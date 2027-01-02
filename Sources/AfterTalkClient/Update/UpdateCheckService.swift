// UpdateCheckService.swift
// AfterTalkClient
//
// Channel-aware update checker shared by the AfterTalk desktop app, `aft update`,
// and the `app_update_check` MCP tool:
//   1. `UpdateCheckPolicy` decides whether a check may run at all
//      (`AFTERTALK_NO_UPDATE_CHECK=1`, Mac App Store, CI / screenshot / debug runs).
//   2. `UpdateCheckService` fetches `latest.json` (`UpdateManifestFetching`), parses
//      it (`UpdateManifest.parse`), compares SemVer (`SemanticVersion`), and attaches
//      channel-appropriate `UpgradeInstructions`.
//
// Networking never blocks Swift's cooperative pool: macOS uses `URLSession`
// async APIs, Linux uses SwiftNIO (`NIOUpdateManifestFetcher`), and `file://`
// manifests are read on a dedicated Dispatch queue.

public import Foundation
#if !os(WASI)
import Dispatch
#endif
import Logging

// MARK: - Policy

/// What initiated an update check.
public enum UpdateCheckTrigger: String, Sendable, Codable {
    /// Background launch-time check (gated by the user preference and environment).
    case automatic
    /// User clicked **Check for Updates…** / ran `aft update`.
    case manual
}

/// Decides whether an update check is permitted in the current environment.
///
/// Honors, for every trigger:
/// - ``InstallChannel/macAppStore`` (store-managed; never contact GitHub)
/// - `AFTERTALK_NO_UPDATE_CHECK=1`
///
/// And additionally for ``UpdateCheckTrigger/automatic`` checks:
/// - the **Check for updates automatically** preference
/// - `CI`, `AFTERTALK_CAPTURE_DIR`, `AFTERTALK_WAYLAND_DEMO`, `AFTERTALK_IDLE_PURITY_CHECK`
/// - `DEBUG` builds unless `AFTERTALK_UPDATE_CHECK_TEST_MODE=1`
public enum UpdateCheckPolicy {
    public static let disableEnvironmentKey = "AFTERTALK_NO_UPDATE_CHECK"
    public static let testModeEnvironmentKey = "AFTERTALK_UPDATE_CHECK_TEST_MODE"

    public enum Decision: Sendable, Equatable {
        case allowed
        case skipped(reason: String)
    }

    public static func evaluate(
        trigger: UpdateCheckTrigger,
        channel: InstallChannel,
        automaticChecksEnabled: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isDebugBuild: Bool = AfterTalkBuildFlags.isDebugBuild
    ) -> Decision {
        guard channel.allowsInAppUpdateChecks else {
            return .skipped(reason: "Updates are managed by the Mac App Store.")
        }
        if isTruthy(environment[disableEnvironmentKey]) {
            return .skipped(reason: "Update checks are disabled by \(disableEnvironmentKey).")
        }
        guard trigger == .automatic else { return .allowed }

        if !automaticChecksEnabled {
            return .skipped(reason: "Automatic update checks are turned off.")
        }
        if isTruthy(environment["CI"]) {
            return .skipped(reason: "Automatic update checks are disabled in CI.")
        }
        if let capture = environment["AFTERTALK_CAPTURE_DIR"], !capture.isEmpty {
            return .skipped(reason: "Automatic update checks are disabled during screenshot capture.")
        }
        if isTruthy(environment["AFTERTALK_WAYLAND_DEMO"]) || isTruthy(environment["AFTERTALK_IDLE_PURITY_CHECK"]) {
            return .skipped(reason: "Automatic update checks are disabled during automated demo runs.")
        }
        if isDebugBuild && !isTruthy(environment[testModeEnvironmentKey]) {
            return .skipped(reason: "Automatic update checks are disabled in DEBUG builds (set \(testModeEnvironmentKey)=1).")
        }
        return .allowed
    }

    /// `1`, `true`, `yes`, `on` (case-insensitive) are truthy.
    static func isTruthy(_ value: String?) -> Bool {
        guard let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return false }
        return ["1", "true", "yes", "on"].contains(normalized)
    }

    /// `true` when an automatic check is due (default cadence: once every 24 hours).
    public static func isAutomaticCheckDue(lastCheck: Date?, now: Date = Date(), interval: TimeInterval = 24 * 60 * 60) -> Bool {
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= interval || now < lastCheck
    }
}

// MARK: - Status

/// Outcome of a completed manifest comparison.
public struct UpdateCheckResult: Sendable, Equatable, Codable {
    /// Detected install channel.
    public var detection: InstallChannelDetection
    /// Running build version.
    public var current: ResolvedAppVersion
    /// Fetched manifest.
    public var manifest: UpdateManifest
    /// Channel-appropriate upgrade guidance.
    public var instructions: UpgradeInstructions
    /// When the check completed.
    public var checkedAt: Date

    public init(
        detection: InstallChannelDetection,
        current: ResolvedAppVersion,
        manifest: UpdateManifest,
        instructions: UpgradeInstructions,
        checkedAt: Date
    ) {
        self.detection = detection
        self.current = current
        self.manifest = manifest
        self.instructions = instructions
        self.checkedAt = checkedAt
    }

    /// Latest advertised version string.
    public var latestVersion: String { manifest.version }

    /// `true` when the running build is known and older than the advertised release.
    public var isUpdateAvailable: Bool {
        guard let current = current.version, let latest = manifest.semanticVersion else { return false }
        return current < latest
    }
}

/// Lifecycle state of an update check (drives the Platinum Update dialog).
public enum UpdateStatus: Sendable, Equatable {
    case idle
    case checking
    /// A newer release is available.
    case updateAvailable(UpdateCheckResult)
    /// The running build is the newest (or newer than) the advertised release.
    case upToDate(UpdateCheckResult)
    /// The latest release is known but the running build has no version metadata.
    case unknownCurrentVersion(UpdateCheckResult)
    /// The check was not performed (policy / App Store).
    case skipped(reason: String)
    /// The check failed (offline, HTTP error, malformed manifest).
    case failed(message: String)

    /// Stable machine identifier (`update-available`, `up-to-date`, ...).
    public var identifier: String {
        switch self {
        case .idle: return "idle"
        case .checking: return "checking"
        case .updateAvailable: return "update-available"
        case .upToDate: return "up-to-date"
        case .unknownCurrentVersion: return "unknown-current-version"
        case .skipped: return "skipped"
        case .failed: return "failed"
        }
    }

    /// The comparison result, when one exists.
    public var result: UpdateCheckResult? {
        switch self {
        case .updateAvailable(let r), .upToDate(let r), .unknownCurrentVersion(let r): return r
        default: return nil
        }
    }

    /// One-line human-readable summary.
    public var summary: String {
        switch self {
        case .idle:
            return "Not checked yet."
        case .checking:
            return "Checking for updates…"
        case .updateAvailable(let r):
            return "AfterTalk \(r.latestVersion) is available — you have \(r.current.displayString)."
        case .upToDate(let r):
            return "AfterTalk \(r.current.displayString) is up to date."
        case .unknownCurrentVersion(let r):
            return "The latest release is AfterTalk \(r.latestVersion) (this is a development build)."
        case .skipped(let reason):
            return reason
        case .failed(let message):
            return message
        }
    }
}

/// Flat, `Codable` report for `aft update --json` and the `app_update_check` MCP tool.
public struct UpdateCheckReport: Codable, Sendable, Equatable {
    public var status: String
    public var message: String
    public var channel: String
    public var channelName: String
    public var channelReason: String
    public var currentVersion: String
    public var latestVersion: String?
    public var tag: String?
    public var publishedAt: Date?
    public var releaseURL: String?
    public var releaseNotes: String?
    public var updateAvailable: Bool
    public var instructions: UpgradeInstructions

    public init(status: UpdateStatus, detection: InstallChannelDetection, current: ResolvedAppVersion, appImagePath: String? = nil) {
        let result = status.result
        self.status = status.identifier
        self.message = status.summary
        self.channel = detection.channel.rawValue
        self.channelName = detection.channel.displayName
        self.channelReason = detection.reason
        self.currentVersion = current.displayString
        self.latestVersion = result?.latestVersion
        self.tag = result?.manifest.tag
        self.publishedAt = result?.manifest.publishedAt
        self.releaseURL = result?.manifest.releaseURL
        self.releaseNotes = result.map { $0.manifest.conciseReleaseNotes(maxLines: 40) }
        self.updateAvailable = result?.isUpdateAvailable ?? false
        self.instructions = result?.instructions
            ?? UpgradeInstructions.make(detection: detection, manifest: nil, appImagePath: appImagePath)
    }

    /// Pretty-printed JSON with sorted keys and RFC 3339 dates.
    public func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

// MARK: - Preferences

/// Persistence for the **Check for updates automatically** preference and last-check timestamp.
public protocol UpdatePreferencesStore: Sendable {
    /// Defaults to `true` until the user opts out.
    var automaticChecksEnabled: Bool { get set }
    /// Timestamp of the last completed automatic or manual check.
    var lastCheckDate: Date? { get set }
}

/// `UserDefaults`-backed ``UpdatePreferencesStore`` shared across macOS and Linux.
/// Safe to share: `UserDefaults` may be used from any thread, but is not marked `Sendable`.
public struct UserDefaultsUpdatePreferencesStore: UpdatePreferencesStore, @unchecked Sendable {
    public static let automaticChecksDefaultsKey = "AfterTalkGUI.AutomaticUpdateChecks"
    public static let lastCheckDefaultsKey = "AfterTalkGUI.LastUpdateCheckDate"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var automaticChecksEnabled: Bool {
        get {
            guard defaults.object(forKey: Self.automaticChecksDefaultsKey) != nil else { return true }
            return defaults.bool(forKey: Self.automaticChecksDefaultsKey)
        }
        set { defaults.set(newValue, forKey: Self.automaticChecksDefaultsKey) }
    }

    public var lastCheckDate: Date? {
        get { defaults.object(forKey: Self.lastCheckDefaultsKey) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Self.lastCheckDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.lastCheckDefaultsKey)
            }
        }
    }
}

// MARK: - Fetching

/// Transport errors surfaced as friendly ``UpdateStatus/failed(message:)`` text.
public enum UpdateFetchError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedURL(String)
    case httpStatus(Int)
    case tooManyRedirects
    case responseTooLarge
    case offline(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedURL(let url):
            return "Unsupported update manifest URL: \(url)"
        case .httpStatus(let code):
            return code == 404
                ? "No published AfterTalk release was found (HTTP 404)."
                : "The update server returned HTTP \(code)."
        case .tooManyRedirects:
            return "The update server redirected too many times."
        case .responseTooLarge:
            return "The update manifest is unexpectedly large."
        case .offline:
            return "Couldn't reach the update server. Check your internet connection and try again."
        }
    }
}

/// Downloads `latest.json` bytes.
public protocol UpdateManifestFetching: Sendable {
    func fetch(_ url: URL, timeoutSeconds: Int) async throws -> Data
}

/// Maximum accepted manifest size (real manifests are ~2–4 KB).
let maxManifestBytes = 1 * 1024 * 1024

/// Reads the list of released versions from a local file.
///
/// Reads `file://` manifests (used by `aft update --manifest-url file:///…` and tests) on a
/// dedicated Dispatch queue so the cooperative thread pool never performs blocking file I/O.
public struct FileUpdateManifestFetcher: UpdateManifestFetching {
    public init() {}

    public func fetch(_ url: URL, timeoutSeconds: Int) async throws -> Data {
        guard url.isFileURL else { throw UpdateFetchError.unsupportedURL(url.absoluteString) }
        #if os(WASI)
        throw UpdateFetchError.unsupportedURL(url.absoluteString)
        #else
        let path = url.path
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard let data = FileManager.default.contents(atPath: path) else {
                    continuation.resume(throwing: UpdateFetchError.offline("No such file: \(path)"))
                    return
                }
                guard data.count <= maxManifestBytes else {
                    continuation.resume(throwing: UpdateFetchError.responseTooLarge)
                    return
                }
                continuation.resume(returning: data)
            }
        }
        #endif
    }
}

#if os(macOS)
/// Refuses redirects from `https` to anything else. The redirect response then counts as the answer, and its status
/// as an error.
private final class SecureRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let isSecure = request.url?.scheme?.lowercased() == "https"
        completionHandler(isSecure || response.url?.scheme?.lowercased() != "https" ? request : nil)
    }
}

/// macOS `URLSession` fetcher (ephemeral session: no cookies, no disk cache; system proxies & trust store).
public struct URLSessionUpdateManifestFetcher: UpdateManifestFetching {
    public init() {}

    public func fetch(_ url: URL, timeoutSeconds: Int) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = TimeInterval(timeoutSeconds)
        config.timeoutIntervalForResource = TimeInterval(timeoutSeconds)
        let session = URLSession(configuration: config, delegate: SecureRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("AfterTalk", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw UpdateFetchError.offline(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw UpdateFetchError.offline("Non-HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw UpdateFetchError.httpStatus(http.statusCode)
        }
        guard data.count <= maxManifestBytes else { throw UpdateFetchError.responseTooLarge }
        return data
    }
}
#endif

/// Fetches the list of released versions.
///
/// Platform default fetcher: `file://` → ``FileUpdateManifestFetcher``; `https://` → `URLSession`
/// on macOS, SwiftNIO + NIOSSL elsewhere (zero `libcurl` for `--static-swift-stdlib` Linux builds).
public struct DefaultUpdateManifestFetcher: UpdateManifestFetching {
    public init() {}

    public func fetch(_ url: URL, timeoutSeconds: Int) async throws -> Data {
        if url.isFileURL {
            return try await FileUpdateManifestFetcher().fetch(url, timeoutSeconds: timeoutSeconds)
        }
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw UpdateFetchError.unsupportedURL(url.absoluteString)
        }
        #if os(macOS)
        return try await URLSessionUpdateManifestFetcher().fetch(url, timeoutSeconds: timeoutSeconds)
        #elseif !os(WASI)
        return try await NIOUpdateManifestFetcher().fetch(url, timeoutSeconds: timeoutSeconds)
        #else
        throw UpdateFetchError.unsupportedURL(url.absoluteString)
        #endif
    }
}

// MARK: - Configuration

/// Everything ``UpdateCheckService`` needs to evaluate a manifest for this install.
public struct UpdateCheckConfiguration: Sendable, Equatable {
    /// Stable `latest.json` URL (self-hosted Cloudflare R2; falls back to GitHub Releases if unavailable).
    public static let defaultManifestURL = UpdateManifest.defaultURL
    /// Environment variable overriding the manifest URL (testing / mirrors).
    public static let manifestURLEnvironmentKey = "AFTERTALK_UPDATE_MANIFEST_URL"

    public var manifestURL: URL
    public var detection: InstallChannelDetection
    public var currentVersion: ResolvedAppVersion
    public var architecture: HostArchitecture
    public var appImagePath: String?
    public var timeoutSeconds: Int

    public init(
        manifestURL: URL = UpdateCheckConfiguration.defaultManifestURL,
        detection: InstallChannelDetection,
        currentVersion: ResolvedAppVersion,
        architecture: HostArchitecture = .current,
        appImagePath: String? = nil,
        timeoutSeconds: Int = 15
    ) {
        self.manifestURL = manifestURL
        self.detection = detection
        self.currentVersion = currentVersion
        self.architecture = architecture
        self.appImagePath = appImagePath
        self.timeoutSeconds = timeoutSeconds
    }

    /// Builds a configuration for the running process.
    ///
    /// - Parameters:
    ///   - probe: Install channel probe (pass the app target's `AFTERTALK_MAC_APP_STORE` flag).
    ///   - infoDictionaryVersion: `CFBundleShortVersionString` from `Bundle.main` (GUI).
    ///   - channelOverride: Explicit channel (`aft update --channel`).
    ///   - manifestURLOverride: Explicit manifest URL (`aft update --manifest-url`).
    public static func current(
        probe: InstallChannelProbe,
        infoDictionaryVersion: String? = nil,
        channelOverride: InstallChannel? = nil,
        manifestURLOverride: URL? = nil
    ) -> UpdateCheckConfiguration {
        var detection = InstallChannelDetector.detect(probe)
        if let channelOverride {
            detection = InstallChannelDetection(channel: channelOverride, reason: "--channel \(channelOverride.rawValue)", packageName: detection.packageName)
        }
        let envURL = probe.environment[manifestURLEnvironmentKey].flatMap { URL(string: $0) }
        return UpdateCheckConfiguration(
            manifestURL: manifestURLOverride ?? envURL ?? defaultManifestURL,
            detection: detection,
            currentVersion: AfterTalkVersionResolver.resolve(probe: probe, infoDictionaryVersion: infoDictionaryVersion),
            architecture: .current,
            appImagePath: probe.appImagePath
        )
    }
}

// MARK: - Service

/// Actor performing policy-gated, channel-aware update checks against `latest.json`.
public actor UpdateCheckService {
    public let configuration: UpdateCheckConfiguration
    private let fetcher: any UpdateManifestFetching
    private let dateProvider: @Sendable () -> Date
    private let logger = Logger(label: "com.codebutler.aftertalk.update")

    public init(
        configuration: UpdateCheckConfiguration,
        fetcher: any UpdateManifestFetching = DefaultUpdateManifestFetcher(),
        dateProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.configuration = configuration
        self.fetcher = fetcher
        self.dateProvider = dateProvider
    }

    /// Runs one check. Never throws: every failure maps to ``UpdateStatus/failed(message:)`` and
    /// every policy veto maps to ``UpdateStatus/skipped(reason:)``.
    public func check(
        trigger: UpdateCheckTrigger,
        automaticChecksEnabled: Bool = true,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isDebugBuild: Bool = AfterTalkBuildFlags.isDebugBuild
    ) async -> UpdateStatus {
        switch UpdateCheckPolicy.evaluate(
            trigger: trigger,
            channel: configuration.detection.channel,
            automaticChecksEnabled: automaticChecksEnabled,
            environment: environment,
            isDebugBuild: isDebugBuild
        ) {
        case .skipped(let reason):
            logger.debug("Skipping \(trigger.rawValue) update check: \(reason)")
            return .skipped(reason: reason)
        case .allowed:
            break
        }

        do {
            let data = try await fetchWithFallback()
            let manifest = try UpdateManifest.parse(data)
            return Self.evaluate(manifest: manifest, configuration: configuration, now: dateProvider())
        } catch {
            let message = (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
            logger.debug("Update check failed: \(message)")
            return .failed(message: message)
        }
    }

    /// Fetches `configuration.manifestURL`, falling back once to ``UpdateManifest/fallbackGitHubURL``
    /// when using the default self-hosted R2 feed and the primary fetch fails.
    private func fetchWithFallback() async throws -> Data {
        do {
            return try await fetcher.fetch(configuration.manifestURL, timeoutSeconds: configuration.timeoutSeconds)
        } catch let primaryError {
            guard configuration.manifestURL == UpdateManifest.defaultURL,
                  UpdateManifest.fallbackGitHubURL != configuration.manifestURL else {
                throw primaryError
            }
            logger.debug("Primary R2 update manifest failed (\(primaryError.localizedDescription)); trying GitHub Releases fallback.")
            do {
                return try await fetcher.fetch(UpdateManifest.fallbackGitHubURL, timeoutSeconds: configuration.timeoutSeconds)
            } catch {
                throw primaryError
            }
        }
    }

    /// Pure comparison of `manifest` against `configuration` (no I/O).
    public static func evaluate(
        manifest: UpdateManifest,
        configuration: UpdateCheckConfiguration,
        now: Date = Date()
    ) -> UpdateStatus {
        let result = UpdateCheckResult(
            detection: configuration.detection,
            current: configuration.currentVersion,
            manifest: manifest,
            instructions: UpgradeInstructions.make(
                detection: configuration.detection,
                manifest: manifest,
                architecture: configuration.architecture,
                appImagePath: configuration.appImagePath
            ),
            checkedAt: now
        )
        guard configuration.currentVersion.version != nil else {
            return .unknownCurrentVersion(result)
        }
        return result.isUpdateAvailable ? .updateAvailable(result) : .upToDate(result)
    }
}
