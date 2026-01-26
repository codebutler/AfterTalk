import XCTest
@testable import ClassicShareCLI
@testable import AppleTalkCore

final class AppleTalkPacketTests: XCTestCase {
    func testNBPLookupPacketBuild() {
        let address = AppleTalkAddress(network: 0, node: 1, socket: 2)
        let packet = AppleTalkCore.NBPBuilder.lookupPacket(object: "Test", type: "AFPServer", zone: "*", id: 7, address: address)
        // First byte is (function << 4) | count, so lookup (0x02) << 4 | 1 = 0x21
        XCTAssertEqual(packet.first, (AppleTalkCore.NBPConstants.lookup << 4) | 0x01)
        XCTAssertGreaterThan(packet.count, 10)
    }

    func testNBPLookupReplyParse() {
        var data = Data()
        // First byte is (function << 4) | count
        // lookupReply (0x03) << 4 | 1 tuple = 0x31
        data.append((AppleTalkCore.NBPConstants.lookupReply << 4) | 0x01)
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

        let tuples = AppleTalkCore.NBPParser.parseLookupReply(data)
        XCTAssertEqual(tuples.count, 1)
        XCTAssertEqual(tuples.first?.object, "Test")
        XCTAssertEqual(tuples.first?.type, "AFPServer")
    }

    func testDDPShortHeaderBuild() {
        let payload = Data([0x01, 0x02, 0x03])
        let ddp = DDPBuilder.buildShortHeader(destinationSocket: 2, sourceSocket: 4, protocolType: 0x02, payload: payload)
        XCTAssertEqual(ddp.count, 5 + payload.count)
        XCTAssertEqual(ddp[2], 2)
        XCTAssertEqual(ddp[3], 4)
        XCTAssertEqual(ddp[4], 0x02)
    }

    func testEtherTalkFrameRoundTrip() {
        let src = MacAddress([0x00, 0x01, 0x02, 0x03, 0x04, 0x05])
        let dst = MacAddress([0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let frame = EtherTalkFraming.buildAppleTalkFrame(destination: dst, source: src, payload: payload)
        let parsed = EtherTalkFraming.parseEtherTalkPayload(frame)
        XCTAssertNotNil(parsed)
        XCTAssertTrue(parsed?.isAppleTalk ?? false)
        XCTAssertEqual(parsed?.payload.prefix(4), payload)
    }

    func testAARPProbeFormat() {
        let mac = MacAddress([0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        let proto = [UInt8(0), 0, 0, 0x01]
        let data = AARPBuilder.probe(sourceMac: mac, protocolAddress: proto)
        XCTAssertEqual(data.count, 28)
        XCTAssertEqual(data[6], 0x00)
        XCTAssertEqual(data[7], 0x03)
    }
}
