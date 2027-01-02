// PPCClipboardTests.swift
// PPCToolboxTests
//
// Unit tests for Program Linking Standard Additions clipboard Apple Events
// ('Jons'/'gClp', 'Jons'/'pClp', 'Jons'/'iClp'), Core Suite 'pcli' fallback,
// Classic PPC wire encoding/decoding, and lossless TEXT/PICT conversion.

import Foundation
import Testing
@testable import PPCToolbox
import ClassicMacFormats
import Utilities

private typealias PPCAppleEvent = PPCToolbox.AppleEvent

private actor MockPPCSender: PPCAppleEventSender {
    var receivedEvents: [PPCAppleEvent] = []
    var handler: @Sendable (PPCAppleEvent) async throws -> PPCAppleEvent?

    init(handler: @escaping @Sendable (PPCAppleEvent) async throws -> PPCAppleEvent?) {
        self.handler = handler
    }

    func sendAppleEvent(
        _ event: PPCAppleEvent,
        expectReply: Bool,
        throwOnReplyError: Bool,
        replyTimeout: Duration
    ) async throws -> PPCAppleEvent? {
        receivedEvents.append(event)
        let reply = try await handler(event)
        if throwOnReplyError, let errn = reply?.errorNumber, errn != 0 {
            throw PPCError.appleEventError(code: errn, message: reply?.errorString)
        }
        return reply
    }

    func events() -> [PPCAppleEvent] { receivedEvents }
}

@Suite("PPC Standard Additions Clipboard")
struct PPCClipboardTests {

    @Test("Standard Additions get/set/info clipboard events encode and decode on Classic PPC wire")
    func testClipboardEventsWireRoundTrip() throws {
        // 1. the clipboard ('Jons'/'gClp') with 'rtyp' = 'PICT'
        let getEv = PPCAppleEvent.getClipboard(as: AEConstants.typePICT, returnID: 42)
        #expect(getEv.eventClass == "Jons")
        #expect(getEv.eventID == "gClp")
        #expect(getEv.parameter(for: AEConstants.keyRequestedType) == .type("PICT"))

        let getWire = try AEDescCodec.encodeClassicPPCAppleEvent(getEv, expectReply: true)
        let getDecoded = try AEDescCodec.decodePPCAppleEventPayload(getWire)
        #expect(getDecoded.eventClass == "Jons")
        #expect(getDecoded.eventID == "gClp")
        #expect(getDecoded.returnID == 42)
        #expect(getDecoded.parameter(for: "rtyp") == .type("PICT"))

        // 2. set the clipboard to ('Jons'/'pClp') with 'TEXT' payload (CR line endings)
        let desc = try PPCClipboardCodec.encodeDescriptor(from: MacClipboardContent(text: "Hello\nMac OS 9!"))
        let setEv = PPCAppleEvent.setClipboard(to: desc, returnID: 43)
        #expect(setEv.eventClass == "Jons")
        #expect(setEv.eventID == "pClp")

        let setWire = try AEDescCodec.encodeClassicPPCAppleEvent(setEv, expectReply: true)
        let setDecoded = try AEDescCodec.decodePPCAppleEventPayload(setWire)
        #expect(setDecoded.eventClass == "Jons")
        #expect(setDecoded.eventID == "pClp")
        #expect(setDecoded.directObject == .text("Hello\rMac OS 9!"))

        // 3. clipboard info ('Jons'/'iClp')
        let infoEv = PPCAppleEvent.clipboardInfo(for: AEConstants.typeChar, returnID: 44)
        let infoWire = try AEDescCodec.encodeClassicPPCAppleEvent(infoEv, expectReply: true)
        let infoDecoded = try AEDescCodec.decodePPCAppleEventPayload(infoWire)
        #expect(infoDecoded.eventClass == "Jons")
        #expect(infoDecoded.eventID == "iClp")
        #expect(infoDecoded.parameter(for: "for ") == .type("TEXT"))
    }

    @Test("PICT descriptor encodes as 'PICT' and decodes back to PNG via PPCClipboardCodec")
    func testPICTDescriptorRoundTrip() throws {
        let rgba: [UInt8] = [
            255, 0, 0, 255,   0, 255, 0, 255,
            0, 0, 255, 255,   255, 255, 0, 255,
        ]
        let png = try #require(MacIconParser.encodePNG(rgba: Data(rgba), width: 2, height: 2))
        let desc = try PPCClipboardCodec.encodeDescriptor(from: MacClipboardContent(pngImage: png), preferImage: true)
        #expect(desc.descriptorType == AEConstants.typePICT)
        #expect(desc.pictData != nil)

        // Round-trip through Classic PPC Apple Event wire framing
        let ev = PPCAppleEvent.setClipboard(to: desc, returnID: 7)
        let wire = try AEDescCodec.encodeClassicPPCAppleEvent(ev, expectReply: true)
        let decodedEv = try AEDescCodec.decodePPCAppleEventPayload(wire)
        let direct = try #require(decodedEv.directObject)
        let content = PPCClipboardCodec.decodeDescriptor(direct)
        #expect(content.imageWidth == 2)
        #expect(content.imageHeight == 2)
        let backPNG = try #require(content.pngImage)
        let decodedPNG = try MacPNGDecoder.decode(backPNG)
        #expect(decodedPNG.rgba == rgba)
    }

    @Test("A PICT descriptor that holds a JPEG gives the JPEG file")
    func jpegInPICT() {
        // A version 2 picture of 32 x 32 with a CompressedQuickTime opcode, $8200 (Imaging With QuickDraw, App. A).
        let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0] + [UInt8](repeating: 0x11, count: 200) + [0xFF, 0xD9]
        let payload = [UInt8](repeating: 0, count: 154) + jpeg
        let pict: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 32, 0, 32, 0x00, 0x11, 0x02, 0xFF, 0x0C, 0x00, 0xFF, 0xFF, 0xFF, 0xFF]
            + [UInt8](repeating: 0, count: 20) + [0x82, 0x00, 0, 0, UInt8(payload.count / 256), UInt8(payload.count % 256)]
            + payload + [0x00, 0xFF]
        let content = PPCClipboardCodec.decodeDescriptor(.raw(type: AEConstants.typePICT, data: Data(pict)))
        #expect(content.pngImage == nil)
        #expect(content.jpegImage?.starts(with: jpeg.prefix(4)) == true)
        #expect(content.imageWidth == 32)
    }

    @Test("Auto getClipboard queries clipboard info and pulls both TEXT and PICT flavors")
    func testAutoGetClipboardFetchesTextAndPICT() async throws {
        let rgba: [UInt8] = [0xAA, 0xBB, 0xCC, 0xFF, 0x11, 0x22, 0x33, 0xFF]
        let pict = try #require(MacPICTEncoder.encode(rgba: rgba, width: 2, height: 1))

        let sender = MockPPCSender { ev in
            if ev.eventClass == "Jons" && ev.eventID == "iClp" {
                return PPCAppleEvent.reply(to: ev, directObject: .list([
                    .list([.type("TEXT"), .int32(12)]),
                    .list([.type("PICT"), .int32(Int32(pict.count))]),
                ]))
            }
            if ev.eventClass == "Jons" && ev.eventID == "gClp" {
                if ev.parameter(for: "rtyp") == .type("TEXT") {
                    return PPCAppleEvent.reply(to: ev, directObject: .text("Line 1\rLine 2"))
                }
                if ev.parameter(for: "rtyp") == .type("PICT") {
                    return PPCAppleEvent.reply(to: ev, directObject: .pict(pict))
                }
            }
            return PPCAppleEvent.reply(to: ev, errorNumber: -1708)
        }

        let content = try await sender.getClipboard()
        #expect(content.text == "Line 1\nLine 2")
        #expect(content.imageWidth == 2)
        #expect(content.imageHeight == 1)
        #expect(content.pngImage != nil)

        let events = await sender.events()
        #expect(events.map(\.eventID) == ["iClp", "gClp", "gClp"])
    }

    @Test("System 7.5-8.1 fallback retries core/getd and core/setd on pClipboard ('pcli') on -1708")
    func testCoreSuitePClipboardFallbackOnErrAEEventNotHandled() async throws {
        let sender = MockPPCSender { ev in
            if ev.eventClass == "Jons" {
                return PPCAppleEvent.reply(to: ev, errorNumber: AEConstants.errAEEventNotHandled)
            }
            if ev.eventClass == "core" && ev.eventID == "getd" {
                return PPCAppleEvent.reply(to: ev, directObject: .text("System 7.6.1\rClipboard"))
            }
            if ev.eventClass == "core" && ev.eventID == "setd" {
                return PPCAppleEvent.reply(to: ev)
            }
            return PPCAppleEvent.reply(to: ev, errorNumber: -1708)
        }

        let pulled = try await sender.getClipboard()
        #expect(pulled.text == "System 7.6.1\nClipboard")

        try await sender.setClipboardText("Hello\nSystem 7")
        let events = await sender.events()
        let hasGetData = events.contains { $0.eventClass == AEConstants.classCore && $0.eventID == AEConstants.eventGetData }
        let hasSetData = events.contains {
            $0.eventClass == AEConstants.classCore
                && $0.eventID == AEConstants.eventSetData
                && $0.parameter(for: AEConstants.keyAEData) == .text("Hello\rSystem 7")
        }
        #expect(hasGetData)
        #expect(hasSetData)
    }
}
