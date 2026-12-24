// AppleTalkRoutingTests.swift
// Tests for RTMP (Ch. 5), ZIP (Ch. 8), NBP BrRq (Ch. 7), and AppleTalkZoneDiscovery.

import Testing
import Foundation
@testable import AppleTalkCore

private actor MockRouterDatagramIO: AppleTalkDatagramIO {
    var sentDatagrams: [(dest: AppleTalkAddress, srcSocket: UInt8, proto: UInt8, payload: Data)] = []
    private var incoming: [AppleTalkDatagram] = []
    private let responder: (@Sendable (AppleTalkAddress, UInt8, UInt8, Data) -> [AppleTalkDatagram])?

    init(responder: (@Sendable (AppleTalkAddress, UInt8, UInt8, Data) -> [AppleTalkDatagram])? = nil) {
        self.responder = responder
    }

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        sentDatagrams.append((destination, sourceSocket, protocolType, payload))
        if let replies = responder?(destination, sourceSocket, protocolType, payload) {
            incoming.append(contentsOf: replies)
        }
    }

    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
        for p in payloads {
            try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: p)
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        guard !incoming.isEmpty else { return nil }
        return incoming.removeFirst()
    }
}

@Suite("AppleTalk RTMP, ZIP, and NBP BrRq Tests")
struct AppleTalkRoutingTests {

    // MARK: - RTMP (Ch. 5)

    @Test("RTMP Request packet is 1 byte (0x01)")
    func testRTMPRequestPacket() {
        let req = RTMPBuilder.requestPacket()
        #expect(req == Data([0x01]))
    }

    @Test("RTMP extended Data/Response parsing")
    func testRTMPExtendedParse() {
        let pkt = RTMPBuilder.extendedResponsePacket(
            routerNet: 100,
            routerNode: 42,
            rangeStart: 100,
            rangeEnd: 110
        )
        #expect(pkt.count == 10)
        #expect(pkt[2] == 0x08)
        #expect(pkt[6] == 0x80)
        #expect(pkt[9] == 0x82)

        let parsed = RTMPParser.parseData(pkt)
        #expect(parsed != nil)
        #expect(parsed?.routerNet == 100)
        #expect(parsed?.routerNode == 42)
        #expect(parsed?.isExtended == true)
        #expect(parsed?.networkRange == AppleTalkNetworkRange(start: 100, end: 110))
    }

    @Test("RTMP non-extended Data parsing (0x00, 0x00, 0x82)")
    func testRTMPNonExtendedParse() {
        let pkt = Data([0x00, 0x15, 0x08, 0x05, 0x00, 0x00, 0x82, 0x00, 0x16, 0x01])
        let parsed = RTMPParser.parseData(pkt)
        #expect(parsed != nil)
        #expect(parsed?.routerNet == 21)
        #expect(parsed?.routerNode == 5)
        #expect(parsed?.isExtended == false)
        #expect(parsed?.networkRange == AppleTalkNetworkRange(start: 21, end: 21))
    }

    // MARK: - ZIP GetNetInfo (Ch. 8)

    @Test("ZIP GetNetInfo Request has 5 zero bytes before zone length at offset 6")
    func testZIPGetNetInfoRequest() {
        let emptyReq = ZIPBuilder.getNetInfoRequest(zoneName: "")
        #expect(emptyReq == Data([0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))

        let namedReq = ZIPBuilder.getNetInfoRequest(zoneName: "Lab")
        #expect(namedReq == Data([0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x4C, 0x61, 0x62]))
    }

    @Test("ZIP GetNetInfo Reply parses ZoneInvalid + DefaultZone and multicast MAC")
    func testZIPGetNetInfoReplyInvalidZone() {
        let mcast: [UInt8] = [0x09, 0x00, 0x07, 0x00, 0x00, 0x1A]
        let raw = ZIPBuilder.getNetInfoReply(
            flags: ZIPConstants.flagZoneInvalid | ZIPConstants.flagOnlyOneZone,
            networkRange: AppleTalkNetworkRange(start: 500, end: 505),
            requestedZoneName: "",
            multicastAddress: mcast,
            defaultZoneName: "Engineering"
        )
        let parsed = ZIPParser.parseGetNetInfoReply(raw)
        #expect(parsed != nil)
        #expect(parsed?.zoneInvalid == true)
        #expect(parsed?.onlyOneZone == true)
        #expect(parsed?.useBroadcast == false)
        #expect(parsed?.networkRange == AppleTalkNetworkRange(start: 500, end: 505))
        #expect(parsed?.multicastAddress == mcast)
        #expect(parsed?.defaultZoneName == "Engineering")
        #expect(parsed?.effectiveZone == "Engineering")
    }

    @Test("ZIP GetNetInfo Reply with valid requested zone")
    func testZIPGetNetInfoReplyValidZone() {
        let mcast: [UInt8] = [0x09, 0x00, 0x07, 0x00, 0x00, 0x02]
        let raw = ZIPBuilder.getNetInfoReply(
            flags: 0x00,
            networkRange: AppleTalkNetworkRange(start: 10, end: 20),
            requestedZoneName: "Media Lab",
            multicastAddress: mcast
        )
        let parsed = ZIPParser.parseGetNetInfoReply(raw)
        #expect(parsed != nil)
        #expect(parsed?.zoneInvalid == false)
        #expect(parsed?.defaultZoneName == nil)
        #expect(parsed?.effectiveZone == "Media Lab")
    }

    // MARK: - ZIP ATP Queries (GetMyZone / GetZoneList / GetLocalZones)

    @Test("ZIP ATP GetZoneList request & reply round-trip")
    func testZIPATPQueryRoundTrip() {
        let req = ZIPBuilder.atpQueryPacket(
            function: ZIPConstants.atpGetZoneList,
            transactionID: 0x1234,
            startIndex: 1
        )
        #expect(req == Data([0x40, 0x01, 0x12, 0x34, 0x08, 0x00, 0x00, 0x01]))

        let replyRaw = ZIPBuilder.atpQueryReplyPacket(
            transactionID: 0x1234,
            isLastPacket: true,
            zones: ["Accounting", "Engineering", "Media Lab"]
        )
        let parsed = ZIPParser.parseATPQueryReply(replyRaw)
        #expect(parsed != nil)
        #expect(parsed?.transactionID == 0x1234)
        #expect(parsed?.isLastPacket == true)
        #expect(parsed?.count == 3)
        #expect(parsed?.zones == ["Accounting", "Engineering", "Media Lab"])
    }

    // MARK: - Zone Multicast Hash & NBP BrRq

    @Test("ZIP Zone Multicast Ethernet address is within ELAP range 09:00:07:00:00:00..FC")
    func testZoneMulticastHash() {
        let mac1 = ZIPZoneMulticast.ethernetAddress(for: "Engineering")
        let mac2 = ZIPZoneMulticast.ethernetAddress(for: "engineering")
        #expect(mac1.count == 6)
        #expect(Array(mac1.prefix(5)) == [0x09, 0x00, 0x07, 0x00, 0x00])
        #expect(mac1[5] < 253)
        #expect(mac1 == mac2) // Case-insensitive
    }

    @Test("NBP BrRq packet encodes function 1 (0x11) and Phase 2 zone substitution")
    func testNBPBrRqPacket() {
        let addr = AppleTalkAddress(network: 100, node: 5, socket: 0x20)
        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            defaultZone: "Engineering"
        )
        #expect(router.effectiveNBPZone(for: "*") == "Engineering")
        #expect(router.effectiveNBPZone(for: "") == "Engineering")
        #expect(router.effectiveNBPZone(for: "Media Lab") == "Media Lab")

        let pkt = NBPBuilder.broadcastRequestPacket(
            object: "=",
            type: "AFPServer",
            zone: router.effectiveNBPZone(for: "*"),
            id: 77,
            address: addr
        )
        #expect(pkt[0] == 0x11) // BrRq (1 << 4) | tupleCount (1)
        #expect(pkt[1] == 77)
    }

    // MARK: - End-to-End Router & Paginated Zone Discovery

    @Test("AppleTalkZoneDiscovery returns noRouter on zoneless network")
    func testDiscoveryNoRouter() async {
        let io = MockRouterDatagramIO()
        let result = await AppleTalkZoneDiscovery.discoverRouterAndZones(
            io: io,
            replySocket: 0x20,
            probeTimeout: .milliseconds(60)
        )
        #expect(result == .noRouter)
    }

    @Test("AppleTalkZoneDiscovery discovers router via GetNetInfo and paginates GetZoneList")
    func testDiscoveryPaginatedZones() async {
        let routerNet: UInt16 = 200
        let routerNode: UInt8 = 1
        let allZones = ["Media Lab", "Engineering", "Twilight", "AppleShare"]

        let io = MockRouterDatagramIO { dest, srcSocket, proto, payload in
            // Answer ZIP GetNetInfo Request
            if proto == ZIPConstants.ddpProtocolType,
               dest.socket == ZIPConstants.socket,
               payload.first == ZIPConstants.getNetInfoRequest {
                let reply = ZIPBuilder.getNetInfoReply(
                    flags: ZIPConstants.flagZoneInvalid,
                    networkRange: AppleTalkNetworkRange(start: 200, end: 210),
                    requestedZoneName: "",
                    multicastAddress: ZIPZoneMulticast.ethernetAddress(for: "Engineering"),
                    defaultZoneName: "Engineering"
                )
                return [AppleTalkDatagram(
                    sourceNet: routerNet, sourceNode: routerNode, sourceSocket: ZIPConstants.socket,
                    destinationNet: 65280, destinationNode: 1, destinationSocket: srcSocket,
                    protocolType: ZIPConstants.ddpProtocolType,
                    payload: reply
                )]
            }

            // Answer ATP GetZoneList with 2 pages (2 zones per page)
            if proto == DDPConstants.protocolATP,
               dest.socket == ZIPConstants.socket,
               payload.count >= 8,
               payload[4] == ZIPConstants.atpGetZoneList {
                let tid = (UInt16(payload[2]) << 8) | UInt16(payload[3])
                let startIdx = Int((UInt16(payload[6]) << 8) | UInt16(payload[7])) // 1-based
                let zeroIdx = max(0, startIdx - 1)
                let slice = zeroIdx < allZones.count ? Array(allZones[zeroIdx..<min(allZones.count, zeroIdx + 2)]) : []
                let isLast = (zeroIdx + slice.count) >= allZones.count
                let reply = ZIPBuilder.atpQueryReplyPacket(transactionID: tid, isLastPacket: isLast, zones: slice)
                return [AppleTalkDatagram(
                    sourceNet: routerNet, sourceNode: routerNode, sourceSocket: ZIPConstants.socket,
                    destinationNet: 65280, destinationNode: 1, destinationSocket: srcSocket,
                    protocolType: DDPConstants.protocolATP,
                    payload: reply
                )]
            }
            return []
        }

        let result = await AppleTalkZoneDiscovery.discoverRouterAndZones(
            io: io,
            replySocket: 0x20,
            probeTimeout: .milliseconds(150),
            queryTimeout: .milliseconds(300)
        )
        #expect(result.router?.address == AppleTalkAddress(network: routerNet, node: routerNode, socket: 0))
        #expect(result.router?.networkRange == AppleTalkNetworkRange(start: 200, end: 210))
        #expect(result.myZone == "Engineering")
        #expect(result.zones == ["AppleShare", "Engineering", "Media Lab", "Twilight"])
    }
}
