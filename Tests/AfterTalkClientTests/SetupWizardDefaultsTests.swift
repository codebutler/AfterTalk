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
        XCTAssertEqual(draft.proxyPort, "1984")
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
        XCTAssertFalse(draft.enableChatRoom)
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
            "claude mcp add aftertalk -- '/Applications/After Talk.app/Contents/MacOS/aft' mcp"
        )

        XCTAssertEqual(SetupWizardDefaults.proxyEndpoint(hostIP: "192.168.1.42", port: "1984"), "192.168.1.42:1984")
        XCTAssertEqual(SetupWizardDefaults.proxyEndpoint(hostIP: nil, port: ""), "<this-computer-ip>:1984")
    }

    // MARK: - Agent Setup Instructions

    private static let appCLI = "/Applications/AfterTalk.app/Contents/MacOS/aft"
    private static let spacedCLI = "/Users/alice/My Apps/AfterTalk.app/Contents/MacOS/aft"

    private func parseJSONObject(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let data = try XCTUnwrap(text.data(using: .utf8), file: file, line: line)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any], file: file, line: line)
    }

    func testAgentTabsOrderAndTitles() {
        XCTAssertEqual(
            MCPAgentKind.allCases.map(\.displayName),
            ["Claude Code", "Claude Desktop", "Codex", "Cursor", "VS Code", "Other"]
        )
        let all = MCPAgentSetupInstructions.allInstructions(context: MCPAgentSetupContext(command: Self.appCLI, platform: .macOS))
        XCTAssertEqual(all.map(\.agent), MCPAgentKind.allCases)
        for item in all {
            XCTAssertFalse(item.summary.isEmpty)
            XCTAssertTrue(item.summary.contains("Settings > MCP"), "\(item.agent) should mention approval")
            XCTAssertFalse(item.snippets.isEmpty)
            // Snippet IDs must be unique so each Copy button tracks its own "Copied!" state
            XCTAssertEqual(Set(item.snippets.map(\.id)).count, item.snippets.count)
        }
    }

    func testClaudeCodeInstructions() {
        let ctx = MCPAgentSetupContext(command: Self.appCLI, platform: .macOS)
        let item = MCPAgentSetupInstructions.instructions(for: .claudeCode, context: ctx)
        XCTAssertNil(item.configFilePath)
        XCTAssertEqual(item.snippets.count, 1)
        XCTAssertEqual(item.snippets[0].format, .shell)
        XCTAssertEqual(item.snippets[0].copyLabel, "Copy Command")
        XCTAssertEqual(item.snippets[0].text, "claude mcp add aftertalk -- \(Self.appCLI) mcp")

        let spaced = MCPAgentSetupInstructions.instructions(
            for: .claudeCode,
            context: MCPAgentSetupContext(command: Self.spacedCLI, platform: .macOS)
        )
        XCTAssertEqual(spaced.snippets[0].text, "claude mcp add aftertalk -- '\(Self.spacedCLI)' mcp")
    }

    func testClaudeDesktopInstructionsAndPlatformPaths() throws {
        let mac = MCPAgentSetupInstructions.instructions(
            for: .claudeDesktop,
            context: MCPAgentSetupContext(command: Self.appCLI, platform: .macOS)
        )
        XCTAssertEqual(mac.configFilePath, "~/Library/Application Support/Claude/claude_desktop_config.json")
        XCTAssertTrue(mac.summary.contains("Settings > Developer"))
        XCTAssertTrue(mac.summary.contains("Edit Config"))
        XCTAssertEqual(mac.snippets.first?.format, .json)
        XCTAssertEqual(mac.snippets.first?.copyLabel, "Copy JSON")

        let root = try parseJSONObject(try XCTUnwrap(mac.snippets.first?.text))
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        let entry = try XCTUnwrap(servers["aftertalk"] as? [String: Any])
        XCTAssertEqual(entry["command"] as? String, Self.appCLI)
        XCTAssertEqual(entry["args"] as? [String], ["mcp"])
        XCTAssertNil(entry["type"])

        let linux = MCPAgentSetupInstructions.instructions(
            for: .claudeDesktop,
            context: MCPAgentSetupContext(command: "/usr/bin/aft", platform: .linux)
        )
        XCTAssertEqual(linux.configFilePath, "~/.config/Claude/claude_desktop_config.json")
    }

    func testCodexCommandAndTOML() {
        let item = MCPAgentSetupInstructions.instructions(
            for: .codex,
            context: MCPAgentSetupContext(command: Self.appCLI, platform: .macOS)
        )
        XCTAssertNil(item.configFilePath)
        XCTAssertEqual(item.snippets.map(\.format), [.shell])
        XCTAssertEqual(item.snippets[0].copyLabel, "Copy Command")
        XCTAssertEqual(item.snippets[0].text, "codex mcp add aftertalk -- \(Self.appCLI) mcp")

        // TOML helper still escapes quotes and backslashes for direct callers
        XCTAssertEqual(
            MCPAgentSetupInstructions.codexConfigTOML(command: Self.appCLI),
            """
            [mcp_servers.aftertalk]
            command = "\(Self.appCLI)"
            args = ["mcp"]
            """
        )
        XCTAssertEqual(
            MCPAgentSetupInstructions.codexConfigTOML(command: #"/opt/a"b\aft"#).split(separator: "\n")[1],
            #"command = "/opt/a\"b\\aft""#
        )
        XCTAssertEqual(
            MCPAgentSetupInstructions.codexCommand(command: Self.spacedCLI),
            "codex mcp add aftertalk -- '\(Self.spacedCLI)' mcp"
        )
    }

    func testCursorInstructions() throws {
        for platform in [MountPlatformKind.macOS, .linux] {
            let item = MCPAgentSetupInstructions.instructions(
                for: .cursor,
                context: MCPAgentSetupContext(command: Self.spacedCLI, platform: platform)
            )
            XCTAssertEqual(item.configFilePath, "~/.cursor/mcp.json")
            XCTAssertTrue(item.summary.contains(".cursor/mcp.json"))
            let root = try parseJSONObject(try XCTUnwrap(item.snippets.first?.text))
            let entry = try XCTUnwrap((root["mcpServers"] as? [String: Any])?["aftertalk"] as? [String: Any])
            // JSON keeps the raw path (no shell quoting inside JSON strings)
            XCTAssertEqual(entry["command"] as? String, Self.spacedCLI)
        }
    }

    func testVSCodeServersSchema() throws {
        let item = MCPAgentSetupInstructions.instructions(
            for: .vsCode,
            context: MCPAgentSetupContext(command: Self.appCLI, platform: .macOS)
        )
        XCTAssertEqual(item.configFilePath, ".vscode/mcp.json")
        let root = try parseJSONObject(try XCTUnwrap(item.snippets.first?.text))
        XCTAssertNil(root["mcpServers"], "VS Code uses a top-level \"servers\" key")
        let entry = try XCTUnwrap((root["servers"] as? [String: Any])?["aftertalk"] as? [String: Any])
        XCTAssertEqual(entry["type"] as? String, "stdio")
        XCTAssertEqual(entry["command"] as? String, Self.appCLI)
        XCTAssertEqual(entry["args"] as? [String], ["mcp"])
    }

    func testOtherInstructionsWithAndWithoutHTTP() throws {
        let noHTTP = MCPAgentSetupInstructions.instructions(
            for: .other,
            context: MCPAgentSetupContext(command: Self.appCLI, platform: .macOS, httpURL: nil)
        )
        XCTAssertEqual(noHTTP.snippets.map(\.format), [.json, .shell])
        XCTAssertEqual(noHTTP.snippets[0].text, SetupWizardDefaults.mcpClientConfigJSON(command: Self.appCLI))
        XCTAssertEqual(noHTTP.snippets[1].text, "\(Self.appCLI) mcp")
        XCTAssertNotNil(noHTTP.note)
        _ = try parseJSONObject(noHTTP.snippets[0].text)

        let url = MCPAgentSetupInstructions.localHTTPURL(enabled: true, port: "9000")
        XCTAssertEqual(url, "http://127.0.0.1:9000/mcp")
        let withHTTP = MCPAgentSetupInstructions.instructions(
            for: .other,
            context: MCPAgentSetupContext(command: Self.spacedCLI, platform: .linux, httpURL: url, httpToken: "abc123")
        )
        XCTAssertEqual(withHTTP.snippets.map(\.format), [.json, .shell, .json])
        XCTAssertEqual(withHTTP.snippets[1].text, "'\(Self.spacedCLI)' mcp")
        let http = try XCTUnwrap(
            (parseJSONObject(withHTTP.snippets[2].text)["mcpServers"] as? [String: Any])?["aftertalk"] as? [String: Any]
        )
        XCTAssertEqual(http["type"] as? String, "http")
        XCTAssertEqual(http["url"] as? String, "http://127.0.0.1:9000/mcp")
        XCTAssertEqual(http["headers"] as? [String: String], ["Authorization": "Bearer abc123"])
        XCTAssertNil(withHTTP.note)

        XCTAssertNil(MCPAgentSetupInstructions.localHTTPURL(enabled: false, port: "9000"))
        XCTAssertEqual(MCPAgentSetupInstructions.localHTTPURL(enabled: true, port: " "), "http://127.0.0.1:8748/mcp")
        XCTAssertEqual(MCPAgentSetupInstructions.localHTTPURL(enabled: true, port: "99999"), "http://127.0.0.1:8748/mcp")
    }

    func testShellQuotingAndJSONEscaping() throws {
        XCTAssertEqual(MCPAgentSetupInstructions.shellQuoted("/usr/local/bin/aft"), "/usr/local/bin/aft")
        XCTAssertEqual(MCPAgentSetupInstructions.shellQuoted("/a b/aft"), "'/a b/aft'")
        XCTAssertEqual(MCPAgentSetupInstructions.shellQuoted("/it's/aft"), #"'/it'\''s/aft'"#)
        XCTAssertEqual(MCPAgentSetupInstructions.shellQuoted("/$HOME/aft"), "'/$HOME/aft'")
        XCTAssertEqual(MCPAgentSetupInstructions.shellQuoted(""), "''")

        let tricky = #"/Users/a"b\c/aft"#
        let root = try parseJSONObject(SetupWizardDefaults.mcpClientConfigJSON(command: tricky))
        let entry = try XCTUnwrap((root["mcpServers"] as? [String: Any])?["aftertalk"] as? [String: Any])
        XCTAssertEqual(entry["command"] as? String, tricky)
        XCTAssertEqual(MCPAgentSetupInstructions.jsonStringLiteral("a\u{01}\n"), #""a\u0001\n""#)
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
