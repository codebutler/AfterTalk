// AURPTests.swift
// AppleTalkCoreTests
//
// RFC 1504 AURP wire codec tests and deterministic two-peer tunnel tests:
// - 22-byte IPv4 Domain Header & Null DI
// - Open-Req/Open-Rsp, RI-Req/RI-Rsp/RI-Ack/RI-Upd, ZI-Req/ZI-Rsp (long & optimized),
//   GZN, GDZL, Tickle/Tickle-Ack, RD-Down, DDP encapsulation (packetType = 2)
// - Two-peer handshake, remote zone enumeration (ZIP synthesis), NBP BrRq -> FwdReq translation,
//   and transparent DDP encapsulation round-trip.

import Testing
import Foundation
@testable import AppleTalkCore

@Suite("AURP (RFC 1504) Tests")
struct AURPTests {

    // MARK: - Domain Header & Wire Codecs

    @Test("IPv4 Domain Header encodes to exact RFC 1504 22-byte layout")
    func ipv4DomainHeaderExactBytes() {
        let header = AURPDomainHeader(
            destinationDI: .ipv4(192, 168, 1, 50),
            sourceDI: .ipv4(10, 0, 0, 1),
            packetType: AURPConstants.packetTypeAURP
        )
        let bytes = header.encode()
        #expect(bytes.count == 22)
        #expect(Array(bytes) == [
            0x07, 0x01, 0x00, 0x00, 192, 168, 1, 50, // Destination IP DI
            0x07, 0x01, 0x00, 0x00, 10, 0, 0, 1,     // Source IP DI
            0x00, 0x01,                              // Version = 1
            0x00, 0x00,                              // Reserved = 0
            0x00, 0x03                               // PacketType = 3 (AURP)
        ])

        let decoded = AURPDomainHeader.decode(bytes)
        #expect(decoded?.header == header)
        #expect(decoded?.payloadOffset == 22)
    }

    @Test("Null DI encodes to [0x01, 0x00] and round-trips")
    func nullDomainIdentifier() {
        let header = AURPDomainHeader(
            destinationDI: .null,
            sourceDI: .null,
            packetType: AURPConstants.packetTypeAppleTalkDDP
        )
        let bytes = header.encode()
        #expect(bytes.count == 10)
        #expect(Array(bytes.prefix(4)) == [0x01, 0x00, 0x01, 0x00])
        #expect(AURPDomainHeader.decode(bytes)?.header == header)
    }

    @Test("Open-Req, Open-Rsp, Tickle, Tickle-Ack, RD-Down round-trip")
    func controlPacketsRoundTrip() {
        let dst = AURPDomainIdentifier.ipv4(1, 2, 3, 4)
        let src = AURPDomainIdentifier.ipv4(5, 6, 7, 8)

        let cases: [AURPPacket] = [
            .routing(destinationDI: dst, sourceDI: src, connectionID: 0x1234, sequenceNumber: 0, flags: .allSUI,
                     command: .openReq(version: 1, options: [])),
            .routing(destinationDI: dst, sourceDI: src, connectionID: 0x1234, sequenceNumber: 0, flags: [.remappingActive],
                     command: .openRsp(updateRateOrError: 3, options: [])),
            .routing(destinationDI: dst, sourceDI: src, connectionID: 0x1234, sequenceNumber: 0, flags: [],
                     command: .openRsp(updateRateOrError: AURPErrorCode.invalidVersion.rawValue, options: [])),
            .routing(destinationDI: dst, sourceDI: src, connectionID: 0x1234, sequenceNumber: 0, flags: [],
                     command: .tickle),
            .routing(destinationDI: dst, sourceDI: src, connectionID: 0x1234, sequenceNumber: 0, flags: [],
                     command: .tickleAck),
            .routing(destinationDI: dst, sourceDI: src, connectionID: 0x1234, sequenceNumber: 7, flags: [],
                     command: .routerDown(errorCode: AURPErrorCode.normalClose.rawValue))
        ]

        for original in cases {
            let wire = original.encode()
            let decoded = AURPPacket.decode(wire)
            #expect(decoded == original)
        }
    }

    @Test("RI-Rsp route tuples (extended 6-byte & non-extended 3-byte) and RI-Upd events round-trip")
    func routeAndEventTuplesRoundTrip() {
        let routes: [AURPRouteTuple] = [
            AURPRouteTuple(rangeStart: 100, rangeEnd: 110, isExtended: true, distance: 2),
            AURPRouteTuple(nonExtendedNetwork: 42, distance: 1),
            AURPRouteTuple(rangeStart: 2000, rangeEnd: 2005, isExtended: true, distance: 5)
        ]
        let riRsp = AURPPacket.routing(
            destinationDI: .null,
            sourceDI: .null,
            connectionID: 0x0042,
            sequenceNumber: 1,
            flags: .last,
            command: .riRsp(routes: routes)
        )
        let wireRsp = riRsp.encode()
        // 10B Null-DI Domain Header + 8B AURP Header + (6 + 3 + 6)B tuples = 33B
        #expect(wireRsp.count == 33)
        #expect(AURPPacket.decode(wireRsp) == riRsp)

        let events: [AURPEventTuple] = [
            .nullEvent,
            AURPEventTuple(eventCode: .netAdded, route: AURPRouteTuple(rangeStart: 500, rangeEnd: 509, isExtended: true, distance: 1)),
            AURPEventTuple(eventCode: .netDeleted, route: AURPRouteTuple(nonExtendedNetwork: 42, distance: 0)),
            AURPEventTuple(eventCode: .netDistChange, route: AURPRouteTuple(rangeStart: 100, rangeEnd: 110, isExtended: true, distance: 4))
        ]
        let riUpd = AURPPacket.routing(
            destinationDI: .null,
            sourceDI: .null,
            connectionID: 0x0042,
            sequenceNumber: 2,
            flags: [],
            command: .riUpd(events: events)
        )
        let wireUpd = riUpd.encode()
        // 10 + 8 + (1 + 6 + 4 + 6) = 35B
        #expect(wireUpd.count == 35)
        #expect(AURPPacket.decode(wireUpd) == riUpd)
    }

    @Test("ZI-Rsp decodes both long tuples and RFC 1504 p. 53 optimized back-reference offset tuples")
    func ziRspOptimizedTuples() {
        // Construct a raw ZI-Rsp (subcode=1, count=2):
        // Tuple 1 (long):      net=100, len=10, "GlobalTalk" (first zone length byte is at body offset 6)
        // Tuple 2 (optimized): net=200, 0x8000 | 0x0000 (points back to offset 0 from byte 6 -> "GlobalTalk")
        var body = Data([
            0x00, 0x01,       // subcode = 1 (non-extended ZI-Rsp)
            0x00, 0x02,       // tuple count = 2
            0x00, 0x64,       // net 100
            0x0A              // len 10 (byte 6 -> offset 0 for back-refs)
        ])
        body.append(Data("GlobalTalk".utf8))
        body.append(contentsOf: [
            0x00, 0xC8,       // net 200
            0x80, 0x00        // optimized offset = 0 -> "GlobalTalk"
        ])

        let decoded = AURPCommand.decode(commandCode: .zoneRsp, body: body)
        guard case .ziRsp(let isExtended, let count, let tuples) = decoded else {
            Issue.record("Expected ziRsp")
            return
        }
        #expect(isExtended == false)
        #expect(count == 2)
        #expect(tuples == [
            AURPZoneTuple(network: 100, zoneName: "GlobalTalk"),
            AURPZoneTuple(network: 200, zoneName: "GlobalTalk")
        ])
    }

    @Test("GZN-Req/Rsp and GDZL-Req/Rsp round-trip with MacRoman zone names")
    func gznAndGdzlRoundTrip() {
        let gznReq = AURPPacket.routing(
            destinationDI: .null, sourceDI: .null, connectionID: 1, sequenceNumber: 0,
            command: .gznReq(zoneName: "Café Mac")
        )
        #expect(AURPPacket.decode(gznReq.encode()) == gznReq)

        let gznRsp = AURPPacket.routing(
            destinationDI: .null, sourceDI: .null, connectionID: 1, sequenceNumber: 0,
            command: .gznRsp(
                zoneName: "Café Mac",
                totalTupleCount: 1,
                routes: [AURPRouteTuple(rangeStart: 300, rangeEnd: 305, isExtended: true, distance: 2)]
            )
        )
        #expect(AURPPacket.decode(gznRsp.encode()) == gznRsp)

        let gdzlReq = AURPPacket.routing(
            destinationDI: .null, sourceDI: .null, connectionID: 1, sequenceNumber: 0,
            command: .gdzlReq(startIndex: 1)
        )
        #expect(AURPPacket.decode(gdzlReq.encode()) == gdzlReq)

        let gdzlRsp = AURPPacket.routing(
            destinationDI: .null, sourceDI: .null, connectionID: 1, sequenceNumber: 0, flags: .last,
            command: .gdzlRsp(startIndex: 1, zones: ["Café Mac", "GlobalTalk", "Twilight"])
        )
        #expect(AURPPacket.decode(gdzlRsp.encode()) == gdzlRsp)
    }

    @Test("AURP spec parser handles host, host:port, URI, and localPort query")
    func specParser() {
        let p1 = AURPConstants.parseSpec("air.example.com")
        #expect(p1?.peerHost == "air.example.com")
        #expect(p1?.peerPort == 387)
        #expect(p1?.localPort == 387)

        let p2 = AURPConstants.parseSpec("aurp://192.168.1.9:1387?localPort=2387")
        #expect(p2?.peerHost == "192.168.1.9")
        #expect(p2?.peerPort == 1387)
        #expect(p2?.localPort == 2387)
    }

    // MARK: - Two-Peer Handshake, Zone Enumeration, NBP Translation & DDP Encapsulation

    @Test("Two-peer AURP Open/RI/Zone/GDZL/Tickle handshake, RI-Upd, and ZIP zone synthesis")
    func twoPeerHandshakeAndZoneEnumeration() async throws {
        let (linkClient, linkRouter) = AURPLoopbackWireLink.makePair()

        // Remote AIR / GlobalTalk peer exporting two network ranges & three zones
        let remotePeer = AURPTunnelService(
            peerHost: "10.0.0.1",
            localNetwork: 1000,
            localNode: 254,
            exportedRoutes: [
                AURPRouteTuple(rangeStart: 200, rangeEnd: 209, isExtended: true, distance: 1),
                AURPRouteTuple(nonExtendedNetwork: 300, distance: 2)
            ],
            exportedZones: [
                200: ["Engineering", "Design"],
                300: ["GlobalTalk"]
            ],
            link: linkRouter
        )
        try await remotePeer.startListenerOnly()

        let localPeer = AURPTunnelService(
            peerHost: "10.0.0.2",
            localNetwork: 0xFE01,
            localNode: 1,
            handshakeTimeout: .seconds(5),
            tickleInterval: .seconds(60),
            link: linkClient
        )
        try await localPeer.open(interface: "aurp://10.0.0.2:387", promiscuous: true)

        #expect(await localPeer.isPeerConnected == true)
        let routes = await localPeer.learnedRoutes()
        try #require(routes.count == 2)
        #expect(routes[0].rangeStart == 200 && routes[0].rangeEnd == 209)
        #expect(routes[1].rangeStart == 300 && !routes[1].isExtended)

        let zones = await localPeer.learnedZones()
        #expect(zones == ["Design", "Engineering", "GlobalTalk"])

        // Verify Tickle / Tickle-Ack (bounded poll avoids scheduling flakes under heavy parallel test load)
        try await localPeer.sendTickleNow()
        let tickleDeadline = ContinuousClock.now + .seconds(3)
        while await localPeer.receivedTickleAcks < 1 && ContinuousClock.now < tickleDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await localPeer.receivedTickleAcks >= 1)

        // Verify AppleTalkZoneDiscovery synthesizes ZIP GetNetInfo + GetZoneList transparently!
        let (addr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "aurp://10.0.0.2:387",
            io: localPeer,
            replySocket: 0x20,
            fetchZoneList: true,
            probeTimeout: .seconds(6),
            queryTimeout: .seconds(6)
        )
        #expect(addr.network == 0xFE01)
        #expect(discovery.router != nil)
        #expect(discovery.zones == ["Design", "Engineering", "GlobalTalk"])

        // Verify dynamic RI-Upd (add network 400, then delete network 300)
        try await remotePeer.pushRouteUpdate([
            AURPEventTuple(eventCode: .netAdded, route: AURPRouteTuple(rangeStart: 400, rangeEnd: 405, isExtended: true, distance: 1)),
            AURPEventTuple(eventCode: .netDeleted, route: AURPRouteTuple(nonExtendedNetwork: 300, distance: 0))
        ])
        let updDeadline = ContinuousClock.now + .seconds(3)
        var updatedRoutes = await localPeer.learnedRoutes()
        while updatedRoutes.map(\.rangeStart) != [200, 400] && ContinuousClock.now < updDeadline {
            try await Task.sleep(for: .milliseconds(15))
            updatedRoutes = await localPeer.learnedRoutes()
        }
        #expect(updatedRoutes.map(\.rangeStart) == [200, 400])

        await localPeer.close()
        await remotePeer.close()
    }

    @Test("NBP BrRq translates to AURP-tunneled FwdReq (function 4) and DDP round-trips transparently")
    func nbpBrRqToFwdReqAndDDPRoundTrip() async throws {
        let (linkClient, linkRouter) = AURPLoopbackWireLink.makePair()

        let remotePeer = AURPTunnelService(
            peerHost: "10.0.0.1",
            localNetwork: 1000,
            localNode: 254,
            exportedRoutes: [
                AURPRouteTuple(rangeStart: 200, rangeEnd: 209, isExtended: true, distance: 1),
                AURPRouteTuple(rangeStart: 500, rangeEnd: 505, isExtended: true, distance: 2)
            ],
            exportedZones: [
                200: ["Engineering"],
                500: ["Marketing"]
            ],
            link: linkRouter
        )
        try await remotePeer.startListenerOnly()

        let localPeer = AURPTunnelService(
            peerHost: "10.0.0.2",
            localNetwork: 0xFE01,
            localNode: 1,
            handshakeTimeout: .seconds(5),
            tickleInterval: .seconds(60),
            link: linkClient
        )
        try await localPeer.open(interface: "aurp://10.0.0.2:387", promiscuous: true)

        // 1. Send NBP BrRq for zone "Engineering" -> must translate to FwdReq addressed ONLY to net 200 (not 500!)
        let replyAddr = AppleTalkAddress(network: 0xFE01, node: 1, socket: 0x20)
        let brRq = NBPBuilder.broadcastRequestPacket(
            object: "=",
            type: "AFPServer",
            zone: "Engineering",
            id: 77,
            address: replyAddr
        )
        try await localPeer.sendDDP(
            destination: AppleTalkAddress(network: 0xFE01, node: AURPConstants.virtualRouterNode, socket: NBPConstants.nisSocket),
            sourceSocket: 0x20,
            protocolType: DDPConstants.protocolNBP,
            payload: brRq
        )

        let receivedFwd = try #require(try await waitForDatagram(from: remotePeer))
        #expect(receivedFwd.protocolType == DDPConstants.protocolNBP)
        #expect(receivedFwd.destinationNet == 200)
        #expect(receivedFwd.destinationNode == 0x00) // "any router on target net" per Inside AppleTalk Ch. 7
        #expect(receivedFwd.destinationSocket == NBPConstants.nisSocket)
        let fwdFirstByte = try #require(receivedFwd.payload.first)
        #expect((fwdFirstByte >> 4) == NBPConstants.fwdReq) // Function 4!
        try #require(receivedFwd.payload.count >= 2)
        #expect(receivedFwd.payload[1] == 77)

        // Ensure Marketing net 500 did NOT receive a FwdReq
        let unexpected = try await remotePeer.readDDP()
        #expect(unexpected == nil)

        // 2. Remote peer tunnels back an NBP LkUp-Reply + an ATP/DDP payload -> verify full round-trip
        let nbpReply = NBPBuilder.lookupReplyPacket(id: 77, tuples: [
            NBPTuple(network: 200, node: 42, socket: 250, object: "Quadra 800", type: "AFPServer", zone: "Engineering")
        ])
        try await remotePeer.sendDDP(
            destination: replyAddr,
            sourceSocket: NBPConstants.nisSocket,
            protocolType: DDPConstants.protocolNBP,
            payload: nbpReply
        )

        let clientGotReply = try await waitForDatagram(from: localPeer)
        #expect(clientGotReply?.protocolType == DDPConstants.protocolNBP)
        let parsedTuples = NBPParser.parseLookupReply(clientGotReply?.payload ?? Data())
        #expect(parsedTuples.count == 1)
        #expect(parsedTuples.first?.object == "Quadra 800")
        #expect(parsedTuples.first?.network == 200)
        #expect(parsedTuples.first?.node == 42)

        // 3. Bidirectional DDP ATP encapsulation round-trip
        let atpPayload = Data([0x40, 0x01, 0x11, 0x22, 0x03, 0x00, 0x00, 0x00])
        try await localPeer.sendDDP(
            destination: AppleTalkAddress(network: 200, node: 42, socket: 250),
            sourceSocket: 244,
            protocolType: DDPConstants.protocolATP,
            payload: atpPayload
        )
        let remoteGotATP = try await waitForDatagram(from: remotePeer)
        #expect(remoteGotATP?.sourceNet == 0xFE01)
        #expect(remoteGotATP?.sourceNode == 1)
        #expect(remoteGotATP?.destinationNet == 200)
        #expect(remoteGotATP?.destinationNode == 42)
        #expect(remoteGotATP?.destinationSocket == 250)
        #expect(remoteGotATP?.payload == atpPayload)

        await localPeer.close()
        await remotePeer.close()
    }

    private func waitForDatagram(from service: AURPTunnelService, maxAttempts: Int = 25) async throws -> AppleTalkDatagram? {
        for _ in 0..<maxAttempts {
            if let dgram = try await service.readDDP() {
                return dgram
            }
        }
        return nil
    }

    // MARK: - RE Wave 2 Verification: AIR 3.0.1 AURP Wire & State Machine Fixes

    @Test("Zone-Req subcode 2 accepted, RI-Rsp len%3 != 0 rejected, ZI-Rsp 32B limit & subcode 1/2 count semantics")
    func aurpWireValidationAgainstAIR301() {
        // 1. Zone-Req subcode 2 (zoneInfoExtended) must decode identically to subcode 1 (CODE:3 0x51a4..0x51ca).
        let zReqSub2 = Data([0x00, 0x02, 0x00, 0xC8, 0x01, 0x2C]) // subcode=2, nets 200 & 300
        #expect(AURPCommand.decode(commandCode: .zoneReq, body: zReqSub2) == .ziReq(networks: [200, 300]))

        // 2. RI-Rsp body whose length is not a multiple of 3 is rejected (CODE:1 RTMPOSTNETFUNC 0x5f78..0x5f9c).
        #expect(AURPCommand.decode(commandCode: .riRsp, body: Data([0x00, 0x64, 0x01, 0xFF])) == nil)
        // Truncated extended tuple (3 bytes with bit 7 set) is also rejected.
        #expect(AURPCommand.decode(commandCode: .riRsp, body: Data([0x00, 0x64, 0x81])) == nil)

        // 3. ZI-Rsp subcode 1 honors declaredCount (stops at count; early-exits when count == 0).
        var sub1Body = Data([0x00, 0x01, 0x00, 0x01]) // subcode=1, count=1
        sub1Body.append(contentsOf: [0x00, 0x64, 0x03])
        sub1Body.append(Data("One".utf8))
        sub1Body.append(contentsOf: [0x00, 0xC8, 0x03])
        sub1Body.append(Data("Two".utf8))
        if case .ziRsp(let ext, let count, let tuples) = AURPCommand.decode(commandCode: .zoneRsp, body: sub1Body) {
            #expect(!ext && count == 1)
            #expect(tuples == [AURPZoneTuple(network: 100, zoneName: "One")])
        } else {
            Issue.record("Expected subcode 1 ziRsp")
        }

        // 4. ZI-Rsp rejects raw zone name length > 32 bytes (CODE:1 RTMPOSTZONEFUNC 0x6ce8 -1200).
        var overlongZone = Data([0x00, 0x01, 0x00, 0x01, 0x00, 0x64, 33])
        overlongZone.append(Data(repeating: 0x41, count: 33))
        #expect(AURPCommand.decode(commandCode: .zoneRsp, body: overlongZone) == nil)
    }

    @Test("RI-Upd ZC (event 5) refreshes zones via SZI, hop >= 15 filtered, Router-Down seq=0 sends RI-Ack, close() sends sender RD")
    func aurpStateMachineZCAndRouterDownAndHopFilter() async throws {
        let (linkA, linkB) = AURPLoopbackWireLink.makePair()
        let recordedFromRemote = NSLock()
        nonisolated(unsafe) var packetsToClient: [AURPPacket] = []
        nonisolated(unsafe) var packetsToRemote: [AURPPacket] = []

        final class SpyLink: AURPWireLink, @unchecked Sendable {
            let inner: AURPLoopbackWireLink
            let onSend: @Sendable (AURPPacket) -> Void
            init(_ inner: AURPLoopbackWireLink, onSend: @escaping @Sendable (AURPPacket) -> Void) {
                self.inner = inner
                self.onSend = onSend
            }
            func open(onPacket: @escaping @Sendable (Data) -> Void) async throws -> (localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier) {
                try await inner.open(onPacket: onPacket)
            }
            func send(_ data: Data) async throws {
                if let pkt = AURPPacket.decode(data) { onSend(pkt) }
                try await inner.send(data)
            }
            func close() async { await inner.close() }
        }

        let spyClientLink = SpyLink(linkA) { pkt in recordedFromRemote.withLock { packetsToRemote.append(pkt) } }
        let spyRemoteLink = SpyLink(linkB) { pkt in recordedFromRemote.withLock { packetsToClient.append(pkt) } }

        // Remote exports 1 valid route (dist 1) + 1 unreachable route (dist 15, must be filtered!).
        let remotePeer = AURPTunnelService(
            peerHost: "10.0.0.1",
            localNetwork: 1000,
            localNode: 254,
            exportedRoutes: [
                AURPRouteTuple(rangeStart: 200, rangeEnd: 205, isExtended: true, distance: 1),
                AURPRouteTuple(rangeStart: 999, rangeEnd: 999, isExtended: true, distance: 15)
            ],
            exportedZones: [200: ["OldZone"]],
            link: spyRemoteLink
        )
        try await remotePeer.startListenerOnly()

        let localPeer = AURPTunnelService(
            peerHost: "10.0.0.2",
            localNetwork: 0xFE01,
            localNode: 1,
            handshakeTimeout: .seconds(5),
            tickleInterval: .seconds(60),
            link: spyClientLink
        )
        try await localPeer.open(interface: "aurp://10.0.0.2:387", promiscuous: true)

        // Hop >= 15 route (999) MUST be filtered out on RI-Rsp!
        #expect(await localPeer.learnedRoutes().map(\.rangeStart) == [200])
        #expect(await localPeer.learnedZones() == ["OldZone"])

        // Push RI-Upd with ZC (event 5) after updating remote's exported zone -> local must set SZI on RI-Ack & refresh zone!
        await remotePeer.setExportedZones([200: ["NewZone"]])
        try await remotePeer.pushRouteUpdate([
            AURPEventTuple(eventCode: .netZoneChange, route: AURPRouteTuple(rangeStart: 200, rangeEnd: 205, isExtended: true, distance: 1))
        ])
        let zcDeadline = ContinuousClock.now + .seconds(5)
        while await localPeer.learnedZones() != ["NewZone"] && ContinuousClock.now < zcDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await localPeer.learnedZones() == ["NewZone"])

        // Verify RI-Ack sent in response to RI-Upd had SZI (0x4000) set (AIR 3.0.1 CODE:3 0x46c6).
        let riAcks = recordedFromRemote.withLock { packetsToRemote }.compactMap { pkt -> AURPHeader? in
            if case .routing(let hdr, .riAck) = pkt.body { return hdr }
            return nil
        }
        #expect(riAcks.allSatisfy { $0.flags.contains(.sendZoneInfo) })

        // Verify corrupted DDP checksum is dropped over AURP tunnel (OTLib$ddp FUN_10003f24).
        let badDDP = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 0xFE01, node: 1, socket: 200),
            source: AppleTalkAddress(network: 200, node: 10, socket: 200),
            protocolType: 3,
            payload: Data("bad".utf8),
            hopCount: 1,
            checksum: 0xBEEF
        )
        try await linkB.send(AURPPacket.appleTalkDDP(destinationDI: .null, sourceDI: .null, ddpBytes: badDDP).encode())
        #expect(try await localPeer.readDDP() == nil)

        // Close localPeer -> sends Router-Down(seq=0) to remotePeer's senderConnID -> remotePeer MUST reply RI-Ack(seq=0)!
        recordedFromRemote.withLock { packetsToClient.removeAll() }
        await localPeer.close()
        let rdAckDeadline = ContinuousClock.now + .seconds(3)
        var sawRDAck = false
        while !sawRDAck && ContinuousClock.now < rdAckDeadline {
            let remoteReplies = recordedFromRemote.withLock { packetsToClient }
            sawRDAck = remoteReplies.contains { pkt in
                if case .routing(let hdr, .riAck) = pkt.body, hdr.sequenceNumber == 0 { return true }
                return false
            }
            if !sawRDAck {
                try await Task.sleep(for: .milliseconds(15))
            }
        }
        #expect(sawRDAck, "inbound Router-Down (seq=0) on senderConnID MUST reply with RI-Ack(seq=0)")

        await remotePeer.close()
    }

    @Test("AURP Open-Req validation, MTU pagination (RI-Rsp/ZI-Rsp subcode 2/GDZL), RI-Req retries, LastHeard timeout, and sender close RD")
    func aurpPaginationRetriesAndLastHeard() async throws {
        // 1. Test MTU pagination across RI-Rsp, ZI-Rsp subcode 2 (single network many zones), and GDZL-Rsp.
        let (linkClient, linkRouter) = AURPLoopbackWireLink.makePair()
        var manyZones: [String] = []
        for idx in 1...8 {
            manyZones.append("ZoneNumber_\(idx)")
        }
        var manyRoutes: [AURPRouteTuple] = []
        var zonesMap: [UInt16: [String]] = [100: manyZones]
        for idx: UInt16 in 1...6 {
            let startNet: UInt16 = idx * 100
            let endNet: UInt16 = startNet + 5
            manyRoutes.append(AURPRouteTuple(rangeStart: startNet, rangeEnd: endNet, isExtended: true, distance: 1))
            if idx >= 2 {
                zonesMap[startNet] = ["Zone_\(idx)"]
            }
        }

        // Small maxPacketSize (72 B -> ~42 B command body) forces multi-packet RI-Rsp, subcode 2 ZI-Rsp, and paginated GDZL-Rsp!
        let remotePeer = AURPTunnelService(
            peerHost: "10.0.0.1",
            localNetwork: 1000,
            localNode: 254,
            exportedRoutes: manyRoutes,
            exportedZones: zonesMap,
            maxPacketSize: 72,
            link: linkRouter
        )
        try await remotePeer.startListenerOnly()

        let localPeer = AURPTunnelService(
            peerHost: "10.0.0.2",
            localNetwork: 0xFE01,
            localNode: 1,
            handshakeTimeout: .seconds(5),
            tickleInterval: .seconds(60),
            link: linkClient
        )
        try await localPeer.open(interface: "aurp://10.0.0.2:387", promiscuous: true)

        // All 6 routes learned across paginated RI-Rsp packets, and all 8 subcode-2 zones for net 100 collected!
        #expect(await localPeer.learnedRoutes().count == 6)
        let learned = await localPeer.learnedZones()
        for z in manyZones {
            #expect(learned.contains(z), "missing multi-packet ZI-Rsp subcode 2 zone \(z)")
        }

        // Closing remotePeer MUST emit Router-Down for its active senderConnID (with seq != 0) -> localPeer tears down!
        await remotePeer.close()
        let rdDisconnectDeadline = ContinuousClock.now + .seconds(3)
        while await localPeer.isPeerConnected && ContinuousClock.now < rdDisconnectDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await localPeer.isPeerConnected == false, "remote close() must emit sender Router-Down")
        await localPeer.close()

        // 2. Verify RI-Req retries when first RI-Req is dropped + LastHeard dead-peer timeout + Open-Req connID=0/seq!=0 ignored.
        let (cLink, sLink) = AURPLoopbackWireLink.makePair()
        let riReqCountLock = NSLock()
        nonisolated(unsafe) var riReqSeen = 0

        _ = try await sLink.open { raw in
            guard let pkt = AURPPacket.decode(raw),
                  case .routing(let hdr, let cmd) = pkt.body else { return }
            switch cmd {
            case .openReq:
                let rsp = AURPPacket.routing(
                    destinationDI: .null, sourceDI: .null,
                    connectionID: hdr.connectionID, sequenceNumber: 0,
                    command: .openRsp(updateRateOrError: 3, options: [])
                ).encode()
                Task { try? await sLink.send(rsp) }
            case .riReq:
                let count = riReqCountLock.withLock { riReqSeen += 1; return riReqSeen }
                if count >= 2 {
                    let rsp = AURPPacket.routing(
                        destinationDI: .null, sourceDI: .null,
                        connectionID: hdr.connectionID, sequenceNumber: 1, flags: .last,
                        command: .riRsp(routes: [AURPRouteTuple(nonExtendedNetwork: 77, distance: 1)])
                    ).encode()
                    Task { try? await sLink.send(rsp) }
                }
            default:
                // Ignore Tickles so LastHeard dead-peer timeout triggers!
                break
            }
        }

        let retryingPeer = AURPTunnelService(
            peerHost: "10.0.0.9",
            handshakeTimeout: .seconds(5),
            tickleInterval: .milliseconds(50),
            // Must outlast `open` and the checks after it: the peer never answers a Tickle, so on a
            // stalled runner a short timeout drops the connection before they run.
            lastHeardTimeout: .seconds(2),
            riReqMaxRetries: 3,
            riReqRetryInterval: .milliseconds(100),
            link: cLink
        )
        try await retryingPeer.open(interface: "aurp://10.0.0.9:387", promiscuous: true)
        #expect(riReqCountLock.withLock { riReqSeen } >= 2, "RI-Req must retry when first attempt is dropped")
        #expect(await retryingPeer.learnedRoutes().map(\.rangeStart) == [77])
        #expect(await retryingPeer.isPeerConnected == true)

        // Wait for the LastHeard dead-peer timeout while the peer ignores Tickles.
        let lastHeardDeadline = ContinuousClock.now + .seconds(15)
        while await retryingPeer.isPeerConnected && ContinuousClock.now < lastHeardDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await retryingPeer.isPeerConnected == false, "LastHeard timeout must tear down silent peer")
        #expect(await retryingPeer.learnedRoutes().isEmpty)

        // 3. Verify Open-Req with connID == 0 or seq != 0 is rejected (AIR 3.0.1 CODE:3 0x4ee0/0x4ee8).
        let (p1, p2) = AURPLoopbackWireLink.makePair()
        let probeRepliesLock = NSLock()
        nonisolated(unsafe) var probeReplies: [AURPPacket] = []
        _ = try await p1.open { raw in
            if let pkt = AURPPacket.decode(raw) {
                probeRepliesLock.withLock { probeReplies.append(pkt) }
            }
        }
        let guardServer = AURPTunnelService(peerHost: "10.0.0.1", link: p2)
        try await guardServer.startListenerOnly()
        // connID == 0
        try await p1.send(AURPPacket.routing(
            destinationDI: .null, sourceDI: .null, connectionID: 0, sequenceNumber: 0,
            command: .openReq(version: 1, options: [])
        ).encode())
        // seq != 0
        try await p1.send(AURPPacket.routing(
            destinationDI: .null, sourceDI: .null, connectionID: 42, sequenceNumber: 1,
            command: .openReq(version: 1, options: [])
        ).encode())
        try await Task.sleep(for: .milliseconds(50))
        #expect(probeRepliesLock.withLock { probeReplies }.isEmpty, "Open-Req with connID==0 or seq!=0 must be dropped")

        await guardServer.close()
        await p1.close()
        await retryingPeer.close()
        await sLink.close()
    }

    @Test("AURPWireLinkRegistry dispatches registered custom factory (WASI virtual UDP path)")
    func wireLinkRegistryCustomFactory() async throws {
        let (linkA, linkB) = AURPLoopbackWireLink.makePair(
            diA: .ipv4(10, 0, 2, 1),
            diB: .ipv4(10, 0, 2, 100)
        )
        AURPWireLinkRegistry.registerDefaultFactory { _, _, _ in linkA }
        defer { AURPWireLinkRegistry.registerDefaultFactory(nil) }

        let server = AURPTunnelService(
            peerHost: "10.0.2.1",
            localNetwork: 200,
            exportedRoutes: [AURPRouteTuple(rangeStart: 200, rangeEnd: 200, isExtended: true, distance: 1)],
            exportedZones: [200: ["VirtualLAN"]],
            link: linkB
        )
        try await server.startListenerOnly()
        defer { Task { await server.close() } }

        // Client uses default link factory (nil custom link) -> resolves via AURPWireLinkRegistry
        let client = AURPTunnelService(
            peerHost: "10.0.2.100",
            localNetwork: 100,
            exportedRoutes: [AURPRouteTuple(rangeStart: 100, rangeEnd: 100, isExtended: true, distance: 1)],
            exportedZones: [100: ["Browser"]]
        )
        try await client.open(interface: "aurp://10.0.2.100:387", promiscuous: true)
        defer { Task { await client.close() } }

        let learnedZones = await client.learnedZones()
        #expect(learnedZones == ["VirtualLAN"])
    }
}
