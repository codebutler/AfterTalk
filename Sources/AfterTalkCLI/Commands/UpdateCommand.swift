// UpdateCommand.swift
// AfterTalkCLI
//
// Channel-aware update checker CLI (`aft update`):
// Checks `latest.json` from GitHub Releases (or `--manifest-url`), compares the
// running build's SemVer against the advertised release, and prints upgrade
// instructions tailored to the detected install channel (`macos-dmg`,
// `mac-app-store`, `debian-apt`, `arch-aur`, `linux-appimage`, `docker`, `source-build`).

import ArgumentParser
import Foundation
import AfterTalkClient

struct UpdateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update",
        abstract: "Check for a newer AfterTalk release and show upgrade instructions"
    )

    @OptionGroup var root: AFTCommand

    @Flag(name: .long, help: "Emit machine-readable JSON output")
    var json: Bool = false

    @Option(
        name: .long,
        help: "Override the detected install channel (macos-dmg, mac-app-store, debian-apt, arch-aur, linux-appimage, docker, source-build)"
    )
    var channel: String?

    @Option(
        name: .long,
        help: "Override the latest.json manifest URL (supports https://, http://, or file:/// for testing)"
    )
    var manifestURL: String?

    @Option(
        name: .long,
        help: "Override the current installed version for comparison (e.g. 1.2.0)"
    )
    var currentVersion: String?

    func run() async throws {
        root.globalOptions.configureLogging()

        var channelOverride: InstallChannel?
        if let rawChannel = channel {
            guard let parsed = InstallChannel(identifier: rawChannel) else {
                let valid = InstallChannel.allCases.map(\.rawValue).joined(separator: ", ")
                throw ValidationError("Unknown install channel '\(rawChannel)'. Valid values: \(valid)")
            }
            channelOverride = parsed
        }

        var manifestURLOverride: URL?
        if let rawURL = manifestURL {
            let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("/") {
                manifestURLOverride = URL(fileURLWithPath: trimmed)
            } else if let parsed = URL(string: trimmed), parsed.scheme != nil {
                manifestURLOverride = parsed
            } else {
                throw ValidationError("Invalid --manifest-url '\(rawURL)'. Pass an https://, http://, or file:/// URL.")
            }
        }

        var environment = ProcessInfo.processInfo.environment
        if let rawVersion = currentVersion {
            guard SemanticVersion(rawVersion) != nil else {
                throw ValidationError("Invalid --current-version '\(rawVersion)'. Expected Semantic Version (e.g. 1.2.0).")
            }
            environment[AfterTalkVersionResolver.overrideEnvironmentKey] = rawVersion
        }

        let probe = InstallChannelProbe.current(environment: environment)
        let config = UpdateCheckConfiguration.current(
            probe: probe,
            channelOverride: channelOverride,
            manifestURLOverride: manifestURLOverride
        )
        let service = UpdateCheckService(configuration: config)
        let status = await service.check(
            trigger: .manual,
            automaticChecksEnabled: true,
            environment: environment
        )

        let report = UpdateCheckReport(
            status: status,
            detection: config.detection,
            current: config.currentVersion,
            appImagePath: config.appImagePath
        )

        if json {
            let data = try report.encodedJSON()
            if let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        } else {
            printHumanReadable(status: status, report: report)
        }

        if case .failed = status {
            throw ExitCode.failure
        }
    }

    private func printHumanReadable(status: UpdateStatus, report: UpdateCheckReport) {
        print(status.summary)
        print("")
        print("Current version: \(report.currentVersion)")
        if let latest = report.latestVersion {
            if let tag = report.tag, !tag.isEmpty {
                print("Latest release:  \(latest) (\(tag))")
            } else {
                print("Latest release:  \(latest)")
            }
        }
        print("Install channel: \(report.channelName) (\(report.channel))")

        let showUpgradeGuidance: Bool = {
            switch status {
            case .updateAvailable, .unknownCurrentVersion:
                return true
            default:
                return false
            }
        }()

        if showUpgradeGuidance {
            if let notes = report.releaseNotes, !notes.isEmpty {
                print("")
                print("What's New:")
                print(notes)
            }

            let instructions = report.instructions
            print("")
            print("\(instructions.headline):")
            print("  \(instructions.detail)")
            if !instructions.commands.isEmpty {
                print("")
                for command in instructions.commands {
                    print("  \(command)")
                }
            }
            if instructions.downloadURL != nil || instructions.releaseURL != nil {
                print("")
            }
            if let downloadURL = instructions.downloadURL {
                print("Download: \(downloadURL)")
            }
            if let releaseURL = instructions.releaseURL {
                print("Release:  \(releaseURL)")
            }
        }
    }
}
