// SetupWizardDefaultsTests.swift
// AfterTalkClientTests

import Foundation
import Testing
@testable import AfterTalkClient

struct SetupWizardDefaultsTests {
    @Test func recommendedDraftDefaults() {
        let draft = SetupWizardDefaults.makeRecommendedDraft(
            hostName: "Quadra 800",
            homeDirectory: "/Users/alice",
            platform: .macOS,
            environment: [:],
            directoryExists: { $0 == "/Users/alice/Public" }
        )

        // Router defaults off (only enabled if user has real vintage Mac hardware)
        #expect(!draft.enableRouter)
        #expect(draft.routerZoneName == "AfterTalk")
        #expect(draft.routerSeedModeIndex == 0)
        #expect(draft.routerBridgeLToUDP)
        #expect(!draft.routerBridgeTashTalk)

        // File Sharing defaults on, sharing ~/Public with guest + TCP enabled
        #expect(draft.enableFileSharing)
        #expect(draft.sharedFolderPath == "/Users/alice/Public")
        #expect(draft.sharedVolumeName == "Public")
        #expect(draft.sharedFolderExists)
        #expect(draft.fileSharingAllowGuest)
        #expect(!draft.fileSharingReadOnly)
        #expect(draft.fileSharingEnableTCP)

        // Printing defaults on with all 5 Classic AppleTalk virtual printers enabled
        #expect(draft.enablePrinting)
        #expect(draft.enableLaserWriter)
        #expect(draft.enableImageWriterII)
        #expect(draft.enableImageWriterLQ)
        #expect(draft.enableDeskWriter)
        #expect(draft.enableStyleWriter)
        #expect(!draft.enableLPR)
        #expect(draft.enabledVirtualPrinterCount == 5)
        #expect(draft.printOutputDirectory == "/Users/alice/Downloads/AfterTalk Prints")

        // Retro Proxy defaults on
        #expect(draft.enableHTTPProxy)
        #expect(draft.proxyPort == "1984")
        #expect(draft.proxyUpgradeHTTPS)
        #expect(!draft.enableTLSBridge)

        // P2P defaults on and Discoverable (index 1)
        #expect(draft.enableP2P)
        #expect(draft.computerName == "Quadra 800")
        #expect(draft.p2pZoneName == "AfterTalk")
        #expect(draft.p2pVisibilityIndex == 1)

        // Chat defaults on, with the Lobby
        #expect(draft.enableChatRoom && draft.enableLobby)

        // MCP defaults on
        #expect(draft.enableMCP)
        #expect(!draft.mcpReadOnly)

        // Extras default unchecked
        #expect(!draft.enableTimeServer)
        #expect(!draft.enableMacIPGateway)
        #expect(!draft.enableARAPServer)
        #expect(!draft.enableNetBootServer)
    }

    @Test func linuxXDGPublicDirectoryResolution() {
        let resolved = SetupWizardDefaults.resolveDefaultSharedFolder(
            homeDirectory: "/home/bob",
            platform: .linux,
            environment: ["XDG_PUBLICSHARE_DIR": "$HOME/SharedPublic"],
            directoryExists: { $0 == "/home/bob/SharedPublic" }
        )

        #expect(resolved.path == "/home/bob/SharedPublic")
        #expect(resolved.volumeName == "SharedPublic")
        #expect(resolved.existsOnDisk)
    }

    @Test("The home folder, or one above it, is never suggested for sharing", arguments: ["$HOME", "$HOME/", "/home", "/", "$HOME/a/.."])
    func homeIsNoPublicFolder(value: String) {
        let resolved = SetupWizardDefaults.resolveDefaultSharedFolder(
            homeDirectory: "/home/bob", platform: .linux, environment: ["XDG_PUBLICSHARE_DIR": value], directoryExists: { _ in true }
        )
        #expect(resolved.path == "/home/bob/Public")
    }

    @Test func missingPublicDirectoryReportsCreateNote() {
        let resolved = SetupWizardDefaults.resolveDefaultSharedFolder(
            homeDirectory: "/Users/carol",
            platform: .macOS,
            environment: [:],
            directoryExists: { _ in false }
        )

        #expect(resolved.path == "/Users/carol/Public")
        #expect(!resolved.existsOnDisk)
        #expect(resolved.originNote.contains("create"))
    }

    @Test func mcpClientConfigAndProxyEndpointFormatting() {
        let json = SetupWizardDefaults.mcpClientConfigJSON(command: "/usr/local/bin/aft")
        #expect(json.contains("\"aftertalk\""))
        #expect(json.contains("\"command\": \"/usr/local/bin/aft\""))
        #expect(json.contains("\"args\": [\"mcp\"]"))

        #expect(SetupWizardDefaults.claudeCodeMCPCommand(command: "/Applications/AfterTalk.app/Contents/MacOS/aft") == "claude mcp add --scope user aftertalk -- /Applications/AfterTalk.app/Contents/MacOS/aft mcp")
        #expect(SetupWizardDefaults.claudeCodeMCPCommand(command: "/Applications/After Talk.app/Contents/MacOS/aft") == "claude mcp add --scope user aftertalk -- '/Applications/After Talk.app/Contents/MacOS/aft' mcp")

        #expect(SetupWizardDefaults.proxyEndpoint(hostIP: "192.168.1.42", port: "1984") == "192.168.1.42:1984")
        #expect(SetupWizardDefaults.proxyEndpoint(hostIP: nil, port: "") == "<this-computer-ip>:1984")
    }

    // MARK: - Agent Setup Instructions

    private static let appCLI = "/Applications/AfterTalk.app/Contents/MacOS/aft"
    private static let spacedCLI = "/Users/alice/My Apps/AfterTalk.app/Contents/MacOS/aft"

    private func parseJSONObject(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> [String: Any] {
        let data = try #require(text.data(using: .utf8), sourceLocation: sourceLocation)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any], sourceLocation: sourceLocation)
    }

    @Test func agentTabsOrderAndTitles() {
        #expect(MCPAgentKind.allCases.map(\.displayName) == ["Claude Code", "Claude Desktop", "Codex", "Cursor", "VS Code", "Other"])
        let all = MCPAgentSetupInstructions.allInstructions(context: MCPAgentSetupContext(command: Self.appCLI, platform: .macOS))
        #expect(all.map(\.agent) == MCPAgentKind.allCases)
        for item in all {
            #expect(!item.summary.isEmpty)
            #expect(item.summary.contains("Settings > MCP"), "\(item.agent) should mention approval")
            #expect(!item.snippets.isEmpty)
            // Snippet IDs must be unique so each Copy button tracks its own "Copied!" state
            #expect(Set(item.snippets.map(\.id)).count == item.snippets.count)
        }
    }

    @Test func claudeCodeInstructions() {
        let ctx = MCPAgentSetupContext(command: Self.appCLI, platform: .macOS)
        let item = MCPAgentSetupInstructions.instructions(for: .claudeCode, context: ctx)
        #expect(item.configFilePath == nil)
        #expect(item.snippets.count == 1)
        #expect(item.snippets[0].format == .shell)
        #expect(item.snippets[0].copyLabel == "Copy Command")
        #expect(item.snippets[0].text == "claude mcp add --scope user aftertalk -- \(Self.appCLI) mcp")

        let spaced = MCPAgentSetupInstructions.instructions(
            for: .claudeCode,
            context: MCPAgentSetupContext(command: Self.spacedCLI, platform: .macOS)
        )
        #expect(spaced.snippets[0].text == "claude mcp add --scope user aftertalk -- '\(Self.spacedCLI)' mcp")
    }

    @Test func claudeDesktopInstructionsAndPlatformPaths() throws {
        let mac = MCPAgentSetupInstructions.instructions(
            for: .claudeDesktop,
            context: MCPAgentSetupContext(command: Self.appCLI, platform: .macOS)
        )
        #expect(mac.configFilePath == "~/Library/Application Support/Claude/claude_desktop_config.json")
        #expect(mac.summary.contains("Settings > Developer"))
        #expect(mac.summary.contains("Edit Config"))
        #expect(mac.snippets.first?.format == .json)
        #expect(mac.snippets.first?.copyLabel == "Copy JSON")

        let root = try parseJSONObject(try #require(mac.snippets.first?.text))
        let servers = try #require(root["mcpServers"] as? [String: Any])
        let entry = try #require(servers["aftertalk"] as? [String: Any])
        #expect((entry["command"] as? String) == Self.appCLI)
        #expect((entry["args"] as? [String]) == ["mcp"])
        #expect(entry["type"] == nil)

        let linux = MCPAgentSetupInstructions.instructions(
            for: .claudeDesktop,
            context: MCPAgentSetupContext(command: "/usr/bin/aft", platform: .linux)
        )
        #expect(linux.configFilePath == "~/.config/Claude/claude_desktop_config.json")
    }

    @Test func codexCommandAndTOML() {
        let item = MCPAgentSetupInstructions.instructions(
            for: .codex,
            context: MCPAgentSetupContext(command: Self.appCLI, platform: .macOS)
        )
        #expect(item.configFilePath == nil)
        #expect(item.snippets.map(\.format) == [.shell])
        #expect(item.snippets[0].copyLabel == "Copy Command")
        #expect(item.snippets[0].text == "codex mcp add aftertalk -- \(Self.appCLI) mcp")

        // TOML helper still escapes quotes and backslashes for direct callers
        #expect(MCPAgentSetupInstructions.codexConfigTOML(command: Self.appCLI) == """
            [mcp_servers.aftertalk]
            command = "\(Self.appCLI)"
            args = ["mcp"]
            """)
        #expect(MCPAgentSetupInstructions.codexConfigTOML(command: #"/opt/a"b\aft"#).split(separator: "\n")[1] == #"command = "/opt/a\"b\\aft""#)
        #expect(MCPAgentSetupInstructions.codexCommand(command: Self.spacedCLI) == "codex mcp add aftertalk -- '\(Self.spacedCLI)' mcp")
    }

    @Test func cursorInstructions() throws {
        for platform in [MountPlatformKind.macOS, .linux] {
            let item = MCPAgentSetupInstructions.instructions(
                for: .cursor,
                context: MCPAgentSetupContext(command: Self.spacedCLI, platform: platform)
            )
            #expect(item.configFilePath == "~/.cursor/mcp.json")
            #expect(item.summary.contains(".cursor/mcp.json"))
            let root = try parseJSONObject(try #require(item.snippets.first?.text))
            let entry = try #require((root["mcpServers"] as? [String: Any])?["aftertalk"] as? [String: Any])
            // JSON keeps the raw path (no shell quoting inside JSON strings)
            #expect((entry["command"] as? String) == Self.spacedCLI)
        }
    }

    @Test func vsCodeServersSchema() throws {
        let item = MCPAgentSetupInstructions.instructions(
            for: .vsCode,
            context: MCPAgentSetupContext(command: Self.appCLI, platform: .macOS)
        )
        #expect(item.configFilePath == ".vscode/mcp.json")
        let root = try parseJSONObject(try #require(item.snippets.first?.text))
        #expect(root["mcpServers"] == nil, "VS Code uses a top-level \"servers\" key")
        let entry = try #require((root["servers"] as? [String: Any])?["aftertalk"] as? [String: Any])
        #expect((entry["type"] as? String) == "stdio")
        #expect((entry["command"] as? String) == Self.appCLI)
        #expect((entry["args"] as? [String]) == ["mcp"])
    }

    @Test func otherInstructions() throws {
        let item = MCPAgentSetupInstructions.instructions(
            for: .other,
            context: MCPAgentSetupContext(command: Self.spacedCLI, platform: .linux)
        )
        #expect(item.snippets.map(\.format) == [.json, .shell])
        #expect(item.snippets[0].text == SetupWizardDefaults.mcpClientConfigJSON(command: Self.spacedCLI))
        #expect(item.snippets[1].text == "'\(Self.spacedCLI)' mcp")
        _ = try parseJSONObject(item.snippets[0].text)
    }

    @Test func shellQuotingAndJSONEscaping() throws {
        #expect(MCPAgentSetupInstructions.shellQuoted("/usr/local/bin/aft") == "/usr/local/bin/aft")
        #expect(MCPAgentSetupInstructions.shellQuoted("/a b/aft") == "'/a b/aft'")
        #expect(MCPAgentSetupInstructions.shellQuoted("/it's/aft") == #"'/it'\''s/aft'"#)
        #expect(MCPAgentSetupInstructions.shellQuoted("/$HOME/aft") == "'/$HOME/aft'")
        #expect(MCPAgentSetupInstructions.shellQuoted("") == "''")

        let tricky = #"/Users/a"b\c/aft"#
        let root = try parseJSONObject(SetupWizardDefaults.mcpClientConfigJSON(command: tricky))
        let entry = try #require((root["mcpServers"] as? [String: Any])?["aftertalk"] as? [String: Any])
        #expect((entry["command"] as? String) == tricky)
        #expect(MCPAgentSetupInstructions.jsonStringLiteral("a\u{01}\n") == #""a\u0001\n""#)
    }

    @Test func cliPathResolverPriority() {
        // Prefers /usr/local/bin/aft symlink when present
        let symlinkPath = CLIPathResolver.resolvedMCPCommand(
            bundlePath: "/Applications/AfterTalk.app",
            executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
            platform: .macOS,
            fileExists: { $0 == "/usr/local/bin/aft" || $0 == "/Applications/AfterTalk.app/Contents/MacOS/aft" }
        )
        #expect(symlinkPath.path == "/usr/local/bin/aft")

        // Falls back to bundled /Applications/AfterTalk.app/Contents/MacOS/aft when symlink is absent
        let appCLIPath = CLIPathResolver.resolvedMCPCommand(
            bundlePath: "/Applications/AfterTalk.app",
            executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
            platform: .macOS,
            fileExists: { $0 == "/Applications/AfterTalk.app/Contents/MacOS/aft" }
        )
        #expect(appCLIPath.path == "/Applications/AfterTalk.app/Contents/MacOS/aft")

        // Falls back to sibling aft next to SwiftPM debug binary
        let devCLIPath = CLIPathResolver.resolvedMCPCommand(
            bundlePath: "/Users/alice/AfterTalk/.build/debug",
            executablePath: "/Users/alice/AfterTalk/.build/debug/AfterTalkGUI",
            platform: .macOS,
            fileExists: { $0 == "/Users/alice/AfterTalk/.build/debug/aft" }
        )
        #expect(devCLIPath.path == "/Users/alice/AfterTalk/.build/debug/aft")

        // Linux prefers /usr/bin/aft when packaged
        let linuxPath = CLIPathResolver.resolvedMCPCommand(
            bundlePath: "/usr/bin",
            executablePath: "/usr/bin/AfterTalkGUI",
            platform: .linux,
            fileExists: { $0 == "/usr/bin/aft" }
        )
        #expect(linuxPath.path == "/usr/bin/aft")

        // Symlink status inspection
        #expect((CLIPathResolver.inspectSymlinkStatus(
                bundlePath: "/Applications/AfterTalk.app",
                executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
                platform: .macOS,
                fileExists: { $0 == "/Applications/AfterTalk.app/Contents/MacOS/aft" }
            )) == .notInstalled)
        #expect((CLIPathResolver.inspectSymlinkStatus(
                bundlePath: "/Applications/AfterTalk.app",
                executablePath: "/Applications/AfterTalk.app/Contents/MacOS/AfterTalk",
                platform: .macOS,
                fileExists: { $0 == "/usr/local/bin/aft" }
            )) == .installed(path: "/usr/local/bin/aft"))
    }

    @Test("The command of an AppImage names its own file, not the folder that is gone after a restart")
    func appImageCommand() throws {
        let gui = "/tmp/.mount_a/usr/bin/AfterTalkGUI"
        let environment = ["APPIMAGE": "/home/me/After Talk.AppImage", "APPDIR": "/tmp/.mount_a"]
        let image = CLIPathResolver.runningAppImage(executablePath: gui, environment: environment)
        #expect(image == RunningAppImage(path: "/home/me/After Talk.AppImage"))
        #expect(CLIPathResolver.runningAppImage(executablePath: "/usr/bin/AfterTalkGUI", environment: environment) == nil)

        func command(installed: String? = nil) -> MCPLaunchCommand {
            CLIPathResolver.resolvedMCPCommand(
                bundlePath: "/tmp/.mount_a/usr/bin", executablePath: gui, appImage: image, platform: .linux,
                fileExists: { $0 == "/tmp/.mount_a/usr/bin/aft" || $0 == installed }
            )
        }
        #expect(command(installed: "/usr/bin/aft") == MCPLaunchCommand(path: "/usr/bin/aft"))
        let launch = command()
        #expect(launch == MCPLaunchCommand(path: "/home/me/After Talk.AppImage", arguments: ["--cli", "mcp"]))

        let all = MCPAgentSetupInstructions.allInstructions(
            context: MCPAgentSetupContext(command: launch.path, args: launch.arguments, platform: .linux)
        )
        for snippet in all.flatMap(\.snippets) {
            switch snippet.format {
            case .shell: #expect(snippet.text.hasSuffix("'/home/me/After Talk.AppImage' --cli mcp"))
            case .json: #expect(snippet.text.contains(#""args": ["--cli", "mcp"]"#))
            case .toml: Issue.record("no TOML is shown")
            }
        }
    }

    @Test("Without FUSE the command tells the AppImage to unpack itself")
    func extractedAppImageCommand() {
        let folder = "/tmp/appimage_extracted_14eb6d54"
        let gui = folder + "/usr/bin/AfterTalkGUI"
        let image = CLIPathResolver.runningAppImage(
            executablePath: gui,
            environment: [
                "APPIMAGE": "/home/me/AfterTalk.AppImage", "APPDIR": folder,
                "HOME": "/home/me", "XDG_CACHE_HOME": "/shared/cache",
            ]
        )
        #expect(image == RunningAppImage(path: "/home/me/AfterTalk.AppImage", unpackFolder: "/home/me/.cache/aftertalk/appimage"))
        let launch = CLIPathResolver.resolvedMCPCommand(
            bundlePath: folder, executablePath: gui, appImage: image, platform: .linux, fileExists: { _ in false }
        )
        #expect(MCPAgentSetupInstructions.stdioCommand(command: launch.path, args: launch.arguments)
            == "/usr/bin/env TMPDIR=/home/me/.cache/aftertalk/appimage APPIMAGE_EXTRACT_AND_RUN=1 NO_CLEANUP=1 "
                + "/home/me/AfterTalk.AppImage --cli mcp")
    }

    @Test func applicationsInstallPlanner() {
        #expect(ApplicationsInstallPlanner.isInApplicationsFolder(bundlePath: "/Applications/AfterTalk.app"))
        #expect(!ApplicationsInstallPlanner.needsMoveToApplications(bundlePath: "/Applications/AfterTalk.app"))

        #expect(ApplicationsInstallPlanner.needsMoveToApplications(bundlePath: "/Users/alice/Downloads/AfterTalk.app"))
        #expect(!ApplicationsInstallPlanner.isTranslocatedOrMountedVolume(bundlePath: "/Users/alice/Downloads/AfterTalk.app"))

        #expect(ApplicationsInstallPlanner.needsMoveToApplications(bundlePath: "/Volumes/AfterTalk/AfterTalk.app"))
        #expect(ApplicationsInstallPlanner.isTranslocatedOrMountedVolume(bundlePath: "/Volumes/AfterTalk/AfterTalk.app"))

        #expect(ApplicationsInstallPlanner.isTranslocatedOrMountedVolume(bundlePath: "/private/var/folders/xx/AppTranslocation/1234/d/AfterTalk.app"))

        // Bare SwiftPM dev binary is not an .app bundle
        #expect(!ApplicationsInstallPlanner.isAppBundle(bundlePath: "/Users/alice/AfterTalk/.build/debug"))
        #expect(!ApplicationsInstallPlanner.needsMoveToApplications(bundlePath: "/Users/alice/AfterTalk/.build/debug"))

        #expect(ApplicationsInstallPlanner.destinationPath(for: "/Users/alice/Downloads/AfterTalk.app") == "/Applications/AfterTalk.app")
    }
}
