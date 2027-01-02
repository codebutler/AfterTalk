// ANACopyQuitMCPTests.swift
// AfterTalkMCPTests
//
// End-to-end MCP tool tests for `ana_copy_items` (dual-fork push + AppleDouble + MacBinary +
// Copy & Open + conflict policies) and `ana_quit_apps` (authentic ANA 4.0 opcode `0x41`),
// including read-only mode mutating gate checks.

import Foundation
import Testing
import TestSupport
import MCP
@testable import AfterTalkMCP
import AfterTalkDaemon
import AppleNetworkAssistant
import ClassicMacArchives
import ClassicMacFormats

@Suite("ANA Copy Items & Quit Apps MCP Tests", .timeLimit(.minutes(1)))
struct ANACopyQuitMCPTests {

    @Test("ana_copy_items and ana_quit_apps are registered and work end-to-end over UDP loopback")
    func anaCopyItemsAndQuitAppsEndToEnd() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(
                computerName: "MCP Lab Mac",
                username: "admin",
                password: "xyzzy",
                authProfile: .classicANA4
            )
        )
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        let config = MCPConfiguration(
            mode: .standalone,
            enabledProfiles: MCPProfile.defaultStandalone,
            readOnly: false
        )
        let backend = StandaloneMCPBackend(configuration: config)
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "AfterTalkANATestClient", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)
        defer {
            eventTask.cancel()
            Task {
                await client.disconnect()
                await server.stop()
                await backend.shutdown()
            }
        }

        // Verify both new tools appear in tools/list.
        let toolsRes = try await client.listTools()
        let names = Set(toolsRes.tools.map(\.name))
        #expect(names.contains("ana_copy_items"))
        #expect(names.contains("ana_quit_apps"))

        // Create a temporary MacBinary (.bin) dual-fork test app on disk.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-ana-copy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dataFork = Data("Hello from MCP Copy Items!".utf8)
        let rsrcFork = Data(repeating: 0x5A, count: 1024)
        let macFile = ClassicMacFile(
            filename: "MiniApp",
            fileType: FourCharCode("APPL"),
            creator: FourCharCode("MINI"),
            dataFork: dataFork,
            resourceFork: rsrcFork
        )
        let binURL = tmpDir.appendingPathComponent("MiniApp.bin")
        try MacBinary.encode(macFile, version: .v3).write(to: binURL)

        let targetStr = "127.0.0.1:\(port)"
        let txVal: Value = .object(["type": .string("udp"), "port": .int(Int(port))])
        let credVal: Value = .object(["password": .string("xyzzy")])

        // 1. Call `ana_copy_items` with Copy & Open enabled.
        let copyRes = try await client.callTool(name: "ana_copy_items", arguments: [
            "target": .string(targetStr),
            "local_paths": .array([.string(binURL.path)]),
            "destination": .string("desktop"),
            "conflict_policy": .string("replace"),
            "copy_and_open": .bool(true),
            "transport": txVal,
            "credentials": credVal,
        ])
        #expect(copyRes.isError != true)
        let copyText = copyRes.content.compactMap { block -> String? in
            if case .text(let s, _, _) = block { return s }
            return nil
        }.joined()
        #expect(copyText.contains("\"items_copied\" : 1"))
        #expect(copyText.contains("\"opened_after_copy\" : true"))
        #expect(copyText.contains("\"resource_fork_bytes\" : 1024"))

        // Confirm mock workstation received both forks + FinderInfo and launched MiniApp.
        let logAfterCopy = await agent.snapshotLog()
        #expect(logAfterCopy.copiedTransfers.count == 1)
        let xfer = try #require(logAfterCopy.copiedTransfers.first)
        #expect(xfer.items.first?.name == "MiniApp")
        #expect(xfer.items.first?.dataFork == dataFork)
        #expect(xfer.items.first?.resourceFork == rsrcFork)
        #expect(xfer.items.first?.fileType == ANACopyItem.fourCC("APPL"))
        let desktopAfterCopy = await agent.currentDesktopState()
        #expect(desktopAfterCopy.frontmostApplication == "MiniApp")

        // 2. Call `ana_quit_apps` -> quits MiniApp cleanly and returns to Finder.
        let quitRes = try await client.callTool(name: "ana_quit_apps", arguments: [
            "target": .string(targetStr),
            "transport": txVal,
            "credentials": credVal,
        ])
        #expect(quitRes.isError != true)
        let quitText = quitRes.content.compactMap { block -> String? in
            if case .text(let s, _, _) = block { return s }
            return nil
        }.joined()
        #expect(quitText.contains("\"ok\" : true"))
        let desktopAfterQuit = await agent.currentDesktopState()
        #expect(desktopAfterQuit.frontmostApplication == "Finder")

        // 3. Passing `app` returns an honest error explaining ANA 4.0 0x41 quit-all semantics.
        let badQuit = try await client.callTool(name: "ana_quit_apps", arguments: [
            "target": .string(targetStr),
            "app": .string("SimpleText"),
            "transport": txVal,
            "credentials": credVal,
        ])
        #expect(badQuit.isError == true)
    }

    @Test("A remote client's ana_copy_items leaves out the daemon's own files and what lies outside its folders")
    func copyItemsStaysInAllowedFolders() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("shared"), settings = root.appendingPathComponent("settings")
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        let outside = base.appendingPathComponent("outside.txt")
        for (url, text) in [
            (settings.appendingPathComponent("daemon.json"), "{}"), (settings.appendingPathComponent("daemon-identity.json"), "KEY"),
            (settings.appendingPathComponent("notes.txt"), "notes"), (root.appendingPathComponent("a.txt"), "a"), (outside, "OUTSIDE"),
        ] { try Data(text.utf8).write(to: url) }
        for (link, target) in [
            ("outside-link.txt", outside), ("key-link.txt", settings.appendingPathComponent("daemon-identity.json")),
            ("inside-link.txt", root.appendingPathComponent("a.txt")), ("._a.txt", outside),
        ] { try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(link), withDestinationURL: target) }

        var config = DaemonConfig(hostName: "Test")
        config.remoteManagement.allowedBrowseRoots = [root.path]
        let backend = StandaloneMCPBackend(configuration: DaemonMCPTunnelFactory.configuration(
            for: .admin, config: config, configURL: settings.appendingPathComponent("daemon.json"), keyFiles: []
        ))
        let agent = ANAMockClientAgent(configuration: .init(
            computerName: "Workstation", username: "admin", password: "xyzzy", authProfile: .classicANA4
        ))
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        _ = try await backend.anaCopyItems(ANACopyItemsRequest([
            "target": .string("127.0.0.1:\(port)"), "local_paths": .array([.string(root.path)]),
            "transport": .object(["type": .string("udp"), "port": .int(Int(port))]),
            "credentials": .object(["password": .string("xyzzy")]),
        ]))
        var received: [String: String] = [:]
        func walk(_ item: ANACopyItem) {
            if !item.isDirectory { received[item.name] = String(decoding: item.dataFork, as: UTF8.self) }
            item.children.forEach(walk)
        }
        await agent.snapshotLog().copiedTransfers.flatMap { $0.items }.forEach(walk)
        #expect(received == ["a.txt": "a", "inside-link.txt": "a", "notes.txt": "notes"])
        await agent.stop()
        await backend.shutdown()
    }

    @Test("Read-only MCP mode blocks mutating ana_copy_items and ana_quit_apps")
    func readOnlyModeBlocksMutatingTools() async throws {
        let config = MCPConfiguration(
            mode: .standalone,
            enabledProfiles: MCPProfile.defaultStandalone,
            readOnly: true
        )
        let backend = StandaloneMCPBackend(configuration: config)
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "AfterTalkANAReadOnlyClient", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)
        defer {
            eventTask.cancel()
            Task {
                await client.disconnect()
                await server.stop()
                await backend.shutdown()
            }
        }

        let copyRes = try await client.callTool(name: "ana_copy_items", arguments: [
            "target": .string("127.0.0.1:3283"),
            "local_paths": .array([.string("/tmp/nonexistent")]),
        ])
        #expect(copyRes.isError == true)

        let quitRes = try await client.callTool(name: "ana_quit_apps", arguments: [
            "target": .string("127.0.0.1:3283"),
        ])
        #expect(quitRes.isError == true)
    }
}
