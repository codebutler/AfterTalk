// AppleTalkStackTests.swift
// Tests for AppleTalkStack.swift
//
// Unit tests for AppleTalk stack components including:
// - MacAddress
// - AARPCache
// - EtherTalkConstants
// - DDPConstants
// - NBPConstants
// - NBPTuple
// - NBPBuilder
// - NBPParser
// - DDPDatagram
// - EtherTalkFramer
// - DDPHelper
// - Data.hexDump
// - AARPHelper

import Foundation
import Testing
import TestSupport
@testable import AppleTalkCore

@Suite(.serialized) struct AppleTalkStackTests {

    // MARK: - MacAddress Tests

    @Test func macAddressInit() {
        let mac = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        #expect(mac.bytes == [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
    }

    @Test func macAddressData() {
        let mac = MacAddress(bytes: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])
        let data = mac.data
        #expect(data.count == 6)
        #expect(Array(data) == [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])
    }

    @Test func macAddressEquality() {
        let mac1 = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let mac2 = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let mac3 = MacAddress(bytes: [0xFF, 0x11, 0x22, 0x33, 0x44, 0x55])
        #expect(mac1 == mac2)
        #expect(mac1 != mac3)
    }

    // MARK: - AARPCache Tests

    @Test func aarpCacheEmpty() {
        let cache = AARPCache()
        let address = AppleTalkAddress(network: 100, node: 50, socket: 25)
        #expect(cache.mac(for: address) == nil)
    }

    @Test func aarpCacheUpdateAndLookup() {
        let cache = AARPCache()
        let address = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let mac = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])

        cache.update(address, mac: mac)
        let retrieved = cache.mac(for: address)

        #expect(retrieved != nil)
        #expect(retrieved == mac)
    }

    @Test func aarpCacheOverwrite() {
        let cache = AARPCache()
        let address = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let mac1 = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let mac2 = MacAddress(bytes: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])

        cache.update(address, mac: mac1)
        cache.update(address, mac: mac2)

        #expect(cache.mac(for: address) == mac2)
    }

    @Test func aarpCacheMultipleEntries() {
        let cache = AARPCache()
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 200, node: 60, socket: 30)
        let mac1 = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let mac2 = MacAddress(bytes: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])

        cache.update(address1, mac: mac1)
        cache.update(address2, mac: mac2)

        #expect(cache.mac(for: address1) == mac1)
        #expect(cache.mac(for: address2) == mac2)
    }

    // MARK: - EtherTalkConstants Tests

    @Test func etherTalkConstantsValues() {
        #expect(EtherTalkConstants.dsap == 0xAA)
        #expect(EtherTalkConstants.ssap == 0xAA)
        #expect(EtherTalkConstants.control == 0x03)
        #expect(EtherTalkConstants.appleTalkOUI == [0x08, 0x00, 0x07])
        #expect(EtherTalkConstants.aarpOUI == [0x00, 0x00, 0x00])
        #expect(EtherTalkConstants.appleTalkPID == 0x809B)
        #expect(EtherTalkConstants.aarpPID == 0x80F3)
        #expect(EtherTalkConstants.broadcastMac.bytes == [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
    }

    // MARK: - DDPConstants Tests

    @Test func ddpConstantsValues() {
        #expect(DDPConstants.shortHeaderSize == 5)
        #expect(DDPConstants.longHeaderSize == 13)
        #expect(DDPConstants.lengthMask == 0x03FF)
        #expect(DDPConstants.protocolNBP == 0x02)
    }

    // MARK: - NBPConstants Tests

    @Test func nbpConstantsValues() {
        #expect(NBPConstants.lookup == 0x02)
        #expect(NBPConstants.lookupReply == 0x03)
        #expect(NBPConstants.nisSocket == 2)
    }

    // MARK: - NBPTuple Tests

    @Test func nbpTupleInit() {
        let tuple = NBPTuple(
            network: 0xFF00,
            node: 226,
            socket: 254,
            object: "TestServer",
            type: "AFPServer",
            zone: "*"
        )
        #expect(tuple.network == 0xFF00)
        #expect(tuple.node == 226)
        #expect(tuple.socket == 254)
        #expect(tuple.object == "TestServer")
        #expect(tuple.type == "AFPServer")
        #expect(tuple.zone == "*")
    }

    // MARK: - NBPBuilder Tests

    @Test func nbpBuilderLookupPacket() {
        let address = AppleTalkAddress(network: 0xFF00, node: 226, socket: 254)
        let packet = NBPBuilder.lookupPacket(
            object: "=",
            type: "AFPServer",
            zone: "*",
            id: 7,
            address: address
        )

        // First byte: (function << 4) | count = (2 << 4) | 1 = 0x21
        #expect(packet[0] == 0x21)
        // Second byte: id
        #expect(packet[1] == 7)
        // Network (big endian)
        #expect(packet[2] == 0xFF)
        #expect(packet[3] == 0x00)
        // Node
        #expect(packet[4] == 226)
        // Socket
        #expect(packet[5] == 254)
        // Enumerator
        #expect(packet[6] == 0)
        // Object string: length byte + "="
        #expect(packet[7] == 1)
        #expect(packet[8] == UInt8(ascii: "="))
        // Type string: length byte + "AFPServer"
        #expect(packet[9] == 9)
        // Zone string: length + "*"
        let zoneOffset = 9 + 1 + 9  // After type length + type chars
        #expect(packet[zoneOffset] == 1)
        #expect(packet[zoneOffset + 1] == UInt8(ascii: "*"))
    }

    @Test func nbpBuilderLookupPacketEmptyStrings() {
        let address = AppleTalkAddress(network: 0, node: 1, socket: 2)
        let packet = NBPBuilder.lookupPacket(
            object: "",
            type: "",
            zone: "",
            id: 1,
            address: address
        )

        #expect(packet[0] == 0x21)
        #expect(packet[7] == 0)  // Empty object
        #expect(packet[8] == 0)  // Empty type
        #expect(packet[9] == 0)  // Empty zone
    }

    // MARK: - NBPParser Tests

    @Test func nbpParserParseLookupReplyEmpty() {
        let data = Data()
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserParseLookupReplyTooShort() {
        let data = Data([0x31])  // Only 1 byte
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserParseLookupReplyWrongFunction() {
        var data = Data()
        data.append((NBPConstants.lookup << 4) | 0x01)  // lookup, not lookupReply
        data.append(0x01)
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserParseLookupReplySingleTuple() {
        var data = Data()
        // Function 3 (lookupReply) << 4 | count 1 = 0x31
        data.append(0x31)
        data.append(0x01)  // NBP ID

        // Tuple: network (2), node (1), socket (1), enumerator (1)
        data.append(contentsOf: [0x00, 0x10])  // network = 16
        data.append(0x22)  // node = 34
        data.append(0x04)  // socket = 4
        data.append(0x00)  // enumerator

        // Object name (Pascal string)
        data.append(4)
        data.append(contentsOf: Array("Test".utf8))
        // Type name
        data.append(9)
        data.append(contentsOf: Array("AFPServer".utf8))
        // Zone name
        data.append(1)
        data.append(UInt8(ascii: "*"))

        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.count == 1)
        #expect(tuples[0].network == 16)
        #expect(tuples[0].node == 34)
        #expect(tuples[0].socket == 4)
        #expect(tuples[0].object == "Test")
        #expect(tuples[0].type == "AFPServer")
        #expect(tuples[0].zone == "*")
    }

    @Test func nbpParserParseLookupReplyMultipleTuples() {
        var data = Data()
        // Function 3, count 2
        data.append(0x32)
        data.append(0x01)

        // First tuple
        data.append(contentsOf: [0x00, 0x10])  // network = 16
        data.append(0x22)  // node = 34
        data.append(0x04)  // socket = 4
        data.append(0x00)  // enumerator
        data.append(4)
        data.append(contentsOf: Array("Mac1".utf8))
        data.append(9)
        data.append(contentsOf: Array("AFPServer".utf8))
        data.append(1)
        data.append(UInt8(ascii: "*"))

        // Second tuple
        data.append(contentsOf: [0x00, 0x20])  // network = 32
        data.append(0x33)  // node = 51
        data.append(0x05)  // socket = 5
        data.append(0x01)  // enumerator
        data.append(4)
        data.append(contentsOf: Array("Mac2".utf8))
        data.append(9)
        data.append(contentsOf: Array("AFPServer".utf8))
        data.append(1)
        data.append(UInt8(ascii: "*"))

        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.count == 2)
        #expect(tuples[0].object == "Mac1")
        #expect(tuples[0].network == 16)
        #expect(tuples[1].object == "Mac2")
        #expect(tuples[1].network == 32)
    }

    @Test func nbpParserParseLookupReplyTruncatedTuple() {
        var data = Data()
        data.append(0x31)  // Function 3, count 1
        data.append(0x01)  // ID
        // Only network bytes, missing node/socket
        data.append(contentsOf: [0x00, 0x10])
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserParseLookupReplyTruncatedObjectName() {
        var data = Data()
        data.append(0x31)
        data.append(0x01)
        data.append(contentsOf: [0x00, 0x10, 0x22, 0x04, 0x00])  // Full address
        data.append(10)  // Object length = 10
        data.append(contentsOf: Array("Short".utf8))  // Only 5 bytes, but claimed 10
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserParseLookupReplyTruncatedTypeName() {
        var data = Data()
        data.append(0x31)
        data.append(0x01)
        data.append(contentsOf: [0x00, 0x10, 0x22, 0x04, 0x00])
        data.append(4)
        data.append(contentsOf: Array("Test".utf8))
        data.append(20)  // Type length = 20, but not enough data
        data.append(contentsOf: Array("Short".utf8))
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserParseLookupReplyTruncatedZoneName() {
        var data = Data()
        data.append(0x31)
        data.append(0x01)
        data.append(contentsOf: [0x00, 0x10, 0x22, 0x04, 0x00])
        data.append(4)
        data.append(contentsOf: Array("Test".utf8))
        data.append(9)
        data.append(contentsOf: Array("AFPServer".utf8))
        data.append(10)  // Zone length = 10, but not enough data
        data.append(contentsOf: Array("Zone".utf8))  // Only 4 bytes
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserParseLookupReplyMissingObjectLength() {
        var data = Data()
        data.append(0x31)
        data.append(0x01)
        data.append(contentsOf: [0x00, 0x10, 0x22, 0x04, 0x00])
        // No object length byte
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserParseLookupReplyMissingTypeLength() {
        var data = Data()
        data.append(0x31)
        data.append(0x01)
        data.append(contentsOf: [0x00, 0x10, 0x22, 0x04, 0x00])
        data.append(4)
        data.append(contentsOf: Array("Test".utf8))
        // No type length byte
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserParseLookupReplyMissingZoneLength() {
        var data = Data()
        data.append(0x31)
        data.append(0x01)
        data.append(contentsOf: [0x00, 0x10, 0x22, 0x04, 0x00])
        data.append(4)
        data.append(contentsOf: Array("Test".utf8))
        data.append(9)
        data.append(contentsOf: Array("AFPServer".utf8))
        // No zone length byte
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    // MARK: - EtherTalkFramer Tests

    @Test func etherTalkFramerBuildAppleTalkFrame() {
        let src = MacAddress(bytes: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let dst = MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])

        let frame = EtherTalkFramer.buildAppleTalkFrame(destination: dst, source: src, payload: payload)

        // Minimum frame size is 60 bytes
        #expect(frame.count >= 60)
        // Destination MAC
        #expect(Array(frame[0..<6]) == dst.bytes)
        // Source MAC
        #expect(Array(frame[6..<12]) == src.bytes)
        // SNAP header should be present
        #expect(frame[14] == EtherTalkConstants.dsap)
        #expect(frame[15] == EtherTalkConstants.ssap)
        #expect(frame[16] == EtherTalkConstants.control)
        // AppleTalk OUI
        #expect(Array(frame[17..<20]) == EtherTalkConstants.appleTalkOUI)
        // AppleTalk PID
        let pid = UInt16(frame[20]) << 8 | UInt16(frame[21])
        #expect(pid == EtherTalkConstants.appleTalkPID)
    }

    @Test func etherTalkFramerBuildAARPFrame() {
        let src = MacAddress(bytes: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let dst = MacAddress(bytes: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        let payload = Data([0x01, 0x02, 0x03, 0x04])

        let frame = EtherTalkFramer.buildAARPFrame(destination: dst, source: src, payload: payload)

        #expect(frame.count >= 60)
        // AARP OUI
        #expect(Array(frame[17..<20]) == EtherTalkConstants.aarpOUI)
        // AARP PID
        let pid = UInt16(frame[20]) << 8 | UInt16(frame[21])
        #expect(pid == EtherTalkConstants.aarpPID)
    }

    @Test func etherTalkFramerParseNil() {
        let shortFrame = Data([0x01, 0x02, 0x03])
        let parsed = EtherTalkFramer.parse(shortFrame)
        #expect(parsed == nil)
    }

    @Test func etherTalkFramerParseSNAPAppleTalk() {
        let src = MacAddress(bytes: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let dst = MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])

        let frame = EtherTalkFramer.buildAppleTalkFrame(destination: dst, source: src, payload: payload)
        let parsed = EtherTalkFramer.parse(frame)

        #expect(parsed != nil)
        #expect(parsed?.isAppleTalk == true)
        #expect(parsed?.payload.prefix(4) == payload)
    }

    @Test func etherTalkFramerParseSNAPAARP() {
        let src = MacAddress(bytes: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let dst = MacAddress(bytes: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        let payload = Data([0x01, 0x02, 0x03, 0x04])

        let frame = EtherTalkFramer.buildAARPFrame(destination: dst, source: src, payload: payload)
        let parsed = EtherTalkFramer.parse(frame)

        #expect(parsed != nil)
        #expect(parsed?.isAppleTalk == false)  // AARP, not AppleTalk
        #expect(parsed?.payload.prefix(4) == payload)
    }

    @Test func etherTalkFramerParseRawEthernetAppleTalk() {
        // Build a raw Ethernet II frame with AppleTalk EtherType
        var frame = Data()
        frame.append(contentsOf: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])  // Destination
        frame.append(contentsOf: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])  // Source
        frame.append(UInt8((EtherTalkConstants.appleTalkPID >> 8) & 0xFF))  // EtherType
        frame.append(UInt8(EtherTalkConstants.appleTalkPID & 0xFF))
        frame.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF])  // Payload

        let parsed = EtherTalkFramer.parse(frame)

        #expect(parsed != nil)
        #expect(parsed?.isAppleTalk == true)
        #expect(parsed?.payload == Data([0xDE, 0xAD, 0xBE, 0xEF]))
    }

    @Test func etherTalkFramerParseRawEthernetAARP() {
        // Build a raw Ethernet II frame with AARP EtherType
        var frame = Data()
        frame.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        frame.append(contentsOf: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        frame.append(UInt8((EtherTalkConstants.aarpPID >> 8) & 0xFF))
        frame.append(UInt8(EtherTalkConstants.aarpPID & 0xFF))
        frame.append(contentsOf: [0x01, 0x02, 0x03, 0x04])

        let parsed = EtherTalkFramer.parse(frame)

        #expect(parsed != nil)
        #expect(parsed?.isAppleTalk == false)
    }

    @Test func etherTalkFramerParseInvalidSNAP() {
        // Frame with wrong DSAP/SSAP/control must be rejected (no brute-force scanning)
        var frame = Data()
        frame.append(contentsOf: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])  // Destination
        frame.append(contentsOf: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])  // Source
        frame.append(contentsOf: [0x00, 0x0A])  // Length (8 SNAP + 2 payload)
        frame.append(contentsOf: [0xBB, 0xBB, 0x00])  // Wrong DSAP/SSAP/Control
        frame.append(contentsOf: [0x08, 0x00, 0x07])  // OUI
        frame.append(contentsOf: [0x80, 0x9B])  // PID
        frame.append(contentsOf: [0xDE, 0xAD])  // Payload

        let parsed = EtherTalkFramer.parse(frame)
        #expect(parsed == nil)
    }

    @Test func etherTalkFramerParseUnknownProtocol() {
        // SNAP frame with unknown OUI/PID
        var frame = Data()
        frame.append(contentsOf: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        frame.append(contentsOf: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        frame.append(contentsOf: [0x00, 0x0A])  // Length
        frame.append(contentsOf: [0xAA, 0xAA, 0x03])  // SNAP header
        frame.append(contentsOf: [0x00, 0x00, 0x00])  // Unknown OUI
        frame.append(contentsOf: [0x12, 0x34])  // Unknown PID
        frame.append(contentsOf: [0xDE, 0xAD])

        let parsed = EtherTalkFramer.parse(frame)
        #expect(parsed == nil)
    }

    @Test func etherTalkFramerParseVLANTaggedSNAP() {
        // Valid 802.1Q VLAN-tagged (0x8100) 802.3+SNAP AppleTalk frame
        var frame = Data()
        frame.append(contentsOf: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])  // Destination
        frame.append(contentsOf: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])  // Source
        frame.append(contentsOf: [0x81, 0x00, 0x00, 0x0A])  // 802.1Q VLAN 10
        frame.append(contentsOf: [0x00, 0x0C])  // 802.3 length = 8 SNAP + 4 payload
        frame.append(EtherTalkConstants.dsap)
        frame.append(EtherTalkConstants.ssap)
        frame.append(EtherTalkConstants.control)
        frame.append(contentsOf: EtherTalkConstants.appleTalkOUI)
        frame.append(UInt8((EtherTalkConstants.appleTalkPID >> 8) & 0xFF))
        frame.append(UInt8(EtherTalkConstants.appleTalkPID & 0xFF))
        frame.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF])

        let parsed = EtherTalkFramer.parse(frame)

        #expect(parsed != nil)
        #expect(parsed?.isAppleTalk == true)
        #expect(parsed?.payload == Data([0xDE, 0xAD, 0xBE, 0xEF]))
    }

    @Test func etherTalkFramerRejectsArbitraryPayloadOUI() {
        // Non-AppleTalk frame whose payload happens to contain OUI+PID bytes must NOT be misparsed
        var frame = Data()
        frame.append(contentsOf: [UInt8](repeating: 0, count: 14))
        frame.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        frame.append(contentsOf: EtherTalkConstants.appleTalkOUI)
        frame.append(UInt8((EtherTalkConstants.appleTalkPID >> 8) & 0xFF))
        frame.append(UInt8(EtherTalkConstants.appleTalkPID & 0xFF))
        frame.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF])

        #expect(EtherTalkFramer.parse(frame) == nil)
    }

    @Test func etherTalkFramerRejectsArbitraryPayloadAARPOUI() {
        // Non-AARP frame whose payload happens to contain AARP OUI+PID bytes must NOT be misparsed
        var frame = Data()
        frame.append(contentsOf: [UInt8](repeating: 0, count: 14))
        frame.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        frame.append(contentsOf: EtherTalkConstants.aarpOUI)
        frame.append(UInt8((EtherTalkConstants.aarpPID >> 8) & 0xFF))
        frame.append(UInt8(EtherTalkConstants.aarpPID & 0xFF))
        frame.append(contentsOf: [0x01, 0x02, 0x03, 0x04])

        #expect(EtherTalkFramer.parse(frame) == nil)
    }

    @Test func etherTalkFramerEmptyPayload() {
        let src = MacAddress(bytes: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let dst = MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        let payload = Data()

        let frame = EtherTalkFramer.buildAppleTalkFrame(destination: dst, source: src, payload: payload)

        #expect(frame.count == 60)  // Padded to minimum
    }

    @Test func etherTalkFramerLargePayload() {
        let src = MacAddress(bytes: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let dst = MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        let payload = Data([UInt8](repeating: 0xAB, count: 100))

        let frame = EtherTalkFramer.buildAppleTalkFrame(destination: dst, source: src, payload: payload)

        // 6 + 6 + 2 + 3 + 5 + 100 = 122
        #expect(frame.count == 122)
    }

    // MARK: - DDPHelper Tests

    @Test func ddpHelperBuildShortHeader() {
        let dest = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let src = AppleTalkAddress(network: 200, node: 60, socket: 30)
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])

        let ddp = DDPHelper.buildShortHeader(
            destination: dest,
            source: src,
            protocolType: 0x02,
            payload: payload
        )

        #expect(ddp.count == DDPConstants.shortHeaderSize + payload.count)

        // Length (short header uses socket-only addressing)
        let lengthWord = UInt16(ddp[0]) << 8 | UInt16(ddp[1])
        let length = lengthWord & DDPConstants.lengthMask
        #expect(length == UInt16(DDPConstants.shortHeaderSize + payload.count))

        // Sockets
        #expect(ddp[2] == 25)  // Destination socket
        #expect(ddp[3] == 30)  // Source socket

        // Protocol type
        #expect(ddp[4] == 0x02)

        // Payload
        #expect(ddp.suffix(4) == payload)
    }

    @Test func ddpHelperBuildLongHeader() {
        let dest = AppleTalkAddress(network: 0xFF00, node: 226, socket: 254)
        let src = AppleTalkAddress(network: 0xFF00, node: 1, socket: 4)
        let payload = Data([0x01, 0x02, 0x03])

        let ddp = DDPHelper.buildLongHeader(
            destination: dest,
            source: src,
            protocolType: 0x03,
            payload: payload
        )

        #expect(ddp.count == DDPConstants.longHeaderSize + payload.count)

        // Length word with hop count
        let lengthWord = UInt16(ddp[0]) << 8 | UInt16(ddp[1])
        let length = lengthWord & DDPConstants.lengthMask
        #expect(length == UInt16(DDPConstants.longHeaderSize + payload.count))

        // Checksum (should be 0)
        #expect(ddp[2] == 0x00)
        #expect(ddp[3] == 0x00)

        // Destination network
        #expect(UInt16(ddp[4]) << 8 | UInt16(ddp[5]) == 0xFF00)
        // Source network
        #expect(UInt16(ddp[6]) << 8 | UInt16(ddp[7]) == 0xFF00)

        // Nodes
        #expect(ddp[8] == 226)  // Destination node
        #expect(ddp[9] == 1)    // Source node

        // Sockets
        #expect(ddp[10] == 254)  // Destination socket
        #expect(ddp[11] == 4)    // Source socket

        // Protocol type
        #expect(ddp[12] == 0x03)

        // Payload
        #expect(ddp.suffix(3) == payload)
    }

    @Test func ddpHelperBuildLongHeaderWithHopCount() {
        let dest = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let src = AppleTalkAddress(network: 200, node: 60, socket: 30)
        let payload = Data([0xAB])

        let ddp = DDPHelper.buildLongHeader(
            destination: dest,
            source: src,
            protocolType: 0x02,
            payload: payload,
            hopCount: 5
        )

        // Hop count in upper 6 bits of first word
        let lengthWord = UInt16(ddp[0]) << 8 | UInt16(ddp[1])
        let hopCount = (lengthWord >> 10) & 0x3F
        #expect(hopCount == 5)
    }

    @Test func ddpHelperParseShortHeader() {
        var data = Data()
        let length: UInt16 = 9  // 5 header + 4 payload
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(25)  // Dest socket
        data.append(30)  // Src socket
        data.append(0x02)  // Protocol type
        data.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF])  // Payload

        let datagram = DDPHelper.parse(data, lapType: 1)  // LAP type 1 = short

        #expect(datagram != nil)
        #expect(datagram?.destination.socket == 25)
        #expect(datagram?.source.socket == 30)
        #expect(datagram?.destination.network == 0)
        #expect(datagram?.destination.node == 0)
        #expect(datagram?.protocolType == 0x02)
        #expect(datagram?.payload == Data([0xDE, 0xAD, 0xBE, 0xEF]))
    }

    @Test func ddpHelperParseLongHeader() {
        var data = Data()
        let length: UInt16 = 16  // 13 header + 3 payload
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(0x00)  // Checksum high
        data.append(0x00)  // Checksum low
        data.append(0xFF)  // Dest network high
        data.append(0x00)  // Dest network low
        data.append(0xFF)  // Src network high
        data.append(0x00)  // Src network low
        data.append(226)   // Dest node
        data.append(1)     // Src node
        data.append(254)   // Dest socket
        data.append(4)     // Src socket
        data.append(0x03)  // Protocol type
        data.append(contentsOf: [0x01, 0x02, 0x03])  // Payload

        let datagram = DDPHelper.parse(data, lapType: 2)  // LAP type 2 = long

        #expect(datagram != nil)
        #expect(datagram?.destination.network == 0xFF00)
        #expect(datagram?.destination.node == 226)
        #expect(datagram?.destination.socket == 254)
        #expect(datagram?.source.network == 0xFF00)
        #expect(datagram?.source.node == 1)
        #expect(datagram?.source.socket == 4)
        #expect(datagram?.protocolType == 0x03)
        #expect(datagram?.payload == Data([0x01, 0x02, 0x03]))
    }

    @Test func ddpHelperParseAutoDetect() {
        // Auto-detect based on length (no lapType provided)
        var data = Data()
        let length: UInt16 = 16  // Long header
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(0x00)  // Checksum
        data.append(0x00)
        data.append(0x00)  // Dest network
        data.append(0x10)
        data.append(0x00)  // Src network
        data.append(0x20)
        data.append(50)    // Dest node
        data.append(60)    // Src node
        data.append(25)    // Dest socket
        data.append(30)    // Src socket
        data.append(0x02)  // Protocol type
        data.append(contentsOf: [0xAB, 0xCD, 0xEF])

        let datagram = DDPHelper.parse(data)  // No lapType

        #expect(datagram != nil)
        #expect(datagram?.destination.network == 16)
        #expect(datagram?.source.network == 32)
    }

    @Test func ddpHelperParseShortAutoDetect() {
        // Short header auto-detect
        var data = Data()
        let length: UInt16 = 6  // Short header (5) + 1 payload
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(25)    // Dest socket
        data.append(30)    // Src socket
        data.append(0x02)  // Protocol type
        data.append(0xAB)  // Payload

        let datagram = DDPHelper.parse(data)

        #expect(datagram != nil)
        #expect(datagram?.destination.socket == 25)
        #expect(datagram?.source.socket == 30)
    }

    @Test func ddpHelperParseTooShort() {
        let data = Data([0x00, 0x04])  // Only 2 bytes
        let datagram = DDPHelper.parse(data)
        #expect(datagram == nil)
    }

    @Test func ddpHelperParseInvalidLength() {
        var data = Data()
        data.append(0x00)
        data.append(0x02)  // Length = 2, but short header needs 5
        data.append(25)
        data.append(30)
        data.append(0x02)

        let datagram = DDPHelper.parse(data)
        #expect(datagram == nil)
    }

    @Test func ddpHelperParseLengthExceedsData() {
        var data = Data()
        let length: UInt16 = 100  // Claims 100 bytes
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(25)
        data.append(30)
        data.append(0x02)

        let datagram = DDPHelper.parse(data)
        #expect(datagram == nil)
    }

    @Test func ddpHelperParseLongHeaderTooShort() {
        // LAP type 2 but not enough data for long header
        var data = Data()
        let length: UInt16 = 13
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(contentsOf: [0x00, 0x00, 0x00])  // Only 5 bytes total

        let datagram = DDPHelper.parse(data, lapType: 2)
        #expect(datagram == nil)
    }

    @Test func ddpHelperProtocolTypeName() {
        #expect(DDPHelper.protocolTypeName(1) == "RTMP")
        #expect(DDPHelper.protocolTypeName(2) == "NBP")
        #expect(DDPHelper.protocolTypeName(3) == "ATP")
        #expect(DDPHelper.protocolTypeName(4) == "AEP")
        #expect(DDPHelper.protocolTypeName(5) == "RTMP-Req")
        #expect(DDPHelper.protocolTypeName(6) == "ZIP")
        #expect(DDPHelper.protocolTypeName(7) == "ADSP")
        #expect(DDPHelper.protocolTypeName(0) == "?")
        #expect(DDPHelper.protocolTypeName(255) == "?")
    }

    @Test func ddpHelperAtpControlName() {
        // TReq (0x40)
        #expect(DDPHelper.atpControlName(0x40) == "TReq")
        // TResp (0x80)
        #expect(DDPHelper.atpControlName(0x80) == "TResp")
        // TRel (0xC0)
        #expect(DDPHelper.atpControlName(0xC0) == "TRel")
        // Unknown
        #expect(DDPHelper.atpControlName(0x00) == "?")

        // With flags
        #expect(DDPHelper.atpControlName(0x60) == "TReq+XO")  // TReq + XO
        #expect(DDPHelper.atpControlName(0x50) == "TReq+EOM")  // TReq + EOM
        #expect(DDPHelper.atpControlName(0x70) == "TReq+XO+EOM")  // TReq + XO + EOM
        #expect(DDPHelper.atpControlName(0x90) == "TResp+EOM")  // TResp + EOM
        #expect(DDPHelper.atpControlName(0xB0) == "TResp+XO+EOM")  // TResp + XO + EOM
    }

    @Test func ddpHelperAspFunctionName() {
        #expect(DDPHelper.aspFunctionName(1) == "CloseSess")
        #expect(DDPHelper.aspFunctionName(2) == "Command")
        #expect(DDPHelper.aspFunctionName(3) == "GetStatus")
        #expect(DDPHelper.aspFunctionName(4) == "OpenSess")
        #expect(DDPHelper.aspFunctionName(5) == "Tickle")
        #expect(DDPHelper.aspFunctionName(6) == "Write")
        #expect(DDPHelper.aspFunctionName(7) == "WriteCont")
        #expect(DDPHelper.aspFunctionName(8) == "Attention")
        #expect(DDPHelper.aspFunctionName(0) == "?")
        #expect(DDPHelper.aspFunctionName(255) == "?")
    }

    // MARK: - Data.hexDump Tests

    @Test func dataHexDumpEmpty() {
        let data = Data()
        #expect(data.hexDump == "")
    }

    @Test func dataHexDumpSingleByte() {
        let data = Data([0xAB])
        #expect(data.hexDump == "AB")
    }

    @Test func dataHexDumpMultipleBytes() {
        let data = Data([0xDE, 0xAD, 0xBE, 0xEF])
        #expect(data.hexDump == "DE AD BE EF")
    }

    @Test func dataHexDumpLowValues() {
        let data = Data([0x00, 0x01, 0x0F])
        #expect(data.hexDump == "00 01 0F")
    }

    // MARK: - AARPHelper Tests

    @Test func aarpHelperBuildProbe() {
        let mac = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let proto: [UInt8] = [0x00, 0xFF, 0x00, 0x01]

        let data = AARPHelper.buildProbe(sourceMac: mac, sourceProto: proto)

        #expect(data.count == 28)
        // Hardware type = 1 (Ethernet)
        #expect(data[0] == 0x00)
        #expect(data[1] == 0x01)
        // Protocol type = 0x809B (AppleTalk)
        #expect(data[2] == 0x80)
        #expect(data[3] == 0x9B)
        // Hardware addr length = 6
        #expect(data[4] == 0x06)
        // Protocol addr length = 4
        #expect(data[5] == 0x04)
        // Function = 3 (Probe)
        #expect(data[6] == 0x00)
        #expect(data[7] == 0x03)
        // Source MAC
        #expect(Array(data[8..<14]) == mac.bytes)
        // Source proto
        #expect(Array(data[14..<18]) == proto)
        // Target MAC (zeros for probe)
        #expect(Array(data[18..<24]) == [0, 0, 0, 0, 0, 0])
        // Target proto (same as source for probe)
        #expect(Array(data[24..<28]) == proto)
    }

    @Test func aarpHelperBuildRequest() {
        let mac = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let srcProto: [UInt8] = [0x00, 0xFF, 0x00, 0x01]
        let tgtProto: [UInt8] = [0x00, 0xFF, 0x00, 0x02]

        let data = AARPHelper.buildRequest(sourceMac: mac, sourceProto: srcProto, targetProto: tgtProto)

        #expect(data.count == 28)
        // Function = 1 (Request)
        #expect(data[6] == 0x00)
        #expect(data[7] == 0x01)
        // Source proto
        #expect(Array(data[14..<18]) == srcProto)
        // Target MAC (zeros for request)
        #expect(Array(data[18..<24]) == [0, 0, 0, 0, 0, 0])
        // Target proto
        #expect(Array(data[24..<28]) == tgtProto)
    }

    @Test func aarpHelperBuildResponse() {
        let srcMac = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let tgtMac = MacAddress(bytes: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])
        let srcProto: [UInt8] = [0x00, 0xFF, 0x00, 0x01]
        let tgtProto: [UInt8] = [0x00, 0xFF, 0x00, 0x02]

        let data = AARPHelper.buildResponse(sourceMac: srcMac, sourceProto: srcProto, targetMac: tgtMac, targetProto: tgtProto)

        #expect(data.count == 28)
        // Function = 2 (Response)
        #expect(data[6] == 0x00)
        #expect(data[7] == 0x02)
        // Source MAC
        #expect(Array(data[8..<14]) == srcMac.bytes)
        // Target MAC
        #expect(Array(data[18..<24]) == tgtMac.bytes)
    }

    @Test func aarpHelperParse() {
        var data = Data()
        data.append(0x00)  // Hardware type
        data.append(0x01)
        data.append(0x80)  // Protocol type
        data.append(0x9B)
        data.append(0x06)  // HW addr len
        data.append(0x04)  // Proto addr len
        data.append(0x00)  // Function
        data.append(0x02)
        data.append(contentsOf: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])  // Source MAC
        data.append(contentsOf: [0x00, 0xFF, 0x00, 0x01])  // Source proto
        data.append(contentsOf: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])  // Target MAC
        data.append(contentsOf: [0x00, 0xFF, 0x00, 0x02])  // Target proto

        let parsed = AARPHelper.parse(data)

        #expect(parsed != nil)
        #expect(parsed?.function == 2)
        #expect(parsed?.sourceMac.bytes == [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        #expect(parsed?.sourceProto == [0x00, 0xFF, 0x00, 0x01])
        #expect(parsed?.targetMac.bytes == [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])
        #expect(parsed?.targetProto == [0x00, 0xFF, 0x00, 0x02])
    }

    @Test func aarpHelperParseTooShort() {
        let data = Data([0x00, 0x01, 0x80, 0x9B])  // Only 4 bytes
        let parsed = AARPHelper.parse(data)
        #expect(parsed == nil)
    }

    @Test func aarpHelperParseExactly28Bytes() {
        var data = Data(count: 28)
        data[0] = 0x00; data[1] = 0x01  // hwType = Ethernet (1)
        data[2] = 0x80; data[3] = 0x9B  // protoType = AppleTalk (0x809B)
        data[4] = 0x06                  // hwLen = 6
        data[5] = 0x04                  // protoLen = 4
        data[6] = 0x00; data[7] = 0x01  // Function = 1 (Request)

        let parsed = AARPHelper.parse(data)
        #expect(parsed != nil)
        #expect(parsed?.function == 1)

        // Invalid hwType / protoType / function must be rejected
        var invalid = Data(count: 28)
        invalid[7] = 0x01
        #expect(AARPHelper.parse(invalid) == nil)
    }

    @Test func aarpHelperRoundTrip() {
        let srcMac = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let tgtMac = MacAddress(bytes: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])
        let srcProto: [UInt8] = [0x00, 0xFF, 0x00, 0x01]
        let tgtProto: [UInt8] = [0x00, 0xFF, 0x00, 0x02]

        let data = AARPHelper.buildResponse(sourceMac: srcMac, sourceProto: srcProto, targetMac: tgtMac, targetProto: tgtProto)
        let parsed = AARPHelper.parse(data)

        #expect(parsed != nil)
        #expect(parsed?.function == 2)
        #expect(parsed?.sourceMac == srcMac)
        #expect(parsed?.sourceProto == srcProto)
        #expect(parsed?.targetMac == tgtMac)
        #expect(parsed?.targetProto == tgtProto)
    }

    // MARK: - DDPDatagram Tests

    @Test func ddpDatagramProperties() {
        let src = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let dest = AppleTalkAddress(network: 200, node: 60, socket: 30)
        let payload = Data([0xDE, 0xAD])

        let datagram = DDPDatagram(source: src, destination: dest, protocolType: 0x03, payload: payload)

        #expect(datagram.source == src)
        #expect(datagram.destination == dest)
        #expect(datagram.protocolType == 0x03)
        #expect(datagram.payload == payload)
    }

    // MARK: - Edge Cases and Integration Tests

    @Test func nbpBuilderAndParserRoundTrip() {
        // Build an NBP lookup reply and parse it
        var data = Data()
        data.append(0x31)  // lookupReply, count=1
        data.append(0x07)  // ID

        data.append(contentsOf: [0xFF, 0x00])  // network = 0xFF00
        data.append(226)  // node
        data.append(254)  // socket
        data.append(0x00)  // enumerator

        data.append(4)
        data.append(contentsOf: Array("Mac7".utf8))
        data.append(9)
        data.append(contentsOf: Array("AFPServer".utf8))
        data.append(1)
        data.append(UInt8(ascii: "*"))

        let tuples = NBPParser.parseLookupReply(data)

        #expect(tuples.count == 1)
        #expect(tuples[0].network == 0xFF00)
        #expect(tuples[0].node == 226)
        #expect(tuples[0].socket == 254)
        #expect(tuples[0].object == "Mac7")
        #expect(tuples[0].type == "AFPServer")
        #expect(tuples[0].zone == "*")
    }

    @Test func ddpHelperShortAndLongHeaderRoundTrip() {
        let dest = AppleTalkAddress(network: 0xFF00, node: 226, socket: 254)
        let src = AppleTalkAddress(network: 0xFF00, node: 1, socket: 4)
        let payload = Data([0xAB, 0xCD, 0xEF])

        // Long header
        let longDDP = DDPHelper.buildLongHeader(destination: dest, source: src, protocolType: 0x03, payload: payload)
        let longParsed = DDPHelper.parse(longDDP, lapType: 2)

        #expect(longParsed != nil)
        #expect(longParsed?.destination == dest)
        #expect(longParsed?.source == src)
        #expect(longParsed?.protocolType == 0x03)
        #expect(longParsed?.payload == payload)
    }

    @Test func ddpHelperShortHeaderRoundTrip() {
        let dest = AppleTalkAddress(network: 0, node: 0, socket: 254)
        let src = AppleTalkAddress(network: 0, node: 0, socket: 4)
        let payload = Data([0x01, 0x02])

        let shortDDP = DDPHelper.buildShortHeader(destination: dest, source: src, protocolType: 0x02, payload: payload)
        let shortParsed = DDPHelper.parse(shortDDP, lapType: 1)

        #expect(shortParsed != nil)
        #expect(shortParsed?.destination.socket == 254)
        #expect(shortParsed?.source.socket == 4)
        #expect(shortParsed?.protocolType == 0x02)
        #expect(shortParsed?.payload == payload)
    }

    @Test func etherTalkFramerAppleTalkRoundTrip() {
        let src = MacAddress(bytes: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let dst = MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF, 0xCA, 0xFE])

        let frame = EtherTalkFramer.buildAppleTalkFrame(destination: dst, source: src, payload: payload)
        let parsed = EtherTalkFramer.parse(frame)

        #expect(parsed != nil)
        #expect(parsed?.isAppleTalk == true)
        #expect(parsed?.payload.prefix(payload.count) == payload)
    }

    @Test func etherTalkFramerAARPRoundTrip() {
        let src = MacAddress(bytes: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let dst = MacAddress(bytes: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        let payload = AARPHelper.buildProbe(sourceMac: src, sourceProto: [0x00, 0xFF, 0x00, 0x01])

        let frame = EtherTalkFramer.buildAARPFrame(destination: dst, source: src, payload: payload)
        let parsed = EtherTalkFramer.parse(frame)

        #expect(parsed != nil)
        #expect(parsed?.isAppleTalk == false)

        // Parse the AARP payload
        let aarp = AARPHelper.parse(parsed!.payload)
        #expect(aarp != nil)
        #expect(aarp?.function == 3)  // Probe
    }

    // MARK: - Additional Edge Case Tests for Full Coverage

    @Test func etherTalkFramerParseFrameTooShortForEthernet() {
        // Frame with < 14 bytes (minimum Ethernet header)
        let frame = Data([UInt8](repeating: 0, count: 13))
        let parsed = EtherTalkFramer.parse(frame)
        #expect(parsed == nil)
    }

    @Test func etherTalkFramerParseBetween14And22Bytes() {
        // Frame with 14-21 bytes - enough for Ethernet header but not SNAP
        // With unknown EtherType (not AppleTalk/AARP)
        var frame = Data()
        frame.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])  // Dest
        frame.append(contentsOf: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])  // Src
        frame.append(contentsOf: [0x08, 0x00])  // IP EtherType
        frame.append(0xAB)  // Some payload

        let parsed = EtherTalkFramer.parse(frame)
        #expect(parsed == nil)
    }

    @Test func etherTalkFramerFindSNAPWithPayloadStartBeyondCount() {
        // This tests the `guard payloadStart <= frame.count else { continue }` path
        // We need a frame where SNAP header is found but payloadStart exceeds frame.count
        // This is actually impossible since payloadStart = index + 8 and we iterate
        // up to (frame.count - 8), so payloadStart <= frame.count always.
        // But let's test the boundary case
        var frame = Data()
        frame.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])  // Dest
        frame.append(contentsOf: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])  // Src
        frame.append(contentsOf: [0x00, 0x08])  // Length
        // SNAP header at exactly the boundary
        frame.append(EtherTalkConstants.dsap)
        frame.append(EtherTalkConstants.ssap)
        frame.append(EtherTalkConstants.control)
        frame.append(contentsOf: [0x99, 0x99, 0x99])  // Unknown OUI
        frame.append(contentsOf: [0x99, 0x99])  // Unknown PID
        // No more data after SNAP

        let parsed = EtherTalkFramer.parse(frame)
        #expect(parsed == nil)
    }

    @Test func etherTalkFramerFindSequenceEmptyData() {
        // Empty data should return nil
        let frame = Data()
        let parsed = EtherTalkFramer.parse(frame)
        #expect(parsed == nil)
    }

    @Test func etherTalkFramerFindSequenceDataTooShort() {
        // Data shorter than the sequence we're looking for
        let frame = Data([0x08, 0x00])
        let parsed = EtherTalkFramer.parse(frame)
        #expect(parsed == nil)
    }

    @Test func etherTalkFramerFindSequenceNotFound() {
        // Valid Ethernet frame size but with no AppleTalk/AARP markers
        var frame = Data()
        frame.append(contentsOf: [UInt8](repeating: 0x99, count: 30))

        let parsed = EtherTalkFramer.parse(frame)
        #expect(parsed == nil)
    }

    @Test func etherTalkFramerFindSequenceAppleTalkAtEndOfFrame() {
        // Test the findSequence fallback path where AppleTalk OUI+PID is at very end
        // Non-SNAP frame containing OUI+PID bytes at end must be rejected
        var frame = Data()
        frame.append(contentsOf: [UInt8](repeating: 0, count: 20))
        frame.append(contentsOf: EtherTalkConstants.appleTalkOUI)
        frame.append(UInt8((EtherTalkConstants.appleTalkPID >> 8) & 0xFF))
        frame.append(UInt8(EtherTalkConstants.appleTalkPID & 0xFF))

        #expect(EtherTalkFramer.parse(frame) == nil)
    }

    @Test func etherTalkFramerFindSequenceAARPAtEndOfFrame() {
        // Non-SNAP frame containing AARP OUI+PID bytes at end must be rejected
        var frame = Data()
        frame.append(contentsOf: [UInt8](repeating: 0, count: 20))
        frame.append(contentsOf: EtherTalkConstants.aarpOUI)
        frame.append(UInt8((EtherTalkConstants.aarpPID >> 8) & 0xFF))
        frame.append(UInt8(EtherTalkConstants.aarpPID & 0xFF))

        #expect(EtherTalkFramer.parse(frame) == nil)
    }

    @Test func ddpHelperParseWithLapType1ExplicitShort() {
        // Explicitly requesting short header parsing with LAP type 1
        var data = Data()
        // Put a long header length to verify LAP type overrides
        let length: UInt16 = 16
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(25)    // Dest socket
        data.append(30)    // Src socket
        data.append(0x02)  // Protocol type
        data.append(contentsOf: [UInt8](repeating: 0xAB, count: 11))  // Payload to make length=16

        // With LAP type 1, should parse as short header
        let datagram = DDPHelper.parse(data, lapType: 1)

        #expect(datagram != nil)
        #expect(datagram?.destination.socket == 25)
        #expect(datagram?.source.socket == 30)
        #expect(datagram?.destination.network == 0)
        #expect(datagram?.destination.node == 0)
    }

    @Test func ddpHelperParseAutoDetectFallsToShort() {
        // Length indicates short header, auto-detect should use short
        var data = Data()
        let length: UInt16 = 8  // Short header (5) + 3 payload < 13 (long header)
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(25)    // Dest socket
        data.append(30)    // Src socket
        data.append(0x02)  // Protocol type
        data.append(contentsOf: [0xAB, 0xCD, 0xEF])

        let datagram = DDPHelper.parse(data)

        #expect(datagram != nil)
        #expect(datagram?.destination.socket == 25)
    }

    @Test func nbpParserCountZero() {
        // Function = lookupReply but count = 0
        var data = Data()
        data.append(0x30)  // Function 3, count 0
        data.append(0x01)  // ID

        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func ddpHelperProtocolTypeNameAll() {
        // Test all known protocol types
        #expect(DDPHelper.protocolTypeName(1) == "RTMP")
        #expect(DDPHelper.protocolTypeName(2) == "NBP")
        #expect(DDPHelper.protocolTypeName(3) == "ATP")
        #expect(DDPHelper.protocolTypeName(4) == "AEP")
        #expect(DDPHelper.protocolTypeName(5) == "RTMP-Req")
        #expect(DDPHelper.protocolTypeName(6) == "ZIP")
        #expect(DDPHelper.protocolTypeName(7) == "ADSP")
        // Unknown values
        #expect(DDPHelper.protocolTypeName(8) == "?")
        #expect(DDPHelper.protocolTypeName(100) == "?")
    }

    @Test func ddpHelperAtpControlNameAllCombinations() {
        // Test all control bit combinations
        // Base control types (bits 6-7)
        #expect(DDPHelper.atpControlName(0x00) == "?")  // Unknown
        #expect(DDPHelper.atpControlName(0x40) == "TReq")
        #expect(DDPHelper.atpControlName(0x80) == "TResp")
        #expect(DDPHelper.atpControlName(0xC0) == "TRel")

        // With XO flag (bit 5)
        #expect(DDPHelper.atpControlName(0x20) == "?+XO")  // Unknown + XO
        #expect(DDPHelper.atpControlName(0x60) == "TReq+XO")
        #expect(DDPHelper.atpControlName(0xA0) == "TResp+XO")
        #expect(DDPHelper.atpControlName(0xE0) == "TRel+XO")

        // With EOM flag (bit 4)
        #expect(DDPHelper.atpControlName(0x10) == "?+EOM")  // Unknown + EOM
        #expect(DDPHelper.atpControlName(0x50) == "TReq+EOM")
        #expect(DDPHelper.atpControlName(0x90) == "TResp+EOM")
        #expect(DDPHelper.atpControlName(0xD0) == "TRel+EOM")

        // With both XO and EOM
        #expect(DDPHelper.atpControlName(0x30) == "?+XO+EOM")
        #expect(DDPHelper.atpControlName(0x70) == "TReq+XO+EOM")
        #expect(DDPHelper.atpControlName(0xB0) == "TResp+XO+EOM")
        #expect(DDPHelper.atpControlName(0xF0) == "TRel+XO+EOM")
    }

    @Test func ddpHelperAspFunctionNameAll() {
        // Test all ASP function codes
        #expect(DDPHelper.aspFunctionName(1) == "CloseSess")
        #expect(DDPHelper.aspFunctionName(2) == "Command")
        #expect(DDPHelper.aspFunctionName(3) == "GetStatus")
        #expect(DDPHelper.aspFunctionName(4) == "OpenSess")
        #expect(DDPHelper.aspFunctionName(5) == "Tickle")
        #expect(DDPHelper.aspFunctionName(6) == "Write")
        #expect(DDPHelper.aspFunctionName(7) == "WriteCont")
        #expect(DDPHelper.aspFunctionName(8) == "Attention")
        // Unknown values
        #expect(DDPHelper.aspFunctionName(9) == "?")
        #expect(DDPHelper.aspFunctionName(100) == "?")
    }

    @Test func aarpHelperBuildPacketCustomFunction() {
        let mac = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let proto: [UInt8] = [0x00, 0xFF, 0x00, 0x01]

        // Test with function value that uses high byte
        let data = AARPHelper.buildPacket(
            function: 0x0102,
            sourceMac: mac,
            sourceProto: proto,
            targetMac: mac,
            targetProto: proto
        )

        #expect(data[6] == 0x01)
        #expect(data[7] == 0x02)
    }

    @Test func etherTalkFramerSNAPWithUnknownOUIButValidPID() {
        // SNAP header with correct AppleTalk PID but wrong OUI
        var frame = Data()
        frame.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        frame.append(contentsOf: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        frame.append(contentsOf: [0x00, 0x08])
        frame.append(EtherTalkConstants.dsap)
        frame.append(EtherTalkConstants.ssap)
        frame.append(EtherTalkConstants.control)
        frame.append(contentsOf: [0x99, 0x99, 0x99])  // Wrong OUI
        frame.append(UInt8((EtherTalkConstants.appleTalkPID >> 8) & 0xFF))
        frame.append(UInt8(EtherTalkConstants.appleTalkPID & 0xFF))
        frame.append(contentsOf: [0xDE, 0xAD])

        let parsed = EtherTalkFramer.parse(frame)
        // Should fail because OUI doesn't match even though PID does
        #expect(parsed == nil)
    }

    @Test func etherTalkFramerSNAPWithValidOUIButWrongPID() {
        // SNAP header with correct AppleTalk OUI but wrong PID
        var frame = Data()
        frame.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        frame.append(contentsOf: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        frame.append(contentsOf: [0x00, 0x08])
        frame.append(EtherTalkConstants.dsap)
        frame.append(EtherTalkConstants.ssap)
        frame.append(EtherTalkConstants.control)
        frame.append(contentsOf: EtherTalkConstants.appleTalkOUI)
        frame.append(contentsOf: [0x99, 0x99])  // Wrong PID
        frame.append(contentsOf: [0xDE, 0xAD])

        let parsed = EtherTalkFramer.parse(frame)
        // Should fail because PID doesn't match
        #expect(parsed == nil)
    }

    // MARK: - NBPParser Edge Cases for Line Coverage

    @Test func nbpParserNoDataAfterAddress() {
        // Tests line 123: guard offset < data.count else { break }
        // Data ends exactly after address (network+node+socket+enumerator) with no object length
        var data = Data()
        data.append(0x31)  // Function 3, count 1
        data.append(0x01)  // ID
        // Address: network (2) + node (1) + socket (1) + enumerator (1) = 5 bytes
        data.append(contentsOf: [0x00, 0x10])  // network
        data.append(0x22)  // node
        data.append(0x04)  // socket
        data.append(0x00)  // enumerator
        // No object length byte - data ends here

        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserNoDataAfterObjectName() {
        // Tests line 130: guard offset < data.count else { break }
        // Data ends exactly after object name with no type length byte
        var data = Data()
        data.append(0x31)
        data.append(0x01)
        data.append(contentsOf: [0x00, 0x10, 0x22, 0x04, 0x00])  // Address
        data.append(2)  // Object length = 2
        data.append(contentsOf: Array("AB".utf8))  // Object name
        // No type length byte - data ends here

        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserNoDataAfterTypeName() {
        // Tests line 137: guard offset < data.count else { break }
        // Data ends exactly after type name with no zone length byte
        var data = Data()
        data.append(0x31)
        data.append(0x01)
        data.append(contentsOf: [0x00, 0x10, 0x22, 0x04, 0x00])  // Address
        data.append(2)
        data.append(contentsOf: Array("AB".utf8))  // Object
        data.append(2)
        data.append(contentsOf: Array("CD".utf8))  // Type
        // No zone length byte - data ends here

        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpParserPartialTupleInSecond() {
        // First tuple is complete, second tuple is truncated
        // This tests the break behavior in the middle of parsing
        var data = Data()
        data.append(0x32)  // Function 3, count 2
        data.append(0x01)  // ID

        // First complete tuple
        data.append(contentsOf: [0x00, 0x10, 0x22, 0x04, 0x00])
        data.append(4)
        data.append(contentsOf: Array("Mac1".utf8))
        data.append(9)
        data.append(contentsOf: Array("AFPServer".utf8))
        data.append(1)
        data.append(UInt8(ascii: "*"))

        // Second tuple - only partial address
        data.append(contentsOf: [0x00, 0x20])  // Only network bytes

        let tuples = NBPParser.parseLookupReply(data)
        // Should return only the first complete tuple
        #expect(tuples.count == 1)
        #expect(tuples[0].object == "Mac1")
    }

    // MARK: - DDPHelper Edge Cases

    @Test func ddpHelperParseEmptyData() {
        let data = Data()
        let datagram = DDPHelper.parse(data)
        #expect(datagram == nil)
    }

    @Test func ddpHelperParseLengthGreaterThanData() {
        // Length field claims more data than actually present
        var data = Data()
        let length: UInt16 = 50  // Claims 50 bytes
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(contentsOf: [UInt8](repeating: 0, count: 10))  // Only 12 bytes total

        let datagram = DDPHelper.parse(data)
        #expect(datagram == nil)
    }

    @Test func ddpHelperParseLengthLessThanShortHeader() {
        // Length field < 5 (short header size)
        var data = Data()
        let length: UInt16 = 3
        data.append(UInt8((length >> 8) & 0xFF))
        data.append(UInt8(length & 0xFF))
        data.append(contentsOf: [0, 0, 0])

        let datagram = DDPHelper.parse(data)
        #expect(datagram == nil)
    }

    @Test func ddpHelperBuildLongHeaderMaxHopCount() {
        // Test hop count with maximum value (6 bits = 63)
        let dest = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let src = AppleTalkAddress(network: 200, node: 60, socket: 30)
        let payload = Data()

        let ddp = DDPHelper.buildLongHeader(
            destination: dest,
            source: src,
            protocolType: 0x02,
            payload: payload,
            hopCount: 15
        )

        // Inside AppleTalk Ch. 4: hop count is 4 bits (0..15) and top 2 bits must be 0
        let lengthWord = UInt16(ddp[0]) << 8 | UInt16(ddp[1])
        #expect((lengthWord & 0xC000) == 0)
        let hopCount = (lengthWord >> 10) & 0x0F
        #expect(hopCount == 15)
    }

    @Test func ddpHelperBuildLongHeaderHopCountMasked() {
        // Test that hop count is masked to 4 bits (0x0F) and top 2 bits remain zero
        let dest = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let src = AppleTalkAddress(network: 200, node: 60, socket: 30)
        let payload = Data()

        // Pass 0xFF (255), should be masked to 0x0F (15)
        let ddp = DDPHelper.buildLongHeader(
            destination: dest,
            source: src,
            protocolType: 0x02,
            payload: payload,
            hopCount: 0xFF
        )

        let lengthWord = UInt16(ddp[0]) << 8 | UInt16(ddp[1])
        #expect((lengthWord & 0xC000) == 0)
        let hopCount = (lengthWord >> 10) & 0x0F
        #expect(hopCount == 15)  // 0xFF & 0x0F = 15
    }

    @Test func ddpHelperBuildShortHeaderEmptyPayload() {
        let dest = AppleTalkAddress(network: 0, node: 0, socket: 25)
        let src = AppleTalkAddress(network: 0, node: 0, socket: 30)
        let payload = Data()

        let ddp = DDPHelper.buildShortHeader(
            destination: dest,
            source: src,
            protocolType: 0x02,
            payload: payload
        )

        #expect(ddp.count == DDPConstants.shortHeaderSize)

        // Verify length word
        let lengthWord = UInt16(ddp[0]) << 8 | UInt16(ddp[1])
        let length = lengthWord & DDPConstants.lengthMask
        #expect(length == 5)
    }

    @Test func ddpHelperBuildLongHeaderEmptyPayload() {
        let dest = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let src = AppleTalkAddress(network: 200, node: 60, socket: 30)
        let payload = Data()

        let ddp = DDPHelper.buildLongHeader(
            destination: dest,
            source: src,
            protocolType: 0x02,
            payload: payload
        )

        #expect(ddp.count == DDPConstants.longHeaderSize)
    }

    // MARK: - MacAddress Edge Cases

    @Test func macAddressEmptyBytes() {
        let mac = MacAddress(bytes: [])
        #expect(mac.bytes.isEmpty)
        #expect(mac.data.isEmpty)
    }

    @Test func macAddressSingleByte() {
        let mac = MacAddress(bytes: [0xFF])
        #expect(mac.bytes.count == 1)
        #expect(mac.data.count == 1)
    }

    // MARK: - AARPCache Edge Cases

    @Test func aarpCacheLookupAfterOverwrite() {
        let cache = AARPCache()
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 100, node: 50, socket: 26)  // Same node, different socket
        let mac1 = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let mac2 = MacAddress(bytes: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])

        cache.update(address1, mac: mac1)
        cache.update(address2, mac: mac2)

        // Both should exist independently
        #expect(cache.mac(for: address1) == mac1)
        #expect(cache.mac(for: address2) == mac2)
    }

    // MARK: - Additional test for findSequence not found case

    @Test func etherTalkFramerParseNoMatchingSequence() {
        // Frame with valid Ethernet header structure but neither AppleTalk nor AARP markers
        // and no SNAP header - tests the findSequence "not found" return path
        var frame = Data()
        // Ethernet header with unknown type
        frame.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])  // Dest
        frame.append(contentsOf: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])  // Src
        frame.append(contentsOf: [0x00, 0x20])  // Length (not EtherType for AppleTalk/AARP)
        // Junk data that doesn't contain AppleTalk OUI+PID or AARP OUI+PID
        frame.append(contentsOf: [UInt8](repeating: 0x55, count: 30))

        let parsed = EtherTalkFramer.parse(frame)
        #expect(parsed == nil)
    }
}

@Suite("NBP lookups passed on by a router")
struct ForwardedLookupTests {
    /// A `FwdReq` as a router sends it to the only node behind it.
    private func forwarded(_ lookup: Data) -> Data {
        var packet = Data(lookup)
        packet[0] = NBPConstants.fwdReq << 4 | packet[0] & 0x0F
        return packet
    }

    @Test("A FwdReq is answered like a LkUp, a BrRq is not")
    func answerableFunctions() throws {
        let lookup = NBPBuilder.lookupPacket(
            object: "=", type: "AFPServer", zone: "Lab", id: 9, address: .init(network: 5, node: 6, socket: 200)
        )
        #expect(try #require(NBPParser.parseAnswerableLookup(lookup)).isForwarded == false)
        let request = try #require(NBPParser.parseAnswerableLookup(forwarded(lookup)))
        #expect(request.isForwarded && request.id == 9 && request.tuple.type == "AFPServer")
        var broadcast = Data(lookup)
        broadcast[0] = NBPConstants.brRq << 4 | 1
        #expect(NBPParser.parseAnswerableLookup(broadcast) == nil)
    }

    @Test("The reply goes to the originator, or to the sender if the tuple has no usable address")
    func replyAddress() {
        func reply(node: UInt8, socket: UInt8, sender: UInt8 = 9) -> AppleTalkAddress? {
            NBPParser.replyAddress(
                for: NBPTuple(network: 5, node: node, socket: socket, object: "=", type: "=", zone: "*"),
                in: AppleTalkDatagram(
                    sourceNet: 7, sourceNode: sender, sourceSocket: 2, destinationNet: 0, destinationNode: 1,
                    destinationSocket: 2, protocolType: 2, payload: Data()
                )
            )
        }
        #expect(reply(node: 6, socket: 200) == AppleTalkAddress(network: 5, node: 6, socket: 200))
        #expect(reply(node: 0, socket: 200) == AppleTalkAddress(network: 7, node: 9, socket: 2))
        #expect(reply(node: 6, socket: 0xFF) == AppleTalkAddress(network: 7, node: 9, socket: 2))
        #expect(reply(node: 0, socket: 0, sender: 0xFF) == nil)
    }

    @Test("A node answers a forwarded lookup for a name in its own zone, whatever the zone is called")
    func nodeAnswers() async throws {
        let wire = VirtualEthernet()
        let server = wire.node(1), client = wire.node(2)
        defer { server.close(); client.close() }
        let address = try await server.start()
        _ = try await client.start()
        let socket = try await server.openSocket()
        try server.register(object: "Files", type: "AFPServer", zone: "*", socket: socket)
        #expect(server.localMatches(object: "Files", type: "AFPServer", zone: "Lab").isEmpty)
        #expect(server.localMatches(object: "Files", type: "AFPServer", zone: "Lab", isForwarded: true).first?.node == address.node)
    }
}

@Suite("LToUDP groups")
struct LToUDPGroupTests {
    @Test("Only multicast addresses are groups", arguments: [
        ("239.192.76.84", true), ("224.0.0.1", true), ("10.0.0.1", false), ("240.0.0.1", false), ("nonsense", false), ("", false),
    ])
    func multicastGroup(group: String, valid: Bool) {
        #expect(LToUDPConstants.isMulticastGroup(group) == valid)
    }
}
