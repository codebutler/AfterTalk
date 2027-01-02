// TimbuktuClipboardTests.swift
// TimbuktuProtocolTests
//
// Unit and loopback tests for Timbuktu Pro Service 4 (`clipboard`, version 2)
// wire framing (opcodes 0xF8..0xFF), multi-chunk transfers, PNG <-> PICT conversion,
// legacy 0x0020/0x22 fallback, and hostCapClipboard advertisement.

import Foundation
import Testing
import TestSupport
@testable import TimbuktuProtocol
import ClassicMacFormats
import Utilities

@Suite("Timbuktu Pro Service 4 Clipboard")
struct TimbuktuClipboardTests {

    @Test("Service 4 wire opcodes encode and decode exact byte layouts from ScreenSharingHost")
    func testService4WireCodec() throws {
        let pushStart = TimbuktuClipboardWire.encodePushStart(allocBytes: 0x0001_0203)
        #expect(Array(pushStart) == [0xFE, 0x00, 0x01, 0x02, 0x03])

        let pushChunk = try TimbuktuClipboardWire.encodePushChunk(Data([0x41, 0x42, 0x43]))
        #expect(Array(pushChunk) == [0xFD, 0x00, 0x03, 0x41, 0x42, 0x43])

        #expect(Array(TimbuktuClipboardWire.encodePushEnd(abort: false)) == [0xFC, 0x00])
        #expect(Array(TimbuktuClipboardWire.encodePushEnd(abort: true)) == [0xFC, 0x01])
        #expect(Array(TimbuktuClipboardWire.encodePullStart()) == [0xFB])

        let pullHeader = TimbuktuClipboardWire.encodePullHeader(maxFlavorBytes: 512, totalScrapBytes: 1024)
        #expect(Array(pullHeader) == [0xFA, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x04, 0x00])
        let parsedHeader = try TimbuktuClipboardWire.decodePullHeader(pullHeader)
        #expect(parsedHeader.maxFlavorBytes == 512)
        #expect(parsedHeader.totalScrapBytes == 1024)

        let pullChunk = try TimbuktuClipboardWire.encodePullChunk(Data([0xDE, 0xAD]))
        #expect(Array(pullChunk) == [0xF9, 0x00, 0x02, 0xDE, 0xAD])
        #expect(Array(TimbuktuClipboardWire.encodePullEnd(status: 0)) == [0xF8, 0x00, 0x00])
        #expect(try TimbuktuClipboardWire.decodeStatus(TimbuktuClipboardWire.encodeStatus(-108)) == -108)
    }

    @Test("Modern 0x0023 Service 4 push & pull round-trips multi-chunk UTF-8/MacRoman text and PICT image")
    func testModernService4PushPullRoundTrip() async throws {
        let host = TimbuktuMockHost()
        do {
            // 1. Multi-chunk text (> 3000 bytes so it spans 3+ 1024-byte 0xFD / 0xF9 chunks)
            let longText = (0..<120).map { "Line \($0): Café €10 — Timbuktu Pro™" }.joined(separator: "\n")
            try await TimbuktuClient.pushClipboard(
                MacClipboardContent(text: longText),
                provider: host,
                credentials: .guest
            )

            let storedFlavors = await host.currentClipboardFlavors()
            #expect(storedFlavors.count == 1)
            #expect(storedFlavors[0].type == MacScrapFlavor.typeTEXT)
            #expect(!storedFlavors[0].data.contains(0x0A)) // CR-only on Classic Mac

            let pulledText = try await TimbuktuClient.pullClipboard(provider: host, credentials: .guest)
            #expect(pulledText.text == longText)

            // 2. PNG -> PICT v2 -> PNG round-trip over Service 4
            let w = 10
            let h = 6
            var rgba = [UInt8](repeating: 0xFF, count: w * h * 4)
            for i in 0..<(w * h) {
                rgba[i * 4] = UInt8((i * 13) & 0xFF)
                rgba[i * 4 + 1] = UInt8((i * 29) & 0xFF)
                rgba[i * 4 + 2] = UInt8((i * 43) & 0xFF)
            }
            let png = try #require(MacIconParser.encodePNG(rgba: Data(rgba), width: w, height: h))

            try await TimbuktuClient.pushClipboard(
                MacClipboardContent(text: "Caption", pngImage: png),
                provider: host,
                credentials: .registeredUser(username: "admin", password: "secret")
            )
            let pulledMixed = try await TimbuktuClient.pullClipboard(
                provider: host,
                credentials: .registeredUser(username: "admin", password: "secret")
            )
            #expect(pulledMixed.text == "Caption")
            #expect(pulledMixed.imageWidth == w)
            #expect(pulledMixed.imageHeight == h)
            let backPNG = try #require(pulledMixed.pngImage)
            let decodedBack = try MacPNGDecoder.decode(backPNG)
            #expect(decodedBack.rgba == rgba)
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }

    @Test("Legacy 0x0020/0x22 Service 4 push & pull round-trips cleanly")
    func testLegacyService4PushPull() async throws {
        var cfg = TimbuktuMockHost.Configuration()
        cfg.legacyOnlyMode = true
        let host = TimbuktuMockHost(configuration: cfg)
        do {
            try await TimbuktuClient.pushClipboard(
                MacClipboardContent(text: "System 7.5.5\nLegacy Timbuktu"),
                provider: host,
                credentials: .guest
            )
            let pulled = try await TimbuktuClient.pullClipboard(provider: host, credentials: .guest)
            #expect(pulled.text == "System 7.5.5\nLegacy Timbuktu")
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }

    @Test("Service 4 propagates host OSStatus error cleanly")
    func testService4HostErrorThrows() async {
        var cfg = TimbuktuMockHost.Configuration()
        cfg.clipboardErrorStatus = -108 // memFullErr
        let host = TimbuktuMockHost(configuration: cfg)

        await #expect(throws: TimbuktuError.self) {
            _ = try await TimbuktuClient.pullClipboard(provider: host, credentials: .guest)
        }
        await #expect(throws: TimbuktuError.self) {
            try await TimbuktuClient.pushClipboard(MacClipboardContent(text: "fail"), provider: host, credentials: .guest)
        }
        await host.stop()
    }

    @Test("ScreenShare session exposes supportsClipboard from 0x82 hostCapClipboard bit")
    func testScreenSessionSupportsClipboardFlag() async throws {
        let host = TimbuktuMockHost()
        do {
            let session = try await TimbuktuClient.openScreenSession(
                provider: host,
                mode: .control,
                credentials: .guest,
                timeout: .seconds(15)
            )
            do {
                _ = try await session.waitForFrame(afterSequence: 0, timeout: .seconds(15))
                let supported = await session.supportsClipboard
                #expect(supported == true)

                // Also verify typeClipboardText fallback normalizes CRLF -> CR keystrokes
                let sent = try await session.typeClipboardText("Hi\r\nMac", interKeyDelay: .zero)
                #expect(sent == 6) // H, i, Return, M, a, c
            } catch {
                await session.close()
                throw error
            }
            await session.close()
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }
}
