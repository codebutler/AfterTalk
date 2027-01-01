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
@testable import MacIPGateway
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
            let atpReq = ATPPacketBuilder.requestPacket(transactionID: tid, userBytes: MacIPConstants.atpUserBytes, payload: reqBody, exactlyOnce: xo, bitmap: 0x01)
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
                   let atp = ATPHeader(data: dgram.payload),
                   atp.isResponse,
                   atp.transactionID == tid,
                   let msg = KIPControlMessage.parse(atp.payload) {
                    return msg
                }
            }
            throw NSError(domain: "MacIPTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for KIP reply \(opcode)"])
        }

        // 1. NBP lookup for `=:IPGATEWAY@*` MUST return dotted-decimal `<gatewayIP>:IPGATEWAY@*`
        //    (NOT `"Test MacIP GW"`): MacTCP 2.0.6 (`iplp 128` `findKIP @ 0x09c8` -> `FUN_00000bc4`)
        //    unconditionally parses `tuple.object` as dotted-decimal IPv4!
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
        #expect(discoveredGW?.object == config.gatewayIP.description)
        #expect(IPv4Address(discoveredGW?.object ?? "") == config.gatewayIP)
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
            payload: ATPPacketBuilder.releasePacket(transactionID: 100)
        )

        // 3. IPNAME (op 2) resolves known hostname and returns error on unknown hostname
        let nameHit = try await sendKIP(tid: 101, opcode: .ipName, hostname: "apple.classic")
        #expect(nameHit.knownOpcode == .ipName)
        #expect(nameHit.ipAddress == IPv4Address(17, 253, 144, 10))

        let nameMiss = try await sendKIP(tid: 102, opcode: .ipName, hostname: "missing.invalid")
        #expect(nameMiss.knownOpcode == .ipError)

        // 4. IPSERVER (op 3, MacTCP 2.0.6 `kipGetDNSAddr @ 0x0776`) MUST return DNS without revoking `.10` lease!
        #expect(KIPOpcode.ipServer.rawValue == 3)
        #expect(KIPOpcode.ipRelease.rawValue == 5)
        let srvReply = try await sendKIP(tid: 103, opcode: .ipServer)
        #expect(srvReply.opcode == 3)
        #expect(srvReply.knownOpcode == .ipServer)
        #expect(srvReply.nameServer == IPv4Address(1, 1, 1, 1))
        #expect(srvReply.gatewayIP == IPv4Address(192, 168, 199, 1))
        let snapAfterServer = await gateway.snapshot()
        #expect(snapAfterServer.leases.contains { $0.ipAddress == IPv4Address(192, 168, 199, 10) })

        // IPBROADCAST (op 6)
        let bcastReply = try await sendKIP(tid: 104, opcode: .ipBroadcast)
        #expect(bcastReply.knownOpcode == .ipBroadcast)
        #expect(bcastReply.ipAddress == IPv4Address(192, 168, 199, 255))

        // 5. IPRELEASE (op 5) explicitly releases .10
        let relReply = try await sendKIP(tid: 105, opcode: .ipRelease, ip: IPv4Address(192, 168, 199, 10))
        #expect(relReply.opcode == 5)
        #expect(relReply.knownOpcode == .ipRelease)
        #expect(relReply.ipAddress == IPv4Address(192, 168, 199, 10))
        let snapAfterRelease = await gateway.snapshot()
        #expect(!snapAfterRelease.leases.contains { $0.ipAddress == IPv4Address(192, 168, 199, 10) })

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

    @Test("Authentic MacTCP 2.0.6 boot sequence (findKIP -> 164B IPGP_ASSIGN -> 164B IPGP_SERVER) preserves dynamic lease & Proxy ARP honors Atlk_probe")
    func testMacTCP206AuthenticBootAndProxyARPScoping() async throws {
        let bus = LToUDPPacketBus()
        let gwIO = LToUDPService(isServerNode: true, preferredNode: 205, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let clientIO = LToUDPService(isServerNode: false, preferredNode: 66, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)

        let subnet = IPv4Subnet(cidr: "192.168.100.0/24")!
        let config = MacIPGatewayConfiguration(
            gatewayName: "AfterTalk MacIP",
            subnet: subnet,
            dnsServer: IPv4Address(9, 9, 9, 9),
            enableICMPProxy: false
        )
        let gateway = MacIPGateway(io: gwIO, interface: "ltoudp://mactcp-re", ownsIO: true, configuration: config)
        let gwAddr = try await gateway.start()
        try await clientIO.open(interface: "ltoudp://mactcp-re", promiscuous: true)
        defer {
            Task {
                await gateway.stop()
                await clientIO.close()
            }
        }

        let clientAddr = try #require(await clientIO.acquiredLocalAddress())
        let clientSocket: UInt8 = 72

        func nbpProbe(object: String, type: String, id: UInt8, wait: Duration) async throws -> NBPTuple? {
            let pkt = NBPBuilder.lookupPacket(
                object: object,
                type: type,
                zone: "*",
                id: id,
                address: AppleTalkAddress(network: clientAddr.network, node: clientAddr.node, socket: clientSocket)
            )
            try await clientIO.sendDDP(
                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                sourceSocket: clientSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: pkt
            )
            let deadline = ContinuousClock.now + wait
            while ContinuousClock.now < deadline {
                if let dgram = try await clientIO.readDDP(),
                   dgram.protocolType == DDPConstants.protocolNBP,
                   dgram.destinationSocket == clientSocket,
                   let tuple = NBPParser.parseLookupReply(dgram.payload).first {
                    return tuple
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            return nil
        }

        func sendRaw164ByteMacTCPATP(tid: UInt16, rawOpcode: UInt32) async throws -> Data {
            // MacTCP 2.0.6 (`iplp 128` `kipGetIPAddr @ 0x0712` / `kipGetDNSAddr @ 0x0776`)
            // sends a 164-byte (`0xA4`) ATP ALO TReq with BE UInt32 opcode at offset +0.
            var body = Data(repeating: 0, count: 164)
            body[0] = UInt8((rawOpcode >> 24) & 0xFF)
            body[1] = UInt8((rawOpcode >> 16) & 0xFF)
            body[2] = UInt8((rawOpcode >> 8) & 0xFF)
            body[3] = UInt8(rawOpcode & 0xFF)
            let atpReq = ATPPacketBuilder.requestPacket(transactionID: tid, userBytes: MacIPConstants.atpUserBytes, payload: body, exactlyOnce: false, bitmap: 0x01)
            try await clientIO.sendDDP(
                destination: gwAddr,
                sourceSocket: clientSocket,
                protocolType: DDPConstants.protocolATP,
                payload: atpReq
            )
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if let dgram = try await clientIO.readDDP(),
                   dgram.protocolType == DDPConstants.protocolATP,
                   dgram.destinationSocket == clientSocket,
                   let atp = ATPHeader(data: dgram.payload),
                   atp.isResponse,
                   atp.transactionID == tid {
                    #expect(atp.control == 0x90) // TResp | EOM
                    #expect(atp.userBytes == 0x0001_0000) // 0x00010000
                    return atp.payload
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw NSError(domain: "MacIPTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for MacTCP ATP reply"])
        }

        // Step 1: `findKIP @ 0x09c8` -> `=:IPGATEWAY@*` MUST return dotted-decimal gateway IP (`192.168.100.1`).
        let gwTuple = try #require(await nbpProbe(object: "=", type: "IPGATEWAY", id: 10, wait: .seconds(5)))
        #expect(gwTuple.object == "192.168.100.1")
        #expect(gwTuple.socket == 72)

        // Step 2: `kipGetIPAddr @ 0x0712` -> raw opcode 0x00000001 (`IPGP_ASSIGN`).
        let assignRaw = try await sendRaw164ByteMacTCPATP(tid: 501, rawOpcode: 1)
        let assignParsed = try #require(KIPControlMessage.parse(assignRaw))
        #expect(assignParsed.opcode == 1)
        #expect(assignParsed.ipAddress == IPv4Address(192, 168, 100, 10))
        #expect(assignParsed.nameServer == IPv4Address(9, 9, 9, 9))

        // Step 3: `kipGetDNSAddr @ 0x0776` -> raw opcode 0x00000003 (`IPGP_SERVER`) sent immediately after ASSIGN.
        // Verify reply[0..3] == 3, reply[8..11] == primary DNS, and the dynamic lease is STILL active!
        let dnsRaw = try await sendRaw164ByteMacTCPATP(tid: 502, rawOpcode: 3)
        let dnsParsed = try #require(KIPControlMessage.parse(dnsRaw))
        #expect(dnsParsed.opcode == 3)
        #expect(dnsParsed.nameServer == IPv4Address(9, 9, 9, 9))
        let leasesAfterDNS = await gateway.snapshot().leases
        #expect(leasesAfterDNS.count == 1)
        #expect(leasesAfterDNS.first?.ipAddress == IPv4Address(192, 168, 100, 10))

        // Step 4: Proxy ARP scoping (`Atlk_probe @ 0x0834`):
        // - Unassigned on-subnet manual IP `192.168.100.77:IPADDRESS@*` MUST NOT get a Proxy ARP reply.
        let manualProbe = try await nbpProbe(object: "192.168.100.77", type: "IPADDRESS", id: 11, wait: .milliseconds(250))
        #expect(manualProbe == nil)

        // - Assigned on-subnet client IP `192.168.100.10:IPADDRESS@*` MUST NOT be answered by the gateway.
        let leasedProbe = try await nbpProbe(object: "192.168.100.10", type: "IPADDRESS", id: 12, wait: .milliseconds(250))
        #expect(leasedProbe == nil)

        // - Gateway's own IP `192.168.100.1:IPADDRESS@*` MUST be answered.
        let gwIPProbe = try #require(await nbpProbe(object: "192.168.100.1", type: "IPADDRESS", id: 13, wait: .seconds(5)))
        #expect(gwIPProbe.object == "192.168.100.1")
        #expect(gwIPProbe.node == gwAddr.node)
        #expect(gwIPProbe.socket == 72)

        // - Off-subnet IP `1.1.1.1:IPADDRESS@*` MUST be answered by Proxy ARP.
        let offSubnetProbe = try #require(await nbpProbe(object: "1.1.1.1", type: "IPADDRESS", id: 14, wait: .seconds(5)))
        #expect(offSubnetProbe.object == "1.1.1.1")
        #expect(offSubnetProbe.node == gwAddr.node)
        #expect(offSubnetProbe.socket == 72)

        // Step 5: Raw opcode 0x00000005 (`IPGP_RELEASE`) revokes the dynamic lease cleanly.
        let releaseRaw = try await sendRaw164ByteMacTCPATP(tid: 503, rawOpcode: 5)
        let releaseParsed = try #require(KIPControlMessage.parse(releaseRaw))
        #expect(releaseParsed.opcode == 5)
        #expect(releaseParsed.ipAddress == IPv4Address(192, 168, 100, 10))
        #expect(await gateway.snapshot().leases.isEmpty)
    }

    @Test("AppleTalkNode mode registers dotted-decimal <gatewayIP>:IPGATEWAY@* exclusively for MacTCP findKIP")
    func testNodeModeRegistersGatewayIPForIPGATEWAY() async throws {
        let device = QueuedFrameDevice { _ in }
        let node = AppleTalkNode(device: device, mac: [0x02, 0xCA, 0xFE, 0x00, 0x00, 0x01])
        let subnet = IPv4Subnet(cidr: "192.168.222.0/24")!
        let config = MacIPGatewayConfiguration(
            gatewayName: "AfterTalk MacIP",
            subnet: subnet,
            gatewayIP: IPv4Address(192, 168, 222, 1),
            enableICMPProxy: false
        )
        let gateway = MacIPGateway(node: node, configuration: config)
        let bound = try await gateway.start()
        defer {
            Task {
                await gateway.stop()
                node.close()
            }
        }

        let gwTuples = try await node.lookup(
            object: "=",
            type: MacIPConstants.nbpGatewayType,
            zone: "*",
            timeout: .milliseconds(150),
            interval: .milliseconds(100)
        )
        #expect(gwTuples.count == 1)
        #expect(gwTuples.first?.object == "192.168.222.1")
        #expect(gwTuples.first?.type == "IPGATEWAY")
        #expect(gwTuples.first?.socket == bound.socket)

        let addrTuples = try await node.lookup(
            object: "=",
            type: MacIPConstants.nbpAddressType,
            zone: "*",
            timeout: .milliseconds(150),
            interval: .milliseconds(100)
        )
        #expect(addrTuples.count == 1)
        #expect(addrTuples.first?.object == "192.168.222.1")
        #expect(addrTuples.first?.type == "IPADDRESS")

        // It also answers for an address outside the subnet, so that Macs send such packets to it
        // (MacTCP 2.0.6 `getAtlkAddr`), but never for another address in the subnet.
        for (address, answers) in [("1.1.1.1", 1), ("192.168.222.9", 0)] {
            let found = try await node.lookup(
                object: address, type: MacIPConstants.nbpAddressType, zone: "*",
                timeout: .milliseconds(150), interval: .milliseconds(100)
            )
            #expect(found.count == answers, "\(address)")
            #expect(found.allSatisfy { $0.object == address && $0.socket == bound.socket })
        }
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

private final class LoopbackHTTPProxyStubHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private var received = Data()
    private var responded = false

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        if let bytes = buf.readBytes(length: buf.readableBytes) {
            received.append(contentsOf: bytes)
        }
        guard !responded, received.range(of: Data("\r\n\r\n".utf8)) != nil else {
            return
        }
        responded = true
        let body = "Hello from host-local Retro Proxy!"
        let response = "HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        var out = context.channel.allocator.buffer(capacity: response.utf8.count)
        out.writeString(response)
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(out)).whenComplete { _ in
            channel.close(promise: nil)
        }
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
            enableICMPProxy: false,
            hostServices: .standard(adding: [udpPort, tcpPort])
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

        func readNextIPv4(step: String, timeout: Duration = .seconds(10)) async throws -> IPv4Packet {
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
            throw NSError(domain: "MacIPE2E", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for DDP type 22 IPv4 packet during \(step)"])
        }

        // Step A: Classic Mac obtains dynamic IP via KIP IPASSIGN
        let assignReq = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: MacIPConstants.atpUserBytes,
            payload: KIPControlMessage.encodeRequest(opcode: .ipAssign),
            exactlyOnce: false,
            bitmap: 0x01
        )
        try await macIO.sendDDP(
            destination: gwAddr,
            sourceSocket: macSocket,
            protocolType: DDPConstants.protocolATP,
            payload: assignReq
        )
        var macIP: IPv4Address?
        let assignDeadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < assignDeadline {
            if let dgram = try await macIO.readDDP(),
               dgram.protocolType == DDPConstants.protocolATP,
               let atp = ATPHeader(data: dgram.payload),
               atp.isResponse,
               let reply = KIPControlMessage.parse(atp.payload) {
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
        let pongIP = try await readNextIPv4(step: "ICMP echo reply")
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
            destination: config.gatewayIP,
            payload: udpReq.serialize(sourceIP: clientIP, destinationIP: config.gatewayIP)
        )
        try await macIO.sendDDP(
            destination: gwAddr,
            sourceSocket: macSocket,
            protocolType: MacIPConstants.ddpProtocolIP,
            payload: udpIP.serialize()
        )
        let udpRespIP = try await readNextIPv4(step: "UDP NAT echo reply")
        #expect(udpRespIP.source == config.gatewayIP)
        #expect(udpRespIP.destination == clientIP)
        let udpResp = try #require(UDPPacket.parse(udpRespIP.payload, sourceIP: config.gatewayIP, destinationIP: clientIP, validateChecksum: true))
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
                destination: config.gatewayIP,
                payload: seg.serialize(sourceIP: clientIP, destinationIP: config.gatewayIP)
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

        let synAckIP = try await readNextIPv4(step: "TCP SYN-ACK")
        let synAckTCP = try #require(TCPPacket.parse(synAckIP.payload, sourceIP: config.gatewayIP, destinationIP: clientIP, validateChecksum: true))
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
        var bufferedTCP: [UInt32: Data] = [:]
        let tcpDeadline = ContinuousClock.now + .seconds(15)
        while receivedEcho.count < fullMessage.count && ContinuousClock.now < tcpDeadline {
            let pktIP = try await readNextIPv4(step: "TCP echo data (received \(receivedEcho.count)/\(fullMessage.count)B)", timeout: .seconds(10))
            guard pktIP.protocolNumber == IPProtocol.tcp.rawValue else { continue }
            let seg = try #require(TCPPacket.parse(pktIP.payload, sourceIP: config.gatewayIP, destinationIP: clientIP, validateChecksum: true))
            #expect(seg.payload.count <= Int(MacIPMTU.clampedTCPMSS))
            if !seg.payload.isEmpty {
                if seg.sequenceNumber == serverExpectedSeq {
                    receivedEcho.append(seg.payload)
                    serverExpectedSeq &+= UInt32(seg.payload.count)
                    while let nextChunk = bufferedTCP.removeValue(forKey: serverExpectedSeq) {
                        receivedEcho.append(nextChunk)
                        serverExpectedSeq &+= UInt32(nextChunk.count)
                    }
                    try await sendClientTCP(flags: [.ack], ack: serverExpectedSeq)
                } else if Int32(bitPattern: seg.sequenceNumber &- serverExpectedSeq) > 0 {
                    bufferedTCP[seg.sequenceNumber] = seg.payload
                }
            }
        }
        #expect(receivedEcho == fullMessage)

        // D.4: Clean FIN teardown
        try await sendClientTCP(flags: [.fin, .ack], ack: serverExpectedSeq)
        clientSeq &+= 1
        var sawFinOrAck = false
        let closeDeadline = ContinuousClock.now + .seconds(10)
        while !sawFinOrAck && ContinuousClock.now < closeDeadline {
            let pktIP = try await readNextIPv4(step: "TCP FIN/ACK close", timeout: .seconds(10))
            guard pktIP.protocolNumber == IPProtocol.tcp.rawValue,
                  let seg = TCPPacket.parse(pktIP.payload, sourceIP: config.gatewayIP, destinationIP: clientIP, validateChecksum: true) else {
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
        #expect(stopped.networks.isEmpty)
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
            networks: [AppleTalkServedNetwork(interface: "vmenet0", address: AppleTalkAddress(network: 65280, node: 1, socket: 72))],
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

    @Test("HostnameResolver and UserspaceNATEngine ICMP proxy stay off Swift's cooperative pool")
    func testConcurrentDNSAndICMPProxyDoNotStarveCooperativePool() async throws {
        // Fan out concurrent `getaddrinfo` lookups ("localhost") alongside a cooperative-pool
        // responsiveness probe to verify DNS resolution never pins cooperative worker threads.
        let resolved = await withTaskGroup(of: IPv4Address?.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await HostnameResolver.resolveIPv4("localhost")
                }
            }
            var ips: [IPv4Address] = []
            for await ip in group {
                if let ip { ips.append(ip) }
            }
            return ips
        }
        #expect(resolved.count == 8)
        #expect(resolved.allSatisfy { $0 == IPv4Address(127, 0, 0, 1) })

        // Verify concurrent proxied ICMP Echo requests (non-blocking O_NONBLOCK + DispatchSourceRead)
        // never starve the cooperative executor even if targets do not reply within 1.5s.
        let nat = UserspaceNATEngine(
            gatewayIP: IPv4Address(192, 168, 199, 1),
            dnsServer: IPv4Address(127, 0, 0, 1),
            enableICMPProxy: true,
            emitIPv4: { _ in }
        )
        await nat.start()
        defer { Task { await nat.stop() } }

        let clientIP = IPv4Address(192, 168, 199, 10)
        // Use RFC 5737 TEST-NET-1 (192.0.2.1) so any proxied ICMP ping times out cleanly without reply.
        // Fan out >= 3x core count (at least 12, capped at 36) pings: if ICMP ever regressed to
        // blocking Swift's cooperative pool (1.5s timeout each), this would serialize >= 3 waves
        // (>= 4.5s total; >= 6.0s on 3-core CI runners) before any cooperative probe could run.
        let unroutableTarget = IPv4Address(192, 0, 2, 1)
        let pingCount = UInt16(min(36, max(12, ProcessInfo.processInfo.activeProcessorCount * 3)))
        for seq in UInt16(1)...pingCount {
            let icmp = ICMPPacket(
                type: ICMPPacket.typeEchoRequest,
                code: 0,
                identifier: 0x4242,
                sequence: seq,
                payload: Data("strict-pool-test".utf8)
            )
            let ip = IPv4Packet(
                identification: seq,
                ttl: 64,
                protocolNumber: IPProtocol.icmp.rawValue,
                source: clientIP,
                destination: unroutableTarget,
                payload: icmp.serialize()
            )
            await nat.handleInboundPacket(ip)
        }

        // Cooperative pool must remain responsive well below the >= 4.5s multi-wave blocking floor
        // while still tolerating CPU contention on busy 3-core shared CI runners.
        let start = ContinuousClock.now
        let completedProbes = await withTaskGroup(of: Int.self) { group in
            for i in 0..<4 {
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(25))
                    return i
                }
            }
            var count = 0
            for await _ in group { count += 1 }
            return count
        }
        let elapsed = ContinuousClock.now - start
        #expect(completedProbes == 4)
        #expect(elapsed < .milliseconds(3500), "Cooperative pool stalled for \(elapsed) with \(pingCount) unroutable ICMP pings in flight")
    }

    @Test("UserspaceNATEngine gatewayIP target resolution: TCP -> 127.0.0.1, UDP:53 -> dnsServer, UDP non-53 -> 127.0.0.1")
    func testGatewayIPTargetResolutionRules() {
        let gatewayIP = IPv4Address(192, 168, 223, 1)
        let dnsServer = IPv4Address(9, 9, 9, 9)
        let externalIP = IPv4Address(93, 184, 216, 34)

        // TCP: virtual gatewayIP maps to host loopback for all host-local services; external IPs stay untouched.
        #expect(UserspaceNATEngine.resolveTCPTargetIP(remoteIP: gatewayIP, gatewayIP: gatewayIP) == .loopback)
        #expect(UserspaceNATEngine.resolveTCPTargetIP(remoteIP: externalIP, gatewayIP: gatewayIP) == externalIP)

        // UDP: gatewayIP:53 preserves transparent forwarding to dnsServer; non-53 gatewayIP maps to 127.0.0.1.
        #expect(
            UserspaceNATEngine.resolveUDPTargetIP(
                destinationIP: gatewayIP,
                destinationPort: 53,
                gatewayIP: gatewayIP,
                dnsServer: dnsServer
            ) == dnsServer
        )
        #expect(
            UserspaceNATEngine.resolveUDPTargetIP(
                destinationIP: gatewayIP,
                destinationPort: 123,
                gatewayIP: gatewayIP,
                dnsServer: dnsServer
            ) == .loopback
        )
        #expect(
            UserspaceNATEngine.resolveUDPTargetIP(
                destinationIP: gatewayIP,
                destinationPort: 1984,
                gatewayIP: gatewayIP,
                dnsServer: dnsServer
            ) == .loopback
        )
        // External UDP destinations (both port 53 and non-53) remain unchanged.
        #expect(
            UserspaceNATEngine.resolveUDPTargetIP(
                destinationIP: externalIP,
                destinationPort: 53,
                gatewayIP: gatewayIP,
                dnsServer: dnsServer
            ) == externalIP
        )
        #expect(
            UserspaceNATEngine.resolveUDPTargetIP(
                destinationIP: externalIP,
                destinationPort: 123,
                gatewayIP: gatewayIP,
                dnsServer: dnsServer
            ) == externalIP
        )
    }

    @Test("UserspaceNATEngine routes gatewayIP TCP HTTP and non-53 UDP traffic to 127.0.0.1 while preserving gatewayIP source headers")
    func testGatewayIPLoopbackHTTPAndUDPEndToEnd() async throws {
        let serverGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let httpChannel = try await ServerBootstrap(group: serverGroup)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                ch.pipeline.addHandler(LoopbackHTTPProxyStubHandler())
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let httpPort = UInt16(httpChannel.localAddress!.port!)

        let udpChannel = try await DatagramBootstrap(group: serverGroup)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { ch in
                ch.pipeline.addHandler(LoopbackUDPEchoHandler())
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let udpPort = UInt16(udpChannel.localAddress!.port!)

        let (packetStream, packetCont) = AsyncStream<Data>.makeStream()
        var packetIter = packetStream.makeAsyncIterator()

        let gatewayIP = IPv4Address(192, 168, 223, 1)
        let clientIP = IPv4Address(192, 168, 223, 10)
        let nat = UserspaceNATEngine(
            gatewayIP: gatewayIP,
            dnsServer: IPv4Address(1, 1, 1, 1),
            enableICMPProxy: false,
            hostServices: .standard(adding: [httpPort, udpPort]),
            emitIPv4: { data in
                packetCont.yield(data)
            }
        )
        await nat.start()
        defer {
            packetCont.finish()
            Task {
                await nat.stop()
                try? await httpChannel.close().get()
                try? await udpChannel.close().get()
                try? await serverGroup.shutdownGracefully()
            }
        }

        // 1. TCP: Classic Mac sends SYN + HTTP proxy request to gatewayIP:<httpPort> (NOT 127.0.0.1!).
        let clientPort: UInt16 = 50_123
        var clientSeq: UInt32 = 20_000

        func sendTCP(flags: TCPFlags, ack: UInt32, options: Data = Data(), payload: Data = Data()) async {
            let tcp = TCPPacket(
                sourcePort: clientPort,
                destinationPort: httpPort,
                sequenceNumber: clientSeq,
                acknowledgmentNumber: ack,
                flags: flags,
                windowSize: 16_384,
                options: options,
                payload: payload
            )
            let ip = IPv4Packet(
                identification: UInt16.random(in: 1...60_000),
                ttl: 64,
                protocolNumber: IPProtocol.tcp.rawValue,
                source: clientIP,
                destination: gatewayIP,
                payload: tcp.serialize(sourceIP: clientIP, destinationIP: gatewayIP)
            )
            await nat.handleInboundPacket(ip)
        }

        await sendTCP(flags: [.syn], ack: 0, options: TCPPacket.mssOptionData(1460))
        clientSeq &+= 1

        let synAckRaw = try #require(await packetIter.next())
        let synAckIP = try #require(IPv4Packet.parse(synAckRaw, validateChecksum: true))
        #expect(synAckIP.source == gatewayIP)
        #expect(synAckIP.destination == clientIP)
        let synAckTCP = try #require(TCPPacket.parse(synAckIP.payload, sourceIP: gatewayIP, destinationIP: clientIP, validateChecksum: true))
        #expect(synAckTCP.flags.contains(.syn))
        #expect(synAckTCP.flags.contains(.ack))
        #expect(synAckTCP.sourcePort == httpPort)
        #expect(synAckTCP.destinationPort == clientPort)
        #expect(synAckTCP.acknowledgmentNumber == clientSeq)

        var serverExpectedSeq = synAckTCP.sequenceNumber &+ 1

        // Complete 3-way handshake + send HTTP/1.0 proxy request to gatewayIP:<httpPort>.
        let httpReq = Data("GET http://example.retro/hello HTTP/1.0\r\nHost: example.retro\r\n\r\n".utf8)
        await sendTCP(flags: [.ack, .psh], ack: serverExpectedSeq, payload: httpReq)
        clientSeq &+= UInt32(httpReq.count)

        var httpResponseBytes = Data()
        var sawFIN = false
        for _ in 0..<12 {
            guard let raw = await packetIter.next() else { break }
            let ip = try #require(IPv4Packet.parse(raw, validateChecksum: true))
            #expect(ip.source == gatewayIP)
            #expect(ip.destination == clientIP)
            let seg = try #require(TCPPacket.parse(ip.payload, sourceIP: gatewayIP, destinationIP: clientIP, validateChecksum: true))
            #expect(seg.sourcePort == httpPort)
            #expect(seg.destinationPort == clientPort)
            if !seg.payload.isEmpty && seg.sequenceNumber == serverExpectedSeq {
                httpResponseBytes.append(seg.payload)
                serverExpectedSeq &+= UInt32(seg.payload.count)
                await sendTCP(flags: [.ack], ack: serverExpectedSeq)
            }
            if seg.flags.contains(.fin) {
                serverExpectedSeq &+= 1
                await sendTCP(flags: [.fin, .ack], ack: serverExpectedSeq)
                sawFIN = true
                break
            }
        }
        let httpResponseText = String(decoding: httpResponseBytes, as: UTF8.self)
        #expect(httpResponseText.contains("HTTP/1.0 200 OK"))
        #expect(httpResponseText.contains("Hello from host-local Retro Proxy!"))
        #expect(sawFIN)

        // 2. UDP: Classic Mac sends non-53 UDP datagram to gatewayIP:<udpPort> -> maps to 127.0.0.1:<udpPort>,
        //    reply returns to Classic Mac with source IP == gatewayIP.
        let udpPayload = Data("NTP-or-host-UDP".utf8)
        let udpReq = UDPPacket(sourcePort: 51_234, destinationPort: udpPort, payload: udpPayload)
        let udpIP = IPv4Packet(
            identification: 77,
            ttl: 64,
            protocolNumber: IPProtocol.udp.rawValue,
            source: clientIP,
            destination: gatewayIP,
            payload: udpReq.serialize(sourceIP: clientIP, destinationIP: gatewayIP)
        )
        await nat.handleInboundPacket(udpIP)

        var udpReplyPacket: IPv4Packet?
        for _ in 0..<6 {
            guard let raw = await packetIter.next() else { break }
            if let ip = IPv4Packet.parse(raw, validateChecksum: true),
               ip.protocolNumber == IPProtocol.udp.rawValue {
                udpReplyPacket = ip
                break
            }
        }
        let udpRespIP = try #require(udpReplyPacket)
        #expect(udpRespIP.source == gatewayIP)
        #expect(udpRespIP.destination == clientIP)
        let udpResp = try #require(UDPPacket.parse(udpRespIP.payload, sourceIP: gatewayIP, destinationIP: clientIP, validateChecksum: true))
        #expect(udpResp.sourcePort == udpPort)
        #expect(udpResp.destinationPort == 51_234)
        #expect(udpResp.payload == Data("ECHO:NTP-or-host-UDP".utf8))
    }
}

@Suite("MacIP gateway: names and kept replies", .timeLimit(.minutes(1)))
struct MacIPGatewayLinkTests {
    @Test("The release timer of a request is 30 seconds to 8 minutes")
    func releaseTimer() throws {
        let seconds = try (0...7).map { bits -> Int in
            var packet = ATPPacketBuilder.requestPacket(transactionID: 1, userBytes: MacIPConstants.atpUserBytes, payload: Data(), exactlyOnce: true, bitmap: 1)
            packet[0] |= UInt8(bits)
            return try #require(ATPHeader(data: packet)).releaseTimeout.seconds
        }
        #expect(seconds == [30, 60, 120, 240, 480, 30, 30, 30])
    }

    @Test("On LocalTalk a lookup in any zone finds the gateway, and unreleased replies are limited")
    func localTalk() async throws {
        let bus = LToUDPPacketBus()
        let gatewayIO = LToUDPService(isServerNode: true, preferredNode: 203, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let mac = LToUDPService(isServerNode: false, preferredNode: 43, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        let gateway = MacIPGateway(
            io: gatewayIO, interface: "ltoudp://test", ownsIO: true,
            configuration: MacIPGatewayConfiguration(
                gatewayName: "GW", subnet: try #require(IPv4Subnet(cidr: "192.168.199.0/24")), enableICMPProxy: false
            )
        )
        let address = try await gateway.start()
        try await mac.open(interface: "ltoudp://test", promiscuous: true)
        let own = try #require(await mac.acquiredLocalAddress())
        #expect(address.node == 203)

        func next(_ protocolType: UInt8) async throws -> AppleTalkDatagram? {
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                if let datagram = try await mac.readDDP(), datagram.protocolType == protocolType, datagram.destinationSocket == 72 {
                    return datagram
                }
            }
            return nil
        }
        // What the Chooser of System 6 sends on a cable without a router.
        try await mac.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket), sourceSocket: 72,
            protocolType: DDPConstants.protocolNBP,
            payload: NBPBuilder.lookupPacket(
                object: "=", type: MacIPConstants.nbpGatewayType, zone: "Reserved for use by the Chooser.", id: 3,
                address: AppleTalkAddress(network: own.network, node: own.node, socket: 72)
            )
        )
        #expect(NBPParser.parseLookupReply(try #require(await next(DDPConstants.protocolNBP)).payload).first?.type == "IPGATEWAY")

        let body = KIPControlMessage.encodeRequest(opcode: .ipServer, ipAddress: .zero, hostname: "")
        for id in 1...300 as ClosedRange<UInt16> {
            try await mac.sendDDP(
                destination: address, sourceSocket: 72, protocolType: DDPConstants.protocolATP,
                payload: ATPPacketBuilder.requestPacket(transactionID: id, userBytes: MacIPConstants.atpUserBytes, payload: body, exactlyOnce: true, bitmap: 1)
            )
            #expect(try await next(DDPConstants.protocolATP) != nil)
        }
        #expect(await gateway.keptReplyCount == 256)
        await gateway.stop()
        await mac.close()
    }

    @Test("An address whose lease ran out goes to another Mac last")
    func expiredAddresses() throws {
        var leases = MacIPLeaseManager(
            subnet: try #require(IPv4Subnet(cidr: "192.168.199.0/24")),
            poolRange: IPv4Address(192, 168, 199, 10)...IPv4Address(192, 168, 199, 11)
        )
        let start = Date(), later = start + 3601
        func mac(_ node: UInt8) -> AppleTalkAddress { AppleTalkAddress(network: 1, node: node, socket: 72) }
        #expect(leases.assignDynamic(for: mac(10), now: start)?.ipAddress == IPv4Address(192, 168, 199, 10))

        // An unused address first, without asking anybody.
        #expect(leases.addressToVerify(for: mac(11), now: later) == nil)
        #expect(leases.assignDynamic(for: mac(11), now: later)?.ipAddress == IPv4Address(192, 168, 199, 11))
        // Then the old one, to be checked unless its Mac itself returns.
        #expect(leases.addressToVerify(for: mac(10), now: later) == nil)
        #expect(leases.addressToVerify(for: mac(12), now: later) == IPv4Address(192, 168, 199, 10))
        leases.confirmUnused(IPv4Address(192, 168, 199, 10))
        #expect(leases.addressToVerify(for: mac(12), now: later) == nil)
        #expect(leases.assignDynamic(for: mac(12), now: later)?.ipAddress == IPv4Address(192, 168, 199, 10))
    }

    @Test("A pool of millions of addresses is not searched for every Mac", .timeLimit(.minutes(1)))
    func largePool() throws {
        var leases = MacIPLeaseManager(
            subnet: try #require(IPv4Subnet(cidr: "10.0.0.0/8")),
            poolRange: IPv4Address(10, 0, 0, 2)...IPv4Address(10, 255, 255, 254)
        )
        let start = ContinuousClock.now
        for node in UInt8(1)...100 {
            let mac = AppleTalkAddress(network: 1, node: node, socket: 72)
            #expect(leases.addressToVerify(for: mac) == nil)
            #expect(leases.assignDynamic(for: mac)?.ipAddress == IPv4Address(10, 0, 0, 1 + node))
        }
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test("An idle Mac keeps its address as long as it answers for it", arguments: [true, false])
    func idleMacKeepsAddress(answers: Bool) async throws {
        let bus = LToUDPPacketBus()
        func station(_ node: UInt8, isServer: Bool = false) -> LToUDPService {
            LToUDPService(isServerNode: isServer, preferredNode: node, probeCount: 1, probeInterval: .milliseconds(5), bus: bus)
        }
        let address = IPv4Address(192, 168, 199, 10)
        let gateway = MacIPGateway(
            io: station(203, isServer: true), interface: "ltoudp://test", ownsIO: true,
            configuration: MacIPGatewayConfiguration(
                gatewayName: "GW", subnet: try #require(IPv4Subnet(cidr: "192.168.199.0/24")),
                poolRange: address...address, enableICMPProxy: false
            )
        )
        let gatewayAddress = try await gateway.start()
        let idle = station(43), new = station(44)
        try await idle.open(interface: "ltoudp://test", promiscuous: true)
        try await new.open(interface: "ltoudp://test", promiscuous: true)
        let idleNode = try #require(await idle.acquiredLocalAddress())

        func requestAddress(_ mac: LToUDPService) async throws -> KIPControlMessage? {
            try await mac.sendDDP(
                destination: gatewayAddress, sourceSocket: 72, protocolType: DDPConstants.protocolATP,
                payload: ATPPacketBuilder.requestPacket(
                    transactionID: 1, userBytes: MacIPConstants.atpUserBytes,
                    payload: KIPControlMessage.encodeRequest(opcode: .ipAssign, ipAddress: .zero, hostname: ""),
                    exactlyOnce: true, bitmap: 1
                )
            )
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                if let datagram = try await mac.readDDP(), datagram.protocolType == DDPConstants.protocolATP,
                   let packet = ATPHeader(data: datagram.payload) {
                    return KIPControlMessage.parse(packet.payload)
                }
            }
            return nil
        }
        #expect(try await requestAddress(idle)?.ipAddress == address)
        await gateway.expireLeases(asOf: Date() + 7200)

        let answering = Task {
            while answers, !Task.isCancelled {
                // Only what is sent to this Mac itself, as if it were behind a router.
                guard let datagram = try await idle.readDDP(), datagram.protocolType == DDPConstants.protocolNBP,
                      datagram.destinationNode == idleNode.node,
                      let lookup = NBPParser.parseLookupRequest(datagram.payload), lookup.tuple.object == address.description
                else { continue }
                try await idle.sendDDP(
                    destination: AppleTalkAddress(network: lookup.tuple.network, node: lookup.tuple.node, socket: lookup.tuple.socket),
                    sourceSocket: NBPConstants.nisSocket, protocolType: DDPConstants.protocolNBP,
                    payload: NBPBuilder.lookupReplyPacket(id: lookup.id, tuples: [NBPTuple(
                        network: idleNode.network, node: idleNode.node, socket: 72, enumerator: 1,
                        object: address.description, type: "IPADDRESS", zone: "*"
                    )])
                )
            }
        }
        let reply = try #require(try await requestAddress(new))
        #expect(reply.knownOpcode == (answers ? .ipError : .ipAssign))
        #expect(await gateway.snapshot().leases.map(\.appleTalkAddress.node) == [answers ? idleNode.node : 44])
        answering.cancel()
        await gateway.stop()
        await idle.close()
        await new.close()
    }
}
