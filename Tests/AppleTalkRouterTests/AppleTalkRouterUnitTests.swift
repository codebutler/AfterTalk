// AppleTalkRouterUnitTests.swift
// AppleTalkRouterTests
//
// Unit tests for CLI port spec parsing, DDP checksum/hop count, RTMP routing table
// (split horizon, aging, notify neighbor, overlap rejection), and ZIP ZIT
// (GetNetInfo flags, ZIP Reply / ExtendedReply reassembly, ATP pagination).

import Foundation
import Testing
import AppleTalkCore
@testable import AppleTalkRouter

@Suite("AppleTalk Router Unit Tests")
struct AppleTalkRouterUnitTests {

    // MARK: - CLI Spec Parsing & Validation

    @Test("Parse EtherTalk, LToUDP, non-seed, soft-seed, and AURP CLI specs")
    func parseCLISpecs() throws {
        let eth = try RouterPortConfig.parseCLISpec("vmenet0:100-105:Engineering,QA")
        #expect(eth.kind == .etherTalk)
        #expect(eth.interface == "vmenet0")
        #expect(eth.seedMode == .seed)
        #expect(eth.networkRange == AppleTalkNetworkRange(start: 100, end: 105))
        #expect(eth.zones == ["Engineering", "QA"])
        #expect(eth.effectiveDefaultZone == "Engineering")

        let lto = try RouterPortConfig.parseCLISpec("ltoudp:200-200:LocalTalk")
        #expect(lto.kind == .ltoUDP)
        #expect(lto.isExtended == false)
        #expect(lto.networkRange == AppleTalkNetworkRange(start: 200, end: 200))
        #expect(lto.zones == ["LocalTalk"])

        let nonSeed = try RouterPortConfig.parseCLISpec("en0:nonseed")
        #expect(nonSeed.seedMode == .nonSeed)
        #expect(nonSeed.networkRange == nil)

        let softSeed = try RouterPortConfig.parseCLISpec("en1:softseed:300-305:Lab")
        #expect(softSeed.seedMode == .softSeed)
        #expect(softSeed.networkRange == AppleTalkNetworkRange(start: 300, end: 305))
        #expect(softSeed.zones == ["Lab"])

        let aurp = try RouterPortConfig.parseAURPPeerSpec("air.example.com:387", localPort: 1387)
        #expect(aurp.kind == .aurp)
        #expect(aurp.interface == "air.example.com:387")
        #expect(aurp.localPort == 1387)

        let ttSeed = try RouterPortConfig.parseCLISpec("tashtalk@/dev/cu.usbserial-FT1234:300:LocalTalk")
        #expect(ttSeed.kind == .tashTalk)
        #expect(ttSeed.isExtended == false)
        #expect(ttSeed.interface == "/dev/cu.usbserial-FT1234")
        #expect(ttSeed.networkRange == AppleTalkNetworkRange(start: 300, end: 300))
        #expect(ttSeed.zones == ["LocalTalk"])

        let ttShorthand = try RouterPortConfig.parseCLISpec("/dev/ttyUSB0:301:PhoneNET")
        #expect(ttShorthand.kind == .tashTalk)
        #expect(ttShorthand.interface == "/dev/ttyUSB0")
        #expect(ttShorthand.networkRange == AppleTalkNetworkRange(start: 301, end: 301))

        let ttNonSeed = try RouterPortConfig.parseCLISpec("tashtalk@/dev/ttyUSB0:nonseed")
        #expect(ttNonSeed.kind == .tashTalk)
        #expect(ttNonSeed.seedMode == .nonSeed)

        let udpSeed = try RouterPortConfig.parseCLISpec("udp://127.0.0.1:15000:100-105:ZoneA,ZoneA2")
        #expect(udpSeed.kind == .udpEthernet)
        #expect(udpSeed.kind.rawValue == "udp-eth")
        #expect(udpSeed.kind.displayName == "UDP Ethernet (QEMU)")
        #expect(udpSeed.kind.isExterior == false)
        #expect(udpSeed.isExtended == true)
        #expect(udpSeed.interface == "udp://127.0.0.1:15000")
        #expect(udpSeed.seedMode == .seed)
        #expect(udpSeed.networkRange == AppleTalkNetworkRange(start: 100, end: 105))
        #expect(udpSeed.zones == ["ZoneA", "ZoneA2"])

        let udpAlias = try RouterPortConfig.parseCLISpec("udp-eth://127.0.0.1:15002:110-115:QEMU")
        #expect(udpAlias.kind == .udpEthernet)
        #expect(udpAlias.interface == "udp-eth://127.0.0.1:15002")
        #expect(udpAlias.networkRange == AppleTalkNetworkRange(start: 110, end: 115))
        #expect(udpAlias.zones == ["QEMU"])

        let udpAtShorthand = try RouterPortConfig.parseCLISpec("udp-eth@127.0.0.1:15003:120-125:QEMU")
        #expect(udpAtShorthand.kind == .udpEthernet)
        #expect(udpAtShorthand.interface == "udp://127.0.0.1:15003")
        #expect(udpAtShorthand.networkRange == AppleTalkNetworkRange(start: 120, end: 125))

        let udpNonSeed = try RouterPortConfig.parseCLISpec("udp://127.0.0.1:15001:nonseed")
        #expect(udpNonSeed.kind == .udpEthernet)
        #expect(udpNonSeed.interface == "udp://127.0.0.1:15001")
        #expect(udpNonSeed.seedMode == .nonSeed)

        let udpLocalRemote = try RouterPortConfig.parseCLISpec("udp://127.0.0.1:15010@127.0.0.1:15000:200-205:ZoneB")
        #expect(udpLocalRemote.kind == .udpEthernet)
        #expect(udpLocalRemote.interface == "udp://127.0.0.1:15010@127.0.0.1:15000")
        #expect(udpLocalRemote.networkRange == AppleTalkNetworkRange(start: 200, end: 205))
        #expect(udpLocalRemote.zones == ["ZoneB"])

        let udpShorthand = try RouterPortConfig.parseCLISpec("udp://127.0.0.1:15011@15000:softseed:210-215:Lab")
        #expect(udpShorthand.kind == .udpEthernet)
        #expect(udpShorthand.interface == "udp://127.0.0.1:15011@15000")
        #expect(udpShorthand.seedMode == .softSeed)
        #expect(udpShorthand.networkRange == AppleTalkNetworkRange(start: 210, end: 215))
    }

    @Test("Reject invalid LToUDP/TashTalk multi-net range, multi-zone LocalTalk, and overlapping port ranges")
    func validateInvalidConfigs() throws {
        #expect(throws: RouterConfigError.self) {
            _ = try RouterPortConfig.parseCLISpec("ltoudp:200-205:LocalTalk")
        }
        #expect(throws: RouterConfigError.self) {
            _ = try RouterPortConfig.parseCLISpec("tashtalk@/dev/ttyUSB0:300-305:LocalTalk")
        }
        // Non-extended LocalTalk networks allow exactly one zone (Inside AppleTalk Ch. 8 p. 8-4).
        #expect(throws: RouterConfigError.tooManyNonExtendedZones("ltoudp")) {
            _ = try RouterPortConfig.parseCLISpec("ltoudp:200:AfterTalk,Extra")
        }
        #expect(throws: RouterConfigError.tooManyNonExtendedZones("tashtalk:ttyUSB0")) {
            _ = try RouterPortConfig.parseCLISpec("tashtalk@/dev/ttyUSB0:300:AfterTalk,Extra")
        }

        // Multiple ports with disjoint network ranges MAY share the same zone name
        // (Inside AppleTalk Ch. 7 p. 7-10 & Ch. 8 p. 8-4).
        let sharedEth = try RouterPortConfig.parseCLISpec("en0:softseed:100-105:AfterTalk")
        let sharedLto = try RouterPortConfig.parseCLISpec("ltoudp:softseed:200:AfterTalk")
        let sharedTT = try RouterPortConfig.parseCLISpec("tashtalk@/dev/ttyUSB0:softseed:300:AfterTalk")
        try AppleTalkRouterConfig(ports: [sharedEth, sharedLto, sharedTT]).validate()

        let p1 = try RouterPortConfig.parseCLISpec("en0:100-110:ZoneA")
        let p2 = try RouterPortConfig.parseCLISpec("en1:105-115:ZoneB")
        let cfg = AppleTalkRouterConfig(ports: [p1, p2])
        #expect(throws: RouterConfigError.overlappingRanges("en0", "en1")) {
            try cfg.validate()
        }
    }

    // MARK: - DDP Checksum & Hop Count

    @Test("DDP checksum is invariant under hop-count increment and rejects corruption")
    func ddpChecksumAndHopCount() throws {
        let src = AppleTalkAddress(network: 100, node: 42, socket: 128)
        let dst = AppleTalkAddress(network: 200, node: 10, socket: 250)
        let payload = Data("AppleTalk DDP Checksum Test".utf8)

        let raw0 = DDPHelper.buildLongHeader(destination: dst, source: src, protocolType: 3, payload: payload, hopCount: 0)
        let cksum = DDPHelper.computeChecksum(forLongPacket: raw0)
        #expect(cksum != 0)

        let withCksum = DDPHelper.buildLongHeader(destination: dst, source: src, protocolType: 3, payload: payload, hopCount: 0, checksum: cksum)
        let parsed0 = try #require(DDPHelper.parse(withCksum, lapType: 2))
        #expect(parsed0.hopCount == 0)
        #expect(parsed0.checksum == cksum)
        #expect(DDPHelper.verifyChecksum(parsed0))

        // Incrementing hop count to 7 keeps checksum identical (checksum begins at byte 4)
        let forwarded = DDPHelper.buildLongHeader(destination: dst, source: src, protocolType: 3, payload: payload, hopCount: 7, checksum: cksum)
        let parsed7 = try #require(DDPHelper.parse(forwarded, lapType: 2))
        #expect(parsed7.hopCount == 7)
        #expect(DDPHelper.verifyChecksum(parsed7))

        // Corrupting a payload byte causes verification to fail
        var corrupted = forwarded
        corrupted[corrupted.count - 1] ^= 0xFF
        let parsedBad = try #require(DDPHelper.parse(corrupted, lapType: 2))
        #expect(!DDPHelper.verifyChecksum(parsedBad))
    }

    // MARK: - RTMP Multi-Tuple Codec & Routing Table

    @Test("RTMP multi-tuple packet encoding/decoding splits cleanly at 586-byte DDP limit")
    func rtmpMultiPacketEncoding() throws {
        var tuples: [RTMPRouteTuple] = []
        for i in 0..<120 {
            let base = UInt16(1000 + i * 2)
            tuples.append(RTMPRouteTuple(
                networkRange: AppleTalkNetworkRange(start: base, end: base + 1),
                distance: UInt8(i % 14),
                isExtended: true
            ))
        }
        let packets = RTMPBuilder.dataPackets(
            routerNet: 100,
            routerNode: 1,
            portRange: AppleTalkNetworkRange(start: 100, end: 105),
            isExtended: true,
            tuples: tuples
        )
        #expect(packets.count == 2)
        for pkt in packets {
            #expect(pkt.count <= RTMPConstants.maxDDPPayload)
        }

        var decoded: [RTMPRouteTuple] = []
        for pkt in packets {
            let parsed = try #require(RTMPParser.parseDataPacket(pkt))
            #expect(parsed.header.routerNet == 100)
            #expect(parsed.header.networkRange == AppleTalkNetworkRange(start: 100, end: 105))
            decoded.append(contentsOf: parsed.tuples)
        }
        #expect(decoded == tuples)
    }

    @Test("RTMP split horizon, Notify Neighbor (distance 31), overlap rejection, and route aging")
    func rtmpSplitHorizonAndAging() {
        var table = RoutingTable()
        table.addDirectlyConnected(range: AppleTalkNetworkRange(start: 100, end: 105), portID: "portA", isExtended: true)
        table.addDirectlyConnected(range: AppleTalkNetworkRange(start: 200, end: 200), portID: "portB", isExtended: false)

        let peer = AppleTalkAddress(network: 100, node: 254, socket: 0)
        let incoming = [
            RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 300, end: 305), distance: 1, isExtended: true),
            // Overlapping with 100-105 -> must be ignored
            RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 102, end: 108), distance: 0, isExtended: true),
            // Distance 15 -> unreachable (15+1 = 16), must not be added
            RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: 400, end: 405), distance: 15, isExtended: true),
        ]
        let delta = table.processRTMPData(tuples: incoming, fromPort: "portA", sender: peer)
        #expect(delta.added == [AppleTalkNetworkRange(start: 300, end: 305)])
        #expect(table.lookup(network: 302)?.distance == 2)
        #expect(table.lookup(network: 400) == nil)

        // Split horizon on portA: omits portA's direct route (100-105) AND 300-305 (learned on portA)
        let outA = table.tuplesForBroadcast(outPort: "portA", splitHorizon: true)
        #expect(outA.map(\.networkRange) == [AppleTalkNetworkRange(start: 200, end: 200)])

        // Split horizon on portB: includes 100-105 (hops 0) and 300-305 (hops 2), omits 200-200
        let outB = table.tuplesForBroadcast(outPort: "portB", splitHorizon: true)
        #expect(outB.map(\.networkRange) == [
            AppleTalkNetworkRange(start: 100, end: 105),
            AppleTalkNetworkRange(start: 300, end: 305),
        ])

        // Route aging: Good -> Suspect -> Bad0 -> Bad1 -> Deleted (direct routes never age!)
        #expect(table.ageRoutes().isEmpty)
        #expect(table.entry(forExactRange: AppleTalkNetworkRange(start: 300, end: 305))?.state == .suspect)
        #expect(table.entry(forExactRange: AppleTalkNetworkRange(start: 100, end: 105))?.state == .good)

        #expect(table.ageRoutes().isEmpty)
        #expect(table.entry(forExactRange: AppleTalkNetworkRange(start: 300, end: 305))?.state == .bad0)

        // Notify Neighbor: Bad routes advertised with distance 31 on other ports
        let outBWithBad = table.tuplesForBroadcast(outPort: "portB", splitHorizon: true)
        let badTuple = outBWithBad.first { $0.networkRange.start == 300 }
        #expect(badTuple?.distance == RTMPConstants.badDistance)

        #expect(table.ageRoutes().isEmpty)
        #expect(table.entry(forExactRange: AppleTalkNetworkRange(start: 300, end: 305))?.state == .bad1)

        let deleted = table.ageRoutes()
        #expect(deleted == [AppleTalkNetworkRange(start: 300, end: 305)])
        #expect(table.lookup(network: 300, includeBad: true) == nil)
        // Direct routes still intact
        #expect(table.lookup(network: 100)?.distance == 0)
        #expect(table.lookup(network: 200)?.distance == 0)
    }

    @Test("processRTMPData reports added, distance change, and an empty delta on an unchanged replay")
    func rtmpDataDeltaReportsChange() {
        var table = RoutingTable()
        table.addDirectlyConnected(range: AppleTalkNetworkRange(start: 100, end: 100), portID: "portA", isExtended: false)
        let peer = AppleTalkAddress(network: 100, node: 254, socket: 0)
        func tuples(distance: UInt8) -> [RTMPRouteTuple] {
            (0..<50).map { RTMPRouteTuple(networkRange: AppleTalkNetworkRange(start: UInt16(300 + $0), end: UInt16(300 + $0)), distance: distance, isExtended: false) }
        }

        // First broadcast installs every route; none of a 50-tuple ("multi-packet") set is dropped.
        let first = table.processRTMPData(tuples: tuples(distance: 2), fromPort: "portA", sender: peer)
        #expect(first.added.count == 50)
        #expect(!first.isEmpty)
        for start in 300..<350 { #expect(table.lookup(network: UInt16(start))?.distance == 3) }

        // Replaying the identical broadcast changes nothing: the delta is empty, so the caller can
        // skip the O(table) indirect-route reconciliation without losing any route.
        let replay = table.processRTMPData(tuples: tuples(distance: 2), fromPort: "portA", sender: peer)
        #expect(replay.isEmpty)
        #expect(replay.added.isEmpty && replay.removed.isEmpty && !replay.changed)
        #expect(table.entries.count == 51)

        // A better metric for the same routes is a real change: `changed`, not empty.
        let closer = table.processRTMPData(tuples: tuples(distance: 1), fromPort: "portA", sender: peer)
        #expect(closer.changed)
        #expect(!closer.isEmpty)
        #expect(table.lookup(network: 300)?.distance == 2)
    }

    @Test("processRTMPData reports an equal-cost takeover that only moves a route's source port")
    func rtmpDataDeltaReportsEqualCostPortTakeover() {
        // A network learned through one neighbour at distance 2, then offered at the SAME resulting
        // distance by a neighbour on a different port. The route's distance does not change, but its
        // source port does — which changes what is exportable to AURP tunnel peers. The delta must
        // report a change so the caller runs the indirect-route reconciliation. (Devin review, PR 697.)
        var table = RoutingTable()
        let range = AppleTalkNetworkRange(start: 500, end: 500)
        let peerA = AppleTalkAddress(network: 10, node: 1, socket: 0)
        let peerB = AppleTalkAddress(network: 20, node: 1, socket: 0)
        let viaA = table.processRTMPData(tuples: [RTMPRouteTuple(networkRange: range, distance: 1, isExtended: false)], fromPort: "portA", sender: peerA)
        #expect(viaA.added.count == 1)
        #expect(table.entry(forExactRange: range)?.portID == "portA")

        // Same resulting distance (1 + 1 == 2) from a different port: distance unchanged, port changes.
        let takeover = table.processRTMPData(tuples: [RTMPRouteTuple(networkRange: range, distance: 1, isExtended: false)], fromPort: "portB", sender: peerB)
        #expect(takeover.added.isEmpty && takeover.removed.isEmpty)
        #expect(takeover.changed)
        #expect(!takeover.isEmpty)
        #expect(table.entry(forExactRange: range)?.portID == "portB")

        // Replaying that same offer now changes nothing.
        let replay = table.processRTMPData(tuples: [RTMPRouteTuple(networkRange: range, distance: 1, isExtended: false)], fromPort: "portB", sender: peerB)
        #expect(replay.isEmpty)
    }

    @Test("processRTMPData reports a state change when a route is poisoned without a distance change")
    func rtmpDataDeltaReportsPoisonStateChange() {
        // A neighbour poisons (Notify Neighbor, distance 31) a route it previously advertised. The
        // distance is unchanged but the route goes Good -> Bad; the caller (and restoreExteriorRoutes)
        // must be able to see that something changed so a waiting exterior offer can take over and the
        // AURP reconciliation runs. (Devin review, PR 697.)
        var table = RoutingTable()
        let range = AppleTalkNetworkRange(start: 600, end: 600)
        let peer = AppleTalkAddress(network: 30, node: 1, socket: 0)
        _ = table.processRTMPData(tuples: [RTMPRouteTuple(networkRange: range, distance: 1, isExtended: false)], fromPort: "portA", sender: peer)
        #expect(table.entry(forExactRange: range)?.state == .good)

        let poison = table.processRTMPData(tuples: [RTMPRouteTuple(networkRange: range, distance: RTMPConstants.badDistance, isExtended: false)], fromPort: "portA", sender: peer)
        #expect(poison.changed)
        #expect(!poison.isEmpty)
        #expect(table.entry(forExactRange: range)?.state == .bad0)

        // A second poison of an already-bad route changes nothing.
        let again = table.processRTMPData(tuples: [RTMPRouteTuple(networkRange: range, distance: RTMPConstants.badDistance, isExtended: false)], fromPort: "portA", sender: peer)
        #expect(again.isEmpty)
    }

    // MARK: - ZIP ZIT, GetNetInfo, ExtendedReply & ATP Pagination

    @Test("ZIP GetNetInfo flags, zone multicast hash, and ExtendedReply reassembly")
    func zipGetNetInfoAndExtendedReply() throws {
        var zit = ZoneInformationTable()
        let rangeA = AppleTalkNetworkRange(start: 100, end: 105)
        zit.setCompleteZones(for: rangeA, zones: ["Engineering", "QA"], defaultZone: "Engineering")

        // Valid zone request (case-insensitive)
        let validRaw = try #require(zit.buildGetNetInfoReply(for: rangeA, requestedZone: "qa", supportsMulticast: true))
        let validReply = try #require(ZIPParser.parseGetNetInfoReply(validRaw))
        #expect(!validReply.zoneInvalid)
        #expect(!validReply.onlyOneZone)
        #expect(!validReply.useBroadcast)
        #expect(validReply.multicastAddress == ZIPZoneMulticast.ethernetAddress(for: "QA"))
        #expect(validReply.defaultZoneName == nil)

        // Invalid zone request -> ZoneInvalid + default zone + default zone multicast MAC
        let invalidRaw = try #require(zit.buildGetNetInfoReply(for: rangeA, requestedZone: "Unknown", supportsMulticast: true))
        let invalidReply = try #require(ZIPParser.parseGetNetInfoReply(invalidRaw))
        #expect(invalidReply.zoneInvalid)
        #expect(invalidReply.defaultZoneName == "Engineering")
        #expect(invalidReply.multicastAddress == ZIPZoneMulticast.ethernetAddress(for: "Engineering"))

        // Multi-packet ZIP ExtendedReply reassembly for remote network 500
        let range500 = AppleTalkNetworkRange(start: 500, end: 510)
        zit.ensureNetwork(range500)
        #expect(zit.incompleteNetworks() == [500])

        let manyZones = (1...35).map { String(format: "ExtendedZoneNameNumber%02d", $0) }
        let extPackets = ZIPBuilder.replyPackets(networkZones: [(network: 500, zones: manyZones)])
        #expect(extPackets.count >= 2)

        // First packet alone must NOT mark the entry complete
        let firstParsed = try #require(ZIPParser.parseReply(extPackets[0]))
        #expect(firstParsed.isExtended)
        #expect(Int(firstParsed.countField) == manyZones.count)
        zit.ingestZIPReply(isExtended: firstParsed.isExtended, countField: firstParsed.countField, entries: firstParsed.entries)
        #expect(zit.entry(for: range500)?.isComplete == false)
        #expect(zit.networks(inZone: manyZones[0]).isEmpty)

        // Feed remaining packets -> becomes complete!
        for pkt in extPackets.dropFirst() {
            let p = try #require(ZIPParser.parseReply(pkt))
            zit.ingestZIPReply(isExtended: p.isExtended, countField: p.countField, entries: p.entries)
        }
        #expect(zit.entry(for: range500)?.isComplete == true)
        #expect(zit.networks(inZone: manyZones[0]) == [range500])

        // Paginated ATP GetZoneList must paginate cleanly within 578-byte ATP packets
        var collected: [String] = []
        var startIdx: UInt16 = 1
        var pages = 0
        while pages < 10 {
            pages += 1
            let respRaw = try #require(zit.buildATPZoneReply(
                function: ZIPConstants.atpGetZoneList,
                transactionID: UInt16(pages),
                startIndex: startIdx,
                portRange: rangeA,
                isExtendedPort: true
            ))
            #expect(respRaw.count <= 8 + ZIPConstants.maxATPDataPayload)
            let parsed = try #require(ZIPParser.parseATPQueryReply(respRaw))
            collected.append(contentsOf: parsed.zones)
            if parsed.isLastPacket { break }
            startIdx += parsed.count
        }
        #expect(pages >= 2)
        #expect(collected.count == manyZones.count + 2)
    }

    @Test("EtherTalkRouterPort open completes without starving actor on non-blocking RawFrameDevice")
    func etherTalkPortNonBlockingDeviceDoesNotHang() async throws {
        final class NonBlockingEmptyDevice: RawFrameDevice, @unchecked Sendable {
            func readFrames() throws -> [Data] { [] }
            func writeFrame(_ frame: Data) throws {}
            func close() {}
            // Uses default RawFrameDevice.waitForFrames(until:) which returns false immediately
        }

        let cfg = RouterPortConfig(
            id: "en0",
            kind: .etherTalk,
            interface: "en0",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            zones: ["Engineering"],
            preferredNode: 1
        )
        let port = EtherTalkRouterPort(
            config: cfg,
            device: NonBlockingEmptyDevice(),
            mac: [0x02, 0x00, 0x00, 0x00, 0x00, 0x01],
            probeCount: 3,
            probeInterval: .milliseconds(5)
        )

        let addr = try await port.open(
            onPacket: { _ in },
            onExteriorEvent: { _ in },
            exportRoutesAndZones: { ([], [:]) }
        )
        #expect(addr.network == 100)
        #expect(addr.node == 1)
        await port.close()
    }

    #if !os(WASI)
    @Test("AURPRouterPort open times out cleanly when peer does not respond")
    func aurpPortUnreachablePeerDoesNotHang() async throws {
        final class SilentWireLink: AURPWireLink, @unchecked Sendable {
            func open(onPacket: @escaping @Sendable (Data) -> Void) async throws -> (localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier) {
                (.ipv4(127, 0, 0, 1), .ipv4(192, 0, 2, 1))
            }
            func send(_ data: Data) async throws {}
            func close() async {}
        }

        let cfg = RouterPortConfig(
            id: "aurp:unreachable",
            kind: .aurp,
            interface: "192.0.2.1:387",
            seedMode: .nonSeed
        )
        let port = AURPRouterPort(
            config: cfg,
            link: SilentWireLink(),
            handshakeTimeout: .seconds(3600)
        )

        // Returns at once, so that the router's other ports open.
        _ = try await port.open(
            onPacket: { _ in },
            onExteriorEvent: { _ in },
            exportRoutesAndZones: { ([], [:]) }
        )
        await port.close()
    }

    @Test("A port that may only take free networks waits for a tunnel's first routes, but not for ever")
    func freeNetworksAfterTunnel() async throws {
        final class SilentWireLink: AURPWireLink, @unchecked Sendable {
            func open(onPacket: @escaping @Sendable (Data) -> Void) async throws -> (localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier) {
                (.ipv4(127, 0, 0, 1), .ipv4(192, 0, 2, 1))
            }
            func send(_ data: Data) async throws {}
            func close() async {}
        }
        func port(timeout: Duration) async throws -> AURPRouterPort {
            let port = AURPRouterPort(
                config: RouterPortConfig(id: "aurp:silent", kind: .aurp, interface: "192.0.2.1:387", seedMode: .nonSeed),
                link: SilentWireLink(), handshakeTimeout: timeout
            )
            _ = try await port.open(onPacket: { _ in }, onExteriorEvent: { _ in }, exportRoutesAndZones: { ([], [:]) })
            return port
        }
        let quick = try await port(timeout: .milliseconds(50))
        await quick.waitForFirstRoutes()
        await quick.waitForFirstRoutes()
        await quick.close()

        // Closing the port ends the wait too.
        let slow = try await port(timeout: .seconds(3600))
        let waiting = Task { await slow.waitForFirstRoutes() }
        try await Task.sleep(for: .milliseconds(50))
        await slow.close()
        await waiting.value
    }

    @Test("A passive AURP port sends data under the name that its peer calls it")
    func aurpPassiveDomainIdentifier() async throws {
        actor Wire: AURPWireLink {
            private var deliver: (@Sendable (Data) -> Void)?
            private(set) var sent: [Data] = []
            func open(onPacket: @escaping @Sendable (Data) -> Void) async throws -> (localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier) {
                deliver = onPacket
                return (.ipv4(127, 0, 0, 1), .null)
            }
            func send(_ data: Data) async throws { sent.append(data) }
            func close() async {}
            func receive(_ packet: AURPPacket) { deliver?(packet.encode()) }
        }
        let wire = Wire()
        let port = AURPRouterPort(
            config: RouterPortConfig(id: "aurp:any", kind: .aurp, interface: "0.0.0.0:387", seedMode: .nonSeed), link: wire
        )
        _ = try await port.open(onPacket: { _ in }, onExteriorEvent: { _ in }, exportRoutesAndZones: { ([], [:]) })
        await wire.receive(.routing(
            destinationDI: .ipv4(192, 168, 1, 5), sourceDI: .ipv4(192, 168, 1, 9), connectionID: 5, sequenceNumber: 0,
            flags: [], command: .openReq(version: 1, options: [])
        ))
        for _ in 0..<500 where await wire.sent.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try await port.sendDDP(
            DDPDatagram(
                source: AppleTalkAddress(network: 100, node: 1, socket: 4),
                destination: AppleTalkAddress(network: 200, node: 2, socket: 4), protocolType: 4, payload: Data([1])
            ),
            target: .broadcast
        )
        let last = try #require(await wire.sent.last.flatMap(AURPPacket.decode))
        #expect(last.domainHeader.sourceDI == .ipv4(192, 168, 1, 5))
        #expect(last.domainHeader.destinationDI == .ipv4(192, 168, 1, 9))
        await port.close()
    }
    #endif

    @Test("RouterSnapshot stopped state and RouteTableEntrySnapshot display formatting")
    func testRouterSnapshotModels() {
        #expect(RouterSnapshot.stopped.isRunning == false)
        #expect(RouterSnapshot.stopped.ports.isEmpty)
        #expect(RouterSnapshot.stopped.routes.isEmpty)
        #expect(RouterSnapshot.stopped.zones.isEmpty)

        let directRange = RouteTableEntrySnapshot(
            networkRange: AppleTalkNetworkRange(start: 100, end: 105),
            portID: "en0",
            nextHop: nil,
            hops: 0,
            state: .good,
            isExtended: true,
            zones: ["Engineering", "QA"]
        )
        #expect(directRange.networkDisplay == "100-105")
        #expect(directRange.nextHopDisplay == "Direct")

        let remoteSingle = RouteTableEntrySnapshot(
            networkRange: AppleTalkNetworkRange(start: 200, end: 200),
            portID: "en0",
            nextHop: AppleTalkAddress(network: 100, node: 254, socket: 0),
            hops: 1,
            state: .suspect,
            isExtended: false,
            zones: ["LocalTalk"]
        )
        #expect(remoteSingle.networkDisplay == "200")
        #expect(remoteSingle.nextHopDisplay == "100.254")

        let zipEntry = ZoneTableEntrySnapshot(
            zoneName: "Engineering",
            networks: [AppleTalkNetworkRange(start: 100, end: 105)],
            portIDs: ["en0"]
        )
        let active = RouterSnapshot(
            isRunning: true,
            startedAt: Date(),
            ports: [],
            routes: [directRange, remoteSingle],
            zones: [zipEntry],
            stats: RouterStatsSnapshot(totalForwarded: 42, totalDropped: 1, totalLocalDelivered: 10)
        )
        #expect(active.isRunning)
        #expect(active.routes.count == 2)
        #expect(active.zones == [zipEntry])
        #expect(active.stats.totalForwarded == 42)
    }

    @Test("Non-seed / soft-seed initial discovery probe sends AIR 3.0.1 RTMP RDR 0x02 (actChkNet 0x10da)")
    func nonSeedInitialProbeSendsRDR0x02() async throws {
        // Verify RTMPBuilder helper directly
        #expect(RTMPBuilder.routeDataRequestPacket(splitHorizon: true) == Data([0x02]))
        #expect(RTMPBuilder.routeDataRequestPacket(splitHorizon: false) == Data([0x03]))

        // Start a non-seed EtherTalk port and inspect the RTMP Request packet it transmits at startup.
        let lock = NSLock()
        nonisolated(unsafe) var sentDDPs: [DDPDatagram] = []
        let dev = QueuedFrameDevice { frame in
            guard let parsed = EtherTalkFramer.parse(frame), parsed.isAppleTalk,
                  let ddp = DDPHelper.parse(parsed.payload, lapType: 2) else { return }
            lock.withLock { sentDDPs.append(ddp) }
        }
        defer { dev.close() }

        let cfg = RouterPortConfig(
            id: "nonSeed",
            kind: .etherTalk,
            interface: "nonSeed",
            seedMode: .nonSeed
        )
        let port = EtherTalkRouterPort(
            config: cfg,
            device: dev,
            mac: [0x02, 0xA1, 0x00, 0x00, 0x00, 0x01],
            probeCount: 1,
            probeInterval: .milliseconds(2)
        )
        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [cfg]),
            ports: [port]
        )
        try await router.start()
        let probeDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < probeDeadline {
            let hasProbe = lock.withLock { sentDDPs }.contains {
                $0.protocolType == RTMPConstants.requestProtocolType
                    && $0.destination.socket == RTMPConstants.socket
            }
            if hasProbe { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await router.stop()

        let rtmpReqs = lock.withLock { sentDDPs }.filter {
            $0.protocolType == RTMPConstants.requestProtocolType
                && $0.destination.socket == RTMPConstants.socket
        }
        #expect(!rtmpReqs.isEmpty, "non-seed port must broadcast an initial RTMP discovery probe")
        #expect(rtmpReqs.first?.payload == Data([RTMPConstants.routeDataRequestSplitHorizon]),
                "AIR 3.0.1 CODE 2 actChkNet (0x10da) sends RDR 0x02 rather than bare RTMP Request 0x01")
    }

    @Test("The table of stations is limited, forgets old ones, and keeps those in use")
    func stationTable() {
        let mac = MacAddress(bytes: [2, 0, 0, 0, 0, 1])
        var table = StationTable<UInt32>()
        let start = ContinuousClock.now
        for station in 0..<UInt32(10_000) {
            table.learn(station, at: mac, now: start)
            table.learn(7, at: mac, now: start)
        }
        #expect(table.count <= 2 * StationTable<UInt32>.capacity)
        #expect(table.address(of: 7) == mac)
        #expect(table.address(of: 100) == nil)
        table.learn(8, at: mac, now: start + .seconds(301))
        table.learn(8, at: mac, now: start + .seconds(602))
        #expect(table.address(of: 7) == nil)
        #expect(table.count == 1)
    }

    @Test("PortForwardingPolicy ignores legacy allowPeerToPeerTransit JSON key for Codable backwards compatibility")
    func portForwardingPolicyLegacyJSONDecodesCleanly() throws {
        let legacyTrueJSON = Data("""
        {
            "allowPeerToPeerTransit": true,
            "allowLocalLANBridge": true,
            "allowAppleShare": true,
            "allowPrinting": false,
            "isPublicGuest": false
        }
        """.utf8)
        let decodedTrue = try JSONDecoder().decode(PortForwardingPolicy.self, from: legacyTrueJSON)
        #expect(decodedTrue.allowLocalLANBridge == true)
        #expect(decodedTrue.allowAppleShare == true)
        #expect(decodedTrue.allowPrinting == false)
        #expect(decodedTrue.isPublicGuest == false)

        let legacyFalseJSON = Data("""
        {
            "allowPeerToPeerTransit": false,
            "allowLocalLANBridge": false,
            "allowAppleShare": true,
            "allowPrinting": true,
            "isPublicGuest": true
        }
        """.utf8)
        let decodedFalse = try JSONDecoder().decode(PortForwardingPolicy.self, from: legacyFalseJSON)
        #expect(decodedFalse.allowLocalLANBridge == false)
        #expect(decodedFalse.allowPrinting == true)
        #expect(decodedFalse.isPublicGuest == true)
    }
}
