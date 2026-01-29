import Foundation
import Testing
@testable import AppleTalkCore

@Suite(.serialized) struct AppleTalkPacketTests {
    @Test func nbpLookupPacketBuild() {
        let address = AppleTalkAddress(network: 0, node: 1, socket: 2)
        let packet = NBPBuilder.lookupPacket(object: "Test", type: "AFPServer", zone: "*", id: 7, address: address)
        // First byte is (function << 4) | count, so lookup (0x02) << 4 | 1 = 0x21
        #expect(packet.first == (NBPConstants.lookup << 4) | 0x01)
        #expect(packet.count > 10)
    }

    @Test func nbpLookupReplyParse() {
        var data = Data()
        // First byte is (function << 4) | count
        // lookupReply (0x03) << 4 | 1 tuple = 0x31
        data.append((NBPConstants.lookupReply << 4) | 0x01)
        data.append(0x01)  // NBP ID
        // Tuple: network (2 bytes), node (1), socket (1), enumerator (1)
        data.append(contentsOf: [0x00, 0x10])  // network = 16
        data.append(0x22)  // node = 34
        data.append(0x04)  // socket = 4
        data.append(0x00)  // enumerator
        // Object name (Pascal string)
        data.append(4)
        data.append(contentsOf: Array("Test".utf8))
        // Type name (Pascal string)
        data.append(9)
        data.append(contentsOf: Array("AFPServer".utf8))
        // Zone name (Pascal string)
        data.append(1)
        data.append(UInt8(ascii: "*"))

        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.count == 1)
        #expect(tuples.first?.object == "Test")
        #expect(tuples.first?.type == "AFPServer")
    }

    @Test func ddpShortHeaderBuild() {
        let payload = Data([0x01, 0x02, 0x03])
        let src = AppleTalkAddress(network: 0, node: 0, socket: 4)
        let dst = AppleTalkAddress(network: 0, node: 0, socket: 2)
        let ddp = DDPHelper.buildShortHeader(destination: dst, source: src, protocolType: 0x02, payload: payload)
        #expect(ddp.count == 5 + payload.count)
        #expect(ddp[2] == 2)  // destination socket
        #expect(ddp[3] == 4)  // source socket
        #expect(ddp[4] == 0x02)  // protocol type
    }

    @Test func etherTalkFrameRoundTrip() {
        let src = MacAddress(bytes: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let dst = MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let frame = EtherTalkFramer.buildAppleTalkFrame(destination: dst, source: src, payload: payload)
        let parsed = EtherTalkFramer.parse(frame)
        #expect(parsed != nil)
        #expect(parsed?.isAppleTalk ?? false)
        #expect(parsed?.payload.prefix(4) == payload)
    }

    @Test func aarpProbeFormat() {
        let mac = MacAddress(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let proto = [UInt8(0), 0, 0, 0x01]
        let data = AARPHelper.buildProbe(sourceMac: mac, sourceProto: proto)
        #expect(data.count == 28)
        #expect(data[6] == 0x00)
        #expect(data[7] == 0x03)
    }

    // MARK: - Additional NBP Tests

    @Test func nbpLookupReplyEmptyData() {
        let data = Data()
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpLookupReplyTooShort() {
        // Only 1 byte (needs at least 2)
        let data = Data([0x31])
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpLookupReplyWrongFunction() {
        // Function 0x02 (lookup) instead of 0x03 (lookupReply)
        var data = Data()
        data.append((NBPConstants.lookup << 4) | 0x01)  // lookup, not lookupReply
        data.append(0x01)
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpLookupReplyMultipleTuples() {
        var data = Data()
        // Two tuples
        data.append((NBPConstants.lookupReply << 4) | 0x02)
        data.append(0x01)  // NBP ID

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

    @Test func nbpLookupReplyTruncatedTuple() {
        var data = Data()
        data.append((NBPConstants.lookupReply << 4) | 0x01)
        data.append(0x01)
        // Truncated - only network bytes, no node/socket
        data.append(contentsOf: [0x00, 0x10])
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    @Test func nbpLookupReplyTruncatedObjectName() {
        var data = Data()
        data.append((NBPConstants.lookupReply << 4) | 0x01)
        data.append(0x01)
        data.append(contentsOf: [0x00, 0x10, 0x22, 0x04, 0x00])  // Full address
        data.append(10)  // Object length = 10
        data.append(contentsOf: Array("Short".utf8))  // Only 5 bytes, but said 10
        let tuples = NBPParser.parseLookupReply(data)
        #expect(tuples.isEmpty)
    }

    // MARK: - Additional DDP Tests

    @Test func ddpShortHeaderMinimal() {
        let payload = Data()
        let src = AppleTalkAddress(network: 0, node: 0, socket: 0)
        let dst = AppleTalkAddress(network: 0, node: 0, socket: 0)
        let ddp = DDPHelper.buildShortHeader(destination: dst, source: src, protocolType: 0, payload: payload)
        #expect(ddp.count == 5)
    }

    @Test func ddpShortHeaderMaxSocket() {
        let payload = Data([0xFF])
        let src = AppleTalkAddress(network: 0, node: 0, socket: 255)
        let dst = AppleTalkAddress(network: 0, node: 0, socket: 255)
        let ddp = DDPHelper.buildShortHeader(destination: dst, source: src, protocolType: 255, payload: payload)
        #expect(ddp.count == 6)
        #expect(ddp[2] == 255)  // destination socket
        #expect(ddp[3] == 255)  // source socket
        #expect(ddp[4] == 255)  // protocol type
    }

    // MARK: - Additional EtherTalk Tests

    @Test func etherTalkFrameTooShort() {
        let shortFrame = Data([0x01, 0x02, 0x03])
        let parsed = EtherTalkFramer.parse(shortFrame)
        #expect(parsed == nil)
    }

    @Test func etherTalkFrameEmptyPayload() {
        let src = MacAddress(bytes: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let dst = MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        let payload = Data()
        let frame = EtherTalkFramer.buildAppleTalkFrame(destination: dst, source: src, payload: payload)
        #expect(frame.count >= 22)  // 6+6+2+8 = 22 min for 802.3/SNAP
    }

    // MARK: - NBP Tuple Tests

    @Test func nbpTupleCreation() {
        let tuple = NBPTuple(
            network: 1234,
            node: 56,
            socket: 78,
            object: "TestServer",
            type: "AFPServer",
            zone: "MyZone"
        )
        #expect(tuple.network == 1234)
        #expect(tuple.node == 56)
        #expect(tuple.socket == 78)
        #expect(tuple.object == "TestServer")
        #expect(tuple.type == "AFPServer")
        #expect(tuple.zone == "MyZone")
    }

    @Test func nbpTupleNetworkAddress() {
        let tuple = NBPTuple(
            network: 0xFF00,
            node: 0xE2,
            socket: 0xFE,
            object: "Mac7",
            type: "AFPServer",
            zone: "*"
        )
        // NBPTuple stores address components directly
        #expect(tuple.network == 0xFF00)
        #expect(tuple.node == 0xE2)
        #expect(tuple.socket == 0xFE)
    }
}
