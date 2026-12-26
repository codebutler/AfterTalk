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
            handshakeTimeout: .seconds(2),
            tickleInterval: .seconds(60),
            link: linkClient
        )
        try await localPeer.open(interface: "aurp://10.0.0.2:387", promiscuous: true)

        #expect(await localPeer.isPeerConnected == true)
        let routes = await localPeer.learnedRoutes()
        #expect(routes.count == 2)
        #expect(routes[0].rangeStart == 200 && routes[0].rangeEnd == 209)
        #expect(routes[1].rangeStart == 300 && !routes[1].isExtended)

        let zones = await localPeer.learnedZones()
        #expect(zones == ["Design", "Engineering", "GlobalTalk"])

        // Verify Tickle / Tickle-Ack (bounded poll avoids scheduling flakes under heavy parallel test load)
        try await localPeer.sendTickleNow()
        for _ in 0..<25 {
            if await localPeer.receivedTickleAcks >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await localPeer.receivedTickleAcks >= 1)

        // Verify AppleTalkZoneDiscovery synthesizes ZIP GetNetInfo + GetZoneList transparently!
        let (addr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "aurp://10.0.0.2:387",
            io: localPeer,
            replySocket: 0x20,
            fetchZoneList: true,
            probeTimeout: .milliseconds(250),
            queryTimeout: .milliseconds(400)
        )
        #expect(addr.network == 0xFE01)
        #expect(discovery.router != nil)
        #expect(discovery.zones == ["Design", "Engineering", "GlobalTalk"])

        // Verify dynamic RI-Upd (add network 400, then delete network 300)
        try await remotePeer.pushRouteUpdate([
            AURPEventTuple(eventCode: .netAdded, route: AURPRouteTuple(rangeStart: 400, rangeEnd: 405, isExtended: true, distance: 1)),
            AURPEventTuple(eventCode: .netDeleted, route: AURPRouteTuple(nonExtendedNetwork: 300, distance: 0))
        ])
        try await Task.sleep(for: .milliseconds(40))
        let updatedRoutes = await localPeer.learnedRoutes()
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
            handshakeTimeout: .seconds(2),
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

        let receivedFwd = try await waitForDatagram(from: remotePeer)
        #expect(receivedFwd != nil)
        #expect(receivedFwd?.protocolType == DDPConstants.protocolNBP)
        #expect(receivedFwd?.destinationNet == 200)
        #expect(receivedFwd?.destinationNode == 0x00) // "any router on target net" per Inside AppleTalk Ch. 7
        #expect(receivedFwd?.destinationSocket == NBPConstants.nisSocket)
        #expect((receivedFwd!.payload[0] >> 4) == NBPConstants.fwdReq) // Function 4!
        #expect(receivedFwd?.payload[1] == 77)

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
}
