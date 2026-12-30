// AUXMacIPInteropTests.swift
// MacIPGatewayTests
//
// Spec-verified protocol & wire-loopback interoperability tests for Apple A/UX 3.1.1
// MacTCP / MacIP (KIP) interoperability over EtherTalk Phase 2.
//
// NOTE: These are deterministic protocol-spec and in-process EtherTalk Phase 2 loopback
// tests. They do NOT represent live hardware or Snow emulator execution.
//
// Authoritative specifications & binary references:
// - IETF `draft-ietf-appleip-MacIP-02` (MacIP-1)
// - *Inside AppleTalk, Second Edition* (1990), Ch. 7 (NBP) & Ch. 9 (ATP)
// - `docs/reverse-engineering/02-timelord-interpoll-macip.md` §4
//   (`MacTCP 2.0.6 iplp 128 Atalk LAP` & `Apple IP Gateway 1.0 DRVR 69 .MacIP`)

#if !os(WASI)

import Foundation
import Synchronization
import Testing
@testable import AppleTalkCore
@testable import MacIPGateway

@Suite("A/UX 3.1.1 MacIP / MacTCP Interop Tests", .timeLimit(.minutes(1)))
struct AUXMacIPInteropTests {

    private final class VirtualEtherHub: @unchecked Sendable {
        private let lock = NSLock()
        private var nextID = 0
        private var ports: [(id: Int, device: QueuedFrameDevice)] = []

        func attach() -> QueuedFrameDevice {
            let myID = lock.withLock { nextID += 1; return nextID }
            let device = QueuedFrameDevice { [weak self] frame in
                guard let self else { return }
                let targets = self.lock.withLock {
                    self.ports.compactMap { $0.id == myID ? nil : $0.device }
                }
                for target in targets {
                    target.deliver(frame)
                }
            }
            lock.withLock { ports.append((myID, device)) }
            return device
        }
    }

    /// Collects every datagram a socket receives, so a test can wait for one without cancelling a
    /// read. Racing `readDDP()` against a timer drops a datagram that arrives as the timer fires.
    private final class SocketInbox: Sendable {
        private let received = Mutex<[AppleTalkDatagram]>([])
        private let pump = Mutex<Task<Void, Never>?>(nil)

        func start(reading socket: AppleTalkSocket) {
            let task = Task { [weak self] in
                while !Task.isCancelled, let datagram = try? await socket.readDDP() {
                    self?.received.withLock { $0.append(datagram) }
                }
            }
            pump.withLock { $0 = task }
        }

        func stop() {
            pump.withLock { $0?.cancel() }
        }

        /// Returns the first match among the datagrams received so far, or nil after `timeout`.
        func first<T: Sendable>(
            timeout: Duration = .seconds(15),
            _ match: @Sendable (AppleTalkDatagram) -> T?
        ) async throws -> T? {
            let deadline = ContinuousClock.now + timeout
            while true {
                let expired = ContinuousClock.now >= deadline
                if let found = received.withLock({ $0.lazy.compactMap(match).first }) { return found }
                if expired { return nil }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    @Test("A/UX MacTCP lifecycle over EtherTalk Phase 2: IPGATEWAY NBP, IPGP_ASSIGN -> IPGP_SERVER (no release) -> DDP type 22 ICMP -> IPGP_RELEASE")
    func auxMacTCPLifecycleOverEtherTalkPhase2() async throws {
        let hub = VirtualEtherHub()
        var limits = AppleTalkNode.Limits()
        limits.aarpProbeIntervalSeconds = 0.005

        let gwNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x00, 0x31, 0x10], limits: limits)
        let auxNode = AppleTalkNode(device: hub.attach(), mac: [0x08, 0x00, 0x07, 0x00, 0x31, 0x11], limits: limits)

        _ = try await gwNode.start()
        _ = try await auxNode.start()
        defer {
            gwNode.close()
            auxNode.close()
        }

        let subnet = try #require(IPv4Subnet(cidr: "192.168.199.0/24"))
        let config = MacIPGatewayConfiguration(
            gatewayName: "AUX-Gateway",
            zone: "*",
            subnet: subnet,
            gatewayIP: IPv4Address(192, 168, 199, 1),
            poolRange: IPv4Address(192, 168, 199, 20)...IPv4Address(192, 168, 199, 30),
            dnsServer: IPv4Address(1, 1, 1, 1),
            socket: MacIPConstants.defaultSocket
        )

        let gateway = MacIPGateway(node: gwNode, configuration: config)
        _ = try await gateway.start()
        defer {
            Task { await gateway.stop() }
        }

        // 1. NBP discovery: MacTCP findKIP queries =:IPGATEWAY@* and requires dotted-decimal gateway IP object
        //    A lookup always runs for its full timeout, so repeat a short one until the gateway answers.
        var gwTuples: [NBPTuple] = []
        let lookupDeadline = ContinuousClock.now + .seconds(15)
        while gwTuples.isEmpty && ContinuousClock.now < lookupDeadline {
            gwTuples = try await auxNode.lookup(object: "=", type: MacIPConstants.nbpGatewayType, zone: "*", timeout: .milliseconds(400))
        }
        #expect(gwTuples.contains(where: { $0.object == "192.168.199.1" && $0.socket == MacIPConstants.defaultSocket }))
        let gwTuple = try #require(gwTuples.first(where: { $0.object == "192.168.199.1" }))
        let gwAddr = AppleTalkAddress(network: gwTuple.network, node: gwTuple.node, socket: gwTuple.socket)

        // Open A/UX MacIP socket 72 (0x48)
        let auxSock = try await auxNode.openSocket(MacIPConstants.defaultSocket)
        let inbox = SocketInbox()
        inbox.start(reading: auxSock)
        defer {
            inbox.stop()
            auxSock.closeNow()
        }

        func sendATPAndReadReply(tid: UInt16, opcode: KIPOpcode, ip: IPv4Address = .zero) async throws -> KIPControlMessage {
            let req = KIPATPHeader.buildRequest(
                transactionID: tid,
                data: KIPControlMessage.encodeRequest(opcode: opcode, ipAddress: ip)
            )
            try await auxSock.sendDDP(destination: gwAddr, sourceSocket: auxSock.number, protocolType: DDPConstants.protocolATP, payload: req)
            let reply = try await inbox.first { dgram -> KIPControlMessage? in
                guard dgram.protocolType == DDPConstants.protocolATP,
                      let atp = KIPATPHeader.parse(dgram.payload),
                      atp.isResponse,
                      atp.transactionID == tid else { return nil }
                return KIPControlMessage.parse(atp.data)
            }
            if let reply { return reply }
            throw NSError(domain: "AUXMacIP", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for ATP reply \(opcode)"])
        }

        // 2. MacTCP Step 1: IPGP_ASSIGN (opcode 1) allocates dynamic IP + DNS + subnet mask
        let assignReply = try await sendATPAndReadReply(tid: 1, opcode: .ipAssign)
        #expect(assignReply.knownOpcode == .ipAssign)
        #expect(assignReply.ipAddress == IPv4Address(192, 168, 199, 20))
        #expect(assignReply.nameServer == IPv4Address(1, 1, 1, 1))
        #expect(assignReply.subnetMask == IPv4Address(255, 255, 255, 0))
        let clientIP = assignReply.ipAddress

        // 3. MacTCP Step 2: IPGP_SERVER (opcode 3) immediately follows IPGP_ASSIGN to query primary DNS
        //    and MUST NOT release the active dynamic lease!
        let serverReply = try await sendATPAndReadReply(tid: 2, opcode: .ipServer)
        #expect(serverReply.knownOpcode == .ipServer)
        #expect(serverReply.nameServer == IPv4Address(1, 1, 1, 1))

        let snapAfterServer = await gateway.snapshot()
        #expect(snapAfterServer.leases.contains(where: { $0.ipAddress == clientIP }))

        // 4. DDP Type 22 (0x16) on socket 72: ICMP Echo Request -> Echo Reply from gateway
        let echoPayload = Data("A/UX-3.1.1-MacIP".utf8)
        let icmpReq = ICMPPacket(type: ICMPPacket.typeEchoRequest, identifier: 0x3111, sequence: 1, payload: echoPayload)
        let ipReq = IPv4Packet(
            identification: 1,
            protocolNumber: IPProtocol.icmp.rawValue,
            source: clientIP,
            destination: config.gatewayIP,
            payload: icmpReq.serialize()
        )
        let rawIP = ipReq.serialize()
        #expect(rawIP.count <= MacIPMTU.defaultMTU)
        try await auxSock.sendDDP(destination: gwAddr, sourceSocket: auxSock.number, protocolType: MacIPConstants.ddpProtocolIP, payload: rawIP)

        let pong = try await inbox.first { dgram -> (ip: IPv4Packet, icmp: ICMPPacket)? in
            guard dgram.protocolType == MacIPConstants.ddpProtocolIP,
                  let ip = IPv4Packet.parse(dgram.payload, validateChecksum: true),
                  let icmp = ICMPPacket.parse(ip.payload, validateChecksum: true),
                  icmp.type == ICMPPacket.typeEchoReply else { return nil }
            return (ip, icmp)
        }
        let (ip, icmp) = try #require(pong, "The gateway must answer an ICMP echo request")
        #expect(ip.source == config.gatewayIP)
        #expect(ip.destination == clientIP)
        #expect(icmp.identifier == 0x3111)
        #expect(icmp.payload == echoPayload)

        // 5. Explicit IPGP_RELEASE (opcode 5) releases lease cleanly
        let releaseReply = try await sendATPAndReadReply(tid: 3, opcode: .ipRelease, ip: clientIP)
        #expect(releaseReply.knownOpcode == .ipRelease)
        let snapAfterRelease = await gateway.snapshot()
        #expect(!snapAfterRelease.leases.contains(where: { $0.ipAddress == clientIP }))

        await gateway.stop()
        auxNode.close()
        gwNode.close()
    }
}

#endif // !os(WASI)
