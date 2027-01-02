// TimbuktuMCPTests.swift
// AfterTalkMCPTests
//
// Verifies Timbuktu Pro MCP tool registration (`timbuktu_discover`, `timbuktu_info`,
// `timbuktu_screenshot`, `timbuktu_input`, `timbuktu_flashnote`), read-only gating,
// and end-to-end MCP encoding/input dispatch against `TimbuktuMockHost`.

#if !os(WASI)
import Foundation
import Synchronization
import Testing
import TestSupport
import MCP
import TimbuktuProtocol
import ClassicMacFormats
import Utilities
@testable import AfterTalkMCP

@Suite("Timbuktu MCP Tests")
struct TimbuktuMCPTests {

    @Test("Remote MCP profile registers all 5 Timbuktu tools with proper read-only gating")
    func testTimbuktuToolRegistrationAndReadOnly() async throws {
        let rwConfig = MCPConfiguration(
            mode: .standalone,
            enabledProfiles: [.remote],
            readOnly: false
        )
        let rwBackend = StandaloneMCPBackend(configuration: rwConfig)
        let (rwServer, rwEvents) = await MCPServerFactory.makeServer(backend: rwBackend)
        let (rwClientTx, rwServerTx) = InMemoryTransport.makePair()
        try await rwServer.start(transport: rwServerTx)
        let rwClient = Client(name: "TimbuktuRWTest", version: "1.0.0")
        _ = try await rwClient.connect(transport: rwClientTx)

        let rwTools = Set(try await rwClient.listTools().tools.map(\.name))
        #expect(rwTools.contains("timbuktu_discover"))
        #expect(rwTools.contains("timbuktu_info"))
        #expect(rwTools.contains("timbuktu_screenshot"))
        #expect(rwTools.contains("timbuktu_input"))
        #expect(rwTools.contains("timbuktu_flashnote"))
        #expect(rwTools.contains("timbuktu_clipboard_get"))
        #expect(rwTools.contains("timbuktu_clipboard_set"))
        #expect(rwTools.contains("ppc_clipboard_get"))
        #expect(rwTools.contains("ppc_clipboard_set"))

        await rwClient.disconnect()
        await rwServer.stop()
        rwEvents.cancel()

        // Read-only server must reject mutating Timbuktu tools (timbuktu_input, timbuktu_flashnote).
        let roConfig = MCPConfiguration(
            mode: .standalone,
            enabledProfiles: [.remote],
            readOnly: true
        )
        let roBackend = StandaloneMCPBackend(configuration: roConfig)
        let (roServer, roEvents) = await MCPServerFactory.makeServer(backend: roBackend)
        let (roClientTx, roServerTx) = InMemoryTransport.makePair()
        try await roServer.start(transport: roServerTx)
        let roClient = Client(name: "TimbuktuROTest", version: "1.0.0")
        _ = try await roClient.connect(transport: roClientTx)

        let inputRes = try await roClient.callTool(
            name: "timbuktu_input",
            arguments: ["target": .string("100.61.251"), "action": .string("click"), "x": .int(10), "y": .int(10)]
        )
        #expect(inputRes.isError == true)

        let flashRes = try await roClient.callTool(
            name: "timbuktu_flashnote",
            arguments: ["target": .string("100.61.251"), "message": .string("hello")]
        )
        #expect(flashRes.isError == true)

        let tbClipSetRes = try await roClient.callTool(
            name: "timbuktu_clipboard_set",
            arguments: ["target": .string("100.61.251"), "text": .string("blocked")]
        )
        #expect(tbClipSetRes.isError == true)

        let ppcClipSetRes = try await roClient.callTool(
            name: "ppc_clipboard_set",
            arguments: ["target": .string("Mac9"), "text": .string("blocked")]
        )
        #expect(ppcClipSetRes.isError == true)

        await roClient.disconnect()
        await roServer.stop()
        roEvents.cancel()
    }

    /// A Mac whose connection ends with the first input, as after a click on Shut Down.
    private struct ShutDownHost: TimbuktuTransportProvider {
        final class Stream: TimbuktuStreamTransport, @unchecked Sendable {
            let base: any TimbuktuStreamTransport
            let hasPicture = Mutex(false)
            init(_ base: any TimbuktuStreamTransport) { self.base = base }
            func send(_ data: Data) async throws {
                try await base.send(data)
                if hasPicture.withLock({ $0 }) { await base.close() }
            }
            func receive(maxBytes: Int) async throws -> Data? {
                let data = try await base.receive(maxBytes: maxBytes)
                hasPicture.withLock { $0 = true }
                return data
            }
            func close() async { await base.close() }
        }
        let host: TimbuktuMockHost
        var endpointDescription: String { "shut down" }
        func sendTransaction(_ payload: Data, timeout: Duration) async throws -> Data {
            try await host.sendTransaction(payload, timeout: timeout)
        }
        func openStream(port: UInt16, timeout: Duration) async throws -> any TimbuktuStreamTransport {
            Stream(try await host.openStream(port: port, timeout: timeout))
        }
    }

    @Test("Input that was sent is reported, even if no screenshot can be taken afterwards")
    func inputWithoutScreenshot() async throws {
        let host = TimbuktuMockHost()
        let (answer, png) = try await StandaloneMCPBackend.executeTimbuktuInput(
            provider: ShutDownHost(host: host), action: "move", x: 12, y: 8, text: nil, modifiers: nil,
            captureScreenshot: true, settleMilliseconds: 20_000, credentials: .guest, timeout: .seconds(30)
        )
        #expect(answer.objectValue?["ok"]?.boolValue == true)
        #expect(answer.objectValue?["screenshot_error"]?.stringValue != nil)
        #expect(png == nil)
        await host.stop()
    }

    @Test("StandaloneMCPBackend Timbuktu helpers encode info, capture PNG, and dispatch Control input")
    func testTimbuktuMCPHelpersAgainstMockHost() async throws {
        var cfg = TimbuktuMockHost.Configuration()
        cfg.hostName = "Quadra 800"
        cfg.machineInfo = "Macintosh Quadra 800 (System 7.5.5)"
        cfg.registeredUsers = ["testuser": "afttest1"]
        cfg.screenWidth = 24
        cfg.screenHeight = 16
        let host = TimbuktuMockHost(configuration: cfg)
        do {
            let info = try await TimbuktuClient.queryHostInfo(provider: host, service: .observe)
            let encodedInfo = StandaloneMCPBackend.encodeTimbuktuHostInfo(info, target: host.endpointDescription)
            #expect(encodedInfo.objectValue?["host_name"]?.stringValue == "Quadra 800")
            #expect(encodedInfo.objectValue?["auth_method"]?.stringValue == "des")
            #expect(encodedInfo.objectValue?["guest_allowed"]?.boolValue == true)

            let frame = try await TimbuktuClient.captureScreenshot(
                provider: host,
                credentials: .registeredUser(username: "testuser", password: "afttest1"),
                timeout: .seconds(15),
                settleDuration: .milliseconds(20)
            )
            let (frameVal, png) = StandaloneMCPBackend.encodeTimbuktuFrame(frame, target: host.endpointDescription)
            #expect(frameVal.objectValue?["width"]?.intValue == 24)
            #expect(frameVal.objectValue?["height"]?.intValue == 16)
            #expect(png.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))

            let (inputVal, afterPNG) = try await StandaloneMCPBackend.executeTimbuktuInput(
                provider: host,
                action: "click",
                x: 12,
                y: 8,
                text: nil,
                modifiers: ["command"],
                captureScreenshot: true,
                settleMilliseconds: 50,
                credentials: .guest,
                timeout: .seconds(15)
            )
            #expect(inputVal.objectValue?["ok"]?.boolValue == true)
            #expect(inputVal.objectValue?["action"]?.stringValue == "click")
            #expect(afterPNG != nil)
            #expect(afterPNG?.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))

            // Verify special Classic Mac key combo dispatch (`action: "key"`)
            let (keyVal, _) = try await StandaloneMCPBackend.executeTimbuktuInput(
                provider: host,
                action: "key",
                x: nil,
                y: nil,
                key: "cmd+shift+3",
                text: nil,
                modifiers: nil,
                captureScreenshot: false,
                settleMilliseconds: nil,
                credentials: .guest,
                timeout: .seconds(15)
            )
            #expect(keyVal.objectValue?["ok"]?.boolValue == true)
            #expect(keyVal.objectValue?["action"]?.stringValue == "key")
            #expect(keyVal.objectValue?["adb_key_code"]?.intValue == 0x14)
            #expect(keyVal.objectValue?["mac_roman_char"]?.intValue == Int(UInt8(ascii: "3")))
            #expect(keyVal.objectValue?["modifiers_raw"]?.intValue == Int(ClassicMacModifiers([.command, .shift]).rawValue))

            let (f15Val, _) = try await StandaloneMCPBackend.executeTimbuktuInput(
                provider: host,
                action: "key",
                x: nil,
                y: nil,
                key: "f15",
                text: nil,
                modifiers: nil,
                captureScreenshot: false,
                settleMilliseconds: nil,
                credentials: .guest,
                timeout: .seconds(15)
            )
            #expect(f15Val.objectValue?["ok"]?.boolValue == true)
            #expect(f15Val.objectValue?["adb_key_code"]?.intValue == 0x71)
            #expect(f15Val.objectValue?["mac_roman_char"]?.intValue == 0x10)
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }

    @Test("StandaloneMCPBackend Timbuktu clipboard helpers push & pull text and PNG images")
    func testTimbuktuMCPClipboardAgainstMockHost() async throws {
        let host = TimbuktuMockHost()
        do {
            // 1. Text round-trip
            let setTextVal = try await StandaloneMCPBackend.executeTimbuktuClipboardSet(
                provider: host,
                text: "Hello from MCP!\nLine 2",
                credentials: .guest
            )
            #expect(setTextVal.objectValue?["ok"]?.boolValue == true)
            #expect(setTextVal.objectValue?["has_text"]?.boolValue == true)

            let (getTextVal, getTextImage) = try await StandaloneMCPBackend.executeTimbuktuClipboardGet(
                provider: host,
                credentials: .guest
            )
            #expect(getTextVal.objectValue?["ok"]?.boolValue == true)
            #expect(getTextVal.objectValue?["text"]?.stringValue == "Hello from MCP!\nLine 2")
            #expect(getTextImage == nil)

            // 2. Base64 PNG -> PICT -> PNG round-trip
            let rgba: [UInt8] = [
                255, 0, 0, 255,  0, 255, 0, 255,
                0, 0, 255, 255,  255, 255, 255, 255,
            ]
            let png = try #require(MacIconParser.encodePNG(rgba: Data(rgba), width: 2, height: 2))
            let setImgVal = try await StandaloneMCPBackend.executeTimbuktuClipboardSet(
                provider: host,
                imageBase64: png.base64EncodedString(),
                credentials: .guest
            )
            #expect(setImgVal.objectValue?["ok"]?.boolValue == true)
            #expect(setImgVal.objectValue?["has_image"]?.boolValue == true)

            let (getImgVal, backImage) = try await StandaloneMCPBackend.executeTimbuktuClipboardGet(
                provider: host,
                credentials: .guest
            )
            #expect(getImgVal.objectValue?["has_image"]?.boolValue == true)
            #expect(getImgVal.objectValue?["image_width"]?.intValue == 2)
            #expect(getImgVal.objectValue?["image_height"]?.intValue == 2)
            guard case .image(let data, mimeType: "image/png", _, _)? = backImage else {
                Issue.record("The answer has no PNG image")
                return
            }
            let decoded = try MacPNGDecoder.decode(data)
            #expect(decoded.rgba == rgba)
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }
}
#endif
