// AfterTalkMCPTests.swift
// AfterTalkMCPTests
//
// End-to-end and unit test suite for AfterTalkMCP:
// - Official MCP.Client <-> MCP.Server in-memory handshake, tools, resources, templates, prompts
// - Trust-once-approved MCPApprovalStore (pending -> approve -> persist -> deny -> revoke)
// - Owner-only (0600) UnixSocketListener <-> UnixSocketTransport JSON-RPC round-trip
// - Live loopback AFPServerCore E2E via MCP tools (Unix '/' & Classic Mac HFS ':' paths)
// - Read-only mode enforcement
// - Classic Mac FileTarget archives (.bin/.hqx), resource forks (vers/STR/STR#/snd WAV), & icons (PNG)
// - Packet dissector (talk_decode_packet) + AFP Cleartxt Passwrd credential redaction
// - Managed service lifecycle (retro_proxy, time_server SNTP)
// - Generic MCPInspectable GUI state slicing, gui_dispatch, gui_screenshot PNG, & MCPEventBus
// - Shared library helpers (NBPNameParser, MCPPathNormalizer, LocalMCPHTTPServer guards)

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Testing
import MCP
import AfterTalkClient
import AfterTalkMCP
import AFPProtocol
import AFPServer
import AppleTalkCore
import AppleTalkP2P
import AppleNetworkAssistant
import ClassicMacArchives
import Utilities

@Suite("AfterTalkMCP Server & Bridge Tests")
struct AfterTalkMCPTests {

    // MARK: - 1. Official SDK Handshake, Tools, Resources & Prompts

    @Test("In-memory Client <-> Server registers all tools, resources, templates, and prompts")
    func testInMemoryCapabilitiesAndRegistrations() async throws {
        let config = MCPConfiguration(
            mode: .standalone,
            enabledProfiles: MCPProfile.defaultStandalone,
            readOnly: false
        )
        let backend = StandaloneMCPBackend(configuration: config)
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await server.start(transport: serverTransport)
        let client = Client(name: "AfterTalkTestClient", version: "1.0.0")
        let initResult = try await client.connect(transport: clientTransport)

        #expect(initResult.serverInfo?.name == "AfterTalk")
        #expect(initResult.capabilities.tools != nil)
        #expect(initResult.capabilities.resources != nil)
        #expect(initResult.capabilities.prompts != nil)

        // Tools (26 standalone tools; 3 gui_* tools excluded when mode == .standalone)
        let toolsRes = try await client.listTools()
        let toolNames = Set(toolsRes.tools.map(\.name))
        #expect(toolNames.contains("talk_discover"))
        #expect(toolNames.contains("talk_probe"))
        #expect(toolNames.contains("talk_packets"))
        #expect(toolNames.contains("talk_decode_packet"))
        #expect(toolNames.contains("app_update_check"))
        #expect(toolNames.contains("afp_connect"))
        #expect(toolNames.contains("afp_ls"))
        #expect(toolNames.contains("afp_read_file"))
        #expect(toolNames.contains("afp_write_file"))
        #expect(toolNames.contains("afp_transfer"))
        #expect(toolNames.contains("mac_read_resource"))
        #expect(toolNames.contains("mac_get_icon"))
        #expect(toolNames.contains("mac_encode_archive"))
        #expect(toolNames.contains("mac_unpack_archive"))
        #expect(toolNames.contains("mac_decode_media"))
        #expect(toolNames.contains("print_printers"))
        #expect(toolNames.contains("print_send"))
        #expect(toolNames.contains("print_utility"))
        #expect(toolNames.contains("service_list"))
        #expect(toolNames.contains("service_start"))
        #expect(toolNames.contains("p2p_status"))
        #expect(toolNames.contains("mount_list"))
        #expect(toolNames.contains("ppc_send_event"))
        #expect(toolNames.contains("ana_discover"))
        #expect(toolNames.contains("ana_command"))
        #expect(toolNames.contains("ana_screenshot"))
        #expect(toolNames.contains("ana_input"))
        #expect(toolNames.contains("ana_chat"))
        #expect(!toolNames.contains("gui_get_state"))

        // Resources & URI templates
        let resourcesRes = try await client.listResources()
        let resourceURIs = Set(resourcesRes.resources.map(\.uri))
        #expect(resourceURIs.contains("aftertalk://capabilities"))
        #expect(resourceURIs.contains("aftertalk://interfaces"))
        #expect(resourceURIs.contains("aftertalk://sessions"))
        #expect(resourceURIs.contains("aftertalk://transfers"))
        #expect(resourceURIs.contains("aftertalk://services"))
        #expect(resourceURIs.contains("aftertalk://packets"))
        #expect(resourceURIs.contains("aftertalk://p2p/state"))
        #expect(resourceURIs.contains("aftertalk://saved-servers"))
        #expect(resourceURIs.contains("aftertalk://network/topology"))

        let templatesRes = try await client.listResourceTemplates()
        let templateURIs = Set(templatesRes.templates.map(\.uriTemplate))
        #expect(templateURIs.contains("aftertalk://sessions/{session_id}/messages"))
        #expect(templateURIs.contains("aftertalk://services/{service_id}/snapshot"))
        #expect(templateURIs.contains("aftertalk://packets/{packet_id}"))
        #expect(templateURIs.contains("aftertalk://afp/{session_id}/{volume}/{+path}"))

        // Read live capabilities resource
        let capRes = try await client.readResource(uri: "aftertalk://capabilities")
        let capText = Self.resourceText(capRes.contents)
        #expect(capText.contains("\"mode\""))
        #expect(capText.contains("standalone"))

        // Prompts (all 7)
        let promptsRes = try await client.listPrompts()
        #expect(promptsRes.prompts.count == 7)
        let promptResult = try await client.getPrompt(
            name: "install_vintage_software",
            arguments: [
                "archive_path": "/tmp/app.sit",
                "session_id": "sess_1",
                "destination": "Macintosh HD:Applications",
            ]
        )
        #expect(!promptResult.messages.isEmpty)

        eventTask.cancel()
        await client.disconnect()
        await server.stop()
        await backend.shutdown()
    }

    @Test("Read-only mode blocks mutating tools")
    func testReadOnlyEnforcement() async throws {
        let config = MCPConfiguration(
            mode: .standalone,
            enabledProfiles: [.core, .services],
            readOnly: true
        )
        let backend = StandaloneMCPBackend(configuration: config)
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()

        try await server.start(transport: serverTransport)
        let client = Client(name: "ReadOnlyTest", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)

        let writeRes = try await client.callTool(
            name: "afp_write_file",
            arguments: [
                "session_id": .string("sess_1"),
                "path": .string("/test.txt"),
                "content": .string("hello"),
            ]
        )
        #expect(writeRes.isError == true)

        let svcRes = try await client.callTool(
            name: "service_start",
            arguments: ["kind": .string("retro_proxy")]
        )
        #expect(svcRes.isError == true)

        eventTask.cancel()
        await client.disconnect()
        await server.stop()
        await backend.shutdown()
    }

    // MARK: - 2. Trust-Once-Approved MCPApprovalStore & Unix Socket Bridge

    @Test("MCPApprovalStore pending -> approve -> persist -> deny -> revoke lifecycle")
    func testApprovalStoreLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-mcp-approval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let storeURL = tempDir.appendingPathComponent("approved.json")

        let store = MCPApprovalStore(storageURL: storeURL)

        // 1. First connection suspends in pending state until approved
        let authTask = Task {
            await store.authorizeClient(name: "Claude Desktop", version: "1.2.0", transportDescription: "Unix socket")
        }
        let pending1Deadline = ContinuousClock.now + .seconds(3)
        var snap1 = await store.snapshot()
        while snap1.pendingApprovals.isEmpty && ContinuousClock.now < pending1Deadline {
            try await Task.sleep(for: .milliseconds(15))
            snap1 = await store.snapshot()
        }
        #expect(snap1.pendingApprovals.count == 1)
        let pending1 = try #require(snap1.pendingApprovals.first)
        #expect(pending1.displayName == "Claude Desktop")

        await store.approve(requestID: pending1.id)
        let approved = await authTask.value
        #expect(approved == true)

        // 2. Reconnect is immediately trusted with zero waiting
        let reAuth = await store.authorizeClient(name: "Claude Desktop", version: "1.2.1", transportDescription: "Unix socket")
        #expect(reAuth == true)

        // 3. Persistence across store reload
        let reloaded = MCPApprovalStore(storageURL: storeURL)
        let reloadedAuth = await reloaded.authorizeClient(name: "Claude Desktop", version: "1.2.1", transportDescription: "Unix socket")
        #expect(reloadedAuth == true)

        // 4. Deny flow
        let denyTask = Task {
            await store.authorizeClient(name: "Untrusted Agent", version: "0.1", transportDescription: "HTTP")
        }
        let pending2Deadline = ContinuousClock.now + .seconds(3)
        var snap2 = await store.snapshot()
        while !snap2.pendingApprovals.contains(where: { $0.displayName == "Untrusted Agent" }) && ContinuousClock.now < pending2Deadline {
            try await Task.sleep(for: .milliseconds(15))
            snap2 = await store.snapshot()
        }
        let untrustedReq = try #require(snap2.pendingApprovals.first(where: { $0.displayName == "Untrusted Agent" }))
        await store.deny(requestID: untrustedReq.id)
        #expect(await denyTask.value == false)

        // 5. Revoke drops active sessions immediately
        let disconnected = FlagBox()
        _ = await store.registerConnection(
            clientName: "Claude Desktop",
            version: "1.2.1",
            transportDescription: "Unix socket",
            disconnect: { disconnected.set() }
        )
        let approvedID = MCPApprovalStore.normalizeClientID("Claude Desktop")
        await store.revoke(clientID: approvedID)
        #expect(disconnected.value == true)
        #expect((await store.snapshot()).approvedClients.isEmpty)
    }

    @Test("UnixSocketListener <-> UnixSocketTransport 0600 JSON-RPC round-trip")
    func testUnixSocketBridgeRoundTrip() async throws {
        // Keep path short (< 104 bytes for sockaddr_un.sun_path on macOS)
        let sockPath = "/tmp/aft-mcp-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let approvalStore = MCPApprovalStore(storageURL: nil, autoApproveAll: true)

        let listener = UnixSocketListener(socketPath: sockPath)
        try await listener.start { transport, desc in
            let (server, eventTask) = await MCPServerFactory.makeServer(
                backend: backend,
                approvalStore: approvalStore,
                transportDescription: desc
            )
            try? await server.start(transport: transport)
            try? await server.waitUntilFinished()
            eventTask.cancel()
            await server.stop()
        }
        defer {
            Task {
                await listener.stop()
                await backend.shutdown()
            }
        }

        // Verify 0600 permissions on socket file
        let attrs = try FileManager.default.attributesOfItem(atPath: sockPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((perms & 0o777) == 0o600)

        let clientTransport = try await UnixSocketStdioProxy.connectAsync(socketPath: sockPath)
        let client = Client(name: "UnixBridgeTestClient", version: "1.0.0")
        let initRes = try await client.connect(transport: clientTransport)
        #expect(initRes.serverInfo?.name == "AfterTalk")

        let cap = try await client.readResource(uri: "aftertalk://capabilities")
        #expect(Self.resourceText(cap.contents).contains("AfterTalk"))

        await client.disconnect()
        await listener.stop()
        await backend.shutdown()
    }

    // MARK: - 3. Live Loopback AFPServerCore E2E via MCP Tools

    @Test("Loopback AFPServerCore E2E: connect, write, ls (Unix & HFS paths), stat, read, metadata, rename, delete")
    func testLoopbackAFPEndToEnd() async throws {
        let volDir = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-mcp-afp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: volDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: volDir) }

        // Start a real in-process AFPServerCore on an OS-assigned ephemeral TCP loopback port
        let afpCfg = AFPServerConfig(
            serverName: "MCPTestMac",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            allowGuest: true
        )
        let volume = LocalFilesystemVolume(name: "Macintosh HD", volumeID: 1, rootPath: volDir)
        let afpServer = try await AFPServerCore(config: afpCfg, volumes: [volume])
        let serverTask = Task { try? await afpServer.start() }
        await afpServer.waitUntilListening()
        let tcpPort = try #require(await afpServer.boundTCPPort)
        defer {
            Task {
                await afpServer.stop()
                serverTask.cancel()
            }
        }

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (cTx, sTx) = InMemoryTransport.makePair()
        try await server.start(transport: sTx)
        let client = Client(name: "AFPLoopbackTest", version: "1.0.0")
        _ = try await client.connect(transport: cTx)

        // 1. afp_connect
        let connRes = try await client.callTool(
            name: "afp_connect",
            arguments: [
                "transport": .object(["type": .string("tcp"), "host": .string("127.0.0.1"), "port": .int(Int(tcpPort))]),
                "credentials": .object(["guest": .bool(true)]),
                "volume": .string("Macintosh HD"),
            ]
        )
        #expect(connRes.isError != true)
        let connJSON = try decodeToolJSON(connRes.content)
        let sessionID = try #require(connJSON["session_id"]?.stringValue)
        #expect(connJSON["server_name"]?.stringValue == "MCPTestMac")

        // 2. afp_write_file with create_parents + MacRoman/CR text
        let writeRes = try await client.callTool(
            name: "afp_write_file",
            arguments: [
                "session_id": .string(sessionID),
                "path": .string("/Docs/Read Me"),
                "content": .string("Hello Classic Mac!\nLine 2"),
                "encoding": .string("macroman"),
                "create_parents": .bool(true),
            ]
        )
        #expect(writeRes.isError != true)

        // 3. afp_ls using Classic Mac HFS ':' path syntax!
        let lsRes = try await client.callTool(
            name: "afp_ls",
            arguments: [
                "target": .object([
                    "kind": .string("afp"),
                    "session_id": .string(sessionID),
                    "path": .string("Macintosh HD:Docs:"),
                ]),
            ]
        )
        #expect(lsRes.isError != true)
        let lsJSON = try decodeToolJSON(lsRes.content)
        #expect(lsJSON["count"]?.intValue == 1)

        // 4. afp_read_file verifies text normalized back to '\n'
        let readRes = try await client.callTool(
            name: "afp_read_file",
            arguments: [
                "target": .object([
                    "kind": .string("afp"),
                    "session_id": .string(sessionID),
                    "path": .string("/Docs/Read Me"),
                ]),
            ]
        )
        #expect(readRes.isError != true)
        let readJSON = try decodeToolJSON(readRes.content)
        #expect(readJSON["text"]?.stringValue == "Hello Classic Mac!\nLine 2")

        // 5. mac_metadata set_type_creator + afp_stat
        let metaRes = try await client.callTool(
            name: "mac_metadata",
            arguments: [
                "action": .string("set_type_creator"),
                "target": .object(["kind": .string("afp"), "session_id": .string(sessionID), "path": .string("/Docs/Read Me")]),
                "file_type": .string("TEXT"),
                "creator": .string("ttxt"),
            ]
        )
        #expect(metaRes.isError != true)

        // 6. afp_manage_entry rename & delete
        let mvRes = try await client.callTool(
            name: "afp_manage_entry",
            arguments: [
                "session_id": .string(sessionID),
                "action": .string("rename"),
                "path": .string("/Docs/Read Me"),
                "destination": .string("/Docs/ReadMe2"),
            ]
        )
        #expect(mvRes.isError != true)

        let rmRes = try await client.callTool(
            name: "afp_manage_entry",
            arguments: [
                "session_id": .string(sessionID),
                "action": .string("delete"),
                "path": .string("/Docs"),
                "recursive": .bool(true),
            ]
        )
        #expect(rmRes.isError != true)

        // 6b. mac_unpack_archive E2E: unpack nested .zip.bin.hqx straight onto the live AFPServerCore volume
        let e2eApp = ClassicMacFile(
            filename: "RetroApp",
            fileType: FourCharCode("APPL"),
            creator: FourCharCode("RAPP"),
            finderFlags: [.hasBundle, .hasCustomIcon],
            dataFork: Data("RetroApp AFP E2E data".utf8),
            resourceFork: Data([0x00, 0x00, 0x01, 0x00, 0xCA, 0xFE, 0xBA, 0xBE])
        )
        let e2eZip = try MacZipArchive.encode(e2eApp, compress: true)
        let e2eBin = MacBinary.encode(ClassicMacFile(filename: "RetroApp.zip", dataFork: e2eZip), version: .v3)
        let e2eHqx = BinHex4.encode(ClassicMacFile(filename: "RetroApp.zip.bin", dataFork: e2eBin))
        let e2eTempDir = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-mcp-unpack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: e2eTempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: e2eTempDir) }
        let e2eArchivePath = e2eTempDir.appendingPathComponent("RetroApp.zip.bin.hqx").path
        try e2eHqx.write(to: URL(fileURLWithPath: e2eArchivePath))

        let unpackRes = try await client.callTool(
            name: "mac_unpack_archive",
            arguments: [
                "source": .object(["kind": .string("local"), "path": .string(e2eArchivePath)]),
                "destination": .object(["kind": .string("afp"), "session_id": .string(sessionID), "path": .string("/Unpacked")]),
                "dry_run": .bool(false),
            ]
        )
        #expect(unpackRes.isError != true)
        let unpackJSON = try decodeToolJSON(unpackRes.content)
        #expect(unpackJSON["layer_chain"]?.stringValue == "BinHex 4.0 → MacBinary III → Mac .zip")
        #expect(unpackJSON["files_written"]?.intValue == 1)

        let unpackedStatRes = try await client.callTool(
            name: "afp_stat",
            arguments: [
                "session_id": .string(sessionID),
                "path": .string("/Unpacked/RetroApp"),
            ]
        )
        #expect(unpackedStatRes.isError != true)
        let unpackedStatJSON = try decodeToolJSON(unpackedStatRes.content)
        #expect(unpackedStatJSON["data_fork_bytes"]?.intValue == e2eApp.dataFork.count)
        #expect(unpackedStatJSON["resource_fork_bytes"]?.intValue == e2eApp.resourceFork.count)
        #expect(unpackedStatJSON["file_type"]?.stringValue == "APPL")
        #expect(unpackedStatJSON["creator"]?.stringValue == "RAPP")

        // 7. afp_disconnect
        let discRes = try await client.callTool(name: "afp_disconnect", arguments: ["session_id": .string(sessionID)])
        #expect(discRes.isError != true)

        eventTask.cancel()
        await client.disconnect()
        await server.stop()
        await backend.shutdown()
        await afpServer.stop()
        serverTask.cancel()
    }

    // MARK: - 4. Classic Mac Archives, Resource Forks, Audio WAV & Icon PNG

    @Test("Unified FileTarget archive inspection, resource fork decoders (STR/vers/snd WAV), and icon PNG")
    func testClassicMacArchiveAndMediaResources() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-mcp-rsrc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let rsrcFork = Self.makeSyntheticResourceFork()
        let macFile = ClassicMacFile(
            filename: "RetroApp",
            fileType: Utilities.FourCharCode("APPL"),
            creator: Utilities.FourCharCode("RAPP"),
            dataFork: Data("Classic data fork".utf8),
            resourceFork: rsrcFork
        )
        let binPath = tempDir.appendingPathComponent("RetroApp.bin").path
        try MacBinary.encode(macFile, version: .v3).write(to: URL(fileURLWithPath: binPath))

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let archiveTarget: FileTarget = .archive(source: .local(path: binPath), path: nil)

        // List & stat archive via FileTarget
        let listVal = try await backend.listFiles(target: archiveTarget, includeHidden: true)
        #expect(listVal.objectValue?["count"]?.intValue == 1)

        // List resources
        let rsrcList = try await backend.listResources(target: archiveTarget, resourceType: nil)
        #expect((rsrcList.objectValue?["totalResources"]?.intValue ?? 0) >= 4)

        // Decode STR resource
        let (strVal, _) = try await backend.readResource(target: archiveTarget, resourceType: "STR ", resourceID: 128, format: "auto")
        #expect(strVal.objectValue?["text"]?.stringValue == "Hello Macintosh")

        // Decode vers resource
        let (versVal, _) = try await backend.readResource(target: archiveTarget, resourceType: "vers", resourceID: 1, format: "auto")
        #expect(versVal.objectValue?["short_version"]?.stringValue == "1.0")

        // Decode snd resource -> WAV AudioContent
        let (sndVal, sndMedia) = try await backend.readResource(target: archiveTarget, resourceType: "snd ", resourceID: 128, format: "auto")
        #expect(sndVal.objectValue?["decoded_kind"]?.stringValue == "snd")
        #expect(sndMedia.count == 1)
        if case .audio(let wavData, let mime, _, _) = sndMedia.first {
            #expect(mime == "audio/wav")
            #expect(wavData.prefix(4) == Data("RIFF".utf8))
        } else {
            Issue.record("Expected MCP AudioContent for snd resource")
        }

        // Extract icon -> PNG ImageContent
        let (iconPayload, pngData) = try await backend.getIcon(target: archiveTarget, sessionID: nil, creator: nil, fileType: nil, size: 32)
        #expect(iconPayload.objectValue?["width"]?.intValue == 32)
        #expect(pngData.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47])) // PNG magic bytes

        // Re-encode to BinHex 4.0 (.hqx)
        let hqxPath = tempDir.appendingPathComponent("RetroApp.hqx").path
        let encRes = try await backend.encodeArchive(source: archiveTarget, outputLocalPath: hqxPath, format: "binhex")
        #expect((encRes.objectValue?["bytes_written"]?.intValue ?? 0) > 0)
        #expect(FileManager.default.fileExists(atPath: hqxPath))

        // Re-encode to lossless macOS .zip (__MACOSX AppleDouble)
        let zipPath = tempDir.appendingPathComponent("RetroApp.zip").path
        let zipRes = try await backend.encodeArchive(source: archiveTarget, outputLocalPath: zipPath, format: "maczip")
        #expect((zipRes.objectValue?["bytes_written"]?.intValue ?? 0) > 0)
        let zipData = try Data(contentsOf: URL(fileURLWithPath: zipPath))
        let parsedZip = try MacZipArchive.parse(zipData)
        #expect(parsedZip.hasMacOSXMetadata)
        #expect(parsedZip.entries.first?.finderInfo?.fileType == FourCharCode("APPL"))
        #expect(!(parsedZip.entries.first?.resourceFork.isEmpty ?? true))

        // Recursive unpack dry-run on nested Mac .zip -> BinHex 4.0 (.hqx) -> MacBinary III (.bin)
        let nestedBin = MacBinary.encode(ClassicMacFile(
            filename: "RetroApp.zip",
            fileType: FourCharCode("ZIP "),
            creator: FourCharCode("SIT!"),
            dataFork: zipData
        ), version: .v3)
        let nestedHqx = BinHex4.encode(ClassicMacFile(
            filename: "RetroApp.zip.bin",
            fileType: FourCharCode("mBIN"),
            creator: FourCharCode("SIT!"),
            dataFork: nestedBin
        ))
        let nestedPath = tempDir.appendingPathComponent("RetroApp.zip.bin.hqx").path
        try nestedHqx.write(to: URL(fileURLWithPath: nestedPath))

        let dryRunRes = try await backend.unpackArchive(
            source: .local(path: nestedPath),
            destination: nil,
            dryRun: true
        )
        #expect(dryRunRes.objectValue?["dry_run"]?.boolValue == true)
        #expect(dryRunRes.objectValue?["layer_chain"]?.stringValue == "BinHex 4.0 → MacBinary III → Mac .zip")
        #expect(dryRunRes.objectValue?["file_count"]?.intValue == 1)

        // Recursive unpack to local directory preserving data fork, resource fork, and FinderInfo
        let unpackOutDir = tempDir.appendingPathComponent("unpacked_out", isDirectory: true).path
        let localUnpackRes = try await backend.unpackArchive(
            source: .local(path: nestedPath),
            destination: .local(path: unpackOutDir),
            dryRun: false
        )
        #expect(localUnpackRes.objectValue?["dry_run"]?.boolValue == false)
        #expect(localUnpackRes.objectValue?["destination_kind"]?.stringValue == "local")
        #expect(localUnpackRes.objectValue?["files_written"]?.intValue == 1)
        let unpackedAppPath = URL(fileURLWithPath: unpackOutDir).appendingPathComponent("RetroApp").path
        #expect(FileManager.default.fileExists(atPath: unpackedAppPath))
        #expect(MetadataPreserver.getFinderInfo(at: unpackedAppPath)?.fileType == FourCharCode("APPL"))
        #expect(!(MetadataPreserver.readResourceFork(at: unpackedAppPath)?.isEmpty ?? true))

        await backend.shutdown()
    }

    // MARK: - 5. Packet Inspector Dissection & Credential Redaction

    @Test("talk_decode_packet dissects DDP/ATP/ASP/AFP FPLogin and redacts Cleartxt Passwrd")
    func testPacketDecodeAndCredentialRedaction() async throws {
        // Construct Long DDP header (13B) + ATP TReq (8B, ASP Command=2) + AFP FPLogin (0x12) with Cleartxt Passwrd
        var afp = Data([0x12]) // FPLogin
        func appendPString(_ d: inout Data, _ s: String) {
            let b = Data(s.utf8)
            d.append(UInt8(b.count))
            d.append(b)
        }
        appendPString(&afp, "AFPVersion 2.1")
        appendPString(&afp, "Cleartxt Passwrd")
        appendPString(&afp, "alice")
        if afp.count % 2 != 0 { afp.append(0) }
        var pw = Data("S3cr3t!".utf8)
        while pw.count < 8 { pw.append(0) }
        afp.append(pw)

        // ATP TReq header (8 bytes): ctrl=0x60, bitmap=0xFF, tid=1, userBytes=[ASPCommand=2, session=7, seq=0,0]
        var atp = Data([0x60, 0xFF, 0x00, 0x01, 0x02, 0x07, 0x00, 0x00])
        atp.append(afp)

        // Long DDP header (13 bytes): len, cksum, destNet, srcNet, destNode, srcNode, destSock, srcSock, type=3 (ATP)
        let totalLen = UInt16(13 + atp.count)
        var ddp = Data([
            UInt8((totalLen >> 8) & 0x03), UInt8(totalLen & 0xFF),
            0x00, 0x00,
            0xFF, 0x00, // destNet 65280
            0xFF, 0x00, // srcNet 65280
            0xE2,       // destNode 226
            0x01,       // srcNode 1
            0xFE,       // destSock 254
            0x40,       // srcSock 64
            0x03,       // DDP type = ATP
        ])
        ddp.append(atp)

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let hex = ddp.map { String(format: "%02x", $0) }.joined()
        let decoded = try backend.decodeRawPacket(data: hex, layer: "ddp", redactCredentials: true)

        #expect(decoded.objectValue?["has_redacted_credentials"]?.boolValue == true)
        let hexDump = decoded.objectValue?["hex_dump"]?.stringValue ?? ""
        #expect(!hexDump.contains("S3cr3t!"))
        await backend.shutdown()
    }

    // MARK: - 6. Managed Service Lifecycle

    @Test("service_start / service_list / service_status / service_stop for retro_proxy and time_server")
    func testManagedServicesLifecycle() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))

        let proxyStart = try await backend.startService(
            kind: "retro_proxy",
            config: ["http_port": .int(0), "bind_host": .string("127.0.0.1")],
            serviceID: nil
        )
        let proxyID = try #require(proxyStart.objectValue?["service_id"]?.stringValue)
        #expect((proxyStart.objectValue?["http_port"]?.intValue ?? 0) > 0)

        let timeStart = try await backend.startService(
            kind: "time_server",
            config: ["enable_sntp": .bool(true), "enable_timelord": .bool(false), "sntp_port": .int(0)],
            serviceID: nil
        )
        let timeID = try #require(timeStart.objectValue?["service_id"]?.stringValue)

        let list = await backend.listServices(kind: nil)
        #expect(list.objectValue?["count"]?.intValue == 2)

        _ = try await backend.stopService(serviceID: proxyID, graceSeconds: nil)
        _ = try await backend.stopService(serviceID: timeID, graceSeconds: nil)
        #expect((await backend.listServices(kind: nil)).objectValue?["count"]?.intValue == 0)

        await backend.shutdown()
    }

    // MARK: - 7. Generic MCPInspectable GUI State, Dispatch, Screenshot & EventBus

    @Test("GUI-attached backend exposes gui_get_state slicing, gui_dispatch, gui_screenshot, and aftertalk://gui/state")
    func testGUIBackendAndStateSlicing() async throws {
        let mockGUI = MockGUIMCPBackend()
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: mockGUI)
        let (cTx, sTx) = InMemoryTransport.makePair()
        try await server.start(transport: sTx)
        let client = Client(name: "GUITestClient", version: "1.0.0")
        _ = try await client.connect(transport: cTx)

        // Verify gui_* tools are registered when profile includes .gui
        let toolsRes = try await client.listTools()
        let names = Set(toolsRes.tools.map(\.name))
        #expect(names.contains("gui_get_state"))
        #expect(names.contains("gui_dispatch"))
        #expect(names.contains("gui_screenshot"))

        // Read sliced GUI state via parameterized URI template
        let slice = try await client.readResource(uri: "aftertalk://gui/state/windows/chooser")
        #expect(Self.resourceText(slice.contents).trimmingCharacters(in: .whitespacesAndNewlines) == "true")

        // Call gui_dispatch
        let dispRes = try await client.callTool(
            name: "gui_dispatch",
            arguments: ["action": .string("window.open"), "params": .object(["window": .string("mcp_activity")])]
        )
        #expect(dispRes.isError != true)
        #expect((try decodeToolJSON(dispRes.content))["ok"]?.boolValue == true)

        // Call gui_screenshot -> returns PNG ImageContent
        let shotRes = try await client.callTool(name: "gui_screenshot", arguments: [:])
        #expect(shotRes.isError != true)
        let hasPNG = shotRes.content.contains { block in
            if case .image(let data, let mime, _, _) = block {
                return mime == "image/png" && data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47])
            }
            return false
        }
        #expect(hasPNG)

        eventTask.cancel()
        await client.disconnect()
        await server.stop()
    }

    @Test("NetworkMapMCPSerializer exposes recursive N-level parent, depth, collapse state, and comma-delimited summaries")
    func testNetworkMapMCPSerializerRecursiveTreeAndCollapseState() async throws {
        let zones = ["68kMLA", "Kinkos", "RetroLab", "Studio West"]
        var nbp: [NetworkMapNBPEntityInput] = [
            NetworkMapNBPEntityInput(id: "q800", object: "Quadra 800", type: "AFPServer", zone: "Home", network: 100, node: 42, socket: 250, interfaceName: "en0", isAFP: true),
            NetworkMapNBPEntityInput(id: "plus", object: "Mac Plus", type: "AFPServer", zone: "LocalTalk", network: 200, node: 11, socket: 254, interfaceName: "en0", isAFP: true),
        ]
        var aurpRanges: [(UInt16, UInt16)] = []
        for (idx, z) in zones.enumerated() {
            let net = UInt16(3000 + idx)
            aurpRanges.append((net, net))
            nbp.append(NetworkMapNBPEntityInput(
                id: "gt-\(idx)-1", object: "\(z) Mac 1", type: "AFPServer",
                zone: z, network: net, node: 10, socket: 250, interfaceName: "aurp:gt", isAFP: true
            ))
            nbp.append(NetworkMapNBPEntityInput(
                id: "gt-\(idx)-2", object: "\(z) Mac 2", type: "AFPServer",
                zone: z, network: net, node: 11, socket: 250, interfaceName: "aurp:gt", isAFP: true
            ))
        }

        let snap = NetworkMapSnapshot.build(from: NetworkMapInput(
            hubName: "My AfterTalk",
            localPorts: [NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0")],
            nbpEntities: nbp,
            routerGateways: [
                NetworkMapRouterGatewayInput(
                    id: "gatorbox",
                    label: "GatorBox CS",
                    isAURP: false,
                    portID: "en0",
                    parentInterfaceName: "en0",
                    downstreamFabric: .localTalk,
                    isHardwareBridge: true,
                    nextHopAddress: "100.2",
                    hopCount: 1,
                    networkRanges: [(200, 200)],
                    zones: ["LocalTalk"]
                ),
                NetworkMapRouterGatewayInput(
                    id: "gt",
                    label: "GlobalTalk AURP",
                    isAURP: true,
                    portID: "aurp:gt",
                    hopCount: 1,
                    networkRanges: aurpRanges,
                    zones: zones
                ),
            ]
        ))

        // 1. Default collapsed state (GlobalTalk collapsed, GatorBox expanded)
        let defaultVal = NetworkMapMCPSerializer.serialize(
            snapshot: snap,
            viewMode: .map,
            orientation: .topDown
        )
        let obj = try #require(defaultVal.objectValue)
        #expect(obj["max_depth"]?.intValue == 3)
        #expect(obj["node_count"]?.intValue == snap.nodes.count)
        let collapsedList = obj["collapsed_node_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(collapsedList.contains("router:gt"))

        let nodesArr = obj["nodes"]?.arrayValue ?? []
        let gtEntry = try #require(nodesArr.first(where: { $0.objectValue?["id"]?.stringValue == "router:gt" })?.objectValue)
        #expect(gtEntry["depth"]?.intValue == 1)
        #expect(gtEntry["parent_id"]?.stringValue == NetworkMapSnapshot.hubNodeID)
        #expect(gtEntry["is_collapsible"]?.boolValue == true)
        #expect(gtEntry["is_collapsed"]?.boolValue == true)
        #expect(gtEntry["is_visible"]?.boolValue == true)
        #expect(gtEntry["descendant_zone_count"]?.intValue == 4)
        #expect(gtEntry["descendant_device_count"]?.intValue == 8)
        let summary = gtEntry["collapsed_summary"]?.stringValue ?? ""
        #expect(summary == "4 zones, 8 hosts")
        #expect(!summary.contains("·"))

        let gbEntry = try #require(nodesArr.first(where: { $0.objectValue?["id"]?.stringValue == "router:gatorbox" })?.objectValue)
        #expect(gbEntry["parent_id"]?.stringValue == "port:etherTalk:en0")
        #expect(gbEntry["depth"]?.intValue == 2)
        #expect(gbEntry["is_hardware_bridge"]?.boolValue == true)
        #expect(gbEntry["downstream_fabric"]?.stringValue == "localTalk")
        #expect(gbEntry["is_collapsed"]?.boolValue == false)

        // 2. Partially expanded: GlobalTalk expanded, 1 zone expanded -> visible node count grows cleanly
        let partialVal = NetworkMapMCPSerializer.serialize(
            snapshot: snap,
            viewMode: .map,
            orientation: .leftToRight,
            collapsedOverrides: [
                "router:gt": false,
                "zone:router:gt:retrolab": false,
            ]
        )
        let partialObj = try #require(partialVal.objectValue)
        let defaultVis = obj["visible_node_count"]?.intValue ?? 0
        let partialVis = partialObj["visible_node_count"]?.intValue ?? 0
        #expect(partialVis == defaultVis + 4 + 2) // 4 zone groups + 2 RetroLab hosts
    }

    // MARK: - 8. Shared Library Helpers & HTTP Guards

    @Test("NBPNameParser, MCPPathNormalizer, and LocalMCPHTTPServer loopback security guard")
    func testSharedHelpersAndHTTPGuard() async throws {
        // NBPNameParser
        let p1 = NBPNameParser.parse("Mac9:AFPServer@Engineering")
        #expect(p1.object == "Mac9")
        #expect(p1.type == "AFPServer")
        #expect(p1.zone == "Engineering")

        let p2 = NBPNameParser.parse("LaserWriter II@Lab", defaultType: "LaserWriter")
        #expect(p2.object == "LaserWriter II")
        #expect(p2.type == "LaserWriter")
        #expect(p2.zone == "Lab")

        // MCPPathNormalizer HFS <-> Unix (volume-relative slash path)
        #expect(MCPPathNormalizer.slashPath("Macintosh HD:Applications:SimpleText", volumeName: "Macintosh HD") == "Applications/SimpleText")
        #expect(MCPPathNormalizer.slashPath("/Applications/SimpleText", volumeName: "Macintosh HD") == "Applications/SimpleText")
        #expect(MCPPathNormalizer.slashPath("/", volumeName: "Macintosh HD") == "/")
        #expect(MCPPathNormalizer.hfsPath(volumeName: "Macintosh HD", components: ["Applications", "SimpleText"], isDirectory: false) == "Macintosh HD:Applications:SimpleText")

        // LocalMCPHTTPServer refuses non-loopback without bearer token
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let badHTTP = LocalMCPHTTPServer(bindHost: "0.0.0.0", port: 0, bearerToken: nil) { _ in
            let (s, _) = await MCPServerFactory.makeServer(backend: backend)
            return s
        }
        await #expect(throws: (any Error).self) {
            try await badHTTP.start()
        }

        // Loopback ephemeral HTTP binds cleanly and stops cleanly
        let okHTTP = LocalMCPHTTPServer(bindHost: "127.0.0.1", port: 0, bearerToken: nil) { _ in
            let (s, _) = await MCPServerFactory.makeServer(backend: backend)
            return s
        }
        try await okHTTP.start()
        #expect(await okHTTP.boundPort > 0)
        await okHTTP.stop()
        await backend.shutdown()
    }

    // MARK: - 9. Regression Tests (PR #142 Live Bugs)

    @Test("ARC-007: mac_get_icon succeeds on Classic Mac APPL with BNDL/FREF and ics#/ics4/ics8 only (no -16455 or ICN#)")
    func testMacGetIconApplicationSmallIconsFallback() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-mcp-icon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let rsrcFork = Self.makeSmallOnlyAppResourceFork()
        let macFile = ClassicMacFile(
            filename: "SimpleText",
            fileType: Utilities.FourCharCode("APPL"),
            creator: Utilities.FourCharCode("ttxt"),
            dataFork: Data(),
            resourceFork: rsrcFork
        )
        let binPath = tempDir.appendingPathComponent("SimpleText.bin").path
        try MacBinary.encode(macFile, version: .v3).write(to: URL(fileURLWithPath: binPath))

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let target: FileTarget = .archive(source: .local(path: binPath), path: nil)

        // Even when caller requests size 32, falls back cleanly to 16x16 ics8 at BNDL ID 128
        let (payload32, png32) = try await backend.getIcon(target: target, sessionID: nil, creator: nil, fileType: nil, size: 32)
        #expect(payload32.objectValue?["width"]?.intValue == 16)
        #expect(payload32.objectValue?["height"]?.intValue == 16)
        #expect(payload32.objectValue?["resource_type"]?.stringValue == "ics8")
        #expect(payload32.objectValue?["resource_id"]?.intValue == 128)
        #expect(png32.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))

        // If local ~/macemu/macos755/MacOS7.5.5.img is available (read-only), verify real System 7.5.5 SimpleText!
        let realImg = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("macemu/macos755/MacOS7.5.5.img").path
        if FileManager.default.fileExists(atPath: realImg) {
            let realTarget: FileTarget = .diskImage(source: .local(path: realImg), path: "/SimpleText")
            let (realPayload, realPNG) = try await backend.getIcon(target: realTarget, sessionID: nil, creator: nil, fileType: nil, size: 32)
            #expect((realPayload.objectValue?["width"]?.intValue ?? 0) > 0)
            #expect(realPNG.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        }

        await backend.shutdown()
    }

    @Test("MCP Activity records approved client's actual displayName instead of generic 'MCP Client'")
    func testMCPActivityUsesApprovedClientDisplayName() async throws {
        let store = MCPApprovalStore(storageURL: nil, autoApproveAll: false)
        await store.preApprove(name: "Claude Code", version: "1.0.24")

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let (server, eventTask) = await MCPServerFactory.makeServer(
            backend: backend,
            approvalStore: store,
            transportDescription: "Unix socket (mcp.sock)"
        )
        let (cTx, sTx) = InMemoryTransport.makePair()
        try await server.start(transport: sTx)

        let client = Client(name: "Claude Code", version: "1.0.24")
        _ = try await client.connect(transport: cTx)

        let res = try await client.callTool(name: "talk_list_interfaces", arguments: [:])
        #expect(res.isError != true)

        let snap = await store.snapshot()
        let entry = try #require(snap.recentActivity.first)
        #expect(entry.operation == "talk_list_interfaces")
        #expect(entry.clientName == "Claude Code")
        #expect(entry.clientName != "MCP Client")

        eventTask.cancel()
        await client.disconnect()
        await server.stop()
        await backend.shutdown()
    }

    @Test("service_start(afp_server) supports auth_user, auth_pass, and allow_change_password")
    func testAFPServerServiceStartWithAuthAndChangePassword() async throws {
        let volDir = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-mcp-afp-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: volDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: volDir) }

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let startRes = try await backend.startService(
            kind: "afp_server",
            config: [
                "server_name": .string("AuthTestMac"),
                "volumes": .array([
                    .object([
                        "local_path": .string(volDir.path),
                        "name": .string("AuthVol"),
                    ]),
                ]),
                "enable_appletalk": .bool(false),
                "enable_tcp": .bool(true),
                "tcp_port": .int(0),
                "enable_bonjour": .bool(false),
                "enable_slp": .bool(false),
                "allow_guest": .bool(false),
                "auth_user": .string("testuser"),
                "auth_pass": .string("afttest1"),
                "allow_change_password": .bool(true),
            ],
            serviceID: "afp_auth_test"
        )

        let cfgObj = try #require(startRes.objectValue?["config"]?.objectValue)
        let boundPort = try #require(cfgObj["tcp_port"]?.intValue)
        #expect(boundPort > 0)
        #expect(cfgObj["allow_guest"]?.boolValue == false)
        #expect(cfgObj["auth_user"]?.stringValue == "testuser")
        #expect(cfgObj["allow_change_password"]?.boolValue == true)

        // Verify live AFP authentication succeeds with testuser / afttest1 via env credential ref
        let envKey = "AFTERTALK_TEST_MCP_AFP_PASS_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        setenv(envKey, "afttest1", 1)
        defer { unsetenv(envKey) }

        let connVal = try await backend.connectAFP(
            savedServer: nil,
            transport: TransportSpec(type: "tcp", host: "127.0.0.1", port: UInt16(boundPort)),
            credentials: CredentialRef(mode: "env", username: "testuser", passwordEnv: envKey),
            volume: "AuthVol",
            readOnly: false,
            openInGUI: false
        )
        let sid = try #require(connVal.objectValue?["session_id"]?.stringValue)
        #expect(connVal.objectValue?["server_name"]?.stringValue == "AuthTestMac")
        #expect(connVal.objectValue?["opened_volume"]?.stringValue == "AuthVol")

        _ = try await backend.disconnectAFP(sessionID: sid)
        _ = try await backend.stopService(serviceID: "afp_auth_test", graceSeconds: nil)
        await backend.shutdown()
    }

    // MARK: - Test Helpers

    private static func resourceText(_ contents: [Resource.Content]) -> String {
        guard let first = contents.first else { return "" }
        switch first.body {
        case .text(let s): return s
        case .blob(let d): return String(decoding: d, as: UTF8.self)
        }
    }

    private func decodeToolJSON(_ content: [Tool.Content]) throws -> [String: Value] {
        for item in content {
            if case .text(let txt, _, _) = item,
               let data = txt.data(using: .utf8),
               let val = try? JSONDecoder().decode(Value.self, from: data),
               let dict = val.objectValue {
                return dict
            }
        }
        throw AfterTalkMCPError.operationFailed("No JSON text content returned by tool.")
    }

    /// Builds a valid Classic Mac Resource Fork with `STR `, `vers`, `snd `, `icl8`, and `ICN#`.
    private static func makeSyntheticResourceFork() -> Data {
        func be16(_ d: inout Data, _ v: UInt16) {
            d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
        }
        func be32(_ d: inout Data, _ v: UInt32) {
            d.append(UInt8((v >> 24) & 0xFF)); d.append(UInt8((v >> 16) & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
        }

        // 1. STR  ID 128
        let strText = Data("Hello Macintosh".utf8)
        var strPayload = Data([UInt8(strText.count)])
        strPayload.append(strText)

        // 2. vers ID 1
        var versPayload = Data([0x01, 0x00, 0x80, 0x00, 0x00, 0x00])
        versPayload.append(3); versPayload.append(Data("1.0".utf8))
        versPayload.append(7); versPayload.append(Data("1.0 Mac".utf8))

        // 3. snd  ID 128 (Format 1, 1 synth = sampledSynth (5), 1 cmd = bufferCmd (0x8051) -> stdSH 8-bit PCM)
        var sndPayload = Data()
        be16(&sndPayload, 1)      // format 1
        be16(&sndPayload, 1)      // 1 synth
        be16(&sndPayload, 5)      // sampledSynth
        be32(&sndPayload, 0)      // initOption
        be16(&sndPayload, 1)      // 1 command
        be16(&sndPayload, 0x8051) // bufferCmd + dataOffsetFlag
        be16(&sndPayload, 0)      // param1
        be32(&sndPayload, 20)     // param2 = byte offset to stdSH header
        // stdSH (22 bytes header + 64 PCM samples)
        be32(&sndPayload, 0)          // samplePtr = 0 (inline)
        be32(&sndPayload, 64)         // length = 64 samples
        be32(&sndPayload, 22254 << 16) // 22254 Hz (16.16 Fixed)
        be32(&sndPayload, 0)          // loopStart
        be32(&sndPayload, 0)          // loopEnd
        sndPayload.append(0)          // encode = stdSH (0)
        sndPayload.append(60)         // baseFrequency
        sndPayload.append(Data(repeating: 0x80, count: 64))

        // 4. icl8 + ICN# ID -16455 (32x32 icon)
        let icl8 = Data(repeating: 0xFF, count: 1024)
        let icnMask = Data(repeating: 0xFF, count: 256)

        let items: [(type: String, id: Int16, data: Data)] = [
            ("STR ", 128, strPayload),
            ("vers", 1, versPayload),
            ("snd ", 128, sndPayload),
            ("icl8", -16455, icl8),
            ("ICN#", -16455, icnMask),
        ]

        // Build Resource Data section at offset 256
        var resData = Data()
        var offsets: [Int] = []
        for item in items {
            offsets.append(resData.count)
            be32(&resData, UInt32(item.data.count))
            resData.append(item.data)
        }

        // Build Resource Map
        let typeListOffset: UInt16 = 28
        let typeEntryCount = items.count
        var typeList = Data()
        be16(&typeList, UInt16(typeEntryCount - 1))
        let refListBase = 2 + typeEntryCount * 8
        var refList = Data()
        for (i, item) in items.enumerated() {
            typeList.append(contentsOf: item.type.utf8.prefix(4))
            be16(&typeList, 0) // 1 resource of this type (count - 1)
            be16(&typeList, UInt16(refListBase + i * 12))

            be16(&refList, UInt16(bitPattern: item.id))
            be16(&refList, 0xFFFF) // no name
            let off24 = UInt32(offsets[i]) & 0x00FF_FFFF
            refList.append(0) // attributes
            refList.append(UInt8((off24 >> 16) & 0xFF))
            refList.append(UInt8((off24 >> 8) & 0xFF))
            refList.append(UInt8(off24 & 0xFF))
            be32(&refList, 0) // reserved handle
        }

        let nameListOffset = typeListOffset + UInt16(typeList.count + refList.count)
        var map = Data(count: 24) // 16-byte header copy + 4-byte handle + 2-byte refNum + 2-byte attrs
        be16(&map, typeListOffset)
        be16(&map, nameListOffset)
        map.append(typeList)
        map.append(refList)

        let dataOffset: UInt32 = 256
        let mapOffset: UInt32 = dataOffset + UInt32(resData.count)
        var fork = Data()
        be32(&fork, dataOffset)
        be32(&fork, mapOffset)
        be32(&fork, UInt32(resData.count))
        be32(&fork, UInt32(map.count))
        fork.append(Data(count: Int(dataOffset) - fork.count))
        fork.append(resData)
        fork.append(map)
        return fork
    }
    /// Builds a valid Classic Mac Resource Fork mimicking System 7.5.5 `SimpleText`:
    /// `BNDL` + `FREF('APPL')` + `ics#`/`ics4`/`ics8` at ID 128 (no `-16455` and no 32×32 `ICN#`).
    private static func makeSmallOnlyAppResourceFork() -> Data {
        func be16(_ d: inout Data, _ v: UInt16) {
            d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
        }
        func be32(_ d: inout Data, _ v: UInt32) {
            d.append(UInt8((v >> 24) & 0xFF)); d.append(UInt8((v >> 16) & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
        }

        var bndl = Data("ttxt".utf8)
        be16(&bndl, 0)
        be16(&bndl, 1) // 2 types - 1
        bndl.append(contentsOf: "ICN#".utf8)
        be16(&bndl, 0) // 1 mapping - 1
        be16(&bndl, 0); be16(&bndl, 128)
        bndl.append(contentsOf: "FREF".utf8)
        be16(&bndl, 0) // 1 mapping - 1
        be16(&bndl, 0); be16(&bndl, 128)

        var fref = Data("APPL".utf8)
        be16(&fref, 0)
        fref.append(0)

        let items: [(type: String, id: Int16, data: Data)] = [
            ("BNDL", 128, bndl),
            ("FREF", 128, fref),
            ("ics#", 128, Data(repeating: 0xFF, count: 64)),
            ("ics4", 128, Data(repeating: 0x00, count: 128)),
            ("ics8", 128, Data(repeating: 0x00, count: 256)),
        ]

        var resData = Data()
        var offsets: [Int] = []
        for item in items {
            offsets.append(resData.count)
            be32(&resData, UInt32(item.data.count))
            resData.append(item.data)
        }

        let typeListOffset: UInt16 = 28
        var typeList = Data()
        be16(&typeList, UInt16(items.count - 1))
        let refListBase = 2 + items.count * 8
        var refList = Data()
        for (i, item) in items.enumerated() {
            typeList.append(contentsOf: item.type.utf8.prefix(4))
            be16(&typeList, 0)
            be16(&typeList, UInt16(refListBase + i * 12))

            be16(&refList, UInt16(bitPattern: item.id))
            be16(&refList, 0xFFFF)
            let off24 = UInt32(offsets[i]) & 0x00FF_FFFF
            refList.append(0)
            refList.append(UInt8((off24 >> 16) & 0xFF))
            refList.append(UInt8((off24 >> 8) & 0xFF))
            refList.append(UInt8(off24 & 0xFF))
            be32(&refList, 0)
        }

        let nameListOffset = typeListOffset + UInt16(typeList.count + refList.count)
        var map = Data(count: 24)
        be16(&map, typeListOffset)
        be16(&map, nameListOffset)
        map.append(typeList)
        map.append(refList)

        let dataOffset: UInt32 = 256
        let mapOffset: UInt32 = dataOffset + UInt32(resData.count)
        var fork = Data()
        be32(&fork, dataOffset)
        be32(&fork, mapOffset)
        be32(&fork, UInt32(resData.count))
        be32(&fork, UInt32(map.count))
        fork.append(Data(count: Int(dataOffset) - fork.count))
        fork.append(resData)
        fork.append(map)
        return fork
    }

    @Test("MCP service_start(afp_server) with auth_user enables supports_change_password")
    func mcpAFPServerWithAuthUserEnablesChangePassword() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-mcp-afps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = StandaloneMCPBackend(
            configuration: MCPConfiguration(mode: .standalone, enabledProfiles: MCPProfile.defaultStandalone),
            eventBus: MCPEventBus()
        )
        defer { Task { await backend.shutdown() } }

        let started = try await backend.startService(
            kind: "afp_server",
            config: [
                "server_name": .string("MCP AFP"),
                "enable_appletalk": .bool(false),
                "enable_tcp": .bool(true),
                "tcp_host": .string("127.0.0.1"),
                "tcp_port": .int(0),
                "enable_bonjour": .bool(false),
                "enable_slp": .bool(false),
                "allow_guest": .bool(true),
                "auth_user": .string("testuser"),
                "auth_pass": .string("aft12345"),
                "volumes": .array([
                    .object([
                        "local_path": .string(dir.path),
                        "name": .string("Share"),
                    ])
                ]),
            ],
            serviceID: nil
        )
        let serviceID = try #require(started.objectValue?["service_id"]?.stringValue)
        #expect(started.objectValue?["config"]?.objectValue?["supports_change_password"]?.boolValue == true)
        _ = try await backend.stopService(serviceID: serviceID, graceSeconds: nil)
    }

    private static func firstText(_ content: [Tool.Content]) -> String {
        for block in content {
            if case .text(let s, _, _) = block {
                return s
            }
        }
        return ""
    }

    // MARK: - 14. ANA Remote Screen Capture, Input Control & Admin Commands via MCP

    @Test("ANA MCP tools (ana_discover, ana_command, ana_screenshot PNG, ana_input) work end-to-end over UDP")
    func testANAMCPToolsEndToEnd() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(
                computerName: "MCP Lab G4",
                username: "osxadmin",
                password: "ard12-secret",
                authProfile: .ard12DHEX,
                osVersionBCD: 0x0000_1028,
                clientVersionBCD: 0x0120_8000
            )
        )
        let udpPort = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        let config = MCPConfiguration(mode: .standalone, enabledProfiles: MCPProfile.defaultStandalone, readOnly: false)
        let backend = StandaloneMCPBackend(configuration: config)
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "ANAMCPTestClient", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)
        defer {
            eventTask.cancel()
            Task {
                await client.disconnect()
                await server.stop()
                await backend.shutdown()
            }
        }

        let creds: Value = .object([
            "mode": .string("password"),
            "username": .string("osxadmin"),
            "password": .string("ard12-secret"),
        ])
        let tx: Value = .object([
            "type": .string("udp"),
            "host": .string("127.0.0.1"),
            "port": .int(Int(udpPort)),
        ])

        // 1. ana_discover over UDP loopback
        let discRes = try await client.callTool(name: "ana_discover", arguments: [
            "transport": tx,
            "host": .string("127.0.0.1"),
            "port": .int(Int(udpPort)),
            "timeout_seconds": .double(10.0),
        ])
        #expect(discRes.isError != true)
        let discText = Self.firstText(discRes.content)
        #expect(discText.contains("MCP Lab G4"))

        // 2. ana_command: status + inventory + message
        let statusRes = try await client.callTool(name: "ana_command", arguments: [
            "target": .string("127.0.0.1:\(udpPort)"),
            "action": .string("status"),
            "transport": tx,
            "timeout_seconds": .double(10.0),
        ])
        #expect(statusRes.isError != true)
        #expect(Self.firstText(statusRes.content).contains("MCP Lab G4"))

        let invRes = try await client.callTool(name: "ana_command", arguments: [
            "target": .string("127.0.0.1:\(udpPort)"),
            "action": .string("inventory"),
            "transport": tx,
            "credentials": creds,
            "timeout_seconds": .double(10.0),
        ])
        #expect(invRes.isError != true)
        #expect(Self.firstText(invRes.content).contains("screen_width"))

        let msgRes = try await client.callTool(name: "ana_command", arguments: [
            "target": .string("127.0.0.1:\(udpPort)"),
            "action": .string("message"),
            "params": .object(["title": .string("MCP Admin"), "body": .string("Hello from AfterTalkMCP")]),
            "transport": tx,
            "credentials": creds,
            "timeout_seconds": .double(10.0),
        ])
        #expect(msgRes.isError != true)

        // 3. ana_screenshot with control_mode=true -> returns PNG ImageContent + persistent ana_session_id
        let shotRes = try await client.callTool(name: "ana_screenshot", arguments: [
            "target": .string("127.0.0.1:\(udpPort)"),
            "control_mode": .bool(true),
            "keep_session": .bool(true),
            "timeout_seconds": .double(10.0),
            "transport": tx,
            "credentials": creds,
        ])
        #expect(shotRes.isError != true)
        let shotText = Self.firstText(shotRes.content)
        #expect(shotText.contains("\"ana_session_id\" : \"ana_1\""))
        let pngBlocks = shotRes.content.compactMap { block -> Data? in
            if case .image(let data, let mime, _, _) = block, mime == "image/png" {
                return data
            }
            return nil
        }
        #expect(pngBlocks.count == 1)
        #expect(pngBlocks.first?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))

        // 4. ana_input reusing ana_1 (click + type + post-input screenshot)
        let clickRes = try await client.callTool(name: "ana_input", arguments: [
            "ana_session_id": .string("ana_1"),
            "action": .string("click"),
            "x": .int(120),
            "y": .int(80),
            "keep_session": .bool(true),
        ])
        #expect(clickRes.isError != true)

        let typeRes = try await client.callTool(name: "ana_input", arguments: [
            "ana_session_id": .string("ana_1"),
            "action": .string("type"),
            "text": .string("Hi!"),
            "capture_screenshot": .bool(true),
            "settle_ms": .int(100),
            "keep_session": .bool(true),
        ])
        #expect(typeRes.isError != true)
        let typePNGs = typeRes.content.compactMap { block -> Data? in
            if case .image(let data, let mime, _, _) = block, mime == "image/png" {
                return data
            }
            return nil
        }
        #expect(typePNGs.count == 1)
        #expect(typePNGs.first?.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))

        // 5. Verify mock agent received message and input events (encrypted on ARD 1.2 DHEX!).
        // Poll briefly so the mock agent's async UDP receive loop finishes draining all 9 queued
        // click + keystroke datagrams under heavy parallel CI load.
        let inputDeadline = ContinuousClock.now + .seconds(3)
        var log = await agent.snapshotLog()
        while (log.inputEvents.count < 5 || log.encryptedInputCount < 5) && ContinuousClock.now < inputDeadline {
            try await Task.sleep(for: .milliseconds(20))
            log = await agent.snapshotLog()
        }
        #expect(log.messages.contains { $0.body == "Hello from AfterTalkMCP" })
        #expect(log.inputEvents.count >= 5)
        #expect(log.encryptedInputCount >= 5)

        // 6. Clean disconnect of persistent session
        let discSessRes = try await client.callTool(name: "ana_command", arguments: [
            "action": .string("disconnect"),
            "ana_session_id": .string("ana_1"),
        ])
        #expect(discSessRes.isError != true)
        #expect(Self.firstText(discSessRes.content).contains("\"disconnected\" : true"))
    }

    @Test("ana_chat starts, exchanges live two-way Text Chat (0x0035/0x0036), reads peer typing & messages, and closes cleanly")
    func testANATextChatToolEndToEnd() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(
                computerName: "MCP Chat Mac 9",
                username: "admin",
                password: "xyzzy",
                authProfile: .classicANA4,
                privileges: .allAdmin
            )
        )
        let port = try await agent.startUDP(port: 0)
        defer { Task { await agent.stop() } }

        await agent.setChatAutoResponder { incoming in
            "Mac OS 9 received: \(incoming)"
        }

        let config = MCPConfiguration(mode: .standalone, enabledProfiles: Set(MCPProfile.allCases), readOnly: false)
        let backend = StandaloneMCPBackend(configuration: config)
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "ANAChatTestClient", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)
        defer {
            eventTask.cancel()
            Task {
                await client.disconnect()
                await server.stop()
                await backend.shutdown()
            }
        }

        // 1. Start chat with initial message and wait for auto-reply
        let startRes = try await client.callTool(name: "ana_chat", arguments: [
            "action": .string("start"),
            "target": .string("127.0.0.1:\(port)"),
            "admin_name": .string("AfterTalk MCP"),
            "message": .string("Hello Mac OS 9!"),
            "wait_seconds": .double(3.0),
            "transport": .object(["type": .string("udp")]),
            "credentials": .object(["username": .string("admin")]),
        ])
        #expect(startRes.isError != true, "ana_chat start failed: \(startRes.content)")
        let startText = Self.firstText(startRes.content)
        #expect(startText.contains("\"ana_session_id\" : \"ana_1\""))
        #expect(startText.contains("\"state\" : \"active\""))
        #expect(startText.contains("Mac OS 9 received: Hello Mac OS 9!"))

        // 2. Simulate live typing on workstation and verify action='read' reports peer_typing
        await agent.simulatePeerChatTyping("Typing a follow-up...")
        var readTypingText = ""
        let typingDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < typingDeadline {
            let readTypingRes = try await client.callTool(name: "ana_chat", arguments: [
                "action": .string("read"),
                "ana_session_id": .string("ana_1"),
            ])
            #expect(readTypingRes.isError != true, "ana_chat read typing failed: \(readTypingRes.content)")
            readTypingText = Self.firstText(readTypingRes.content)
            if readTypingText.contains("\"peer_typing\" : \"Typing a follow-up...\"") {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(readTypingText.contains("\"peer_typing\" : \"Typing a follow-up...\""))

        // 3. Commit live line on workstation and confirm it is recorded BEFORE sending the next
        //    admin message; otherwise the UDP nextLine packet can arrive after `sendMessage`
        //    allocates its sequence number and satisfy `waitForRemoteChatActivity` early before
        //    the auto-responder's reply to the second line arrives.
        await agent.simulatePeerChatNextLine()
        var commitReadText = ""
        let commitDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < commitDeadline {
            let commitReadRes = try await client.callTool(name: "ana_chat", arguments: [
                "action": .string("read"),
                "ana_session_id": .string("ana_1"),
            ])
            #expect(commitReadRes.isError != true, "ana_chat read commit failed: \(commitReadRes.content)")
            commitReadText = Self.firstText(commitReadRes.content)
            if commitReadText.contains("Typing a follow-up...") && commitReadText.contains("\"peer_typing\" : \"\"") {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(commitReadText.contains("Typing a follow-up..."))

        let sendRes = try await client.callTool(name: "ana_chat", arguments: [
            "action": .string("send"),
            "ana_session_id": .string("ana_1"),
            "message": .string("Second line via MCP"),
            "wait_seconds": .double(3.0),
        ])
        #expect(sendRes.isError != true, "ana_chat send failed: \(sendRes.content)")
        let sendText = Self.firstText(sendRes.content)
        #expect(sendText.contains("Typing a follow-up..."))
        #expect(sendText.contains("Mac OS 9 received: Second line via MCP"))

        // 4. Close chat cleanly (`0x0035 sub=2`) and disconnect session
        let closeRes = try await client.callTool(name: "ana_chat", arguments: [
            "action": .string("close"),
            "ana_session_id": .string("ana_1"),
            "disconnect_session": .bool(true),
        ])
        #expect(closeRes.isError != true, "ana_chat close failed: \(closeRes.content)")
        let closeText = Self.firstText(closeRes.content)
        #expect(closeText.contains("\"state\" : \"closed\""))
        #expect(closeText.contains("\"close_reason\" : \"localClosed\""))

        let log = await agent.snapshotLog()
        #expect(log.chatOpenCount == 1)
        #expect(log.chatCloseCount == 1)
        #expect(log.chatAdminName == "AfterTalk MCP")
    }

    // MARK: - 15. Transfer Progress Notifications & aftertalk://transfers Resource

    @Test("afp_transfer streams notifications/progress and populates aftertalk://transfers")
    func testAFPTransferProgressAndResource() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-mcp-xfer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let srcURL = tmpDir.appendingPathComponent("payload.bin")
        let dstURL = tmpDir.appendingPathComponent("copied.bin")
        let payload = Data(repeating: 0x5A, count: 65_536)
        try payload.write(to: srcURL)

        let config = MCPConfiguration(mode: .standalone, enabledProfiles: MCPProfile.defaultStandalone, readOnly: false)
        let backend = StandaloneMCPBackend(configuration: config)
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)

        let progressBox = ProgressRecorder()
        let client = Client(name: "ProgressTestClient", version: "1.0.0")
        await client.addNotificationHandler(for: ProgressNotification.self) { message in
            await progressBox.record(message.params)
        }
        _ = try await client.connect(transport: clientTransport)
        defer {
            eventTask.cancel()
            Task {
                await client.disconnect()
                await server.stop()
                await backend.shutdown()
            }
        }

        let handle = try await client.send(
            CallTool.request(
                .init(
                    name: "afp_transfer",
                    arguments: [
                        "source": .object(["kind": .string("local"), "path": .string(srcURL.path)]),
                        "destination": .object(["kind": .string("local"), "path": .string(dstURL.path)]),
                    ]
                ),
                meta: Metadata(progressToken: .string("xfer-tok-1"))
            )
        )
        let xferRes = try await handle.value
        #expect(xferRes.isError != true)
        let xferText = Self.firstText(xferRes.content)
        #expect(xferText.contains("\"transfer_id\" : \"xfer_1\""))
        #expect(try Data(contentsOf: dstURL) == payload)

        // Wait for async progress notification delivery
        let progressDeadline = ContinuousClock.now + .seconds(3)
        var received = await progressBox.all()
        while received.last?.progress != Double(payload.count) && ContinuousClock.now < progressDeadline {
            try? await Task.sleep(for: .milliseconds(15))
            received = await progressBox.all()
        }
        #expect(!received.isEmpty)
        #expect(received.allSatisfy { $0.progressToken == .string("xfer-tok-1") })
        #expect(received.last?.progress == Double(payload.count))
        #expect(received.last?.total == Double(payload.count))

        // Read aftertalk://transfers resource
        let res = try await client.readResource(uri: "aftertalk://transfers")
        let text = Self.resourceText(res.contents)
        #expect(text.contains("\"active_count\" : 0"))
        #expect(text.contains("\"recent_count\" : 1"))
        #expect(text.contains("\"transfer_id\" : \"xfer_1\""))
        #expect(text.contains("\"phase\" : \"completed\""))
        #expect(text.contains("\"percent\" : 100"))
    }

    @Test("ANAAdbKeyMapper maps Classic Mac named keys, shifted ASCII, and modifiers")
    func testANAAdbKeyMapper() throws {
        let ret = try ANAAdbKeyMapper.resolveKey("return")
        #expect(ret.virtualKeyCode == ANAKeyEvent.ADBKeyCode.returnKey)
        #expect(ret.macRomanChar == 0x0D)
        #expect(ret.impliedModifiers.isEmpty)

        let upperA = try ANAAdbKeyMapper.resolveKey("A")
        #expect(upperA.virtualKeyCode == 0x00)
        #expect(upperA.macRomanChar == 0x41)
        #expect(upperA.impliedModifiers.contains(.shift))

        let mods = try ANAAdbKeyMapper.parseModifiers(["cmd", "shift", "opt"])
        #expect(mods.contains(.command))
        #expect(mods.contains(.shift))
        #expect(mods.contains(.option))
    }

    @Test("P2P MCP snapshot and p2p_peer schema omit removed hub_mode permission")
    func testP2PSnapshotAndSchemaOmitHubMode() async throws {
        let alice = try NodeIdentity()
        let peer = TrustedPeerRecord(
            peerID: alice.peerID,
            encryptionPublicKeyHex: alice.encryptionPublicKey.p2pHexString,
            displayName: "Alice",
            zoneName: "AliceLab",
            note: "",
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: true, allowRouterBridge: true)
        )
        let snap = P2PSnapshot(
            isRunning: true,
            peerID: alice.peerID,
            peerCode: alice.peerCode,
            fingerprint: alice.fingerprint,
            visibility: .unlisted,
            trustedPeers: [peer]
        )
        let encoded = StandaloneMCPBackend.encodeP2PSnapshot(
            snap,
            config: P2PNodeConfig(displayName: "Host", zoneName: "HostZone", visibility: .unlisted),
            includeDirectory: false,
            query: nil,
            accessFilter: nil
        )
        let rootObj = try #require(encoded.objectValue)
        let peers = try #require(rootObj["trusted_peers"]?.arrayValue)
        #expect(peers.count == 1)
        let first = try #require(peers.first?.objectValue)
        #expect(first["apple_share"]?.boolValue == true)
        #expect(first["printing"]?.boolValue == true)
        #expect(first["bridge_local_macs"]?.boolValue == true)
        #expect(first["hub_mode"] == nil)

        // Also verify registered p2p_peer schema omits hub_mode
        let config = MCPConfiguration(mode: .standalone, enabledProfiles: [.p2p], readOnly: false)
        let backend = StandaloneMCPBackend(configuration: config)
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "P2PSchemaTestClient", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)
        defer {
            eventTask.cancel()
            Task { await client.disconnect(); await server.stop() }
        }
        let tools = try await client.listTools().tools
        let p2pPeerTool = try #require(tools.first { $0.name == "p2p_peer" })
        let schemaJSON = String(data: try JSONEncoder().encode(p2pPeerTool.inputSchema), encoding: .utf8) ?? ""
        #expect(schemaJSON.contains("bridge_local_macs"))
        #expect(!schemaJSON.contains("hub_mode"))
    }

    @Test("mac_decode_media decodes MacPaint ('PNTG') and HyperCard ('STAK') files with inline PNG and HyperTalk scripts")
    func testMacDecodeMediaMacPaintAndHyperCard() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-mcp-media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. Write synthetic MacPaint file
        var mpBitmap = [UInt8](repeating: 0, count: MacPaintDecoder.uncompressedBitmapLength)
        mpBitmap[0] = 0xFF
        let mpURL = tmpDir.appendingPathComponent("Sketch.pntg")
        try MacPaintDecoder.encode(bitmap: mpBitmap, patterns: [[0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55]], version: 2)
            .write(to: mpURL)

        // 2. Write synthetic 2-card HyperCard stack
        let stackURL = tmpDir.appendingPathComponent("AddressBook.stak")
        let stackData = HyperCardStackDecoder.buildStack(
            formatVersion: 10,
            stackScript: "on openStack\n  go first card\nend openStack",
            backgrounds: [
                .init(
                    id: 100,
                    name: "CardBG",
                    bitmapID: 0,
                    parts: [
                        HyperCardPart(id: 1, kind: .field, isBackgroundPart: true, name: "Name", rect: HyperCardRect(top: 20, left: 20, bottom: 50, right: 300), style: .rectangle),
                        HyperCardPart(id: 2, kind: .button, isBackgroundPart: true, name: "Next", rect: HyperCardRect(top: 280, left: 400, bottom: 308, right: 488), style: .roundRect, script: "on mouseUp\n  go next\nend mouseUp"),
                    ],
                    sharedContents: [:],
                    script: ""
                ),
            ],
            cards: [
                .init(id: 1, backgroundID: 100, name: "Card One", backgroundContents: [1: "Ada Lovelace"]),
                .init(id: 2, backgroundID: 100, name: "Card Two", backgroundContents: [1: "Grace Hopper"]),
            ]
        )
        try stackData.write(to: stackURL)

        let config = MCPConfiguration(mode: .standalone, enabledProfiles: [.core], readOnly: true)
        let backend = StandaloneMCPBackend(configuration: config)
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "MediaDecoderTestClient", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)
        defer {
            eventTask.cancel()
            Task { await client.disconnect(); await server.stop() }
        }

        // Decode MacPaint via MCP
        let mpRes = try await client.callTool(name: "mac_decode_media", arguments: [
            "target": .object(["kind": .string("local"), "path": .string(mpURL.path)]),
        ])
        #expect(mpRes.isError != true)
        let mpStruct = try #require(mpRes.structuredContent?.objectValue)
        #expect(mpStruct["format"]?.stringValue == "macpaint")
        #expect(mpStruct["width"]?.intValue == 576)
        #expect(mpStruct["height"]?.intValue == 720)
        #expect(mpStruct["has_custom_patterns"]?.boolValue == true)
        let mpImgBlock = mpRes.content.compactMap { block -> Data? in
            if case .image(let data, let mime, _, _) = block, mime == "image/png" {
                return data
            }
            return nil
        }.first
        let mpPNG = try #require(mpImgBlock)
        let mpDecodedPNG = try MacPNGDecoder.decode(mpPNG)
        #expect(mpDecodedPNG.width == 576)
        #expect(mpDecodedPNG.height == 720)

        // Decode HyperCard card #2 via MCP
        let hcRes = try await client.callTool(name: "mac_decode_media", arguments: [
            "target": .object(["kind": .string("local"), "path": .string(stackURL.path)]),
            "card_index": .int(2),
            "include_scripts": .bool(true),
            "include_image": .bool(true),
        ])
        #expect(hcRes.isError != true)
        let hcStruct = try #require(hcRes.structuredContent?.objectValue)
        #expect(hcStruct["format"]?.stringValue == "hypercard")
        #expect(hcStruct["card_count"]?.intValue == 2)
        #expect(hcStruct["rendered_card_index"]?.intValue == 2)
        #expect(hcStruct["script_count"]?.intValue == 2)
        let cardsArr = try #require(hcStruct["cards"]?.arrayValue)
        let card2Fields = try #require(cardsArr[1].objectValue?["fields"]?.arrayValue)
        #expect(card2Fields.first?.objectValue?["text"]?.stringValue == "Grace Hopper")
        let scriptsArr = try #require(hcStruct["scripts"]?.arrayValue)
        #expect(scriptsArr.count == 2)

        let hcImgBlock = hcRes.content.compactMap { block -> Data? in
            if case .image(let data, let mime, _, _) = block, mime == "image/png" {
                return data
            }
            return nil
        }.first
        let hcPNG = try #require(hcImgBlock)
        let hcDecodedPNG = try MacPNGDecoder.decode(hcPNG)
        #expect(hcDecodedPNG.width == 512)
        #expect(hcDecodedPNG.height == 342)
    }
    @Test("MCP talk_discover games_only schema and always-on p2p_status DDP priority telemetry")
    func mcpGameModeAndGamesDiscovery() async throws {
        let cfg = MCPConfiguration(
            mode: .standalone,
            enabledProfiles: [.core, .p2p],
            readOnly: false
        )
        let backend = StandaloneMCPBackend(configuration: cfg)
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "GameModeSchemaTestClient", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)
        defer {
            eventTask.cancel()
            Task { await client.disconnect(); await server.stop() }
        }

        // Verify `talk_discover` advertises `games_only` and `p2p_configure` does NOT expose a manual game_mode toggle
        let tools = try await client.listTools().tools
        let discoverTool = try #require(tools.first { $0.name == "talk_discover" })
        let discoverJSON = String(data: try JSONEncoder().encode(discoverTool.inputSchema), encoding: .utf8) ?? ""
        #expect(discoverJSON.contains("games_only"))

        let p2pCfgTool = try #require(tools.first { $0.name == "p2p_configure" })
        let p2pCfgJSON = String(data: try JSONEncoder().encode(p2pCfgTool.inputSchema), encoding: .utf8) ?? ""
        #expect(!p2pCfgJSON.contains("game_mode"))
        #expect(!p2pCfgJSON.contains("auto_engage_game_mode"))

        // Verify `p2p_status` exposes read-only always-on DDP priority queue telemetry and auto_lan_bridge status
        let status = try await backend.p2pStatus(includeDirectory: false, query: nil, accessFilter: nil)
        let obj = try #require(status.objectValue)
        let queueObj = try #require(obj["ddp_priority_queue"]?.objectValue)
        #expect(queueObj["always_on"]?.boolValue == true)
        #expect(queueObj["realtime_dispatched"]?.intValue != nil)
        #expect(queueObj["background_anti_starvation_dispatched"]?.intValue != nil)

        // Verify `p2p_configure` exposes `auto_lan_bridge` + `auto_lan_bridge_interfaces` and updates `p2p_status`
        #expect(p2pCfgJSON.contains("auto_lan_bridge"))
        #expect(p2pCfgJSON.contains("auto_lan_bridge_interfaces"))

        let initialBridge = try #require(obj["auto_lan_bridge"]?.objectValue)
        #expect(initialBridge["enabled"]?.boolValue == true)
        #expect(initialBridge["state"]?.stringValue == "standby")

        let disabledRes = try await backend.p2pConfigure(params: [
            "auto_lan_bridge": .bool(false),
            "auto_lan_bridge_interfaces": .array([.string("en0"), .string("ltoudp"), .string("aurp:ignored")]),
        ])
        let disabledBridge = try #require(disabledRes.objectValue?["auto_lan_bridge"]?.objectValue)
        #expect(disabledBridge["enabled"]?.boolValue == false)
        #expect(disabledBridge["state"]?.stringValue == "disabled")
        #expect(disabledBridge["configured_interfaces"]?.arrayValue?.compactMap(\.stringValue) == ["en0", "ltoudp"])

        let reenabledRes = try await backend.p2pConfigure(params: ["auto_lan_bridge": .bool(true)])
        let reenabledBridge = try #require(reenabledRes.objectValue?["auto_lan_bridge"]?.objectValue)
        #expect(reenabledBridge["enabled"]?.boolValue == true)
        #expect(reenabledBridge["state"]?.stringValue == "standby")
    }

    @Test("talk_probe schema and dispatch expose RemoteHostInspectorService deep & multi-protocol probing")
    func testTalkProbeSchemaAndDispatch() async throws {
        let mock = MockGUIMCPBackend()
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: mock)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "ProbeTestClient", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)
        defer {
            eventTask.cancel()
        }

        let toolsRes = try await client.listTools()
        let probeTool = try #require(toolsRes.tools.first { $0.name == "talk_probe" })
        let props = try #require(probeTool.inputSchema.objectValue?["properties"]?.objectValue)
        #expect(props["deep"] != nil)
        #expect(props["username"] != nil)
        #expect(props["password"] != nil)
        #expect(props["checks"] != nil)

        let res = try await client.callTool(name: "talk_probe", arguments: [
            "target": .string("Quadra 800"),
            "checks": .array([.string("resolve"), .string("afp"), .string("ana"), .string("ppc")]),
            "deep": .bool(true),
        ])
        #expect(res.isError != true)
        let body = try #require(res.structuredContent?.objectValue)
        #expect(body["target"]?.stringValue == "Quadra 800")
        #expect(body["deep"]?.boolValue == true)
        await client.disconnect()
        await server.stop()
    }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

private actor ProgressRecorder {
    private var items: [ProgressNotification.Parameters] = []
    func record(_ p: ProgressNotification.Parameters) { items.append(p) }
    func all() -> [ProgressNotification.Parameters] { items }
}

/// Minimal mock GUI backend verifying `gui_get_state`, `gui_dispatch`, and `gui_screenshot`.
private final class MockGUIMCPBackend: AfterTalkMCPBackend, @unchecked Sendable {
    let configuration = MCPConfiguration(mode: .guiAttached, enabledProfiles: MCPProfile.defaultGUI)
    let eventBus = MCPEventBus()
    var coordinator: MachineCoordinator { standalone.coordinator }
    private let standalone: StandaloneMCPBackend

    init() {
        self.standalone = StandaloneMCPBackend(configuration: configuration, eventBus: eventBus)
    }

    func capabilitiesSnapshot() async -> Value { await standalone.capabilitiesSnapshot() }
    func listInterfaces() async -> Value { await standalone.listInterfaces() }
    func savedServersSnapshot() async -> Value { .object([:]) }
    func listZones(transport: TransportSpec?, localOnly: Bool, timeoutSeconds: Double) async throws -> Value { .object([:]) }
    func discoverNetwork(transport: TransportSpec?, nbpObject: String?, nbpType: String?, zone: String?, probeAFP: Bool, groupByMachine: Bool, timeoutSeconds: Double, gamesOnly: Bool) async throws -> Value { .object([:]) }
    func probeTarget(
        target: String,
        transport: TransportSpec?,
        checks: [String]?,
        pingCount: Int,
        payloadSize: Int,
        deep: Bool,
        username: String?,
        password: String?
    ) async throws -> Value {
        .object([
            "target": .string(target),
            "deep": .bool(deep),
            "reachable": .bool(true),
        ])
    }
    func networkTopologySnapshot() async -> Value { .object([:]) }
    func sniffPackets(transport: TransportSpec?, protocols: [String]?, maxPackets: Int, durationSeconds: Double, includeHex: Bool, redactCredentials: Bool) async throws -> Value { .object([:]) }
    func queryPackets(packetID: String?, protocols: [String]?, search: String?, source: String?, destination: String?, sinceID: UInt64?, limit: Int, includeDetails: Bool, includeHex: Bool, redactCredentials: Bool) async throws -> Value { .object([:]) }
    func decodeRawPacket(data: String, layer: String, redactCredentials: Bool) throws -> Value { .object([:]) }
    func packetsResourceSnapshot() async -> Value { .object([:]) }
    func sessionsSnapshot() async -> Value { .object([:]) }
    func sessionMessagesSnapshot(sessionID: String) async throws -> Value { .object([:]) }
    func transfersSnapshot() async -> Value { .object(["active_count": .int(0), "recent_count": .int(0), "active": .array([]), "recent": .array([])]) }
    func connectAFP(savedServer: String?, transport: TransportSpec?, credentials: CredentialRef?, volume: String?, readOnly: Bool?, openInGUI: Bool, uam: String?) async throws -> Value { .object([:]) }
    func changeAFPPassword(savedServer: String?, transport: TransportSpec?, username: String, oldPasswordEnv: String?, newPasswordEnv: String?, uam: String?) async throws -> Value { .object([:]) }
    func disconnectAFP(sessionID: String) async throws -> Value { .object([:]) }
    func manageVolumes(sessionID: String, action: String, volume: String?, volumePasswordEnv: String?) async throws -> Value { .object([:]) }
    func listFiles(target: FileTarget, includeHidden: Bool) async throws -> Value { .object([:]) }
    func statFile(target: FileTarget, includeRecursiveSize: Bool) async throws -> Value { .object([:]) }
    func readFile(target: FileTarget, fork: String, encoding: String, offset: Int?, length: Int?) async throws -> Value { .object([:]) }
    func writeFile(sessionID: String, volume: String?, path: String, content: String, encoding: String, fileType: String?, creator: String?, overwrite: Bool, createParents: Bool) async throws -> Value { .object([:]) }
    func transferFile(source: FileTarget, destination: FileTarget, preserveMetadata: Bool, createParents: Bool, clearHasBeenInited: Bool, progress: MCPProgressReporter?) async throws -> Value { .object([:]) }
    func manageEntry(sessionID: String, action: String, path: String, destination: String?, volume: String?, recursive: Bool) async throws -> Value { .object([:]) }
    func macMetadata(action: String, target: FileTarget, fileType: String?, creator: String?) async throws -> Value { .object([:]) }
    func listResources(target: FileTarget, resourceType: String?) async throws -> Value { .object([:]) }
    func readResource(target: FileTarget, resourceType: String, resourceID: Int16, format: String) async throws -> (payload: Value, mediaContent: [Tool.Content]) { (.object([:]), []) }
    func getIcon(target: FileTarget?, sessionID: String?, creator: String?, fileType: String?, size: Int) async throws -> (payload: Value, pngData: Data) { (.object([:]), Data()) }
    func encodeArchive(source: FileTarget, outputLocalPath: String, format: String, macBinaryVersion: Int?) async throws -> Value { .object([:]) }
    func unpackArchive(source: FileTarget, destination: FileTarget?, maxDepth: Int, maxTotalBytes: Int64, maxFileCount: Int, unpackDiskImages: Bool, unpackZip: Bool, strictDepth: Bool, dryRun: Bool, wrapMultipleRoots: Bool, clearHasBeenInited: Bool, createParents: Bool) async throws -> Value { .object([:]) }
    func queryTime(protocolMode: String, target: String?, transport: TransportSpec?, zone: String?, port: UInt16?, ntpVersion: UInt8?, localTime: Bool, timeoutSeconds: Double) async throws -> Value { .object([:]) }
    func queryPrinters(printer: String?, transport: TransportSpec?, zone: String?, printerTypes: [String]?, queryStatus: Bool) async throws -> Value { .object([:]) }
    func sendPrintJob(printer: String, localPath: String?, textContent: String?, postscriptContent: String?, printerType: String?, transport: TransportSpec?, zone: String?, color: Bool) async throws -> Value { .object([:]) }
    func laserWriterUtility(printer: String, action: String, params: [String: Value]?, transport: TransportSpec?, zone: String?) async throws -> Value { .object([:]) }
    func listServices(kind: String?) async -> Value { .object([:]) }
    func startService(kind: String, config: [String: Value]?, serviceID: String?) async throws -> Value { .object([:]) }
    func stopService(serviceID: String, graceSeconds: Int?, message: String?) async throws -> Value { .object([:]) }
    func serviceStatus(serviceID: String) async throws -> Value { .object([:]) }
    func serviceAction(serviceID: String, action: String, params: [String: Value]?) async throws -> Value { .object([:]) }
    func p2pStatus(includeDirectory: Bool, query: String?, accessFilter: String?) async throws -> Value { .object([:]) }
    func p2pConfigure(params: [String: Value]) async throws -> Value { .object([:]) }
    func p2pPeerAction(action: String, peerID: String?, greeting: String?, expiresHours: Double?, permissions: [String: Value]?, shareOverrides: [String: String]?) async throws -> Value { .object([:]) }
    func listMounts() async -> Value { .object([:]) }
    func mountVolume(mountPoint: String, savedServer: String?, transport: TransportSpec?, credentials: CredentialRef?, volume: String?, readOnly: Bool) async throws -> Value { .object([:]) }
    func unmountVolume(mountPoint: String) async throws -> Value { .object([:]) }
    func ppcListPorts(target: String, transport: TransportSpec?, credentials: CredentialRef?) async throws -> Value { .object([:]) }
    func ppcGetDictionary(target: String, portName: String, transport: TransportSpec?, credentials: CredentialRef?, language: Int16) async throws -> Value { .object([:]) }
    func ppcSendEvent(target: String, portName: String, eventClass: String, eventID: String, parameters: [String: Value]?, waitReply: Bool, transport: TransportSpec?, credentials: CredentialRef?) async throws -> Value { .object([:]) }
    func applescriptRun(script: String, defaultTarget: String?, zone: String?, checkOnly: Bool, timeoutSeconds: Double, transport: TransportSpec?, credentials: CredentialRef?) async throws -> Value { .object(["ok": .bool(true)]) }
    func anaDiscover(transport: TransportSpec?, host: String?, port: UInt16?, zone: String?, timeoutSeconds: Double) async throws -> Value { .object([:]) }
    func anaCommand(target: String?, action: String, anaSessionID: String?, params: [String: Value]?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value { .object([:]) }
    func anaScreenshot(target: String?, anaSessionID: String?, controlMode: Bool, keepSession: Bool, refresh: Bool, useTileProtocol: Bool?, timeoutSeconds: Double, maxWidth: Int?, maxHeight: Int?, transport: TransportSpec?, credentials: CredentialRef?) async throws -> (payload: Value, pngData: Data) { (.object([:]), Data()) }
    func anaInput(target: String?, anaSessionID: String?, action: String, x: Int?, y: Int?, toX: Int?, toY: Int?, steps: Int?, key: String?, text: String?, modifiers: [String]?, captureScreenshot: Bool, settleMilliseconds: Int?, keepSession: Bool, maxWidth: Int?, maxHeight: Int?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> (payload: Value, pngData: Data?) { (.object([:]), nil) }
    func anaShareScreen(target: String?, anaSessionID: String?, source: String?, listSources: Bool, imagePath: String?, imageBase64: String?, displayIndex: Int?, displayName: String?, windowID: String?, windowTitle: String?, mode: String?, fps: Double?, durationSeconds: Double, scaleToFit: Bool, keepSession: Bool, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value { .object(["ok": .bool(true)]) }
    func anaCopyItems(target: String?, anaSessionID: String?, localPaths: [String], destination: String?, conflictPolicy: String?, copyAndOpen: Bool, unwrapArchives: Bool, fileType: String?, creator: String?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value { .object([:]) }
    func anaQuitApps(target: String?, anaSessionID: String?, appName: String?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value { .object([:]) }
    func anaAnnounceAudio(target: String?, anaSessionID: String?, filePath: String?, chime: Bool, toneHz: Double?, durationSeconds: Double?, codec: String?, sampleRateHz: Double?, gain: Double?, paceRealTime: Bool, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value { .object(["ok": .bool(true)]) }
    func anaChat(action: String, target: String?, anaSessionID: String?, message: String?, adminName: String?, sinceSequence: UInt64?, waitSeconds: Double?, disconnectSession: Bool, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value { .object([:]) }
    func timbuktuDiscover(transport: TransportSpec?, zone: String?, timeoutSeconds: Double) async throws -> Value { .object([:]) }
    func timbuktuInfo(target: String, service: String?, transport: TransportSpec?, timeoutSeconds: Double) async throws -> Value { .object([:]) }
    func timbuktuScreenshot(target: String, transport: TransportSpec?, credentials: CredentialRef?, settleMilliseconds: Int?, timeoutSeconds: Double) async throws -> (payload: Value, pngData: Data) { (.object([:]), Data()) }
    func timbuktuInput(target: String, action: String, x: Int?, y: Int?, key: String?, text: String?, modifiers: [String]?, captureScreenshot: Bool, settleMilliseconds: Int?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> (payload: Value, pngData: Data?) { (.object([:]), nil) }
    func timbuktuFlashNote(target: String, message: String, attachments: [String]?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value { .object([:]) }

    func guiGetState(path: String?) async throws -> Value {
        let root: Value = .object([
            "focused": .string("chooser"),
            "windows": .object(["chooser": .bool(true), "mcp_activity": .bool(false)]),
        ])
        guard let sliced = MCPValueCodec.slice(root, path: path) else {
            throw AfterTalkMCPError.invalidArgument("Path not found: \(path ?? "")")
        }
        return sliced
    }

    func guiDispatch(action: String, params: [String: Value]?) async throws -> Value {
        .object(["action": .string(action), "ok": .bool(true)])
    }

    func guiScreenshot(windowID: String?) async throws -> (payload: Value, pngData: Data) {
        let icon = MacIconParser.MacIcon(width: 2, height: 2, rgba: Data(repeating: 0xFF, count: 16))
        let png = icon.toPNG() ?? Data([0x89, 0x50, 0x4E, 0x47])
        return (.object(["window_id": .string(windowID ?? "all")]), png)
    }

    func shutdown() async {}
}
