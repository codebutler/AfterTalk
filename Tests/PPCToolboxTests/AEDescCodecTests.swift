// AEDescCodecTests.swift
// PPCToolboxTests
//
// Unit tests for AEDesc, AppleEvent, and AEDescCodec binary serialization
// (flattened 'dle2' envelope and raw Classic 'aevt' wire layouts).

import Foundation
import Testing
@testable import PPCToolbox

private typealias AEDesc = PPCToolbox.AEDesc
private typealias AppleEvent = PPCToolbox.AppleEvent

@Suite("AEDesc & Apple Event Wire Codec")
struct AEDescCodecTests {
    @Test func scalarDescriptorsRoundTrip() throws {
        let samples: [AEDesc] = [
            .null,
            .boolean(true),
            .boolean(false),
            .int16(-12345),
            .uint16(54321),
            .int32(-1_234_567_890),
            .uint32(3_456_789_012),
            .int64(-9_000_000_000_000),
            .uint64(12_345_678_901_234_567),
            .float32(3.25),
            .float64(2.718281828459045),
            .text("Café Classic Mac OS 9"),
            .unicodeText("Hello Macintosh — 日本語"),
            .utf8Text("UTF-8 payload ✓"),
            .type("cwin"),
            .enumerated("yes "),
            .keyword("----"),
            .signature("MACS"),
            .psn(high: 0, low: 0x0000_2001),
            .alias(Data([0x00, 0x01, 0x02, 0x03, 0x04])),
            .aete(Data([0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])),
            .raw(type: "CUST", data: Data([0xDE, 0xAD, 0xBE, 0xEF, 0x42])),
        ]

        for sample in samples {
            let encoded = try AEDescCodec.encodeFlattened(sample)
            #expect(encoded.prefix(4) == Data("dle2".utf8))
            let decoded = try AEDescCodec.decodeFlattened(encoded)
            #expect(decoded == sample, "Round-trip failed for \(sample.descriptorType.quotedDescription)")
        }
    }

    @Test func topLevelAndNestedContainersHonorHeadersAndOddPadding() throws {
        // Odd-length items ('bool' = 1B, 'TEXT' = 3B, 'TEXT' = 5B) must be word-aligned inside containers.
        let nestedList = AEDesc.list([
            .boolean(true),
            .text("odd"),
            .int32(42),
            .record([
                AERecordField(keyword: "k1  ", value: .text("abcde")),
                AERecordField(keyword: "k2  ", value: .list([.int16(7), .text("x")])),
            ]),
        ])

        let encoded = try AEDescCodec.encodeFlattened(nestedList)
        // Top-level 'list' starts after 16-byte 'dle2' header with 8 zero bytes + BE32(24) + 'list'.
        #expect(encoded.count >= 40)
        #expect(encoded[16..<24] == Data(repeating: 0, count: 8))
        #expect(encoded[24..<28] == Data([0x00, 0x00, 0x00, 0x18]))
        #expect(encoded[28..<32] == Data("list".utf8))

        let decoded = try AEDescCodec.decodeFlattened(encoded)
        #expect(decoded == nestedList)

        // Top-level 'reco'
        let topRecord = AEDesc.record([
            AERecordField(keyword: "pnam", value: .text("Macintosh HD")),
            AERecordField(keyword: "istd", value: .boolean(true)),
        ])
        let encodedRec = try AEDescCodec.encodeFlattened(topRecord)
        #expect(encodedRec[28..<32] == Data("reco".utf8))
        #expect(try AEDescCodec.decodeFlattened(encodedRec) == topRecord)
    }

    @Test func objectSpecifierTopLevelAndNestedRoundTrip() throws {
        // Nested object specifier: property 'pnam' of window 1 of application
        let win1 = AEObjectSpecifier.element("cwin", index: 1, of: .null)
        let winName = AEObjectSpecifier.property("pnam", of: .objectSpecifier(win1))

        // Top-level 'obj ' omits the 16-byte top-level prefix (starts with count=4, reserved=0).
        let encoded = try AEDescCodec.encodeFlattened(.objectSpecifier(winName))
        #expect(encoded[8..<12] == Data("obj ".utf8))
        #expect(encoded[16..<20] == Data([0x00, 0x00, 0x00, 0x04]))
        #expect(encoded[20..<24] == Data([0x00, 0x00, 0x00, 0x00]))

        let decoded = try AEDescCodec.decodeFlattened(encoded)
        #expect(decoded == .objectSpecifier(winName))
    }

    @Test func appleEventFlattenedAndRawRoundTrip() throws {
        let obj = AEObjectSpecifier.property("vers", of: .null)
        let event = AppleEvent(
            eventClass: AEConstants.classCore,
            eventID: AEConstants.eventGetData,
            returnID: 0x1234,
            transactionID: 77,
            attributes: [
                AERecordField(keyword: AEConstants.keyAddressAttr, value: .signature("MACS")),
                AERecordField(keyword: AEConstants.keyReplyRequestedAttr, value: .int32(1)),
            ],
            parameters: [
                AERecordField(keyword: AEConstants.keyDirectObject, value: .objectSpecifier(obj)),
                AERecordField(keyword: "rtyp", value: .type(AEConstants.typeChar)),
            ]
        )

        // 1. Raw Classic 'aevt' payload
        let rawBytes = try AEDescCodec.encodeRawAppleEvent(event)
        // Verify exact verified header offsets: +0x20 eventClass, +0x24 eventID, +0x28 returnID, +0x80 'aevt', +0x84 0x00010001.
        #expect(rawBytes[0x20..<0x24] == Data("core".utf8))
        #expect(rawBytes[0x24..<0x28] == Data("getd".utf8))
        #expect(rawBytes[0x28..<0x2C] == Data([0x00, 0x00, 0x12, 0x34]))
        #expect(rawBytes[0x80..<0x84] == Data("aevt".utf8))
        #expect(rawBytes[0x84..<0x88] == Data([0x00, 0x01, 0x00, 0x01]))

        let decodedRaw = try AEDescCodec.decodeAppleEvent(rawBytes)
        #expect(decodedRaw.eventClass == AEConstants.classCore)
        #expect(decodedRaw.eventID == AEConstants.eventGetData)
        #expect(decodedRaw.returnID == 0x1234)
        #expect(decodedRaw.transactionID == 77)
        #expect(decodedRaw.targetAddress == .signature("MACS"))
        #expect(decodedRaw.directObject == .objectSpecifier(obj))
        #expect(decodedRaw.parameter(for: "rtyp") == .type(AEConstants.typeChar))

        // 2. Flattened 'dle2' envelope
        let flatBytes = try AEDescCodec.encodeFlattened(.appleEvent(event))
        let decodedFlat = try AEDescCodec.decodeAppleEvent(flatBytes)
        #expect(decodedFlat == decodedRaw)
    }

    @Test func replyEventWithErrorNumberAndStringRoundTrips() throws {
        let req = AppleEvent.restart(returnID: 99)
        let reply = AppleEvent.reply(
            to: req,
            errorNumber: -1708,
            errorString: "Finder refused restart while copy in progress"
        )
        let bytes = try AEDescCodec.encodeFlattened(.appleEvent(reply))
        let decoded = try AEDescCodec.decodeAppleEvent(bytes)

        #expect(decoded.isReply)
        #expect(decoded.returnID == 99)
        #expect(decoded.errorNumber == -1708)
        #expect(decoded.errorString == "Finder refused restart while copy in progress")
    }

    @Test func classicFinderSleepUsesAuthenticSystem761SnoozeID() {
        // Verified against System 7.6.1 Finder Scripting Extension 'aete' resource ID 0 (22,688 B).
        #expect(AEConstants.eventSleep == "snoz")
        let sleepEvent = AppleEvent.sleep(returnID: 7)
        #expect(sleepEvent.eventClass == AEConstants.classFinder)
        #expect(sleepEvent.eventID == "snoz")
        #expect(PPCRemoteAction.sleep.makeAppleEvent().eventID == "snoz")
    }

    @Test func classicPPCWireAppleEventEncodesHighLevelEventMsgAndWireBody() throws {
        let obj = AEObjectSpecifier.property("vers", of: .null)
        let event = AppleEvent(
            eventClass: AEConstants.classCore,
            eventID: AEConstants.eventGetData,
            returnID: 0x0456,
            transactionID: 99,
            attributes: [
                AERecordField(keyword: AEConstants.keyReplyRequestedAttr, value: .int32(1)),
            ],
            parameters: [
                AERecordField(keyword: AEConstants.keyDirectObject, value: .objectSpecifier(obj)),
                AERecordField(keyword: "odd ", value: .text("abc")), // odd-length param verifies word padding
            ]
        )

        let wire = try AEDescCodec.encodeClassicPPCAppleEvent(event)
        // Verify exact 36-byte HighLevelEventMsg header (scod -16463 @ 0x7090):
        // +0x00: headerLength = 36 (0x0024), +0x02: version = 1 (0x0001)
        // +0x08: what = 23 (0x0017), +0x0A: eventClass = 'core', +0x12: eventID = 'getd'
        // +0x18: userRefCon = 0x00000456, +0x20: msgLength = wire.count - 36
        #expect(wire.count > HighLevelEventMsg.wireSize + 12)
        #expect(wire[0] == 0x00 && wire[1] == 0x24)
        #expect(wire[2] == 0x00 && wire[3] == 0x01)
        #expect(wire[8] == 0x00 && wire[9] == 0x17)
        #expect(wire[10..<14] == Data("core".utf8))
        #expect(wire[18..<22] == Data("getd".utf8))
        #expect(wire[24..<28] == Data([0x00, 0x00, 0x04, 0x56]))

        // Verify Classic wire 'aevt' body immediately at offset 36 (NO 136-byte OS X header!):
        #expect(wire[36..<40] == Data("aevt".utf8))
        #expect(wire[40..<44] == Data([0x00, 0x01, 0x00, 0x01]))

        let (header, decoded) = try AEDescCodec.decodeClassicPPCAppleEvent(wire)
        #expect(header.eventClass == AEConstants.classCore)
        #expect(header.eventID == AEConstants.eventGetData)
        #expect(header.userRefCon == 0x0456)
        #expect(Int(header.messageLength) == wire.count - HighLevelEventMsg.wireSize)
        #expect(decoded.eventClass == AEConstants.classCore)
        #expect(decoded.eventID == AEConstants.eventGetData)
        #expect(decoded.returnID == 0x0456)
        #expect(decoded.transactionID == 99)
        #expect(decoded.directObject == .objectSpecifier(obj))
        #expect(decoded.parameter(for: "odd ") == .text("abc"))

        // Auto-detect decoder handles BOTH Classic HighLevelEventMsg + wire 'aevt' AND 'dle2'!
        #expect(try AEDescCodec.decodePPCAppleEventPayload(wire) == decoded)
        let flat = try AEDescCodec.encodeFlattened(.appleEvent(event))
        #expect(try AEDescCodec.decodePPCAppleEventPayload(flat).eventID == AEConstants.eventGetData)
    }

    @Test func classicPPCWireAppleEventAcceptsEmptyZeroByteBody() throws {
        // Verified in System 7.6.1 PACK 8 FUN_00004f3c & scod -16463 FUN_000058be:
        // msgLength == 0 is valid for parameterless events such as 'aevt'/'oapp'.
        let emptyHLE = HighLevelEventMsg(
            eventClass: AEConstants.classRequired,
            eventID: AEConstants.eventOpenApplication,
            userRefCon: 12,
            messageLength: 0
        ).encode()
        let (_, decoded) = try AEDescCodec.decodeClassicPPCAppleEvent(emptyHLE)
        #expect(decoded.eventClass == AEConstants.classRequired)
        #expect(decoded.eventID == AEConstants.eventOpenApplication)
        #expect(decoded.returnID == 12)
        #expect(decoded.parameters.isEmpty)
        #expect(try AEDescCodec.decodePPCAppleEventPayload(emptyHLE) == decoded)
    }

    @Test func classicPPCWireAppleEventInjectsReplyTimeoutAndPostingOptions() throws {
        // Verified in System 7.6.1/8.1 PACK 8 FUN_00004440 @ 0x4618..0x4686 and
        // Mac OS 9.2.2 PACK 8 AevtMgr FUN_000047fe @ 0x4a9a..0x4b30:
        // Classic AEProcessAppleEvent ONLY returns 'aevt'/'ansr' when 'timo' or 'repq'
        // is present in the Classic wire 'aevt' attribute section.
        let event = AppleEvent(
            eventClass: AEConstants.classRequired,
            eventID: AEConstants.eventOpenApplication,
            returnID: 0x0123
        )

        let reqWire = try AEDescCodec.encodeClassicPPCAppleEvent(
            event,
            expectReply: true,
            timeoutTicks: 3600,
            postingOptions: PPCConstants.postingReceiverIDIsTargetID
        )
        let (reqHdr, reqDecoded) = try AEDescCodec.decodeClassicPPCAppleEvent(reqWire)
        #expect(reqHdr.postingOptions == PPCConstants.postingReceiverIDIsTargetID)
        #expect(reqDecoded.attribute(for: AEConstants.keyInteractLevelAttr) == .enumerated(AEConstants.enumNeverInteract))
        #expect(reqDecoded.attribute(for: AEConstants.keyTimeoutAttr) == .int32(3600))

        // Reply packets omit 'timo'/'inte' and use postingReceiverIDIsSessionID (0x6000)
        let replyWire = try AEDescCodec.encodeClassicPPCAppleEvent(
            AppleEvent.reply(to: event),
            expectReply: false,
            postingOptions: PPCConstants.postingReceiverIDIsSessionID
        )
        let (repHdr, repDecoded) = try AEDescCodec.decodeClassicPPCAppleEvent(replyWire)
        #expect(repHdr.postingOptions == PPCConstants.postingReceiverIDIsSessionID)
        #expect(repDecoded.attribute(for: AEConstants.keyTimeoutAttr) == nil)
        #expect(repDecoded.attribute(for: AEConstants.keyReplyRequestedAttr) == nil)
    }

    @Test func ppcClientMatchPortResolvesExactPortToAvoidWildcardRejection() {
        let finder = PortInfoRec(
            authRequired: true,
            port: PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))
        )
        let simpleText = PortInfoRec(
            authRequired: false,
            port: PPCPortRec(name: "SimpleText", kind: .creatorAndType(creator: "ttxt", type: "ep01"))
        )
        let ports = [finder, simpleText]

        // Exact & case-insensitive match returns concrete creator/type instead of wildcard '='
        #expect(PPCClient.matchPort(named: "finder", from: ports) == finder.port)
        #expect(PPCClient.matchPort(named: "SimpleText", from: ports) == simpleText.port)
        // Finder fallback still yields MACS/ep01 even on empty port list
        #expect(
            PPCClient.matchPort(named: "Finder", from: [])
                == PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))
        )
        // Unknown port falls back cleanly to wildcard string '='
        #expect(
            PPCClient.matchPort(named: "NoSuchApp", from: ports)
                == PPCPortRec(name: "NoSuchApp", kind: .string("="))
        )
    }

    @Test func malformedInputsThrowCleanErrors() {
        #expect(throws: AEDescCodecError.self) {
            _ = try AEDescCodec.decodeFlattened(Data([0x01, 0x02]))
        }
        #expect(throws: AEDescCodecError.self) {
            _ = try AEDescCodec.decodeFlattened(Data("BAD!0000null0000".utf8))
        }
        #expect(throws: AEDescCodecError.self) {
            _ = try AEDescCodec.decodeAppleEvent(Data(repeating: 0, count: 140))
        }
    }
}
