// MacIPGatewayTests.swift
// MacIPGatewayTests
//
// Comprehensive unit & end-to-end loopback tests for MacIPGateway (no root or internet required):
// - IPv4 / ICMP / UDP / TCP parsing, RFC 1071 checksums, fragmentation/reassembly, and TCP MSS clamping
// - KIP / MacIPGP ATP control plane (IPASSIGN, IPSTATIC, IPRELEASE, IPNAME, IPSERVER, IPBROADCAST,
//   lease reuse, pool exhaustion, XO dedup) and NBP IPGATEWAY + Proxy ARP
// - Full end-to-end loopback over virtual AppleTalk (LToUDPPacketBus):
//   IPASSIGN -> ICMP Echo ping to gateway -> UDP echo via userspace NAT -> TCP echo via userspace NAT.

import Foundation
import Testing
import AppleTalkCore
import MacIPGateway
import NIOCore
import NIOPosix

// MARK: - 1. IPv4 / ICMP / UDP / TCP Wire & MSS Clamping Tests

@Suite("MacIP Packet, Checksum & MSS Clamping Tests")
struct MacIPPacketTests {

    @Test("IPv4Address and CIDR IPv4Subnet parsing and default pool")
    func testIPv4AndSubnet() {
        let ip = IPv4Address("192.168.199.42")
        #expect(ip == IPv4Address(192, 168, 199, 42))
        #expect(ip?.description == "192.168.199.42")
        #expect(IPv4Address("256.0.0.1") == nil)
        #expect(IPv4Address("192.168.01.1") == nil)
        #expect(IPv4Address("not-an-ip") == nil)

        let subnet = IPv4Subnet(cidr: "192.168.199.0/24")
        #expect(subnet != nil)
        #expect(subnet?.network == IPv4Address(192, 168, 199, 0))
        #expect(subnet?.mask == IPv4Address(255, 255, 255, 0))
        #expect(subnet?.broadcast == IPv4Address(192, 168, 199, 255))
        #expect(subnet?.defaultGateway == IPv4Address(192, 168, 199, 1))
        #expect(subnet?.defaultDynamicPool == IPv4Address(192, 168, 199, 10)...IPv4Address(192, 168, 199, 250))
        #expect(subnet?.contains(IPv4Address(192, 168, 199, 99)) == true)
        #expect(subnet?.contains(IPv4Address(10, 0, 0, 1)) == false)
    }

    @Test("IPv4 header checksum validation rejects corrupted bytes")
    func testIPv4ChecksumValidation() {
        let packet = IPv4Packet(
            identification: 0x1234,
            ttl: 64,
            protocolNumber: IPProtocol.icmp.rawValue,
            source: IPv4Address(192, 168, 199, 10),
            destination: IPv4Address(192, 168, 199, 1),
            payload: Data([1, 2, 3, 4, 5])
        )
        var raw = packet.serialize()
        let parsed = IPv4Packet.parse(raw, validateChecksum: true)
        #expect(parsed != nil)
        #expect(parsed?.source == IPv4Address(192, 168, 199, 10))
        #expect(parsed?.destination == IPv4Address(192, 168, 199, 1))
        #expect(parsed?.payload == Data([1, 2, 3, 4, 5]))

        // Corrupt a single bit in destination IP -> checksum must fail.
        raw[19] ^= 0x01
        #expect(IPv4Packet.parse(raw, validateChecksum: true) == nil)
    }

    @Test("IPv4 fragmentation respects 576/586-byte DDP MTU and reassembles out-of-order")
    func testIPv4FragmentationAndReassembly() {
        let largePayload = Data((0..<1500).map { UInt8($0 & 0xFF) })
        let packet = IPv4Packet(
            identification: 0x4242,
            ttl: 64,
            protocolNumber: IPProtocol.udp.rawValue,
            source: IPv4Address(192, 168, 199, 1),
            destination: IPv4Address(192, 168, 199, 10),
            payload: largePayload
        )
        let fragments = packet.fragment(mtu: MacIPMTU.defaultMTU)
        #expect(fragments.count == 3)
        for frag in fragments {
            #expect(frag.count <= MacIPMTU.defaultMTU)
            #expect(frag.count <= MacIPMTU.maxDDPPayload)
            #expect(IPv4Packet.parse(frag, validateChecksum: true) != nil)
        }

        // Reassemble out-of-order (last, first, middle).
        var reassembler = IPv4Reassembler()
        let p2 = IPv4Packet.parse(fragments[2], validateChecksum: true)!
        let p0 = IPv4Packet.parse(fragments[0], validateChecksum: true)!
        let p1 = IPv4Packet.parse(fragments[1], validateChecksum: true)!
        #expect(reassembler.process(p2) == nil)
        #expect(reassembler.process(p0) == nil)
        let assembled = reassembler.process(p1)
        #expect(assembled != nil)
        #expect(assembled?.payload == largePayload)
        #expect(assembled?.isFragmented == false)
    }

    @Test("ICMP, UDP, and TCP checksum roundtrip")
    func testTransportRoundtrip() {
        let src = IPv4Address(192, 168, 199, 10)
        let dst = IPv4Address(127, 0, 0, 1)

        // ICMP
        let icmp = ICMPPacket(type: ICMPPacket.typeEchoRequest, identifier: 0xBEEF, sequence: 7, payload: Data("ping!".utf8))
        let icmpParsed = ICMPPacket.parse(icmp.serialize(), validateChecksum: true)
        #expect(icmpParsed == icmp)

        // UDP
        let udp = UDPPacket(sourcePort: 50000, destinationPort: 53, payload: Data("hello-udp".utf8))
        var udpRaw = udp.serialize(sourceIP: src, destinationIP: dst)
        #expect(UDPPacket.parse(udpRaw, sourceIP: src, destinationIP: dst, validateChecksum: true) == udp)
        udpRaw[8] ^= 0xFF
        #expect(UDPPacket.parse(udpRaw, sourceIP: src, destinationIP: dst, validateChecksum: true) == nil)

        // TCP
        let tcp = TCPPacket(
            sourcePort: 41234,
            destinationPort: 80,
            sequenceNumber: 1000,
            acknowledgmentNumber: 0,
            flags: [.syn],
            windowSize: 8192,
            options: TCPPacket.mssOptionData(1460)
        )
        var tcpRaw = tcp.serialize(sourceIP: src, destinationIP: dst)
        #expect(TCPPacket.parse(tcpRaw, sourceIP: src, destinationIP: dst, validateChecksum: true) == tcp)
        tcpRaw[13] ^= 0x01
        #expect(TCPPacket.parse(tcpRaw, sourceIP: src, destinationIP: dst, validateChecksum: true) == nil)
    }

    @Test("TCP MSS clamping enforces <= 536 bytes on SYN/SYN-ACK and preserves smaller MSS")
    func testTCPMSSClamping() {
        let src = IPv4Address(192, 168, 199, 10)
        let dst = IPv4Address(93, 184, 216, 34)

        // 1. SYN with MSS 1460 -> clamped to 536
        let synHigh = TCPPacket(
            sourcePort: 49152,
            destinationPort: 80,
            sequenceNumber: 100,
            acknowledgmentNumber: 0,
            flags: [.syn],
            windowSize: 16384,
            options: TCPPacket.mssOptionData(1460)
        )
        let ipHigh = IPv4Packet(
            protocolNumber: IPProtocol.tcp.rawValue,
            source: src,
            destination: dst,
            payload: synHigh.serialize(sourceIP: src, destinationIP: dst)
        )
        let clampedHigh = clampTCPMSSIfNeeded(ipHigh, maxMSS: MacIPMTU.clampedTCPMSS)
        let parsedHigh = TCPPacket.parse(clampedHigh.payload, sourceIP: src, destinationIP: dst, validateChecksum: true)
        #expect(parsedHigh?.mssOption == 536)

        // 2. SYN with MSS 400 -> left untouched at 400
        var synSmall = synHigh
        synSmall.options = TCPPacket.mssOptionData(400)
        #expect(synSmall.clampMSS(maxMSS: 536) == false)
        #expect(synSmall.mssOption == 400)

        // 3. SYN without MSS option -> inserts MSS 536
        var synNoOpt = synHigh
        synNoOpt.options = Data()
        #expect(synNoOpt.clampMSS(maxMSS: 536) == true)
        #expect(synNoOpt.mssOption == 536)

        // 4. Plain ACK without SYN -> untouched
        var plainAck = synHigh
        plainAck.flags = [.ack]
        plainAck.options = Data()
        #expect(plainAck.clampMSS(maxMSS: 536) == false)
        #expect(plainAck.mssOption == nil)
    }
}

// MARK: - 2. KIP ATP Control Plane & Lease Manager Tests

@Suite("MacIP KIP Control Plane & Lease Table Tests")
struct MacIPControlPlaneTests {

    @Test("Lease manager dynamic allocation, reuse, static confirmation, release, and pool exhaustion")
    func testLeaseManagerLifecycle() {
        let subnet = IPv4Subnet(cidr: "192.168.199.0/24")!
        // Small 2-IP pool to test exhaustion deterministically.
        let pool = IPv4Address(192, 168, 199, 10)...IPv4Address(192, 168, 199, 11)
        var mgr = MacIPLeaseManager(subnet: subnet, poolRange: pool, leaseDuration: 600)

        let mac1 = AppleTalkAddress(network: 65280, node: 42, socket: 72)
        let mac2 = AppleTalkAddress(network: 65280, node: 43, socket: 72)
        let mac3 = AppleTalkAddress(network: 65280, node: 44, socket: 72)

        // Assign to mac1 -> .10
        let l1 = mgr.assignDynamic(for: mac1)
        #expect(l1?.ipAddress == IPv4Address(192, 168, 199, 10))

        // Re-assign same mac1 (even from a different ephemeral ATP socket) -> reuses .10!
        let l1Again = mgr.assignDynamic(for: AppleTalkAddress(network: 65280, node: 42, socket: 200))
        #expect(l1Again?.ipAddress == IPv4Address(192, 168, 199, 10))

        // Assign to mac2 -> .11
        let l2 = mgr.assignDynamic(for: mac2)
        #expect(l2?.ipAddress == IPv4Address(192, 168, 199, 11))

        // Pool exhausted -> mac3 gets nil
        #expect(mgr.assignDynamic(for: mac3) == nil)

        // Release mac1 -> .10 becomes available for mac3
        let released = mgr.release(ip: IPv4Address(192, 168, 199, 10), for: mac1)
        #expect(released?.ipAddress == IPv4Address(192, 168, 199, 10))
        let l3 = mgr.assignDynamic(for: mac3)
        #expect(l3?.ipAddress == IPv4Address(192, 168, 199, 10))

        // Static registration: valid IP outside dynamic pool but inside subnet
        let staticRes = mgr.registerStatic(ip: IPv4Address(192, 168, 199, 50), for: mac1)
        #expect((try? staticRes.get())?.ipAddress == IPv4Address(192, 168, 199, 50))

        // Static registration failures: outside subnet, gateway IP, and conflict with mac2
        #expect(mgr.registerStatic(ip: IPv4Address(10, 0, 0, 5), for: mac1) == .failure(.outsideSubnet))
        #expect(mgr.registerStatic(ip: IPv4Address(192, 168, 199, 1), for: mac1) == .failure(.reservedAddress))
        #expect(mgr.registerStatic(ip: IPv4Address(192, 168, 199, 11), for: mac1) == .failure(.alreadyInUse))
    }

    @Test("KIP ATP control plane handles IPASSIGN, IPSTATIC, IPRELEASE, IPNAME, IPSERVER, IPBROADCAST, and NBP Proxy ARP")
    func testKIPControlPlaneOverVirtualAppleTalk() async throws {
        let bus = LToUDPPacketBus()
        let gwIO = LToUDPService(isServerNode: true, preferredNode: 200, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let clientIO = LToUDPService(isServerNode: false, preferredNode: 42, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)

        let subnet = IPv4Subnet(cidr: "192.168.199.0/24")!
        let smallPool = IPv4Address(192, 168, 199, 10)...IPv4Address(192, 168, 199, 11)
        let config = MacIPGatewayConfiguration(
            gatewayName: "Test MacIP GW",
            subnet: subnet,
            poolRange: smallPool,
            dnsServer: IPv4Address(1, 1, 1, 1),
            enableICMPProxy: false
        )

        let gateway = MacIPGateway(
            io: gwIO,
            interface: "ltoudp://test",
            ownsIO: true,
            configuration: config,
            hostnameResolver: { host in
                if host.lowercased() == "apple.classic" { return IPv4Address(17, 253, 144, 10) }
                return nil
            }
        )

        let gwAddr = try await gateway.start()
        try await clientIO.open(interface: "ltoudp://test", promiscuous: true)
        defer {
            Task {
                await gateway.stop()
                await clientIO.close()
            }
        }

        guard let clientAddr = await clientIO.acquiredLocalAddress() else {
            Issue.record("Client did not acquire LToUDP address")
            return
        }
        let clientSocket: UInt8 = 72

        func sendKIP(tid: UInt16, xo: Bool = false, opcode: KIPOpcode, ip: IPv4Address = .zero, hostname: String = "") async throws -> KIPControlMessage {
            let reqBody = KIPControlMessage.encodeRequest(opcode: opcode, ipAddress: ip, hostname: hostname)
            let atpReq = KIPATPHeader.buildRequest(transactionID: tid, xo: xo, bitmap: 0x01, data: reqBody)
            try await clientIO.sendDDP(
                destination: gwAddr,
                sourceSocket: clientSocket,
                protocolType: DDPConstants.protocolATP,
                payload: atpReq
            )
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if let dgram = try await clientIO.readDDP(),
                   dgram.protocolType == DDPConstants.protocolATP,
                   dgram.destinationSocket == clientSocket,
                   let atp = KIPATPHeader.parse(dgram.payload),
                   atp.isResponse,
                   atp.transactionID == tid,
                   let msg = KIPControlMessage.parse(atp.data) {
                    return msg
                }
            }
            throw NSError(domain: "MacIPTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for KIP reply \(opcode)"])
        }

        // 1. NBP lookup for `=:IPGATEWAY@*` discovers our gateway on socket 72
        let nbpLookup = NBPBuilder.lookupPacket(
            object: "=",
            type: MacIPConstants.nbpGatewayType,
            zone: "*",
            id: 1,
            address: AppleTalkAddress(network: clientAddr.network, node: clientAddr.node, socket: clientSocket)
        )
        try await clientIO.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            sourceSocket: clientSocket,
            protocolType: DDPConstants.protocolNBP,
            payload: nbpLookup
        )
        var discoveredGW: NBPTuple?
        let nbpDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < nbpDeadline {
            if let dgram = try await clientIO.readDDP(),
               dgram.protocolType == DDPConstants.protocolNBP,
               let first = NBPParser.parseLookupReply(dgram.payload).first {
                discoveredGW = first
                break
            }
        }
        #expect(discoveredGW?.object == "Test MacIP GW")
        #expect(discoveredGW?.type == "IPGATEWAY")
        #expect(discoveredGW?.socket == gwAddr.socket)

        // 2. IPASSIGN (op 1) with XO=true allocates .10
        let assign1 = try await sendKIP(tid: 100, xo: true, opcode: .ipAssign)
        #expect(assign1.knownOpcode == .ipAssign)
        #expect(assign1.ipAddress == IPv4Address(192, 168, 199, 10))
        #expect(assign1.gatewayIP == IPv4Address(192, 168, 199, 1))
        #expect(assign1.subnetMask == IPv4Address(255, 255, 255, 0))
        #expect(assign1.nameServer == IPv4Address(1, 1, 1, 1))
        #expect(assign1.broadcast == IPv4Address(192, 168, 199, 255))

        // Duplicate XO TReq returns identical cached reply
        let assignDup = try await sendKIP(tid: 100, xo: true, opcode: .ipAssign)
        #expect(assignDup.ipAddress == assign1.ipAddress)

        // Send TRel cleanly
        try await clientIO.sendDDP(
            destination: gwAddr,
            sourceSocket: clientSocket,
            protocolType: DDPConstants.protocolATP,
            payload: KIPATPHeader.buildRelease(transactionID: 100)
        )

        // 3. IPNAME (op 2) resolves known hostname and returns error on unknown hostname
        let nameHit = try await sendKIP(tid: 101, opcode: .ipName, hostname: "apple.classic")
        #expect(nameHit.knownOpcode == .ipName)
        #expect(nameHit.ipAddress == IPv4Address(17, 253, 144, 10))

        let nameMiss = try await sendKIP(tid: 102, opcode: .ipName, hostname: "missing.invalid")
        #expect(nameMiss.knownOpcode == .ipError)

        // 4. IPSERVER (op 5) and IPBROADCAST (op 6)
        let srvReply = try await sendKIP(tid: 103, opcode: .ipServer)
        #expect(srvReply.knownOpcode == .ipServer)
        #expect(srvReply.gatewayIP == IPv4Address(192, 168, 199, 1))

        let bcastReply = try await sendKIP(tid: 104, opcode: .ipBroadcast)
        #expect(bcastReply.knownOpcode == .ipBroadcast)
        #expect(bcastReply.ipAddress == IPv4Address(192, 168, 199, 255))

        // 5. IPRELEASE (op 3) releases .10
        let relReply = try await sendKIP(tid: 105, opcode: .ipRelease, ip: IPv4Address(192, 168, 199, 10))
        #expect(relReply.knownOpcode == .ipRelease)
        #expect(relReply.ipAddress == IPv4Address(192, 168, 199, 10))

        // 6. IPSTATIC (op 4) confirms .50 and rejects out-of-subnet IP
        let staticOK = try await sendKIP(tid: 106, opcode: .ipStatic, ip: IPv4Address(192, 168, 199, 50))
        #expect(staticOK.knownOpcode == .ipStatic)
        #expect(staticOK.ipAddress == IPv4Address(192, 168, 199, 50))

        let staticBad = try await sendKIP(tid: 107, opcode: .ipStatic, ip: IPv4Address(10, 0, 0, 5))
        #expect(staticBad.knownOpcode == .ipError)

        // 7. NBP Proxy ARP: lookup for off-subnet `8.8.8.8:IPADDRESS@*` resolves to gateway!
        let proxyLookup = NBPBuilder.lookupPacket(
            object: "8.8.8.8",
            type: MacIPConstants.nbpAddressType,
            zone: "*",
            id: 2,
            address: AppleTalkAddress(network: clientAddr.network, node: clientAddr.node, socket: clientSocket)
        )
        try await clientIO.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            sourceSocket: clientSocket,
            protocolType: DDPConstants.protocolNBP,
            payload: proxyLookup
        )
        var proxyTuple: NBPTuple?
        let proxyDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < proxyDeadline {
            if let dgram = try await clientIO.readDDP(),
               dgram.protocolType == DDPConstants.protocolNBP,
               let first = NBPParser.parseLookupReply(dgram.payload).first {
                proxyTuple = first
                break
            }
        }
        #expect(proxyTuple?.object == "8.8.8.8")
        #expect(proxyTuple?.node == gwAddr.node)
        #expect(proxyTuple?.socket == gwAddr.socket)
    }
}

// MARK: - 3. End-to-End Loopback Test (IPASSIGN + ICMP Ping + UDP NAT + TCP NAT)

private final class LoopbackUDPEchoHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let env = unwrapInboundIn(data)
        var reply = env.data
        if let bytes = reply.readBytes(length: reply.readableBytes) {
            var out = context.channel.allocator.buffer(capacity: bytes.count + 5)
            out.writeString("ECHO:")
            out.writeBytes(bytes)
            context.writeAndFlush(wrapOutboundOut(AddressedEnvelope(remoteAddress: env.remoteAddress, data: out)), promise: nil)
        }
    }
}

private final class LoopbackTCPEchoHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buf = unwrapInboundIn(data)
        context.writeAndFlush(wrapOutboundOut(buf), promise: nil)
    }
}

@Suite("MacIP End-to-End Userspace NAT Loopback Tests")
struct MacIPEndToEndTests {

    @Test("Simulated Classic Mac: IPASSIGN -> ICMP ping gateway -> UDP NAT echo -> TCP NAT multi-segment echo & close")
    func testEndToEndLoopback() async throws {
        // 1. Start local loopback UDP echo server & TCP echo server on ephemeral ports (zero root, zero internet).
        let serverGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let udpChannel = try await DatagramBootstrap(group: serverGroup)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { ch in ch.pipeline.addHandler(LoopbackUDPEchoHandler()) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let udpPort = UInt16(udpChannel.localAddress!.port!)

        let tcpChannel = try await ServerBootstrap(group: serverGroup)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in ch.pipeline.addHandler(LoopbackTCPEchoHandler()) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let tcpPort = UInt16(tcpChannel.localAddress!.port!)

        // 2. Stand up virtual AppleTalk LToUDP bus with MacIPGateway and a simulated Classic Mac client.
        let bus = LToUDPPacketBus()
        let gwIO = LToUDPService(isServerNode: true, preferredNode: 201, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let macIO = LToUDPService(isServerNode: false, preferredNode: 55, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)

        let config = MacIPGatewayConfiguration(
            gatewayName: "Loopback MacIP",
            subnet: IPv4Subnet(cidr: "192.168.199.0/24")!,
            dnsServer: IPv4Address(1, 1, 1, 1),
            enableICMPProxy: false
        )
        let gateway = MacIPGateway(io: gwIO, interface: "ltoudp://loopback", ownsIO: true, configuration: config)
        let gwAddr = try await gateway.start()
        try await macIO.open(interface: "ltoudp://loopback", promiscuous: true)

        defer {
            Task {
                await gateway.stop()
                await macIO.close()
                try? await udpChannel.close().get()
                try? await tcpChannel.close().get()
                try? await serverGroup.shutdownGracefully()
            }
        }

        let macSocket: UInt8 = 72

        func readNextIPv4(timeout: Duration = .seconds(3)) async throws -> IPv4Packet {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if let dgram = try await macIO.readDDP(),
                   dgram.protocolType == MacIPConstants.ddpProtocolIP,
                   dgram.destinationSocket == macSocket {
                    #expect(dgram.payload.count <= MacIPMTU.maxDDPPayload)
                    if let ip = IPv4Packet.parse(dgram.payload, validateChecksum: true) {
                        return ip
                    }
                }
            }
            throw NSError(domain: "MacIPE2E", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for DDP type 22 IPv4 packet"])
        }

        // Step A: Classic Mac obtains dynamic IP via KIP IPASSIGN
        let assignReq = KIPATPHeader.buildRequest(
            transactionID: 1,
            data: KIPControlMessage.encodeRequest(opcode: .ipAssign)
        )
        try await macIO.sendDDP(
            destination: gwAddr,
            sourceSocket: macSocket,
            protocolType: DDPConstants.protocolATP,
            payload: assignReq
        )
        var macIP: IPv4Address?
        let assignDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < assignDeadline {
            if let dgram = try await macIO.readDDP(),
               dgram.protocolType == DDPConstants.protocolATP,
               let atp = KIPATPHeader.parse(dgram.payload),
               atp.isResponse,
               let reply = KIPControlMessage.parse(atp.data) {
                macIP = reply.ipAddress
                break
            }
        }
        let clientIP = try #require(macIP)
        #expect(clientIP == IPv4Address(192, 168, 199, 10))

        // Step B: Classic Mac pings gateway IP (192.168.199.1) over DDP type 22 -> ICMP Echo Reply
        let pingPayload = Data("Hello Classic Mac!".utf8)
        let pingICMP = ICMPPacket(type: ICMPPacket.typeEchoRequest, identifier: 0x1337, sequence: 1, payload: pingPayload)
        let pingIP = IPv4Packet(
            identification: 1,
            protocolNumber: IPProtocol.icmp.rawValue,
            source: clientIP,
            destination: config.gatewayIP,
            payload: pingICMP.serialize()
        )
        try await macIO.sendDDP(
            destination: gwAddr,
            sourceSocket: macSocket,
            protocolType: MacIPConstants.ddpProtocolIP,
            payload: pingIP.serialize()
        )
        let pongIP = try await readNextIPv4()
        #expect(pongIP.source == config.gatewayIP)
        #expect(pongIP.destination == clientIP)
        let pongICMP = try #require(ICMPPacket.parse(pongIP.payload, validateChecksum: true))
        #expect(pongICMP.type == ICMPPacket.typeEchoReply)
        #expect(pongICMP.identifier == 0x1337)
        #expect(pongICMP.sequence == 1)
        #expect(pongICMP.payload == pingPayload)

        // Step C: Classic Mac sends UDP datagram to local loopback UDP echo server via userspace NAT
        let udpMsg = Data("MacTCP-UDP-Test".utf8)
        let udpReq = UDPPacket(sourcePort: 54321, destinationPort: udpPort, payload: udpMsg)
        let udpIP = IPv4Packet(
            identification: 2,
            protocolNumber: IPProtocol.udp.rawValue,
            source: clientIP,
            destination: .loopback,
            payload: udpReq.serialize(sourceIP: clientIP, destinationIP: .loopback)
        )
        try await macIO.sendDDP(
            destination: gwAddr,
            sourceSocket: macSocket,
            protocolType: MacIPConstants.ddpProtocolIP,
            payload: udpIP.serialize()
        )
        let udpRespIP = try await readNextIPv4()
        #expect(udpRespIP.source == .loopback)
        #expect(udpRespIP.destination == clientIP)
        let udpResp = try #require(UDPPacket.parse(udpRespIP.payload, sourceIP: .loopback, destinationIP: clientIP, validateChecksum: true))
        #expect(udpResp.sourcePort == udpPort)
        #expect(udpResp.destinationPort == 54321)
        #expect(udpResp.payload == Data("ECHO:MacTCP-UDP-Test".utf8))

        // Step D: Classic Mac opens TCP connection to local loopback TCP echo server through userspace NAT,
        // sends > 1100 bytes (requiring DDP-sized segmentation), verifies MSS clamping <= 536, receives all bytes, and closes cleanly.
        let clientTCPPort: UInt16 = 49200
        var clientSeq: UInt32 = 10_000

        func sendClientTCP(flags: TCPFlags, ack: UInt32, options: Data = Data(), payload: Data = Data()) async throws {
            let seg = TCPPacket(
                sourcePort: clientTCPPort,
                destinationPort: tcpPort,
                sequenceNumber: clientSeq,
                acknowledgmentNumber: ack,
                flags: flags,
                windowSize: 16384,
                options: options,
                payload: payload
            )
            let ip = IPv4Packet(
                identification: UInt16.random(in: 10...60000),
                protocolNumber: IPProtocol.tcp.rawValue,
                source: clientIP,
                destination: .loopback,
                payload: seg.serialize(sourceIP: clientIP, destinationIP: .loopback)
            )
            try await macIO.sendDDP(
                destination: gwAddr,
                sourceSocket: macSocket,
                protocolType: MacIPConstants.ddpProtocolIP,
                payload: ip.serialize()
            )
        }

        // D.1: SYN with MSS 1460 -> expect SYN|ACK with MSS <= 536
        try await sendClientTCP(flags: [.syn], ack: 0, options: TCPPacket.mssOptionData(1460))
        clientSeq &+= 1

        let synAckIP = try await readNextIPv4()
        let synAckTCP = try #require(TCPPacket.parse(synAckIP.payload, sourceIP: .loopback, destinationIP: clientIP, validateChecksum: true))
        #expect(synAckTCP.flags.contains(.syn))
        #expect(synAckTCP.flags.contains(.ack))
        #expect(synAckTCP.acknowledgmentNumber == clientSeq)
        let negotiatedMSS = try #require(synAckTCP.mssOption)
        #expect(negotiatedMSS <= MacIPMTU.clampedTCPMSS)

        var serverExpectedSeq = synAckTCP.sequenceNumber &+ 1

        // D.2: Complete 3-way handshake with ACK
        try await sendClientTCP(flags: [.ack], ack: serverExpectedSeq)

        // D.3: Send 1200 bytes in 3 DDP-sized chunks (400B each) and collect all echoed bytes
        let fullMessage = Data((0..<1200).map { UInt8(($0 * 7 + 13) & 0xFF) })
        for chunkStart in stride(from: 0, to: fullMessage.count, by: 400) {
            let chunk = Data(fullMessage[chunkStart..<min(chunkStart + 400, fullMessage.count)])
            try await sendClientTCP(flags: [.ack, .psh], ack: serverExpectedSeq, payload: chunk)
            clientSeq &+= UInt32(chunk.count)
        }

        var receivedEcho = Data()
        let tcpDeadline = ContinuousClock.now + .seconds(5)
        while receivedEcho.count < fullMessage.count && ContinuousClock.now < tcpDeadline {
            let pktIP = try await readNextIPv4(timeout: .seconds(2))
            guard pktIP.protocolNumber == IPProtocol.tcp.rawValue else { continue }
            let seg = try #require(TCPPacket.parse(pktIP.payload, sourceIP: .loopback, destinationIP: clientIP, validateChecksum: true))
            #expect(seg.payload.count <= Int(MacIPMTU.clampedTCPMSS))
            if !seg.payload.isEmpty && seg.sequenceNumber == serverExpectedSeq {
                receivedEcho.append(seg.payload)
                serverExpectedSeq &+= UInt32(seg.payload.count)
                try await sendClientTCP(flags: [.ack], ack: serverExpectedSeq)
            }
        }
        #expect(receivedEcho == fullMessage)

        // D.4: Clean FIN teardown
        try await sendClientTCP(flags: [.fin, .ack], ack: serverExpectedSeq)
        clientSeq &+= 1
        var sawFinOrAck = false
        let closeDeadline = ContinuousClock.now + .seconds(3)
        while !sawFinOrAck && ContinuousClock.now < closeDeadline {
            let pktIP = try await readNextIPv4(timeout: .seconds(1))
            guard pktIP.protocolNumber == IPProtocol.tcp.rawValue,
                  let seg = TCPPacket.parse(pktIP.payload, sourceIP: .loopback, destinationIP: clientIP, validateChecksum: true) else {
                continue
            }
            if seg.flags.contains(.fin) {
                serverExpectedSeq = seg.sequenceNumber &+ 1
                try await sendClientTCP(flags: [.ack], ack: serverExpectedSeq)
                sawFinOrAck = true
            } else if seg.flags.contains(.ack) && seg.acknowledgmentNumber == clientSeq {
                sawFinOrAck = true
            }
        }
        #expect(sawFinOrAck)

        // Step E: Verify live gateway snapshot reports lease & non-zero RX/TX traffic
        let snap = await gateway.snapshot()
        #expect(snap.isRunning)
        #expect(snap.leases.count == 1)
        #expect(snap.leases.first?.ipAddress == clientIP)
        #expect(snap.totalPacketsRx > 0)
        #expect(snap.totalPacketsTx > 0)
        #expect(snap.totalBytesRx > 0)
        #expect(snap.totalBytesTx > 0)
    }

    @Test("MacIPGatewaySnapshot stopped state and read-only lease inspection model")
    func testMacIPGatewaySnapshotModel() {
        let stopped = MacIPGatewaySnapshot.stopped
        #expect(stopped.isRunning == false)
        #expect(stopped.leases.isEmpty)
        #expect(stopped.boundAddress == nil)
        #expect(stopped.activeTCPConnections == 0)
        #expect(stopped.activeUDPFlows == 0)

        let dynamicLease = MacIPLease(
            ipAddress: IPv4Address(192, 168, 199, 10),
            appleTalkAddress: AppleTalkAddress(network: 65280, node: 42, socket: 72),
            kind: .dynamic,
            expiresAt: Date().addingTimeInterval(3600),
            bytesTx: 4096,
            bytesRx: 1024,
            packetsTx: 12,
            packetsRx: 6
        )
        let staticLease = MacIPLease(
            ipAddress: IPv4Address(192, 168, 199, 50),
            appleTalkAddress: AppleTalkAddress(network: 65280, node: 88, socket: 72),
            kind: .static,
            expiresAt: nil
        )
        let active = MacIPGatewaySnapshot(
            isRunning: true,
            gatewayName: "AfterTalk MacIP",
            interface: "vmenet0",
            boundAddress: AppleTalkAddress(network: 65280, node: 1, socket: 72),
            subnet: .defaultMacIP,
            gatewayIP: IPv4Subnet.defaultMacIP.defaultGateway,
            dnsServer: IPv4Address(1, 1, 1, 1),
            leases: [dynamicLease, staticLease],
            activeTCPConnections: 3,
            activeUDPFlows: 1,
            totalPacketsRx: 6,
            totalPacketsTx: 12,
            totalBytesRx: 1024,
            totalBytesTx: 4096,
            startedAt: Date()
        )
        #expect(active.isRunning)
        #expect(active.leases.count == 2)
        #expect(active.leases[0].appleTalkAddressString == "65280.42.72")
        #expect(active.leases[0].kind.displayLabel == "Dynamic")
        #expect(active.leases[1].kind.displayLabel == "Static")
        #expect(active.leases[1].expiresAt == nil)
    }
}
