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

    // MARK: - MacRoman Appendix D Table D-2 & Wildcard Matching

    @Test("MacRoman Table D-2 case folding is case-insensitive and diacritical-sensitive")
    func testMacRomanTableD2() {
        #expect(AppleTalkNameCodec.equalsCaseInsensitive("Café", "CAFÉ"))
        #expect(AppleTalkNameCodec.equalsCaseInsensitive("München", "MÜNCHEN"))
        #expect(AppleTalkNameCodec.equalsCaseInsensitive("Façade", "FAÇADE"))
        #expect(!AppleTalkNameCodec.equalsCaseInsensitive("Cafe", "Café"))
        #expect(ZIPZoneMulticast.ethernetAddress(for: "Café") == ZIPZoneMulticast.ethernetAddress(for: "CAFÉ"))

        // NBP partial wildcard ≈ (U+2248, MacRoman 0xC5)
        #expect(AppleTalkNameCodec.matchesNBPField(pattern: "Mac≈", value: "Mac9 Server"))
        #expect(AppleTalkNameCodec.matchesNBPField(pattern: "≈Server", value: "AFPServer"))
        #expect(AppleTalkNameCodec.matchesNBPField(pattern: "Mac≈9", value: "MacOS 9"))
        #expect(!AppleTalkNameCodec.matchesNBPField(pattern: "Mac≈8", value: "MacOS 9"))
    }

    @Test("NBP zone matching follows Inside AppleTalk Ch. 7 & Ch. 8 rules")
    func testNBPZoneMatching() {
        // Zoneless node (no router): only "*" or "" matches
        #expect(AppleTalkNameCodec.matchesNBPZone(pattern: "*", entityZone: "*", localZone: nil))
        #expect(AppleTalkNameCodec.matchesNBPZone(pattern: "", entityZone: "*", localZone: nil))
        #expect(!AppleTalkNameCodec.matchesNBPZone(pattern: "Engineering", entityZone: "*", localZone: nil))

        // Routed node in "Engineering": "*" entity matches "Engineering" (case-insensitive) and "*", not "Accounting"
        #expect(AppleTalkNameCodec.matchesNBPZone(pattern: "*", entityZone: "*", localZone: "Engineering"))
        #expect(AppleTalkNameCodec.matchesNBPZone(pattern: "engineering", entityZone: "*", localZone: "Engineering"))
        #expect(!AppleTalkNameCodec.matchesNBPZone(pattern: "Accounting", entityZone: "*", localZone: "Engineering"))
    }

    @Test("ZIP GetLocalZones honors OnlyOneZone shortcut and paginates ATP function 9")
    func testGetLocalZones() async {
        // 1. OnlyOneZone shortcut avoids ATP query
        let singleRouter = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            defaultZone: "Engineering",
            onlyOneZone: true
        )
        let silentIO = MockRouterDatagramIO()
        let singleRes = await AppleTalkZoneDiscovery.fetchLocalZones(from: singleRouter, io: silentIO, replySocket: 0x20)
        #expect(singleRes.zones == ["Engineering"])
        #expect(await silentIO.sentDatagrams.isEmpty)

        // 2. Multi-zone cable queries ATP function 9 (GetLocalZones)
        let multiRouter = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            defaultZone: "Engineering",
            onlyOneZone: false
        )
        let multiIO = MockRouterDatagramIO { dest, srcSocket, proto, payload in
            if proto == DDPConstants.protocolATP, dest.socket == ZIPConstants.socket,
               payload.count >= 8, payload[4] == ZIPConstants.atpGetLocalZones {
                let tid = (UInt16(payload[2]) << 8) | UInt16(payload[3])
                let reply = ZIPBuilder.atpQueryReplyPacket(transactionID: tid, isLastPacket: true, zones: ["Studio", "Engineering"])
                return [AppleTalkDatagram(
                    sourceNet: 100, sourceNode: 1, sourceSocket: ZIPConstants.socket,
                    destinationNet: 100, destinationNode: 5, destinationSocket: srcSocket,
                    protocolType: DDPConstants.protocolATP, payload: reply
                )]
            }
            return []
        }
        let multiRes = await AppleTalkZoneDiscovery.fetchLocalZones(from: multiRouter, io: multiIO, replySocket: 0x20)
        #expect(multiRes.zones == ["Engineering", "Studio"])
    }

    @Test("AppleTalkNodeRouting accepts remote host with same node ID, routes RTMP Data to services, drops RTMP Request")
    func testNodeRoutingRules() {
        let local = AppleTalkAddress(network: 100, node: 42, socket: 0)
        let range = AppleTalkNetworkRange(start: 100, end: 105)

        // Remote host on network 200 with same node ID 42 MUST be accepted
        let fromRemoteSameNode = AppleTalkDatagram(
            sourceNet: 200, sourceNode: 42, sourceSocket: 250,
            destinationNet: 100, destinationNode: 42, destinationSocket: 128,
            protocolType: DDPConstants.protocolATP, payload: Data([1])
        )
        #expect(AppleTalkNodeRouting.accepts(fromRemoteSameNode, at: local, networkRange: range))

        // Local echo from our own network+node MUST still be dropped
        let localEcho = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 128,
            destinationNet: 100, destinationNode: 0xFF, destinationSocket: 2,
            protocolType: DDPConstants.protocolNBP, payload: Data([1])
        )
        #expect(!AppleTalkNodeRouting.accepts(localEcho, at: local, networkRange: range))

        // RTMP Data (type 1, socket 1) goes to services; RTMP Request (type 5, socket 1) is dropped
        let rtmpData = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 0xFF, destinationSocket: RTMPConstants.socket,
            protocolType: RTMPConstants.dataProtocolType, payload: Data([0])
        )
        let rtmpReq = AppleTalkDatagram(
            sourceNet: 100, sourceNode: 5, sourceSocket: 128,
            destinationNet: 0, destinationNode: 0xFF, destinationSocket: RTMPConstants.socket,
            protocolType: RTMPConstants.requestProtocolType, payload: Data([1])
        )
        #expect(AppleTalkNodeRouting.destination(of: rtmpData) == .services)
        #expect(AppleTalkNodeRouting.destination(of: rtmpReq) == .drop)
    }

    @Test("Extended-network Phase 2 startup re-acquires address inside cable range and forwards off-network DDP via A-ROUTER")
    func testPhase2StartupAndOffNetworkForwarding() async throws {
        let routerMac: [UInt8] = [0x02, 0x00, 0xAA, 0xBB, 0xCC, 0x01]
        let stationMac: [UInt8] = [0x02, 0x00, 0xAA, 0xBB, 0xCC, 0x02]
        let routerNet: UInt16 = 300
        let routerNode: UInt8 = 1
        let routerProto: [UInt8] = [0, UInt8(routerNet >> 8), UInt8(routerNet & 0xFF), routerNode]

        let captured = Box<(count: Int, destNet: UInt16)>((0, 0))
        let lock = NSLock()

        let deviceBox = Box<QueuedFrameDevice?>(nil)
        let device = QueuedFrameDevice { frame in
            guard let parsed = EtherTalkFramer.parse(frame) else { return }
            let dstMac = Array(frame[frame.startIndex..<(frame.startIndex + 6)])
            let srcMac = Array(frame[(frame.startIndex + 6)..<(frame.startIndex + 12)])

            if !parsed.isAppleTalk, let aarp = AARPHelper.parse(parsed.payload) {
                // Answer AARP Requests for A-ROUTER (300.1)
                if aarp.function == 1 && aarp.targetProto == routerProto {
                    let resp = AARPHelper.buildResponse(
                        sourceMac: MacAddress(bytes: routerMac),
                        sourceProto: routerProto,
                        targetMac: MacAddress(bytes: srcMac),
                        targetProto: aarp.sourceProto
                    )
                    let out = EtherTalkFramer.buildAARPFrame(
                        destination: MacAddress(bytes: srcMac),
                        source: MacAddress(bytes: routerMac),
                        payload: resp
                    )
                    deviceBox.value?.deliver(out)
                }
                return
            }

            guard parsed.isAppleTalk, let ddp = DDPHelper.parse(parsed.payload) else { return }

            // Answer ZIP GetNetInfo Request with cable range 300..305 and zone "Engineering"
            if ddp.protocolType == ZIPConstants.ddpProtocolType && ddp.destination.socket == ZIPConstants.socket,
               ddp.payload.first == ZIPConstants.getNetInfoRequest {
                let gniReply = ZIPBuilder.getNetInfoReply(
                    flags: ZIPConstants.flagZoneInvalid,
                    networkRange: AppleTalkNetworkRange(start: 300, end: 305),
                    requestedZoneName: "",
                    multicastAddress: ZIPZoneMulticast.ethernetAddress(for: "Engineering"),
                    defaultZoneName: "Engineering"
                )
                let replyDDP = DDPHelper.buildLongHeader(
                    destination: ddp.source,
                    source: AppleTalkAddress(network: routerNet, node: routerNode, socket: ZIPConstants.socket),
                    protocolType: ZIPConstants.ddpProtocolType,
                    payload: gniReply
                )
                let out = EtherTalkFramer.buildAppleTalkFrame(
                    destination: MacAddress(bytes: srcMac),
                    source: MacAddress(bytes: routerMac),
                    payload: replyDDP
                )
                deviceBox.value?.deliver(out)
                return
            }

            // Record packets routed to remote network 500 via A-ROUTER's Ethernet MAC
            if ddp.destination.network == 500 && dstMac == routerMac {
                lock.withLock {
                    captured.value.count += 1
                    captured.value.destNet = ddp.destination.network
                }
            }
        }
        deviceBox.value = device
        defer { device.close() }

        let service = LocalAppleTalkService(device: device, mac: stationMac)
        let (addr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "test",
            io: service,
            replySocket: 0x20,
            fetchZoneList: false,
            probeTimeout: .milliseconds(250)
        )

        // Station MUST have re-acquired inside cable range 300...305!
        #expect((300...305).contains(addr.network), "Expected address in 300...305, got \(addr.network).\(addr.node)")
        #expect(discovery.router?.address == AppleTalkAddress(network: routerNet, node: routerNode, socket: 0))
        #expect(discovery.myZone == "Engineering")

        // Sending DDP to remote network 500.42 must go to routerMac while keeping DDP dest = 500.42
        try await service.sendDDP(
            destination: AppleTalkAddress(network: 500, node: 42, socket: 250),
            sourceSocket: 0x20,
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x40, 0x01, 0x00, 0x01, 0, 0, 0, 0])
        )
        let (count, destNet) = lock.withLock { (captured.value.count, captured.value.destNet) }
        #expect(count == 1)
        #expect(destNet == 500)
    }

    @Test("AppleTalkNode NIS replies to NBP tuple address (not router source) and filters by learned zone")
    func testNodeNISRoutedReplyAndZoneFilter() async throws {
        let stationMac: [UInt8] = [0x02, 0x11, 0x22, 0x33, 0x44, 0x01]
        let routerMac: [UInt8] = [0x02, 0x11, 0x22, 0x33, 0x44, 0xFE]
        let routerNet: UInt16 = 100
        let routerNode: UInt8 = 1
        let routerProto: [UInt8] = [0, 0, 100, 1]

        let repliesLock = NSLock()
        let nbpReplies = Box<[(dstMac: [UInt8], ddpDest: AppleTalkAddress, tuples: [NBPTuple])]>([])
        let deviceBox = Box<QueuedFrameDevice?>(nil)

        let device = QueuedFrameDevice { frame in
            guard let parsed = EtherTalkFramer.parse(frame) else { return }
            let dstMac = Array(frame[frame.startIndex..<(frame.startIndex + 6)])
            let srcMac = Array(frame[(frame.startIndex + 6)..<(frame.startIndex + 12)])

            if !parsed.isAppleTalk, let aarp = AARPHelper.parse(parsed.payload),
               aarp.function == 1 && aarp.targetProto == routerProto {
                let resp = AARPHelper.buildResponse(
                    sourceMac: MacAddress(bytes: routerMac),
                    sourceProto: routerProto,
                    targetMac: MacAddress(bytes: srcMac),
                    targetProto: aarp.sourceProto
                )
                deviceBox.value?.deliver(EtherTalkFramer.buildAARPFrame(
                    destination: MacAddress(bytes: srcMac),
                    source: MacAddress(bytes: routerMac),
                    payload: resp
                ))
                return
            }

            if parsed.isAppleTalk, let ddp = DDPHelper.parse(parsed.payload),
               ddp.protocolType == DDPConstants.protocolNBP,
               let fn = ddp.payload.first.map({ $0 >> 4 }), fn == NBPConstants.lookupReply {
                let tuples = NBPParser.parseLookupReply(ddp.payload)
                repliesLock.withLock {
                    nbpReplies.value.append((dstMac, ddp.destination, tuples))
                }
            }
        }
        deviceBox.value = device
        defer { device.close() }

        let node = AppleTalkNode(device: device, mac: stationMac)
        defer { node.close() }
        let socket = try await node.openSocket()
        try socket.registerNBPName(object: "Mac9", type: "AFPServer", zone: "*")

        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: routerNet, node: routerNode, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            defaultZone: "Engineering"
        )
        await node.setRouter(router)

        // 1. Router forwards a LkUp for WRONG zone ("Accounting") -> must NOT reply
        let remoteRequester = AppleTalkAddress(network: 200, node: 77, socket: 0x20)
        let wrongZoneLkUp = NBPBuilder.lookupPacket(object: "=", type: "AFPServer", zone: "Accounting", id: 10, address: remoteRequester)
        let wrongDDP = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            source: AppleTalkAddress(network: routerNet, node: routerNode, socket: NBPConstants.nisSocket),
            protocolType: DDPConstants.protocolNBP,
            payload: wrongZoneLkUp
        )
        device.deliver(EtherTalkFramer.buildAppleTalkFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: MacAddress(bytes: routerMac),
            payload: wrongDDP
        ))
        try await Task.sleep(for: .milliseconds(80))
        #expect(repliesLock.withLock { nbpReplies.value.isEmpty })

        // 2. Router forwards a LkUp for OUR zone ("Engineering") -> MUST reply to remoteRequester (200.77:0x20) via routerMac!
        let rightZoneLkUp = NBPBuilder.lookupPacket(object: "=", type: "AFPServer", zone: "Engineering", id: 11, address: remoteRequester)
        let rightDDP = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            source: AppleTalkAddress(network: routerNet, node: routerNode, socket: NBPConstants.nisSocket),
            protocolType: DDPConstants.protocolNBP,
            payload: rightZoneLkUp
        )
        device.deliver(EtherTalkFramer.buildAppleTalkFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: MacAddress(bytes: routerMac),
            payload: rightDDP
        ))

        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline && repliesLock.withLock({ nbpReplies.value.isEmpty }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let captured = repliesLock.withLock { nbpReplies.value }
        #expect(captured.count == 1)
        #expect(captured.first?.dstMac == routerMac)
        #expect(captured.first?.ddpDest == remoteRequester)
        #expect(captured.first?.tuples.first?.object == "Mac9")
        #expect(captured.first?.tuples.first?.zone == "*")
    }
}

/// The check that ties a session's server to a hardware address (`AppleTalkLinkVerifying`),
/// for servers outside the cable range.
@Suite("Server Link Verification Beyond the Cable")
struct ServerLinkVerificationTests {
    private static let stationMac: [UInt8] = [0x02, 0, 0, 0, 0, 1]
    private static let routerMac: [UInt8] = [0x02, 0, 0, 0, 0, 2]
    private static let otherMac: [UInt8] = [0x02, 0, 0, 0, 0, 3]
    private static let server = AppleTalkAddress(network: 40103, node: 9, socket: 250)

    /// Runs `body` on a node whose router serves 100-105, while the networks in `direct` are
    /// listed as directly reachable. A station other than the router answers AARP for `server`,
    /// and a datagram from it has already come from that station.
    private func withNode(
        direct: DirectNetworks, _ body: (AppleTalkSocket) async throws -> Void
    ) async throws {
        let deviceBox = Box<QueuedFrameDevice?>(nil)
        let device = QueuedFrameDevice { frame in
            guard let parsed = EtherTalkFramer.parse(frame), !parsed.isAppleTalk,
                  let request = AARPHelper.parse(parsed.payload), request.function == 1 else { return }
            let mac: [UInt8]
            switch request.targetProto {
            case [0, 0, 100, 1]: mac = Self.routerMac
            case [0, UInt8(Self.server.network >> 8), UInt8(Self.server.network & 0xFF), Self.server.node]: mac = Self.otherMac
            default: return
            }
            deviceBox.value?.deliver(EtherTalkFramer.buildAARPFrame(
                destination: request.sourceMac, source: MacAddress(bytes: mac),
                payload: AARPHelper.buildResponse(
                    sourceMac: MacAddress(bytes: mac), sourceProto: request.targetProto,
                    targetMac: request.sourceMac, targetProto: request.sourceProto
                )
            ))
        }
        deviceBox.value = device
        defer { device.close() }
        let node = AppleTalkNode(device: device, mac: Self.stationMac) { direct.contains($0) }
        defer { node.close() }
        let socket = try await node.openSocket()
        await node.setRouter(AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105), isExtended: true
        ))
        device.deliver(EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: Self.stationMac), source: MacAddress(bytes: Self.otherMac),
            payload: DDPHelper.buildLongHeader(
                destination: socket.address, source: Self.server, protocolType: DDPConstants.protocolATP, payload: Data(count: 8)
            )
        ))
        let received = try await socket.readDDP()
        #expect(received?.sourceNet == Self.server.network)

        try await body(socket)
    }

    /// Verifies `server` as `AppleTalkTransport` does.
    private func verify(_ socket: AppleTalkSocket) async -> (target: AppleTalkLinkTarget, verified: Bool) {
        let target = await socket.linkTarget(for: Self.server)
        guard case .hardware(let mac) = target else { return (target, false) }
        return (target, await socket.verifyBinding(Self.server, expected: mac))
    }

    @Test("A server on a directly reachable network is verified by its own AARP answer")
    func directNetwork() async throws {
        try await withNode(direct: DirectNetworks([Self.server.network])) { socket in
            let result = await verify(socket)
            #expect(result.target == .hardware(Self.otherMac))
            #expect(result.verified)
            #expect(await socket.verifyBinding(Self.server, expected: Self.routerMac) == false)
        }
    }

    @Test("A network that is no longer listed is refused again, although it was verified before")
    func removedNetwork() async throws {
        let direct = DirectNetworks([Self.server.network])
        try await withNode(direct: direct) { socket in
            #expect(await verify(socket).verified)
            #expect(await socket.pinBinding(Self.server, mac: Self.otherMac))
            direct.removeAll()
            #expect(await socket.verifyBinding(Self.server, expected: Self.otherMac) == false)
        }
    }

    @Test("Another station that answers for a network behind the router is still refused")
    func routedNetwork() async throws {
        try await withNode(direct: DirectNetworks([])) { socket in
            let result = await verify(socket)
            #expect(result.target == .hardware(Self.otherMac))
            #expect(result.verified == false)
        }
    }
}

/// The networks a test host lists as directly reachable.
private final class DirectNetworks: @unchecked Sendable {
    private let lock = NSLock()
    private var networks: Set<UInt16>
    init(_ networks: Set<UInt16>) { self.networks = networks }
    func contains(_ network: UInt16) -> Bool { lock.withLock { networks.contains(network) } }
    func removeAll() { lock.withLock { networks.removeAll() } }
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
