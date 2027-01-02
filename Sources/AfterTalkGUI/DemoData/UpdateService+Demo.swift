// UpdateService+Demo.swift
// AfterTalkGUI
//
// A made-up update for screenshots.

import Foundation
import AfterTalkClient

extension UpdateService {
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
}
