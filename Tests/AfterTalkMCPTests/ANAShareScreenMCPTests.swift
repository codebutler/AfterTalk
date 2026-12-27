// ANAShareScreenMCPTests.swift
// AfterTalkMCPTests
//
// End-to-end tests for the `ana_share_screen` MCP tool:
// 1. Source enumeration (`list_sources: true`) returning displays, windows, backend, and permission flag.
// 2. Projecting a PNG image (`image_path` / `source: "image"`) over UDP loopback against `ANAMockClientAgent`.
// 3. Projecting a binary P6 PPM image (`image_path`) over UDP loopback via `ANAPPMDecoder`.
// 4. Validating `source: "window"` argument checks.

#if !os(WASI)
import Foundation
import Testing
import MCP
import AfterTalkMCP
import AppleNetworkAssistant

@Suite("MCP ANA Share Screen Tool Tests")
struct ANAShareScreenMCPTests {
    @Test("ana_share_screen supports list_sources discovery and projects PNG & PPM images over UDP loopback via MCP")
    func testANAShareScreenMCPToolEndToEnd() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(
                computerName: "MCP Share Mac 922",
                username: "admin",
                password: "secret",
                authProfile: .classicANA4,
                screenWidth: 128,
                screenHeight: 96
            )
        )
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        // Create a real PNG image on disk to test `image_path` end-to-end.
        var srcFB = try ANAFramebuffer(width: 128, height: 96)
        var pixels = [UInt8](repeating: 0xFF, count: 128 * 96 * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = 0x20; pixels[i + 1] = 0x90; pixels[i + 2] = 0xE0; pixels[i + 3] = 0xFF
        }
        try srcFB.replaceRGBA(pixels, width: 128, height: 96)
        let pngData = try #require(srcFB.toPNG())
        let tmpPNG = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-mcp-share-\(UUID().uuidString).png")
        try pngData.write(to: tmpPNG)
        defer { try? FileManager.default.removeItem(at: tmpPNG) }

        // Create a real binary P6 PPM file on disk to test PPM auto-detection via `image_path`.
        var ppmBytes = Array("P6\n64 48\n255\n".utf8)
        for _ in 0..<(64 * 48) {
            ppmBytes.append(contentsOf: [0xE8, 0x40, 0x20])
        }
        let tmpPPM = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-mcp-share-\(UUID().uuidString).ppm")
        try Data(ppmBytes).write(to: tmpPPM)
        defer { try? FileManager.default.removeItem(at: tmpPPM) }

        let config = MCPConfiguration(
            mode: .standalone,
            enabledProfiles: [.remote],
            readOnly: false
        )
        let backend = StandaloneMCPBackend(configuration: config)
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        defer {
            eventTask.cancel()
            Task { await server.stop() }
        }

        try await server.start(transport: serverTransport)
        let client = Client(name: "AfterTalkShareScreenTestClient", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)

        // 1. Verify `ana_share_screen` is registered in the tool catalog.
        let toolsRes = try await client.listTools()
        let toolNames = Set(toolsRes.tools.map(\.name))
        #expect(toolNames.contains("ana_share_screen"))

        // 2. Call `ana_share_screen` with `list_sources: true` (no target required).
        let listRes = try await client.callTool(
            name: "ana_share_screen",
            arguments: ["list_sources": .bool(true)]
        )
        #expect(listRes.isError != true, "ana_share_screen list_sources failed: \(listRes.content)")
        if listRes.isError != true,
           case .text(let listJSON, _, _) = listRes.content.first,
           let listData = listJSON.data(using: .utf8),
           let listDecoded = try JSONSerialization.jsonObject(with: listData) as? [String: Any] {
            #expect(listDecoded["ok"] as? Bool == true)
            #expect(listDecoded["backend"] is String)
            #expect(listDecoded["permission_granted"] is Bool)
            #expect(listDecoded["displays"] is [[String: Any]])
            #expect(listDecoded["windows"] is [[String: Any]])
        } else {
            Issue.record("Expected JSON payload from ana_share_screen list_sources=true, got: \(listRes.content)")
        }

        // 3. Call `ana_share_screen` through MCP JSON-RPC with `source: "image"` & `image_path` (PNG).
        let callResult = try await client.callTool(
            name: "ana_share_screen",
            arguments: [
                "target": .string("127.0.0.1:\(port)"),
                "source": .string("image"),
                "image_path": .string(tmpPNG.path),
                "mode": .string("tile"),
                "fps": .double(2.0),
                "duration_seconds": .double(0.2),
                "scale_to_fit": .bool(true),
                "transport": .object(["type": .string("udp")]),
                "credentials": .object([
                    "username": .string("admin"),
                    "password": .string("secret"),
                ]),
                "timeout_seconds": .double(4.0),
            ]
        )
        #expect(callResult.isError != true, "ana_share_screen PNG call failed: \(callResult.content)")
        guard callResult.isError != true else {
            return
        }
        guard case .text(let jsonText, _, _) = callResult.content.first,
              let jsonData = jsonText.data(using: .utf8),
              let decoded = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            Issue.record("Expected JSON text payload from ana_share_screen, got: \(callResult.content)")
            return
        }

        #expect(decoded["ok"] as? Bool == true)
        #expect(decoded["source"] as? String == "image_file")
        #expect(decoded["target_width"] as? Int == 128)
        #expect(decoded["target_height"] as? Int == 96)
        #expect((decoded["frames_sent"] as? Int ?? 0) >= 1)
        #expect((decoded["packets_sent"] as? Int ?? 0) >= 1)

        let receivedFB = try #require(await agent.receivedSharedScreenFramebuffer())
        let expected = ANAMacSystemPalette.unpackRGB555(ANAMacSystemPalette.packRGB555(r: 0x20, g: 0x90, b: 0xE0))
        #expect(receivedFB.rgba[0] == expected.r)
        #expect(receivedFB.rgba[1] == expected.g)
        #expect(receivedFB.rgba[2] == expected.b)

        // 4. Call `ana_share_screen` with binary P6 PPM image file.
        let ppmResult = try await client.callTool(
            name: "ana_share_screen",
            arguments: [
                "target": .string("127.0.0.1:\(port)"),
                "image_path": .string(tmpPPM.path),
                "mode": .string("tile"),
                "duration_seconds": .double(0.15),
                "transport": .object(["type": .string("udp")]),
                "credentials": .object([
                    "username": .string("admin"),
                    "password": .string("secret"),
                ]),
                "timeout_seconds": .double(4.0),
            ]
        )
        #expect(ppmResult.isError != true, "ana_share_screen PPM call failed: \(ppmResult.content)")

        let log = await agent.snapshotLog()
        #expect(log.shareScreenStartCount == 2)
        #expect(log.shareScreenStopCount == 2)

        // 5. Verify `source: "window"` without `window_id` / `window_title` returns a clean error.
        let badWindow = try await client.callTool(
            name: "ana_share_screen",
            arguments: [
                "target": .string("127.0.0.1:\(port)"),
                "source": .string("window"),
            ]
        )
        #expect(badWindow.isError == true)
    }
}
#endif
