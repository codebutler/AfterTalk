// SetupWizardDefaultsTests.swift
// AfterTalkClientTests

import XCTest
@testable import AfterTalkClient

final class SetupWizardDefaultsTests: XCTestCase {
    func testRecommendedDraftDefaults() {
        let draft = SetupWizardDefaults.makeRecommendedDraft(
            hostName: "Quadra 800",
            homeDirectory: "/Users/alice",
            platform: .macOS,
            environment: [:],
            directoryExists: { $0 == "/Users/alice/Public" }
        )

        // Router defaults off (only enabled if user has real vintage Mac hardware)
        XCTAssertFalse(draft.enableRouter)
        XCTAssertEqual(draft.routerZoneName, "AfterTalk")
        XCTAssertEqual(draft.routerSeedModeIndex, 0)
        XCTAssertTrue(draft.routerBridgeLToUDP)
        XCTAssertFalse(draft.routerBridgeTashTalk)

        // File Sharing defaults on, sharing ~/Public with guest + TCP enabled
        XCTAssertTrue(draft.enableFileSharing)
        XCTAssertEqual(draft.fileSharingServerName, "Quadra 800")
        XCTAssertEqual(draft.sharedFolderPath, "/Users/alice/Public")
        XCTAssertEqual(draft.sharedVolumeName, "Public")
        XCTAssertTrue(draft.sharedFolderExists)
        XCTAssertTrue(draft.fileSharingAllowGuest)
        XCTAssertFalse(draft.fileSharingReadOnly)
        XCTAssertTrue(draft.fileSharingEnableTCP)

        // Printing defaults on with all 5 Classic AppleTalk virtual printers enabled
        XCTAssertTrue(draft.enablePrinting)
        XCTAssertTrue(draft.enableLaserWriter)
        XCTAssertTrue(draft.enableImageWriterII)
        XCTAssertTrue(draft.enableImageWriterLQ)
        XCTAssertTrue(draft.enableDeskWriter)
        XCTAssertTrue(draft.enableStyleWriter)
        XCTAssertFalse(draft.enableLPR)
        XCTAssertEqual(draft.enabledVirtualPrinterCount, 5)
        XCTAssertEqual(draft.printOutputDirectory, "/Users/alice/Downloads/AfterTalk Prints")

        // Retro Proxy defaults on
        XCTAssertTrue(draft.enableHTTPProxy)
        XCTAssertEqual(draft.proxyPort, "8080")
        XCTAssertTrue(draft.proxyUpgradeHTTPS)
        XCTAssertFalse(draft.enableTLSBridge)

        // P2P defaults on and Discoverable (index 1)
        XCTAssertTrue(draft.enableP2P)
        XCTAssertEqual(draft.p2pDisplayName, "Quadra 800")
        XCTAssertEqual(draft.p2pZoneName, "AfterTalk")
        XCTAssertEqual(draft.p2pVisibilityIndex, 1)

        // MCP defaults on
        XCTAssertTrue(draft.enableMCP)
        XCTAssertFalse(draft.mcpReadOnly)
        XCTAssertFalse(draft.mcpEnableLocalHTTP)

        // Extras default unchecked
        XCTAssertFalse(draft.enableTimeServer)
        XCTAssertFalse(draft.enableMacIPGateway)
        XCTAssertFalse(draft.enableARAPServer)
        XCTAssertFalse(draft.enableNetBootServer)
    }

    func testLinuxXDGPublicDirectoryResolution() {
        let resolved = SetupWizardDefaults.resolveDefaultSharedFolder(
            homeDirectory: "/home/bob",
            platform: .linux,
            environment: ["XDG_PUBLICSHARE_DIR": "$HOME/SharedPublic"],
            directoryExists: { $0 == "/home/bob/SharedPublic" }
        )

        XCTAssertEqual(resolved.path, "/home/bob/SharedPublic")
        XCTAssertEqual(resolved.volumeName, "SharedPublic")
        XCTAssertTrue(resolved.existsOnDisk)
    }

    func testMissingPublicDirectoryReportsCreateNote() {
        let resolved = SetupWizardDefaults.resolveDefaultSharedFolder(
            homeDirectory: "/Users/carol",
            platform: .macOS,
            environment: [:],
            directoryExists: { _ in false }
        )

        XCTAssertEqual(resolved.path, "/Users/carol/Public")
        XCTAssertFalse(resolved.existsOnDisk)
        XCTAssertTrue(resolved.originNote.contains("create"))
    }

    func testServerNameFallbackAndTruncation() {
        XCTAssertEqual(SetupWizardDefaults.defaultServerName(hostName: nil), "AfterTalk")
        XCTAssertEqual(SetupWizardDefaults.defaultServerName(hostName: "   "), "AfterTalk")
        let longName = String(repeating: "A", count: 50)
        XCTAssertEqual(SetupWizardDefaults.defaultServerName(hostName: longName).count, 31)
    }

    func testMCPClientConfigAndProxyEndpointFormatting() {
        let json = SetupWizardDefaults.mcpClientConfigJSON(command: "/usr/local/bin/aft")
        XCTAssertTrue(json.contains("\"aftertalk\""))
        XCTAssertTrue(json.contains("\"command\": \"/usr/local/bin/aft\""))
        XCTAssertTrue(json.contains("\"args\": [\"mcp\"]"))

        XCTAssertEqual(
            SetupWizardDefaults.claudeCodeMCPCommand(command: "/Applications/AfterTalk.app/Contents/MacOS/aft"),
            "claude mcp add aftertalk -- /Applications/AfterTalk.app/Contents/MacOS/aft mcp"
        )
        XCTAssertEqual(
            SetupWizardDefaults.claudeCodeMCPCommand(command: "/Applications/After Talk.app/Contents/MacOS/aft"),
            "claude mcp add aftertalk -- \"/Applications/After Talk.app/Contents/MacOS/aft\" mcp"
        )

        XCTAssertEqual(SetupWizardDefaults.proxyEndpoint(hostIP: "192.168.1.42", port: "8080"), "192.168.1.42:8080")
        XCTAssertEqual(SetupWizardDefaults.proxyEndpoint(hostIP: nil, port: ""), "<this-computer-ip>:8080")
    }

    func testCLIPathResolverPriority() {
        // Prefers /usr/local/bin/aft symlink when present
        let symlinkPath = CLIPathResolver.resolvedMCPCommandPath(
            bundlePath: "/Applications/AfterTalk.app",
            executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
            platform: .macOS,
            fileExists: { $0 == "/usr/local/bin/aft" || $0 == "/Applications/AfterTalk.app/Contents/MacOS/aft" }
        )
        XCTAssertEqual(symlinkPath, "/usr/local/bin/aft")

        // Falls back to bundled /Applications/AfterTalk.app/Contents/MacOS/aft when symlink is absent
        let appCLIPath = CLIPathResolver.resolvedMCPCommandPath(
            bundlePath: "/Applications/AfterTalk.app",
            executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
            platform: .macOS,
            fileExists: { $0 == "/Applications/AfterTalk.app/Contents/MacOS/aft" }
        )
        XCTAssertEqual(appCLIPath, "/Applications/AfterTalk.app/Contents/MacOS/aft")

        // Falls back to sibling aft next to SwiftPM debug binary
        let devCLIPath = CLIPathResolver.resolvedMCPCommandPath(
            bundlePath: "/Users/alice/AfterTalk/.build/debug",
            executablePath: "/Users/alice/AfterTalk/.build/debug/AfterTalkGUI",
            platform: .macOS,
            fileExists: { $0 == "/Users/alice/AfterTalk/.build/debug/aft" }
        )
        XCTAssertEqual(devCLIPath, "/Users/alice/AfterTalk/.build/debug/aft")

        // Linux prefers /usr/bin/aft when packaged
        let linuxPath = CLIPathResolver.resolvedMCPCommandPath(
            bundlePath: "/usr/bin",
            executablePath: "/usr/bin/AfterTalkGUI",
            platform: .linux,
            fileExists: { $0 == "/usr/bin/aft" }
        )
        XCTAssertEqual(linuxPath, "/usr/bin/aft")

        // Symlink status inspection
        XCTAssertEqual(
            CLIPathResolver.inspectSymlinkStatus(
                bundlePath: "/Applications/AfterTalk.app",
                executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
                platform: .macOS,
                fileExists: { $0 == "/Applications/AfterTalk.app/Contents/MacOS/aft" }
            ),
            .notInstalled
        )
        XCTAssertEqual(
            CLIPathResolver.inspectSymlinkStatus(
                bundlePath: "/Applications/AfterTalk.app",
                executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
                platform: .macOS,
                fileExists: { $0 == "/usr/local/bin/aft" }
            ),
            .installed(path: "/usr/local/bin/aft")
        )
    }

    func testApplicationsInstallPlanner() {
        XCTAssertTrue(ApplicationsInstallPlanner.isInApplicationsFolder(bundlePath: "/Applications/AfterTalk.app"))
        XCTAssertFalse(ApplicationsInstallPlanner.needsMoveToApplications(bundlePath: "/Applications/AfterTalk.app"))

        XCTAssertTrue(ApplicationsInstallPlanner.needsMoveToApplications(bundlePath: "/Users/alice/Downloads/AfterTalk.app"))
        XCTAssertFalse(ApplicationsInstallPlanner.isTranslocatedOrMountedVolume(bundlePath: "/Users/alice/Downloads/AfterTalk.app"))

        XCTAssertTrue(ApplicationsInstallPlanner.needsMoveToApplications(bundlePath: "/Volumes/AfterTalk/AfterTalk.app"))
        XCTAssertTrue(ApplicationsInstallPlanner.isTranslocatedOrMountedVolume(bundlePath: "/Volumes/AfterTalk/AfterTalk.app"))

        XCTAssertTrue(ApplicationsInstallPlanner.isTranslocatedOrMountedVolume(bundlePath: "/private/var/folders/xx/AppTranslocation/1234/d/AfterTalk.app"))

        // Bare SwiftPM dev binary is not an .app bundle
        XCTAssertFalse(ApplicationsInstallPlanner.isAppBundle(bundlePath: "/Users/alice/AfterTalk/.build/debug"))
        XCTAssertFalse(ApplicationsInstallPlanner.needsMoveToApplications(bundlePath: "/Users/alice/AfterTalk/.build/debug"))

        XCTAssertEqual(
            ApplicationsInstallPlanner.destinationPath(for: "/Users/alice/Downloads/AfterTalk.app"),
            "/Applications/AfterTalk.app"
        )
    }
}
