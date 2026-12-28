// UpdateService.swift
// AfterTalkGUI
//
// Channel-aware desktop update coordinator bridging Sparkle 2 on notarized macOS
// DMG builds and `UpdateCheckService` (`latest.json`) on Linux, source builds,
// and macOS dev builds where Sparkle keys are not configured.
//
// Mac App Store builds (`-D AFTERTALK_MAC_APP_STORE`) compile out every Sparkle
// import/symbol and never trigger in-app update checks (App Store Review
// Guideline 2.4.5(vii)).

import Foundation
import AfterTalkClient
import SwiftImGui
#if os(macOS) && !AFTERTALK_MAC_APP_STORE && canImport(Sparkle)
import Sparkle
#endif

@MainActor
final class UpdateService {
    /// `true` when this app target was built for the Mac App Store.
    static var isMacAppStoreBuild: Bool {
        #if AFTERTALK_MAC_APP_STORE
        return true
        #else
        return false
        #endif
    }

    @State var status: UpdateStatus = .idle
    @State var automaticChecksEnabled: Bool = true
    @State var commandCopied: Bool = false

    /// Detected install channel for this copy of AfterTalk.
    let detection: InstallChannelDetection

    /// Running application version resolved from `Info.plist` / `build-info.json` / override.
    let currentVersion: ResolvedAppVersion

    /// Whether Sparkle 2 (`SPUStandardUpdaterController`) is live and owns update checks.
    private(set) var isSparkleActive: Bool = false

    private var preferencesStore: UserDefaultsUpdatePreferencesStore
    private let checker: UpdateCheckService
    private var activeCheckTask: Task<Void, Never>?
    private var copyResetTask: Task<Void, Never>?
    private var hasCheckedOnLaunch: Bool = false

    #if os(macOS) && !AFTERTALK_MAC_APP_STORE && canImport(Sparkle)
    private var sparkleController: SPUStandardUpdaterController?
    #endif

    init(defaults: UserDefaults = .standard) {
        self.preferencesStore = UserDefaultsUpdatePreferencesStore(defaults: defaults)
        self.automaticChecksEnabled = preferencesStore.automaticChecksEnabled

        let probe = InstallChannelProbe.current(isMacAppStoreBuild: Self.isMacAppStoreBuild)
        let bundleShortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let config = UpdateCheckConfiguration.current(
            probe: probe,
            infoDictionaryVersion: bundleShortVersion
        )
        self.detection = config.detection
        self.currentVersion = config.currentVersion
        self.checker = UpdateCheckService(configuration: config)

        configureSparkleIfEligible(environment: probe.environment)
    }

    /// `false` on Mac App Store builds (either compile-time flag or live `_MASReceipt`).
    ///
    /// On platforms without in-app updates (such as WebAssembly), this remains `true` so
    /// menus and Settings can display disabled/grayed-out update controls while
    /// ``canCheckForUpdates`` prevents any check from executing.
    var showsUpdateUI: Bool {
        !Self.isMacAppStoreBuild && detection.channel.allowsInAppUpdateChecks
    }

    /// `true` when this build can actively run in-app software update checks.
    var canCheckForUpdates: Bool {
        PlatformBridge.supportsSoftwareUpdates && showsUpdateUI
    }

    /// Concise channel label displayed in Settings → Application → General.
    var channelCaption: String {
        if isSparkleActive {
            return "Channel: \(detection.channel.displayName) — downloads and installs signed updates automatically."
        }
        return "Channel: \(detection.channel.displayName) — checks GitHub Releases for newer versions."
    }

    // MARK: - Sparkle 2 Setup (macOS DMG only)

    private func configureSparkleIfEligible(environment: [String: String]) {
        #if os(macOS) && !AFTERTALK_MAC_APP_STORE && canImport(Sparkle)
        guard !Self.isMacAppStoreBuild,
              detection.channel == .macOSDMG,
              environment["AFTERTALK_NO_UPDATE_CHECK"] != "1",
              environment["AFTERTALK_CAPTURE_DIR"]?.isEmpty != false,
              environment["AFTERTALK_IDLE_PURITY_CHECK"] != "1" else {
            return
        }

        // Only start Sparkle when running from a packaged .app bundle that actually has
        // both SUFeedURL and a concrete EdDSA public key stamped into Info.plist.
        // Local SwiftPM / unsigned debug builds keep Sparkle idle and use the Platinum
        // Update dialog backed by `latest.json`.
        guard Bundle.main.bundlePath.hasSuffix(".app"),
              let feedURL = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              !feedURL.isEmpty,
              let edKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              !edKey.isEmpty,
              !edKey.contains("$(") else {
            return
        }

        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        controller.updater.automaticallyChecksForUpdates = automaticChecksEnabled
        self.sparkleController = controller
        self.isSparkleActive = true
        #else
        _ = environment
        #endif
    }

    // MARK: - User Actions

    /// Updates the persisted "Check for updates automatically" preference and syncs Sparkle.
    func setAutomaticChecksEnabled(_ enabled: Bool) {
        guard canCheckForUpdates else { return }
        automaticChecksEnabled = enabled
        preferencesStore.automaticChecksEnabled = enabled
        #if os(macOS) && !AFTERTALK_MAC_APP_STORE && canImport(Sparkle)
        sparkleController?.updater.automaticallyChecksForUpdates = enabled
        #endif
    }

    /// Invoked from **AfterTalk → Check for Updates…** or Settings → **Check Now…**.
    ///
    /// Hands off to Sparkle 2 when active on a signed DMG build; otherwise opens the
    /// Platinum Update dialog and checks `latest.json`.
    func checkForUpdatesInteractive(openDialog: () -> Void) {
        guard canCheckForUpdates else { return }

        #if os(macOS) && !AFTERTALK_MAC_APP_STORE && canImport(Sparkle)
        if let sparkleController, isSparkleActive {
            sparkleController.checkForUpdates(nil)
            return
        }
        #endif

        openDialog()
        runManifestCheck(trigger: .manual, onUpdateAvailable: nil)
    }

    /// Triggers a quiet, once-per-24h background check on launch when Sparkle is not active.
    func checkOnLaunchIfNeeded(onUpdateAvailable: @escaping @MainActor () -> Void) {
        guard canCheckForUpdates, !hasCheckedOnLaunch else { return }
        hasCheckedOnLaunch = true

        // Sparkle runs its own scheduled background check loop when active.
        guard !isSparkleActive else { return }
        guard automaticChecksEnabled else { return }
        guard UpdateCheckPolicy.isAutomaticCheckDue(lastCheck: preferencesStore.lastCheckDate) else {
            return
        }

        runManifestCheck(trigger: .automatic, onUpdateAvailable: onUpdateAvailable)
    }

    /// Re-runs the manifest check from inside the Platinum Update dialog.
    func recheckInDialog() {
        guard canCheckForUpdates else { return }
        runManifestCheck(trigger: .manual, onUpdateAvailable: nil)
    }

    /// Copies the primary channel upgrade command to the clipboard with a 2-second
    /// zero-layout-shift `"Copied!"` confirmation label.
    func copyPrimaryCommand() {
        guard let command = status.result?.instructions.primaryCommand, !command.isEmpty else {
            return
        }
        PlatformBridge.copyToClipboard(command)
        commandCopied = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.commandCopied = false
        }
    }

    /// Opens the release page (or GitHub Releases landing page) in the host browser.
    func openReleasesPage() {
        let raw = status.result?.instructions.releaseURL ?? UpgradeInstructions.releasesPageURL
        guard let url = URL(string: raw) else { return }
        PlatformBridge.openURL(url)
    }

    /// Opens the channel's direct download URL in the host browser.
    func openDownloadURL() {
        guard let raw = status.result?.instructions.downloadURL,
              let url = URL(string: raw) else {
            openReleasesPage()
            return
        }
        PlatformBridge.openURL(url)
    }

    /// Cancels any in-flight check (called on shutdown).
    func stop() {
        activeCheckTask?.cancel()
        activeCheckTask = nil
        copyResetTask?.cancel()
        copyResetTask = nil
    }

    // MARK: - Deterministic Demo Seeding (Screenshot QA)

    /// Seeds a deterministic `.updateAvailable` state without performing network I/O.
    func seedDemoUpdateAvailable(
        channel: InstallChannel = .debianAPT,
        currentVersion: String = "1.2.0",
        latestVersion: String = "1.3.0"
    ) {
        activeCheckTask?.cancel()
        commandCopied = false
        let tag = "v\(latestVersion)"
        let manifest = UpdateManifest(
            version: latestVersion,
            tag: tag,
            publishedAt: Date(timeIntervalSince1970: 1_798_380_000),
            releaseURL: "https://github.com/codebutler/AfterTalk/releases/tag/\(tag)",
            releaseNotes: """
            • Channel-aware auto-update system (Sparkle 2 on macOS DMG, APT, AUR & AppImage)
            • Classic Mac OS 9 Platinum Software Update dialog and aft update CLI command
            • Improved EtherTalk and AFP 2.2 session stability on System 7 through Mac OS 9.2
            • Added .zsync delta update metadata for Linux AppImage releases
            """,
            downloads: [
                UpdateAssetKey.macOSDMG: UpdateDownload(
                    url: "https://github.com/codebutler/AfterTalk/releases/download/\(tag)/AfterTalk-\(latestVersion)-macOS.dmg"
                ),
                UpdateAssetKey.debianDesktop(.arm64): UpdateDownload(
                    url: "https://github.com/codebutler/AfterTalk/releases/download/\(tag)/aftertalk_\(latestVersion)_arm64.deb"
                ),
                UpdateAssetKey.debianDesktop(.x86_64): UpdateDownload(
                    url: "https://github.com/codebutler/AfterTalk/releases/download/\(tag)/aftertalk_\(latestVersion)_amd64.deb"
                ),
                UpdateAssetKey.appImage(.x86_64): UpdateDownload(
                    url: "https://github.com/codebutler/AfterTalk/releases/download/\(tag)/AfterTalk-\(latestVersion)-linux-x86_64.AppImage"
                ),
            ]
        )
        let demoDetection = InstallChannelDetection(channel: channel, reason: "demo preview")
        let demoCurrent = ResolvedAppVersion(
            version: SemanticVersion(currentVersion),
            displayString: currentVersion,
            source: "demo"
        )
        let instructions = UpgradeInstructions.make(
            detection: demoDetection,
            manifest: manifest,
            architecture: .x86_64,
            appImagePath: channel == .linuxAppImage ? "/home/user/Applications/AfterTalk-1.2.0-linux-x86_64.AppImage" : nil
        )
        let result = UpdateCheckResult(
            detection: demoDetection,
            current: demoCurrent,
            manifest: manifest,
            instructions: instructions,
            checkedAt: Date()
        )
        status = .updateAvailable(result)
    }

    // MARK: - Private

    private func runManifestCheck(
        trigger: UpdateCheckTrigger,
        onUpdateAvailable: (@MainActor () -> Void)?
    ) {
        activeCheckTask?.cancel()
        if trigger == .manual {
            status = .checking
            commandCopied = false
        }
        let service = checker
        let autoEnabled = automaticChecksEnabled
        activeCheckTask = Task { @MainActor [weak self] in
            let nextStatus = await service.check(
                trigger: trigger,
                automaticChecksEnabled: autoEnabled
            )
            guard !Task.isCancelled, let self else { return }
            switch nextStatus {
            case .updateAvailable, .upToDate, .unknownCurrentVersion:
                self.preferencesStore.lastCheckDate = Date()
            case .idle, .checking, .skipped, .failed:
                break
            }
            if trigger == .manual {
                self.status = nextStatus
            } else if case .updateAvailable = nextStatus {
                self.status = nextStatus
                onUpdateAvailable?()
            }
        }
    }
}
