// LToUDPTests.swift
// AppleTalkCoreTests
//
// Deterministic in-process tests for LToUDP (LocalTalk over UDP, 239.192.76.84:1954):
// - Wire packet encoding/decoding & spec parsing
// - Self-echo filtering via 4-byte Sender ID
// - Dynamic LLAP node ID acquisition & lapENQ/lapACK collision avoidance
// - Short DDP (lapType 1) and Long DDP (lapType 2) round-trips
// - Passive RTMP router tracking & off-network nextHopNode forwarding
// - In-process NBP lookup & ASP/AFP exchange over LToUDPPacketBus

import Testing
import Foundation
@testable import AppleTalkCore
@testable import AFPProtocol

@Suite("LToUDP Transport Tests")
struct LToUDPTests {

    // MARK: - Wire Framing & Spec Parsing

    @Test("LToUDP packet wire encode/decode round-trip")
    func wireEncodeDecode() {
        let payload = Data([0x00, 0x08, 0xFA, 0xF4, 0x03, 0xAA, 0xBB, 0xCC])
        let packet = LToUDPPacket(
            senderID: 0x1234_5678,
            destinationNode: 0x2A,
            sourceNode: 0x8F,
            lapType: LToUDPConstants.lapDDPShort,
            payload: payload
        )

        let wire = packet.encode()
        #expect(wire.count == 7 + payload.count)
        #expect(Array(wire.prefix(7)) == [0x12, 0x34, 0x56, 0x78, 0x2A, 0x8F, 0x01])

        let decoded = LToUDPPacket.decode(wire)
        #expect(decoded == packet)
    }

    @Test("LToUDP rejects truncated packets shorter than 7 bytes")
    func wireTruncatedRejected() {
        #expect(LToUDPPacket.decode(Data()) == nil)
        #expect(LToUDPPacket.decode(Data([1, 2, 3, 4, 5, 6])) == nil)

        // Exact 7-byte control frame (lapENQ) is valid with empty payload
        let enq = LToUDPPacket.decode(Data([0x00, 0x00, 0x00, 0x01, 0x2A, 0x2A, 0x81]))
        #expect(enq != nil)
        #expect(enq?.lapType == LToUDPConstants.lapENQ)
        #expect(enq?.payload.isEmpty == true)
    }

    @Test("LToUDP spec parser handles defaults, URI, and custom group:port")
    func specParsing() {
        let def = LToUDPConstants.parseSpec("ltoudp")
        #expect(def?.group == "239.192.76.84")
        #expect(def?.port == 1954)

        let uri = LToUDPConstants.parseSpec("ltoudp://239.192.76.84:1954")
        #expect(uri?.group == "239.192.76.84")
        #expect(uri?.port == 1954)

        let custom = LToUDPConstants.parseSpec("239.1.2.3:2954")
        #expect(custom?.group == "239.1.2.3")
        #expect(custom?.port == 2954)

        #expect(LToUDPConstants.parseSpec("en0") == nil)
        #expect(LToUDPConstants.parseSpec("239.1.2.3:0") == nil)
    }

    // MARK: - Self-Echo Filtering

    @Test("Self-echoed packets with matching senderID are silently dropped")
    func selfEchoFiltering() async throws {
        let bus = LToUDPPacketBus()
        let node = LToUDPService(
            preferredNode: 20,
            senderID: 0xDEAD_BEEF,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            bus: bus
        )
        try await node.open(interface: "ltoudp", promiscuous: true)
        defer { Task { await node.close() } }

        // Broadcast packet to 0xFF (which bus echoes right back to our own subscription)
        try await node.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: 2),
            sourceSocket: 0x20,
            protocolType: DDPConstants.protocolNBP,
            payload: Data([0x21, 0x01])
        )

        // Our own broadcast must NOT be delivered back to readDDP()
        let echo = try await node.readDDP()
        #expect(echo == nil)
    }

    // MARK: - Dynamic LLAP Node Acquisition & Collision Handling

    @Test("lapENQ/lapACK defends acquired node ID and forces newcomer to re-select")
    func enqAckCollisionAvoidance() async throws {
        let bus = LToUDPPacketBus()

        let owner = LToUDPService(
            preferredNode: 42,
            senderID: 0x0000_0001,
            probeCount: 3,
            probeInterval: .milliseconds(5),
            bus: bus
        )
        try await owner.open(interface: "ltoudp", promiscuous: true)
        let ownerAddr = await owner.acquiredLocalAddress()
        #expect(ownerAddr?.node == 42)

        // Second node probes the SAME preferred node 42 -> owner replies lapACK -> newcomer backs off!
        let newcomer = LToUDPService(
            preferredNode: 42,
            senderID: 0x0000_0002,
            probeCount: 3,
            probeInterval: .milliseconds(5),
            bus: bus
        )
        try await newcomer.open(interface: "ltoudp", promiscuous: true)
        let newcomerAddr = await newcomer.acquiredLocalAddress()

        #expect(newcomerAddr != nil)
        #expect(newcomerAddr?.node != 42)
        #expect((1...127).contains(newcomerAddr!.node))

        // Server node acquires in 128...254
        let server = LToUDPService(
            isServerNode: true,
            senderID: 0x0000_0003,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            bus: bus
        )
        try await server.open(interface: "ltoudp", promiscuous: true)
        let serverAddr = await server.acquiredLocalAddress()
        #expect(serverAddr != nil)
        #expect((128...254).contains(serverAddr!.node))

        await server.close()
        await newcomer.close()
        await owner.close()
    }

    // MARK: - Short & Long DDP Round-Trip

    @Test("Short DDP (lapType=1) and Long DDP (lapType=2) round-trip cleanly")
    func shortAndLongDDPRoundTrip() async throws {
        let bus = LToUDPPacketBus()

        let nodeA = LToUDPService(
            preferredNode: 11,
            senderID: 0xAAAA_0001,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            bus: bus
        )
        let nodeB = LToUDPService(
            preferredNode: 22,
            senderID: 0xAAAA_0002,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            bus: bus
        )
        try await nodeA.open(interface: "ltoudp", promiscuous: true)
        try await nodeB.open(interface: "ltoudp", promiscuous: true)

        // 1. Short DDP (lapType = 1)
        let shortPayload = Data("hello short ddp".utf8)
        try await nodeA.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 22, socket: 250),
            sourceSocket: 244,
            protocolType: DDPConstants.protocolATP,
            payload: shortPayload
        )
        let rxShort = try await waitForDatagram(from: nodeB)
        #expect(rxShort != nil)
        #expect(rxShort?.sourceNode == 11)
        #expect(rxShort?.destinationNode == 22)
        #expect(rxShort?.sourceSocket == 244)
        #expect(rxShort?.destinationSocket == 250)
        #expect(rxShort?.protocolType == DDPConstants.protocolATP)
        #expect(rxShort?.payload == shortPayload)

        // 2. Long DDP (lapType = 2) with explicit network numbers
        try await nodeA.setLocalAddress(network: 100, node: 11)
        try await nodeB.setLocalAddress(network: 100, node: 22)
        let longPayload = Data("hello long ddp".utf8)
        try await nodeA.sendDDP(
            destination: AppleTalkAddress(network: 100, node: 22, socket: 250),
            sourceSocket: 244,
            protocolType: DDPConstants.protocolATP,
            payload: longPayload
        )
        let rxLong = try await waitForDatagram(from: nodeB)
        #expect(rxLong != nil)
        #expect(rxLong?.sourceNet == 100)
        #expect(rxLong?.sourceNode == 11)
        #expect(rxLong?.destinationNet == 100)
        #expect(rxLong?.destinationNode == 22)
        #expect(rxLong?.payload == longPayload)

        await nodeA.close()
        await nodeB.close()
    }

    // MARK: - Passive RTMP Router Tracking & Next-Hop Forwarding

    @Test("Passive RTMP broadcast learns router, local network, and forwards off-network DDP via router node")
    func passiveRTMPRouterForwarding() async throws {
        let bus = LToUDPPacketBus()
        let (_, tapStream) = await bus.subscribe()

        let client = LToUDPService(
            preferredNode: 33,
            senderID: 0xCCCC_0001,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            bus: bus
        )
        try await client.open(interface: "ltoudp", promiscuous: true)

        // Simulate a TashRouter on LocalTalk node 254 broadcasting RTMP Data for network 100
        let rtmpPayload = Data([
            0x00, 0x64, // routerNet = 100
            0x08,       // 8-bit node ID
            0xFE,       // routerNode = 254
            0x00, 0x00, RTMPConstants.version
        ])
        let rtmpDDP = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
            source: AppleTalkAddress(network: 100, node: 254, socket: RTMPConstants.socket),
            protocolType: RTMPConstants.dataProtocolType,
            payload: rtmpPayload
        )
        let rtmpFrame = LToUDPPacket(
            senderID: 0xEEEE_0254,
            destinationNode: 0xFF,
            sourceNode: 254,
            lapType: LToUDPConstants.lapDDPLong,
            payload: rtmpDDP
        ).encode()
        await bus.broadcast(rtmpFrame)

        // Drain the RTMP datagram so passive tracking has processed it
        let heard = try await waitForDatagram(from: client)
        #expect(heard?.protocolType == RTMPConstants.dataProtocolType)

        let learnedRouter = await client.activeRouter
        #expect(learnedRouter?.address.network == 100)
        #expect(learnedRouter?.address.node == 254)
        let updatedAddr = await client.acquiredLocalAddress()
        #expect(updatedAddr?.network == 100)
        #expect(updatedAddr?.node == 33)

        // Local destination -> direct LLAP node; remote destination (net 200) -> router LLAP node 254!
        let localNextHop = await client.nextHopNode(for: AppleTalkAddress(network: 100, node: 55, socket: 250))
        let remoteNextHop = await client.nextHopNode(for: AppleTalkAddress(network: 200, node: 55, socket: 250))
        #expect(localNextHop == 55)
        #expect(remoteNextHop == 254)

        // Verify the actual wire packet sent to remote net 200 has LLAP dst=254 and DDP dst=200.55.250
        try await client.sendDDP(
            destination: AppleTalkAddress(network: 200, node: 55, socket: 250),
            sourceSocket: 244,
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x40, 0x01, 0x00, 0x01])
        )

        let matchedForwarded: LToUDPPacket? = await withTaskGroup(of: LToUDPPacket?.self) { group in
            group.addTask {
                for await raw in tapStream {
                    if let pkt = LToUDPPacket.decode(raw),
                       pkt.senderID == 0xCCCC_0001,
                       pkt.lapType == LToUDPConstants.lapDDPLong {
                        return pkt
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        #expect(matchedForwarded?.destinationNode == 254)
        #expect(matchedForwarded?.sourceNode == 33)

        await client.close()
    }

    // MARK: - In-Process NBP Lookup & AFP/ASP GetStatus Over LToUDP

    @Test("In-process NBP lookup and AFP/ASP GetStatus over LToUDPPacketBus")
    func nbpAndAFPStatusOverLToUDP() async throws {
        let bus = LToUDPPacketBus()

        // Responder node simulating a Classic Mac AFP server on LToUDP node 142
        let macServer = LToUDPService(
            isServerNode: true,
            preferredNode: 142,
            senderID: 0x5555_0142,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            bus: bus
        )
        try await macServer.open(interface: "ltoudp", promiscuous: true)

        // Minimal FPGetSrvrInfo reply payload (server name = "Macintosh Plus", machine = "Macintosh")
        let serverInfoPayload = Self.buildMinimalServerInfo(
            machineType: "Macintosh",
            serverName: "Macintosh Plus",
            versions: ["AFPVersion 2.1"],
            uams: ["No User Authent"]
        )

        let responderTask = Task {
            while !Task.isCancelled {
                guard let dgram = try? await macServer.readDDP() else { continue }
                if dgram.protocolType == DDPConstants.protocolNBP,
                   let req = NBPParser.parseLookupRequest(dgram.payload),
                   AppleTalkNameCodec.matchesNBPField(pattern: req.tuple.type, value: "AFPServer") {
                    let replyTuple = NBPTuple(
                        network: 0,
                        node: 142,
                        socket: 250,
                        object: "Macintosh Plus",
                        type: "AFPServer",
                        zone: "*"
                    )
                    let reply = NBPBuilder.lookupReplyPacket(id: req.id, tuples: [replyTuple])
                    let dest = AppleTalkAddress(
                        network: req.tuple.network,
                        node: req.tuple.node,
                        socket: req.tuple.socket
                    )
                    try? await macServer.sendDDP(
                        destination: dest,
                        sourceSocket: NBPConstants.nisSocket,
                        protocolType: DDPConstants.protocolNBP,
                        payload: reply
                    )
                } else if dgram.protocolType == DDPConstants.protocolATP,
                          dgram.destinationSocket == 250,
                          dgram.payload.count >= 8,
                          dgram.payload[4] == 3 { // ASP GetStatus
                    let tidHi = dgram.payload[2]
                    let tidLo = dgram.payload[3]
                    var atpReply = Data([0x90, 0x00, tidHi, tidLo, 0x00, 0x00, 0x00, 0x00])
                    atpReply.append(serverInfoPayload)
                    let dest = AppleTalkAddress(
                        network: dgram.sourceNet,
                        node: dgram.sourceNode,
                        socket: dgram.sourceSocket
                    )
                    try? await macServer.sendDDP(
                        destination: dest,
                        sourceSocket: 250,
                        protocolType: DDPConstants.protocolATP,
                        payload: atpReply
                    )
                }
            }
        }
        defer {
            responderTask.cancel()
            Task { await macServer.close() }
        }

        // 1. Discover via NBP over LToUDP
        let browser = LToUDPService(
            preferredNode: 15,
            senderID: 0x5555_0015,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            bus: bus
        )
        try await browser.open(interface: "ltoudp", promiscuous: true)
        let localAddr = try #require(await browser.acquiredLocalAddress())
        let found = try await AppleTalkZoneDiscovery.nbpLookup(
            io: browser,
            localAddress: localAddr,
            replySocket: 0x20,
            router: nil,
            object: "=",
            type: "AFPServer",
            zone: "*",
            timeout: .seconds(2),
            retryInterval: .milliseconds(250)
        )
        await browser.close()

        #expect(found.count == 1)
        let discovered = try #require(found.first)
        #expect(discovered.object == "Macintosh Plus")
        #expect(discovered.node == 142)
        #expect(discovered.socket == 250)

        // 2. Connect AppleTalkTransport -> GetStatus over LToUDP
        let transport = AppleTalkTransport(
            interface: "ltoudp",
            serverSLS: AppleTalkAddress(network: discovered.network, node: discovered.node, socket: discovered.socket),
            sourceSocket: 244,
            localNode: 16,
            ioFactory: {
                LToUDPService(
                    preferredNode: 16,
                    senderID: 0x5555_0016,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    bus: bus
                )
            }
        )
        try await transport.connect()
        let statusData = try await transport.getServerStatus()
        await transport.close()

        let status = try AFPServerInfo(data: statusData)
        #expect(status.serverName == "Macintosh Plus")
        #expect(status.machineType == "Macintosh")
        #expect(status.afpVersions.contains("AFPVersion 2.1"))
    }

    // MARK: - Real POSIX Loopback Multicast Delivery

    @Test("LToUDPMulticastSocket delivers same-host frames via loopback fallback even if LAN multicast is blocked")
    func realMulticastSocketSameHostLoopback() async throws {
        // Use a dedicated test port so parallel runs never interfere with standard port 1954.
        let testPort = UInt16.random(in: 24000...29000)
        let receiver = LToUDPMulticastSocket()
        let sender = LToUDPMulticastSocket()

        actor PacketWaiter {
            var packets: [Data] = []
            var cont: CheckedContinuation<Data?, Never>?
            func push(_ data: Data) {
                packets.append(data)
                if let c = cont {
                    cont = nil
                    c.resume(returning: data)
                }
            }
            func waitFirst() async -> Data? {
                if let first = packets.first { return first }
                return await withCheckedContinuation { c in
                    if let first = packets.first {
                        c.resume(returning: first)
                    } else {
                        cont = c
                        Task {
                            try? await Task.sleep(for: .seconds(1))
                            self.timeout()
                        }
                    }
                }
            }
            private func timeout() {
                if let c = cont {
                    cont = nil
                    c.resume(returning: nil)
                }
            }
        }

        let waiter = PacketWaiter()
        try receiver.open(group: LToUDPConstants.defaultMulticastGroup, port: testPort) { data in
            Task { await waiter.push(data) }
        }
        defer { receiver.close() }

        try sender.open(group: LToUDPConstants.defaultMulticastGroup, port: testPort) { _ in }
        defer { sender.close() }

        let probe = LToUDPPacket(
            senderID: 0xA265_0001,
            destinationNode: 0xFF,
            sourceNode: 0x7F,
            lapType: LToUDPConstants.lapDDPShort,
            payload: Data("LTOUDP-LO-OK".utf8)
        ).encode()

        try sender.send(probe)
        let received = await waiter.waitFirst()
        #expect(received == probe)
    }

    @Test("Datagrams sent to the computer's own address instead of the group are ignored")
    func unicastIsIgnored() async throws {
        let port = UInt16.random(in: 24000...29000)
        let receiver = LToUDPMulticastSocket(), sender = LToUDPMulticastSocket()
        let (stream, arrived) = AsyncStream<Data>.makeStream()
        try receiver.open(group: LToUDPConstants.defaultMulticastGroup, port: port) { arrived.yield($0) }
        defer { receiver.close() }
        try sender.open(group: LToUDPConstants.defaultMulticastGroup, port: port) { _ in }
        defer { sender.close() }

        let direct = Data("direct".utf8), group = Data("to the group".utf8)
        let fd = socket(AF_INET, LToUDPTests.datagram, 0)
        #expect(fd >= 0)
        defer { close(fd) }
        var target = sockaddr_in()
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        target.sin_addr.s_addr = in_addr_t(0x7F00_0001).bigEndian
        // Both sockets share the port, and the system gives a direct datagram to one of them by its sender, so
        // the sender has to go for this.
        sender.close()
        let sent = direct.withUnsafeBytes { bytes in
            withUnsafePointer(to: &target) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        #expect(sent == direct.count)
        try receiver.send(group)
        // The datagrams keep their order on the loopback interface.
        #expect(await stream.first { _ in true } == group)
    }

    #if canImport(Darwin)
    private static let datagram = SOCK_DGRAM
    #else
    private static let datagram = Int32(SOCK_DGRAM.rawValue)
    #endif

    // MARK: - Helpers

    private func waitForDatagram(from service: LToUDPService, maxAttempts: Int = 25) async throws -> AppleTalkDatagram? {
        for _ in 0..<maxAttempts {
            if let dgram = try await service.readDDP() {
                return dgram
            }
        }
        return nil
    }

    private static func buildMinimalServerInfo(
        machineType: String,
        serverName: String,
        versions: [String],
        uams: [String]
    ) -> Data {
        let nameBytes = Array(serverName.utf8)
        let machBytes = Array(machineType.utf8)

        var header = Data()
        let machOffset: UInt16 = UInt16(10 + 1 + nameBytes.count)
        let verOffset: UInt16 = machOffset + UInt16(1 + machBytes.count)
        var verBlock = Data([UInt8(versions.count)])
        for v in versions {
            let b = Array(v.utf8)
            verBlock.append(UInt8(b.count))
            verBlock.append(contentsOf: b)
        }
        let uamOffset: UInt16 = verOffset + UInt16(verBlock.count)
        var uamBlock = Data([UInt8(uams.count)])
        for u in uams {
            let b = Array(u.utf8)
            uamBlock.append(UInt8(b.count))
            uamBlock.append(contentsOf: b)
        }

        func appendU16(_ v: UInt16) {
            header.append(UInt8((v >> 8) & 0xFF))
            header.append(UInt8(v & 0xFF))
        }
        appendU16(machOffset)
        appendU16(verOffset)
        appendU16(uamOffset)
        appendU16(0) // icon offset
        appendU16(0) // flags
        header.append(UInt8(nameBytes.count))
        header.append(contentsOf: nameBytes)
        header.append(UInt8(machBytes.count))
        header.append(contentsOf: machBytes)
        header.append(verBlock)
        header.append(uamBlock)
        return header
    }

    @Test("LToUDPService passively tracks third-party unicast peer flows on the shared bus without touching Hub counters")
    func ltoUDPTracksThirdPartyPeerFlowsWithoutHubPollution() async throws {
        let bus = LToUDPPacketBus()
        let ifaceKey = "ltoudp://239.192.76.84:19991"

        // Observer station representing AfterTalk on node 10
        let observer = LToUDPService(
            preferredNode: 10,
            senderID: 0x7777_0010,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            bus: bus
        )
        try await observer.open(interface: ifaceKey, promiscuous: true)
        defer { Task { await observer.close() } }

        let before = AppleTalkInterfaceTrafficRegistry.shared.snapshot(forInterface: ifaceKey)
        let flowKey = AppleTalkFlowKey(
            source: AppleTalkPeerKey(network: 0, node: 41),
            destination: AppleTalkPeerKey(network: 0, node: 52)
        )
        let beforeFlowCount = before.peerFlows[flowKey] ?? 0
        let beforeRx = before.rxPackets
        let beforeTx = before.txPackets

        // Inject a third-party unicast Short DDP frame from node 41 -> node 52 on the shared bus
        let shortDDP = DDPHelper.buildShortHeader(
            destination: AppleTalkAddress(network: 0, node: 52, socket: 250),
            source: AppleTalkAddress(network: 0, node: 41, socket: 130),
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x40, 0x01, 0x00, 0x01, 0x03, 0x00, 0x00, 0x00])
        )
        let thirdPartyPkt = LToUDPPacket(
            senderID: 0x7777_0041,
            destinationNode: 52,
            sourceNode: 41,
            lapType: LToUDPConstants.lapDDPShort,
            payload: shortDDP
        ).encode()
        await bus.broadcast(thirdPartyPkt)

        // Wait briefly for observer's rxTask to process the bus packet
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let snap = AppleTalkInterfaceTrafficRegistry.shared.snapshot(forInterface: ifaceKey)
            if (snap.peerFlows[flowKey] ?? 0) >= beforeFlowCount + 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let after = AppleTalkInterfaceTrafficRegistry.shared.snapshot(forInterface: ifaceKey)
        #expect((after.peerFlows[flowKey] ?? 0) == beforeFlowCount + 1)
        // Crucial separation: third-party bus frame must NOT increment AfterTalk's Hub RX/TX counters
        #expect(after.rxPackets == beforeRx)
        #expect(after.txPackets == beforeTx)
        #expect(after.peerCounts[AppleTalkPeerKey(network: 0, node: 41)] == nil)
        #expect(after.peerCounts[AppleTalkPeerKey(network: 0, node: 52)] == nil)
    }
}
