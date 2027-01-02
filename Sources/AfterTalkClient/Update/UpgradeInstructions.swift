// UpgradeInstructions.swift
// AfterTalkClient
//
// Channel-appropriate "how do I upgrade?" guidance shared verbatim by the
// Platinum Update dialog, `aft update`, and the `app_update_check` MCP tool, so
// all three frontends always give identical advice.

import Foundation
import Utilities

/// Upgrade guidance for one ``InstallChannel``.
public struct UpgradeInstructions: Codable, Sendable, Equatable {
    /// Channel the guidance applies to.
    public var channel: InstallChannel
    /// One-line headline (`Update with APT`).
    public var headline: String
    /// Short explanatory sentence.
    public var detail: String
    /// Copy-pasteable shell commands, primary first (may be empty, e.g. Sparkle / App Store).
    public var commands: [String]
    /// Direct download for this channel/architecture, when one exists.
    public var downloadURL: String?
    /// GitHub Release page.
    public var releaseURL: String?
    /// `true` when the native in-app path is Sparkle 2 (``InstallChannel/macOSDMG``).
    public var usesSparkle: Bool

    public init(
        channel: InstallChannel,
        headline: String,
        detail: String,
        commands: [String] = [],
        downloadURL: String? = nil,
        releaseURL: String? = nil,
        usesSparkle: Bool = false
    ) {
        self.channel = channel
        self.headline = headline
        self.detail = detail
        self.commands = commands
        self.downloadURL = downloadURL
        self.releaseURL = releaseURL
        self.usesSparkle = usesSparkle
    }

    /// The command shown (and copied) in the Update dialog.
    public var primaryCommand: String? { commands.first }

    /// GitHub Releases landing page used when no manifest is available.
    public static let releasesPageURL = "https://github.com/codebutler/AfterTalk/releases"

    /// Container image that `.github/workflows/release.yml` publishes with each release.
    public static let dockerImage = "ghcr.io/codebutler/aftertalk"

    /// Builds guidance for `detection` using the (optional) fetched `manifest`.
    ///
    /// - Parameters:
    ///   - detection: Detected install channel (and package name, when known).
    ///   - manifest: Parsed `latest.json`; supplies download/release URLs when present.
    ///   - architecture: Host CPU architecture for asset selection.
    ///   - appImagePath: `$APPIMAGE` for AppImage installs (enables an AppImageUpdate command).
    public static func make(
        detection: InstallChannelDetection,
        manifest: UpdateManifest?,
        architecture: HostArchitecture = .current,
        appImagePath: String? = nil
    ) -> UpgradeInstructions {
        let channel = detection.channel
        let download = manifest?.download(for: channel, architecture: architecture, packageName: detection.packageName)
        let releaseURL = manifest?.releaseURL ?? releasesPageURL

        switch channel {
        case .macOSDMG:
            return UpgradeInstructions(
                channel: channel,
                headline: "Update with Sparkle",
                detail: "Choose AfterTalk > Check for Updates… to download, verify, and install the update automatically, or download the notarized disk image.",
                commands: [],
                downloadURL: download?.url,
                releaseURL: releaseURL,
                usesSparkle: true
            )

        case .macAppStore:
            return UpgradeInstructions(
                channel: channel,
                headline: "Update from the Mac App Store",
                detail: "Updates for this copy of AfterTalk are delivered by the Mac App Store.",
                commands: [],
                downloadURL: nil,
                releaseURL: nil
            )

        case .debianAPT where detection.packageName == InstallChannelDetector.daemonPackage:
            // Releases and the APT repository don't have this package. The others would remove its service.
            let version = manifest?.version ?? "<version>"
            return UpgradeInstructions(
                channel: channel,
                headline: "Update the daemon package",
                detail: "This package was built from the source code. In that folder, get the new code, then build and install the package again.",
                commands: [
                    "git pull && swift build -c release --static-swift-stdlib --product aft",
                    "./deploy/raspberry-pi/build-deb.sh .build/release/aft \(version) \(architecture.debianName) dist",
                    "sudo apt install ./dist/aftertalk-daemon_\(version)_\(architecture.debianName).deb",
                ],
                releaseURL: releaseURL
            )

        case .debianAPT:
            var commands = ["sudo apt update && sudo apt upgrade"]
            // The name comes from the update manifest and ends up in a command run as root, so only plain names.
            if let download, isPlainFileName(download.fileName) {
                // Manual fallback when the static APT repository is not configured. The manifest
                // carries the release's SHA-256, so gate the root install on matching that digest
                // (`sha256sum --check` exits non-zero and stops the `&&` chain on any mismatch).
                if let digest = download.sha256, isHexDigest(digest) {
                    commands.append("echo '\(digest)  \(download.fileName)' | sha256sum --check && sudo apt install ./\(download.fileName)")
                } else {
                    commands.append("sudo apt install ./\(download.fileName)")
                }
            }
            return UpgradeInstructions(
                channel: channel,
                headline: "Update with APT",
                detail: "Run the command below in Terminal. If you installed the .deb by hand, download the new package and install it with apt; the command first checks the download against the release's SHA-256.",
                commands: commands,
                downloadURL: download?.url,
                releaseURL: releaseURL
            )

        case .archAUR:
            let package = detection.packageName ?? "aftertalk-bin"
            return UpgradeInstructions(
                channel: channel,
                headline: "Update with Pacman",
                detail: "Upgrade \(package) from the AfterTalk Pacman repository with pacman.",
                commands: ["sudo pacman -Syu"],
                downloadURL: download?.url,
                releaseURL: releaseURL
            )

        case .linuxAppImage:
            var commands: [String] = []
            if let appImagePath, !appImagePath.isEmpty {
                // AppImageUpdate reads the embedded gh-releases-zsync update information and
                // downloads only the changed blocks described by the published .zsync file.
                commands.append("appimageupdatetool \(appImagePath.shellSingleQuoted)")
            }
            return UpgradeInstructions(
                channel: channel,
                headline: "Update the AppImage",
                detail: "Use AppImageUpdate for a fast delta (.zsync) update, or download the new AppImage and replace the old one.",
                commands: commands,
                downloadURL: download?.url,
                releaseURL: releaseURL
            )

        case .docker:
            // A container can't replace its own image, so both commands are for the computer that runs Docker.
            return UpgradeInstructions(
                channel: channel,
                headline: "Update the Docker image",
                detail: "On the computer that runs Docker, get the new image and start the container again. With Docker Compose, run the command below in the folder with docker-compose.yml. If that file names a version instead of \"latest\", change it first.",
                commands: [
                    "docker compose pull && docker compose up -d",
                    "docker pull \(dockerImage)",
                ],
                downloadURL: nil,
                releaseURL: releaseURL
            )

        case .sourceBuild:
            return UpgradeInstructions(
                channel: channel,
                headline: "Update your source build",
                detail: "Pull the latest source and rebuild, or download a packaged release from GitHub.",
                commands: ["git pull && swift build -c release"],
                downloadURL: nil,
                releaseURL: releaseURL
            )
        }
    }
}

/// Whether a name can stand in a shell command as it is.
private func isPlainFileName(_ name: String) -> Bool {
    !name.hasPrefix("-") && !name.hasPrefix(".") && !name.isEmpty && name.unicodeScalars.allSatisfy { scalar in
        switch scalar {
        case "A"..."Z", "a"..."z", "0"..."9", ".", "_", "+", "-", "~": return true
        default: return false
        }
    }
}

/// Whether a string is a 64-character lowercase hex SHA-256 digest, safe to place in a shell command.
private func isHexDigest(_ value: String) -> Bool {
    value.count == 64 && value.unicodeScalars.allSatisfy { scalar in
        switch scalar {
        case "0"..."9", "a"..."f": return true
        default: return false
        }
    }
}
