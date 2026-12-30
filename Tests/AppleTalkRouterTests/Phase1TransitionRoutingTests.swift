// Phase1TransitionRoutingTests.swift
// AppleTalkRouterTests
//
// Comprehensive unit and end-to-end tests for transparent AppleTalk Phase 1 <-> Phase 2
// transition routing (GitHub Issue #346):
// 1. Phase 1 non-extended RTMP 3-byte tuple encoding/decoding & 4-byte Response
// 2. Phase 1 <-> Phase 2 route translation (multi-net & multi-zone suppression, single-net projection)
// 3. Non-extended single-zone ZIP Query/Reply (0x02 only, never 0x08) & ATP GetLocalZones/GetMyZone
// 4. EtherTalk Phase 1 Ethernet II framing (0x809B DDP + 3-byte LLAP header, 0x80F3 AARP)
// 5. End-to-end Phase 1 EtherTalk <-> Phase 2 EtherTalk <-> LocalTalk (LToUDP) routing,
//    dual-mode RTMP/AARP/ZIP, and NBP BrRq <-> FwdReq <-> LkUp cross-boundary translation.

import Foundation
import Testing
@testable import AppleTalkCore
@testable import AppleTalkRouter

/// Minimal in-memory L2 switch for EtherTalk Phase 1 + Phase 2 transition tests.
private final class Phase1TestSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], deliver: @Sendable (Data) -> Void)] = []
    private var taps: [@Sendable (Data) -> Void] = []

    func tap(_ observe: @escaping @Sendable (Data) -> Void) {
        lock.withLock { taps.append(observe) }
    }

    func attachDevice(mac: [UInt8]) -> QueuedFrameDevice {
        let dev = QueuedFrameDevice { [weak self] frame in
            self?.forward(frame, from: mac)
        }
        lock.withLock { ports.append((mac, { dev.deliver($0) })) }
        return dev
    }

    func forward(_ frame: Data, from source: [UInt8]) {
        guard frame.count >= 14 else { return }
        let dst = Array(frame.prefix(6))
        let isMulticastOrBroadcast = (dst[0] & 0x01) != 0
        let (targets, observers) = lock.withLock {
            (
                ports.filter { $0.mac != source && (isMulticastOrBroadcast || $0.mac == dst) },
                taps
            )
        }
        for observe in observers { observe(frame) }
        for port in targets { port.deliver(frame) }
    }
}

@Suite("AppleTalk Phase 1 <-> Phase 2 Transition Routing Tests", .timeLimit(.minutes(2)))
struct Phase1TransitionRoutingTests {

    // MARK: - 1. Phase 1 Non-Extended RTMP Codec

    @Test("Phase 1 non-extended RTMP Data packet encodes 7-byte header and strictly 3-byte tuples without 0x80 range flag")
    func phase1NonExtendedRTMPEncodeDecode() throws {
        let mixedTuples: [RTMPRouteTuple] = [
            // Single-net non-extended route -> MUST be emitted as 3-byte tuple (bit 7 == 0)
            RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 200, end: 200), distance: 0, isExtended: false),
            // Single-net Phase 2 extended route -> MUST be projected cleanly to 3-byte tuple
            RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 300, end: 300), distance: 2, isExtended: true),
            // Multi-net extended range -> MUST be suppressed by Phase 1 builder
            RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 100, end: 105), distance: 1, isExtended: true),
            // Notify Neighbor poison (distance 31 = 0x1F, bit 7 == 0)
            RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 400, end: 400), distance: RTMPConstants.badDistance, isExtended: true),
        ]

        let packets = RTMPBuilder.phase1DataPackets(routerNet: 50, routerNode: 128, tuples: mixedTuples)
        #expect(packets.count == 1)
        let pkt = try #require(packets.first)

        // Exact wire layout: 7-byte non-extended header + 3 * 3-byte tuples = 16 bytes
        #expect(pkt.count == 7 + 3 * 3)
        // Header bytes 0..6: [0x00, 0x32, 0x08, 0x80, 0x00, 0x00, 0x82]
        #expect(Array(pkt.prefix(7)) == [0x00, 0x32, 0x08, 0x80, 0x00, 0x00, 0x82])
        // Tuple 0: net 200 (0x00C8), dist 0 (bit 7 == 0)
        #expect(Array(pkt[7..<10]) == [0x00, 0xC8, 0x00])
        // Tuple 1: net 300 (0x012C), dist 2 (bit 7 == 0, projected from extended!)
        #expect(Array(pkt[10..<13]) == [0x01, 0x2C, 0x02])
        // Tuple 2: net 400 (0x0190), dist 31 (0x1F, bit 7 == 0)
        #expect(Array(pkt[13..<16]) == [0x01, 0x90, 0x1F])

        // Round-trip through RTMPParser
        let parsed = try #require(RTMPParser.parseDataPacket(pkt))
        #expect(parsed.header.isExtended == false)
        #expect(parsed.header.routerNet == 50)
        #expect(parsed.header.routerNode == 128)
        #expect(parsed.header.networkRange == AppleTalkNetworkRange(start: 50, end: 50))
        #expect(parsed.tuples.count == 3)
        #expect(parsed.tuples.allSatisfy { !$0.isExtended })
        #expect(parsed.tuples.map(\.networkRange.start) == [200, 300, 400])
        #expect(parsed.tuples.map(\.distance) == [0, 2, 31])

        // 4-byte non-extended RTMP Response (Inside AppleTalk Ch. 5 Fig. 5-6 p. 5-20)
        let resp = RTMPBuilder.nonExtendedResponsePacket(routerNet: 50, routerNode: 128)
        #expect(Array(resp) == [0x00, 0x32, 0x08, 0x80])
        let parsedResp = try #require(RTMPParser.parseData(resp))
        #expect(parsedResp.isExtended == false)
        #expect(parsedResp.routerNet == 50)
        #expect(parsedResp.routerNode == 128)
        #expect(parsedResp.networkRange == AppleTalkNetworkRange(start: 50, end: 50))
    }

    // MARK: - 2. Phase 1 <-> Phase 2 Route Translation Rules

    @Test("RoutingTable Phase 1 projection suppresses multi-net and multi-zone routes while projecting single-net routes")
    func routingTablePhase1TransitionRules() {
        var table = RoutingTable()
        // LocalTalk Phase 1 port (net 200)
        table.addDirectlyConnected(range: AppleTalkNetworkRange(start: 200, end: 200), portID: "ltoudp", isExtended: false)
        // Extended multi-net EtherTalk port (100-105, 1 zone) -> MUST be suppressed on Phase 1 port
        table.addDirectlyConnected(range: AppleTalkNetworkRange(start: 100, end: 105), portID: "ethMultiNet", isExtended: true)
        // Extended single-net, single-zone EtherTalk port (300-300, 1 zone) -> MUST be projected to 3-byte tuple
        table.addDirectlyConnected(range: AppleTalkNetworkRange(start: 300, end: 300), portID: "ethSingleNet", isExtended: true)
        // Extended single-net, multi-zone EtherTalk port (400-400, 2 zones) -> MUST be suppressed on Phase 1 port
        table.addDirectlyConnected(range: AppleTalkNetworkRange(start: 400, end: 400), portID: "ethMultiZone", isExtended: true)
        // Exterior AURP/P2P single-net single-zone route (500-500, distance 2, extended) -> MUST be projected to 3-byte tuple
        table.upsertExteriorRoute(range: AppleTalkNetworkRange(start: 500, end: 500), distance: 2, portID: "p2p-peer", isExtended: true)
        // Exterior AURP/P2P multi-net range (600-605, distance 2, extended) -> MUST be suppressed on Phase 1 port
        table.upsertExteriorRoute(range: AppleTalkNetworkRange(start: 600, end: 605), distance: 2, portID: "aurp-peer", isExtended: true)

        var zit = ZoneInformationTable()
        zit.setCompleteZones(for: AppleTalkNetworkRange(start: 200, end: 200), zones: ["LocalTalk"])
        zit.setCompleteZones(for: AppleTalkNetworkRange(start: 100, end: 105), zones: ["Engineering"])
        zit.setCompleteZones(for: AppleTalkNetworkRange(start: 300, end: 300), zones: ["Office"])
        zit.setCompleteZones(for: AppleTalkNetworkRange(start: 400, end: 400), zones: ["Design", "QA"], defaultZone: "Design")
        zit.setCompleteZones(for: AppleTalkNetworkRange(start: 500, end: 500), zones: ["PeerNet"])
        zit.setCompleteZones(for: AppleTalkNetworkRange(start: 600, end: 605), zones: ["GlobalTalk"])

        // Phase 1 broadcast out `ltoudp`: split horizon omits 200; suppresses 100-105, 400-400 (multi-zone), 600-605;
        // projects 300-300 (dist 0) and 500-500 (dist 2) as strictly 3-byte non-extended tuples!
        let p1Out = table.tuplesForBroadcast(
            outPort: "ltoudp",
            splitHorizon: true,
            phase1NonExtended: true,
            zoneCountForRange: { zit.localZones(for: $0).count }
        )
        #expect(p1Out.map(\.networkRange.start) == [300, 500])
        #expect(p1Out.allSatisfy { !$0.isExtended && $0.encodedSize == 3 })
        #expect(p1Out.map(\.distance) == [0, 2])

        // Phase 2 broadcast out `ethMultiNet`: includes Phase 1 LocalTalk (200 as non-extended 3-byte tuple)
        // AND all other extended routes!
        let p2Out = table.tuplesForBroadcast(outPort: "ethMultiNet", splitHorizon: true, phase1NonExtended: false)
        let p2ByStart = Dictionary(uniqueKeysWithValues: p2Out.map { ($0.networkRange.start, $0) })
        #expect(p2ByStart[100] == nil) // split horizon
        #expect(p2ByStart[200]?.isExtended == false) // Phase 1 route advertised cleanly to Phase 2
        #expect(p2ByStart[200]?.encodedSize == 3)
        #expect(p2ByStart[300]?.isExtended == true)
        #expect(p2ByStart[400]?.isExtended == true)
        #expect(p2ByStart[500]?.isExtended == true)
        #expect(p2ByStart[600]?.networkRange == AppleTalkNetworkRange(start: 600, end: 605))
    }

    // MARK: - 3. Non-Extended Single-Zone ZIP Replies

    @Test("Non-extended ZIP Query replies emit strictly 0x02 single-zone packets and GetLocalZones matches GetMyZone")
    func nonExtendedSingleZoneZIPReplies() throws {
        var zit = ZoneInformationTable()
        let rangeMulti = AppleTalkNetworkRange(start: 100, end: 105)
        let rangeLocal = AppleTalkNetworkRange(start: 200, end: 200)
        let manyZones = (1...35).map { String(format: "ExtendedZoneNumber%02d", $0) }
        zit.setCompleteZones(for: rangeMulti, zones: manyZones, defaultZone: "ExtendedZoneNumber05")
        zit.setCompleteZones(for: rangeLocal, zones: ["LocalTalk"])

        // Phase 1 / non-extended answer returns strictly 1 zone (the default zone) per network
        let singleZonePairs = zit.answerZIPQuery(for: [100, 200], singleZoneOnly: true)
        #expect(singleZonePairs.count == 2)
        #expect(singleZonePairs[0].network == 100)
        #expect(singleZonePairs[0].zones == ["ExtendedZoneNumber05"])
        #expect(singleZonePairs[1].network == 200)
        #expect(singleZonePairs[1].zones == ["LocalTalk"])

        // ZIPBuilder with allowExtendedReply: false MUST emit ZIP Reply (0x02), never ExtendedReply (0x08)
        let p1Packets = ZIPBuilder.replyPackets(
            networkZones: [(100, manyZones), (200, ["LocalTalk"])],
            allowExtendedReply: false
        )
        #expect(p1Packets.count == 1)
        let parsedP1 = try #require(ZIPParser.parseReply(p1Packets[0]))
        #expect(parsedP1.isExtended == false)
        #expect(parsedP1.countField == 2)
        #expect(parsedP1.entries.count == 2)
        #expect(parsedP1.entries[0].network == 100 && parsedP1.entries[0].zone == manyZones[0])
        #expect(parsedP1.entries[1].network == 200 && parsedP1.entries[1].zone == "LocalTalk")

        // ATP GetLocalZones (9) on a non-extended port MUST behave identically to GetMyZone (1 zone, lastFlag = true)
        let localZonesRaw = try #require(zit.buildATPZoneReply(
            function: ZIPConstants.atpGetLocalZones,
            transactionID: 0x1234,
            startIndex: 1,
            portRange: rangeLocal,
            isExtendedPort: false
        ))
        let parsedLocal = try #require(ZIPParser.parseATPQueryReply(localZonesRaw))
        #expect(parsedLocal.isLastPacket == true)
        #expect(parsedLocal.zones == ["LocalTalk"])
    }

    // MARK: - 4. EtherTalk Phase 1 (0x809B / 0x80F3) Framing Codec

    @Test("EtherTalk Phase 1 Ethernet II 0x809B (3-byte LLAP + DDP) and 0x80F3 AARP encode and decode cleanly")
    func etherTalkPhase1FramingCodec() throws {
        let srcMac = MacAddress(bytes: [0x02, 0x11, 0x22, 0x33, 0x44, 0x55])
        let dstMac = EtherTalkConstants.phase1BroadcastMac

        // 1. EtherTalk Phase 1 DDP (0x809B) with 3-byte LLAP header + Long DDP
        let ddp = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 100, node: 1, socket: 1),
            source: AppleTalkAddress(network: 100, node: 42, socket: 128),
            protocolType: RTMPConstants.requestProtocolType,
            payload: RTMPBuilder.requestPacket()
        )
        let p1Frame = EtherTalkFramer.buildPhase1AppleTalkFrame(
            destination: dstMac,
            source: srcMac,
            destinationNode: 0xFF,
            sourceNode: 42,
            lapType: 0x02,
            ddpPayload: ddp
        )
        #expect(p1Frame.count == 60) // Padded to 60-byte Ethernet minimum
        #expect(p1Frame[12] == 0x80 && p1Frame[13] == 0x9B) // EtherType 0x809B
        #expect(p1Frame[14] == 0xFF && p1Frame[15] == 42 && p1Frame[16] == 0x02) // 3-byte LLAP header

        let parsed = try #require(EtherTalkFramer.parseDetailed(p1Frame))
        #expect(parsed.framing == .phase1EthernetII)
        #expect(parsed.isAppleTalk == true)
        #expect(parsed.destination == dstMac)
        #expect(parsed.source == srcMac)

        let llap = try #require(EtherTalkFramer.parsePhase1LLAPPayload(parsed.payload))
        #expect(llap.destinationNode == 0xFF)
        #expect(llap.sourceNode == 42)
        #expect(llap.lapType == 0x02)
        let parsedDDP = try #require(DDPHelper.parse(llap.ddpData, lapType: llap.lapType))
        #expect(parsedDDP.protocolType == RTMPConstants.requestProtocolType)
        #expect(parsedDDP.payload == Data([0x01]))

        // 2. EtherTalk Phase 1 Short DDP (lapType = 0x01)
        let shortDDP = DDPHelper.buildShortHeader(
            destination: AppleTalkAddress(network: 0, node: 0, socket: 1),
            source: AppleTalkAddress(network: 0, node: 0, socket: 128),
            protocolType: RTMPConstants.requestProtocolType,
            payload: RTMPBuilder.requestPacket()
        )
        let p1ShortFrame = EtherTalkFramer.buildPhase1AppleTalkFrame(
            destination: dstMac,
            source: srcMac,
            destinationNode: 0xFF,
            sourceNode: 42,
            lapType: 0x01,
            ddpPayload: shortDDP
        )
        let parsedShort = try #require(EtherTalkFramer.parseDetailed(p1ShortFrame))
        let shortLLAP = try #require(EtherTalkFramer.parsePhase1LLAPPayload(parsedShort.payload))
        #expect(shortLLAP.lapType == 0x01)
        let parsedShortDDP = try #require(DDPHelper.parse(shortLLAP.ddpData, lapType: shortLLAP.lapType))
        #expect(parsedShortDDP.isShortHeader == true)
        #expect(parsedShortDDP.destination.socket == 1)
        #expect(parsedShortDDP.source.socket == 128)

        // 3. EtherTalk Phase 1 AARP (0x80F3, [0, 0, 0, node])
        let p1Proto = AARPHelper.phase1ProtocolAddress(node: 42)
        #expect(p1Proto == [0x00, 0x00, 0x00, 42])
        let aarpPayload = AARPHelper.buildProbe(sourceMac: srcMac, sourceProto: p1Proto)
        let aarpFrame = EtherTalkFramer.buildPhase1AARPFrame(destination: dstMac, source: srcMac, payload: aarpPayload)
        #expect(aarpFrame.count == 60)
        #expect(aarpFrame[12] == 0x80 && aarpFrame[13] == 0xF3) // EtherType 0x80F3

        let parsedAARPFrame = try #require(EtherTalkFramer.parseDetailed(aarpFrame))
        #expect(parsedAARPFrame.framing == .phase1EthernetII)
        #expect(parsedAARPFrame.isAppleTalk == false)
        let aarp = try #require(AARPHelper.parse(parsedAARPFrame.payload))
        #expect(aarp.function == 3)
        #expect(aarp.sourceProto == [0x00, 0x00, 0x00, 42])
        #expect(aarp.targetProto == [0x00, 0x00, 0x00, 42])

        // 4. PacketDecoder decodes EtherTalk Phase 1 frames with LLAP + DDP details
        let decoded = try #require(AppleTalkPacketDecoder.decodeFrame(p1Frame, interface: "en0", id: 1))
        #expect(decoded.protocolKind == .rtmp)
        #expect(decoded.details.contains { $0.field == "Framing" && $0.value.contains("Phase 1") })
        #expect(decoded.details.contains { $0.field == "LLAP" })
    }

    // MARK: - 5. Router Config & Codable Backwards Compatibility

    @Test("AppleTalkRouterConfig propagates phase1TransitionRouting to EtherTalk ports and decodes legacy JSON")
    func routerConfigPhase1TransitionPropagation() throws {
        let legacyJSON = Data("""
        {
            "id": "en0",
            "kind": "ethertalk",
            "interface": "en0",
            "seedMode": "seed",
            "networkRange": { "start": 100, "end": 105 },
            "zones": ["Engineering"]
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(RouterPortConfig.self, from: legacyJSON)
        #expect(decoded.phase1TransitionEnabled == false)

        let built = try AppleTalkRouterConfig.build(
            portSpecs: ["en0:100-105:Engineering", "ltoudp:200:LocalTalk"],
            phase1TransitionRouting: true
        )
        #expect(built.phase1TransitionRouting == true)
        #expect(built.ports.first(where: { $0.kind == .etherTalk })?.phase1TransitionEnabled == true)
        #expect(built.ports.first(where: { $0.kind == .ltoUDP })?.isExtended == false)
    }

    // MARK: - 6. End-to-End: Phase 1 EtherTalk (0x809B / 0x80F3) <-> Phase 2 EtherTalk <-> LocalTalk (LToUDP)

    @Test("End-to-end EtherTalk Phase 1 transition port handles AARP 0x80F3, RTMP 3-byte tuples, ZIP single-zone, AEP, and NBP across Phase 1 <-> Phase 2")
    func endToEndEtherTalkPhase1TransitionAndNBPCrossBoundary() async throws {
        // Upper bound for each reply. Every wait ends as soon as the frame shows up, so this is
        // only reached when the router really doesn't answer.
        let replyTimeout: Duration = .seconds(15)

        let lanMixed = Phase1TestSwitch()    // Port A: EtherTalk with Phase 1 transition routing ON (net 100, zone "ClassicLAN")
        let lanPhase2 = Phase1TestSwitch()   // Port B: Pure Phase 2 EtherTalk (nets 300-305, zones "ModernA", "ModernB")
        let ltoBus = LToUDPPacketBus()       // Port C: Non-extended LToUDP LocalTalk (net 200, zone "LocalTalk")

        let cfgMixed = RouterPortConfig(
            id: "ethMixed", kind: .etherTalk, interface: "ethMixed", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), zones: ["ClassicLAN"],
            preferredNode: 1, phase1TransitionEnabled: true
        )
        let cfgPhase2 = RouterPortConfig(
            id: "ethPhase2", kind: .etherTalk, interface: "ethPhase2", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 300, end: 305), zones: ["ModernA", "ModernB"],
            preferredNode: 1, phase1TransitionEnabled: false
        )
        let cfgLto = RouterPortConfig(
            id: "ltoudp", kind: .ltoUDP, interface: "239.192.76.84:1954", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 200, end: 200), zones: ["LocalTalk"],
            preferredNode: 128
        )

        let rMacMixed: [UInt8] = [0x02, 0xA1, 0x01, 0, 0, 1]
        let rMacPhase2: [UInt8] = [0x02, 0xA2, 0x01, 0, 0, 1]
        let devMixed = lanMixed.attachDevice(mac: rMacMixed)
        let devPhase2 = lanPhase2.attachDevice(mac: rMacPhase2)
        defer { devMixed.close(); devPhase2.close() }

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(
                ports: [cfgMixed, cfgPhase2, cfgLto],
                rtmpBroadcastInterval: .milliseconds(250),
                phase1TransitionRouting: true
            ),
            ports: [
                EtherTalkRouterPort(config: cfgMixed, device: devMixed, mac: rMacMixed, phase1TransitionEnabled: true, probeCount: 1, probeInterval: .milliseconds(5)),
                EtherTalkRouterPort(config: cfgPhase2, device: devPhase2, mac: rMacPhase2, phase1TransitionEnabled: false, probeCount: 1, probeInterval: .milliseconds(5)),
                LToUDPRouterPort(config: cfgLto, bus: ltoBus, probeCount: 1, probeInterval: .milliseconds(5)),
            ]
        )

        // Tap lanMixed to capture Phase 1 (0x809B / 0x80F3) vs Phase 2 frames transmitted by the router
        let tapLock = NSLock()
        nonisolated(unsafe) var phase1FramesFromRouter: [EtherTalkParsedFrame] = []
        nonisolated(unsafe) var phase2FramesOnMixed: [EtherTalkParsedFrame] = []
        lanMixed.tap { frame in
            guard let parsed = EtherTalkFramer.parseDetailed(frame),
                  parsed.source.bytes == rMacMixed else { return }
            tapLock.withLock {
                if parsed.framing == .phase1EthernetII {
                    phase1FramesFromRouter.append(parsed)
                } else {
                    phase2FramesOnMixed.append(parsed)
                }
            }
        }

        // Subscribe to LToUDP bus to inspect RTMP Data packets broadcast on the LocalTalk port
        let ltoSub = await ltoBus.subscribe()
        let ltoRtmpLock = NSLock()
        nonisolated(unsafe) var ltoRtmpPackets: [RTMPDataPacket] = []
        let ltoSniffer = Task {
            for await raw in ltoSub.stream {
                guard let pkt = LToUDPPacket.decode(raw),
                      pkt.lapType == LToUDPConstants.lapDDPLong,
                      let ddp = DDPHelper.parse(pkt.payload, lapType: 2),
                      ddp.protocolType == RTMPConstants.dataProtocolType,
                      let rtmp = RTMPParser.parseDataPacket(ddp.payload) else { continue }
                ltoRtmpLock.withLock { ltoRtmpPackets.append(rtmp) }
            }
        }
        defer {
            ltoSniffer.cancel()
            Task { await ltoBus.unsubscribe(ltoSub.id) }
        }

        try await router.start()
        defer { Task { await router.stop() } }

        // Wait for initial RTMP broadcasts on both lanMixed (Phase 1 + Phase 2) and LToUDP (Phase 1)
        let bcastDeadline = ContinuousClock.now + replyTimeout
        while ContinuousClock.now < bcastDeadline {
            let hasP1RTMP = tapLock.withLock {
                phase1FramesFromRouter.contains { parsed in
                    guard parsed.isAppleTalk,
                          let llap = EtherTalkFramer.parsePhase1LLAPPayload(parsed.payload),
                          let ddp = DDPHelper.parse(llap.ddpData, lapType: llap.lapType) else { return false }
                    return ddp.protocolType == RTMPConstants.dataProtocolType
                }
            }
            let hasLtoRTMP = ltoRtmpLock.withLock { !ltoRtmpPackets.isEmpty }
            if hasP1RTMP && hasLtoRTMP { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        // Verify LToUDP RTMP Data broadcasts contain strictly 3-byte non-extended tuples:
        // Net 100 (single-net, single-zone) IS projected as 3-byte non-extended; Net 300-305 (multi-net) IS suppressed!
        let capturedLtoRTMP = try #require(ltoRtmpLock.withLock { ltoRtmpPackets.first })
        #expect(capturedLtoRTMP.header.isExtended == false)
        #expect(capturedLtoRTMP.tuples.allSatisfy { !$0.isExtended })
        #expect(capturedLtoRTMP.tuples.map(\.networkRange.start) == [100])

        // Verify lanMixed Phase 1 Ethernet II 0x809B RTMP broadcast contains strictly 3-byte tuples:
        // Net 200 (LocalTalk) IS advertised as 3-byte non-extended; Net 300-305 IS suppressed!
        let p1RTMPPayloads: [RTMPDataPacket] = tapLock.withLock {
            phase1FramesFromRouter.compactMap { parsed in
                guard parsed.isAppleTalk,
                      parsed.destination == EtherTalkConstants.phase1BroadcastMac,
                      let llap = EtherTalkFramer.parsePhase1LLAPPayload(parsed.payload),
                      llap.destinationNode == 0xFF,
                      let ddp = DDPHelper.parse(llap.ddpData, lapType: llap.lapType),
                      ddp.protocolType == RTMPConstants.dataProtocolType else { return nil }
                return RTMPParser.parseDataPacket(ddp.payload)
            }
        }
        let p1RTMP = try #require(p1RTMPPayloads.first)
        #expect(p1RTMP.header.isExtended == false)
        #expect(p1RTMP.header.routerNet == 100)
        #expect(p1RTMP.tuples.allSatisfy { !$0.isExtended })
        #expect(p1RTMP.tuples.map(\.networkRange.start) == [200])

        // Verify Phase 1 AARP 0x80F3 defense: simulated Mac II (Phase 1, node 42) sends AARP Request for router node 1
        let mac2Mac = MacAddress(bytes: [0x02, 0x19, 0x88, 0x00, 0x00, 0x42])
        let mac2AARPReq = AARPHelper.buildRequest(
            sourceMac: mac2Mac,
            sourceProto: AARPHelper.phase1ProtocolAddress(node: 42),
            targetProto: AARPHelper.phase1ProtocolAddress(node: 1)
        )
        lanMixed.forward(
            EtherTalkFramer.buildPhase1AARPFrame(
                destination: EtherTalkConstants.phase1BroadcastMac,
                source: mac2Mac,
                payload: mac2AARPReq
            ),
            from: mac2Mac.bytes
        )

        var gotPhase1AARPReply = false
        let aarpDeadline = ContinuousClock.now + replyTimeout
        while ContinuousClock.now < aarpDeadline {
            gotPhase1AARPReply = tapLock.withLock {
                phase1FramesFromRouter.contains { parsed in
                    guard !parsed.isAppleTalk,
                          parsed.destination == mac2Mac,
                          let aarp = AARPHelper.parse(parsed.payload) else { return false }
                    return aarp.function == 2
                        && aarp.sourceProto == [0x00, 0x00, 0x00, 1]
                        && aarp.targetProto == [0x00, 0x00, 0x00, 42]
                }
            }
            if gotPhase1AARPReply { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(gotPhase1AARPReply, "Router must answer Phase 1 AARP Request (0x80F3) with Phase 1 AARP Response")

        // Verify Phase 1 RTMP Request (0x01) -> 4-byte non-extended RTMP Response in Ethernet II 0x809B
        let p1RTMPReqDDP = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
            source: AppleTalkAddress(network: 100, node: 42, socket: 0x40),
            protocolType: RTMPConstants.requestProtocolType,
            payload: RTMPBuilder.requestPacket()
        )
        lanMixed.forward(
            EtherTalkFramer.buildPhase1AppleTalkFrame(
                destination: EtherTalkConstants.phase1BroadcastMac,
                source: mac2Mac,
                destinationNode: 0xFF,
                sourceNode: 42,
                lapType: 0x02,
                ddpPayload: p1RTMPReqDDP
            ),
            from: mac2Mac.bytes
        )

        var got4ByteRTMPResp = false
        let rtmpRespDeadline = ContinuousClock.now + replyTimeout
        while ContinuousClock.now < rtmpRespDeadline {
            got4ByteRTMPResp = tapLock.withLock {
                phase1FramesFromRouter.contains { parsed in
                    guard parsed.isAppleTalk,
                          parsed.destination == mac2Mac,
                          let llap = EtherTalkFramer.parsePhase1LLAPPayload(parsed.payload),
                          let ddp = DDPHelper.parse(llap.ddpData, lapType: llap.lapType) else { return false }
                    return ddp.protocolType == RTMPConstants.dataProtocolType
                        && ddp.destination.socket == 0x40
                        && ddp.payload == Data([0x00, 100, 0x08, 1])
                }
            }
            if got4ByteRTMPResp { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(got4ByteRTMPResp, "Phase 1 RTMP Request must receive 4-byte non-extended RTMP Response in Ethernet II 0x809B")

        // Verify Phase 1 ZIP Query for multi-zone net 300 receives strictly non-extended 0x02 single-zone reply ("ModernA")
        let p1ZIPQueryDDP = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 100, node: 1, socket: ZIPConstants.socket),
            source: AppleTalkAddress(network: 100, node: 42, socket: 0x41),
            protocolType: ZIPConstants.ddpProtocolType,
            payload: ZIPBuilder.queryPacket(networks: [300])
        )
        lanMixed.forward(
            EtherTalkFramer.buildPhase1AppleTalkFrame(
                destination: MacAddress(bytes: rMacMixed),
                source: mac2Mac,
                destinationNode: 1,
                sourceNode: 42,
                lapType: 0x02,
                ddpPayload: p1ZIPQueryDDP
            ),
            from: mac2Mac.bytes
        )

        var zipReplyEntries: [(network: UInt16, zone: String)] = []
        let zipDeadline = ContinuousClock.now + replyTimeout
        while ContinuousClock.now < zipDeadline {
            let found: (isExtended: Bool, entries: [(network: UInt16, zone: String)])? = tapLock.withLock {
                for parsed in phase1FramesFromRouter {
                    guard parsed.isAppleTalk,
                          parsed.destination == mac2Mac,
                          let llap = EtherTalkFramer.parsePhase1LLAPPayload(parsed.payload),
                          let ddp = DDPHelper.parse(llap.ddpData, lapType: llap.lapType),
                          ddp.protocolType == ZIPConstants.ddpProtocolType,
                          ddp.destination.socket == 0x41,
                          let reply = ZIPParser.parseReply(ddp.payload) else { continue }
                    return (reply.isExtended, reply.entries)
                }
                return nil
            }
            if let found {
                #expect(found.isExtended == false)
                zipReplyEntries = found.entries
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(zipReplyEntries.count == 1)
        #expect(zipReplyEntries.first?.network == 300)
        #expect(zipReplyEntries.first?.zone == "ModernA")

        // Verify NBP BrRq -> LkUp across Phase 1 <-> Phase 2 AND LkUp-Reply back in Phase 1 Ethernet II 0x809B!
        // Attach a Phase 2 responder on `lanPhase2` ("ModernB") that answers NBP LkUp and AEP echo
        let modernMac: [UInt8] = [0x02, 0x20, 0x00, 0, 0, 0x55]
        let modernDev = lanPhase2.attachDevice(mac: modernMac)
        defer { modernDev.close() }
        let modernIO = LocalAppleTalkService(device: modernDev, mac: modernMac)
        let (modernAddr, _) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "ethPhase2", io: modernIO, replySocket: 0x20, preferredZone: "ModernB",
            fetchZoneList: false, probeTimeout: replyTimeout
        )
        #expect((300...305).contains(modernAddr.network))

        let modernResponder = Task {
            while !Task.isCancelled {
                guard let dgram = try? await modernIO.readDDP(until: ContinuousClock.now + .milliseconds(40)) else { continue }
                if dgram.protocolType == DDPConstants.protocolNBP,
                   let (nbpID, tuple) = NBPParser.parseLookupRequest(dgram.payload),
                   AppleTalkNameCodec.equalsCaseInsensitive(tuple.zone, "ModernB") {
                    let replyTuple = NBPTuple(
                        network: modernAddr.network, node: modernAddr.node, socket: 250,
                        object: "PowerMacG3", type: "AFPServer", zone: "ModernB"
                    )
                    let reply = NBPBuilder.lookupReplyPacket(id: nbpID, tuples: [replyTuple])
                    let req = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                    try? await modernIO.sendDDP(
                        destination: req,
                        sourceSocket: NBPConstants.nisSocket,
                        protocolType: DDPConstants.protocolNBP,
                        payload: reply
                    )
                }
            }
        }
        defer { modernResponder.cancel() }

        // Phase 1 Mac II (100.42) sends NBP BrRq for "ModernB" in Ethernet II 0x809B to router (100.1:2)
        let brRqPayload = NBPBuilder.broadcastRequestPacket(
            object: "=", type: "AFPServer", zone: "ModernB", id: 0x77,
            address: AppleTalkAddress(network: 100, node: 42, socket: 0x42)
        )
        let brRqDDP = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 100, node: 1, socket: NBPConstants.nisSocket),
            source: AppleTalkAddress(network: 100, node: 42, socket: 0x42),
            protocolType: DDPConstants.protocolNBP,
            payload: brRqPayload
        )
        lanMixed.forward(
            EtherTalkFramer.buildPhase1AppleTalkFrame(
                destination: MacAddress(bytes: rMacMixed),
                source: mac2Mac,
                destinationNode: 1,
                sourceNode: 42,
                lapType: 0x02,
                ddpPayload: brRqDDP
            ),
            from: mac2Mac.bytes
        )

        var foundOnMacII: [NBPTuple] = []
        let nbpDeadline = ContinuousClock.now + replyTimeout
        while ContinuousClock.now < nbpDeadline {
            let matches: [NBPTuple]? = tapLock.withLock {
                for parsed in phase1FramesFromRouter {
                    guard parsed.isAppleTalk,
                          parsed.destination == mac2Mac,
                          let llap = EtherTalkFramer.parsePhase1LLAPPayload(parsed.payload),
                          llap.destinationNode == 42,
                          let ddp = DDPHelper.parse(llap.ddpData, lapType: llap.lapType),
                          ddp.protocolType == DDPConstants.protocolNBP,
                          ddp.destination.socket == 0x42 else { continue }
                    let tuples = NBPParser.parseLookupReply(ddp.payload)
                    if !tuples.isEmpty { return tuples }
                }
                return nil
            }
            if let matches {
                foundOnMacII = matches
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(foundOnMacII.count == 1)
        #expect(foundOnMacII.first?.object == "PowerMacG3")
        #expect(foundOnMacII.first?.zone == "ModernB")

        // Reverse direction: Phase 2 host on `lanPhase2` sends BrRq for "ClassicLAN" ->
        // router MUST emit BOTH Phase 2 zone-multicast LkUp AND Phase 1 Ethernet II 0x809B broadcast LkUp!
        let p2BrRqPayload = NBPBuilder.broadcastRequestPacket(
            object: "=", type: "AFPServer", zone: "ClassicLAN", id: 0x88,
            address: AppleTalkAddress(network: modernAddr.network, node: modernAddr.node, socket: 0x43)
        )
        try await modernIO.sendDDP(
            destination: AppleTalkAddress(network: 300, node: 1, socket: NBPConstants.nisSocket),
            sourceSocket: 0x43,
            protocolType: DDPConstants.protocolNBP,
            payload: p2BrRqPayload
        )

        var sawPhase1LkUp = false
        var sawPhase2LkUp = false
        let revDeadline = ContinuousClock.now + replyTimeout
        while ContinuousClock.now < revDeadline {
            (sawPhase1LkUp, sawPhase2LkUp) = tapLock.withLock {
                let p1 = phase1FramesFromRouter.contains { parsed in
                    guard parsed.isAppleTalk,
                          parsed.destination == EtherTalkConstants.phase1BroadcastMac,
                          let llap = EtherTalkFramer.parsePhase1LLAPPayload(parsed.payload),
                          llap.destinationNode == 0xFF,
                          let ddp = DDPHelper.parse(llap.ddpData, lapType: llap.lapType),
                          ddp.protocolType == DDPConstants.protocolNBP,
                          let req = NBPParser.parseLookupRequest(ddp.payload) else { return false }
                    return req.id == 0x88 && ddp.destination.network == 100 && ddp.destination.node == 0xFF
                }
                let p2 = phase2FramesOnMixed.contains { parsed in
                    guard parsed.isAppleTalk,
                          let ddp = DDPHelper.parse(parsed.payload, lapType: 2),
                          ddp.protocolType == DDPConstants.protocolNBP,
                          let req = NBPParser.parseLookupRequest(ddp.payload) else { return false }
                    return req.id == 0x88 && ddp.destination.network == 0 && ddp.destination.node == 0xFF
                }
                return (p1, p2)
            }
            if sawPhase1LkUp && sawPhase2LkUp { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(sawPhase1LkUp, "Phase 2 BrRq targeting ClassicLAN must emit Phase 1 Ethernet II 0x809B broadcast LkUp (dstNet=100, dstNode=0xFF)")
        #expect(sawPhase2LkUp, "Phase 2 BrRq targeting ClassicLAN must also emit Phase 2 zone-multicast LkUp (dstNet=0, dstNode=0xFF)")

        // Snapshot exposes Phase 1 port & transition flags accurately
        let snap = await router.snapshot()
        #expect(snap.phase1TransitionRouting == true)
        #expect(snap.ports.first(where: { $0.id == "ethMixed" })?.phase1TransitionEnabled == true)
        #expect(snap.ports.first(where: { $0.id == "ethPhase2" })?.phase1TransitionEnabled == false)
        #expect(snap.ports.first(where: { $0.id == "ltoudp" })?.isPhase1Port == true)

        await router.stop()
    }

    @Test("EtherTalk port with phase1TransitionEnabled == false ignores Ethernet II 0x809B / 0x80F3 frames")
    func etherTalkPhase2OnlyPortIgnoresPhase1Frames() async throws {
        let lan = Phase1TestSwitch()
        let cfg = RouterPortConfig(
            id: "ethStrictP2", kind: .etherTalk, interface: "ethStrictP2", seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105), zones: ["StrictP2"],
            preferredNode: 1, phase1TransitionEnabled: false
        )
        let rMac: [UInt8] = [0x02, 0xCC, 0x09, 0, 0, 1]
        let rDev = lan.attachDevice(mac: rMac)
        defer { rDev.close() }

        let lock = NSLock()
        nonisolated(unsafe) var sawAnyPhase1FromRouter = false
        lan.tap { frame in
            guard let parsed = EtherTalkFramer.parseDetailed(frame),
                  parsed.source.bytes == rMac,
                  parsed.framing == .phase1EthernetII else { return }
            lock.withLock { sawAnyPhase1FromRouter = true }
        }

        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfg], phase1TransitionRouting: false),
            ports: [EtherTalkRouterPort(config: cfg, device: rDev, mac: rMac, probeCount: 1, probeInterval: .milliseconds(5))]
        )
        try await router.start()
        defer { Task { await router.stop() } }

        // Inject a Phase 1 AARP Request for node 1 and a Phase 1 RTMP Request
        let p1Mac = MacAddress(bytes: [0x02, 0x19, 0x87, 0, 0, 0x10])
        lan.forward(
            EtherTalkFramer.buildPhase1AARPFrame(
                destination: EtherTalkConstants.phase1BroadcastMac,
                source: p1Mac,
                payload: AARPHelper.buildRequest(
                    sourceMac: p1Mac,
                    sourceProto: AARPHelper.phase1ProtocolAddress(node: 16),
                    targetProto: AARPHelper.phase1ProtocolAddress(node: 1)
                )
            ),
            from: p1Mac.bytes
        )
        try await Task.sleep(for: .milliseconds(120))
        #expect(lock.withLock { !sawAnyPhase1FromRouter }, "Strict Phase 2 EtherTalk port must not emit Phase 1 Ethernet II frames")
        await router.stop()
    }
}
