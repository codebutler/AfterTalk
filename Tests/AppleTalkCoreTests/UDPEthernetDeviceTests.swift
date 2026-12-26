// UDPEthernetDeviceTests.swift
// AppleTalkCoreTests
//
// Unit and loopback tests for UDPEthernetSpec parsing, locally administered MAC
// derivation, raw Ethernet L2 frame transport over localhost UDP, and full
// LocalAppleTalkService AARP + DDP + NBP + AEP Echo exchange between two
// UDPEthernetDevice endpoints with zero privileges.

import Foundation
import Testing
@testable import AppleTalkCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("UDP Ethernet Spec & Rootless L2 Transport Tests")
struct UDPEthernetDeviceTests {

    // MARK: - Spec Parsing (WASI-safe)

    @Test("Parse udp:// and udp-eth:// interface specs")
    func parseValidSpecs() {
        #expect(UDPEthernetSpec.isUDPEthernetInterface("udp://127.0.0.1:15000"))
        #expect(UDPEthernetSpec.isUDPEthernetInterface("UDP-ETH://127.0.0.1:15000"))
        #expect(!UDPEthernetSpec.isUDPEthernetInterface("en0"))
        #expect(!UDPEthernetSpec.isUDPEthernetInterface("vmenet0"))
        #expect(!UDPEthernetSpec.isUDPEthernetInterface("ltoudp://239.192.76.84:1954"))

        let hubSpec = UDPEthernetSpec.parse("udp://127.0.0.1:15000")
        #expect(hubSpec == UDPEthernetSpec(remoteHost: "127.0.0.1", remotePort: 15000, localHost: "127.0.0.1", localPort: 0))
        #expect(hubSpec?.canonicalString == "udp://127.0.0.1:15000")

        let aliasSpec = UDPEthernetSpec.parse("udp-eth://192.168.1.10:16000")
        #expect(aliasSpec == UDPEthernetSpec(remoteHost: "192.168.1.10", remotePort: 16000, localHost: "0.0.0.0", localPort: 0))

        let shorthand = UDPEthernetSpec.parse("udp://127.0.0.1:15001@15000")
        #expect(shorthand == UDPEthernetSpec(remoteHost: "127.0.0.1", remotePort: 15000, localHost: "127.0.0.1", localPort: 15001))
        #expect(shorthand?.canonicalString == "udp://127.0.0.1:15001@15000")

        let fullPeer = UDPEthernetSpec.parse("udp://127.0.0.1:15001@10.0.0.5:15002")
        #expect(fullPeer == UDPEthernetSpec(remoteHost: "10.0.0.5", remotePort: 15002, localHost: "127.0.0.1", localPort: 15001))
        #expect(fullPeer?.canonicalString == "udp://127.0.0.1:15001@10.0.0.5:15002")

        let withQuery = UDPEthernetSpec.parse("udp://127.0.0.1:15000?local=15200&mac=02:AF:7A:11:22:33")
        #expect(withQuery?.localPort == 15200)
        #expect(withQuery?.explicitMac == [0x02, 0xAF, 0x7A, 0x11, 0x22, 0x33])
    }

    @Test("Reject malformed udp:// specs and multicast MAC overrides")
    func rejectInvalidSpecs() {
        #expect(UDPEthernetSpec.parse("en0") == nil)
        #expect(UDPEthernetSpec.parse("udp://") == nil)
        #expect(UDPEthernetSpec.parse("udp://127.0.0.1") == nil)
        #expect(UDPEthernetSpec.parse("udp://127.0.0.1:0") == nil)
        #expect(UDPEthernetSpec.parse("udp://127.0.0.1:99999") == nil)
        #expect(UDPEthernetSpec.parse("udp://127.0.0.1:15000/extra") == nil)
        #expect(UDPEthernetSpec.parse("udp://127.0.0.1:15000?mac=09:00:07:FF:FF:FF") == nil) // multicast bit set
        #expect(UDPEthernetSpec.parse("udp://127.0.0.1:15000?mac=notamac") == nil)
        #expect(UDPEthernetSpec.parse("udp://127.0.0.1:15000?unknown=1") == nil)
    }

    @Test("Locally administered MAC addresses are unicast and unique per bound port")
    func locallyAdministeredMACDerivation() {
        let mac1 = UDPEthernetSpec.makeLocallyAdministeredMAC(localPort: 41001, processID: 1234, sequence: 0)
        let mac2 = UDPEthernetSpec.makeLocallyAdministeredMAC(localPort: 41002, processID: 1234, sequence: 1)
        #expect(mac1.count == 6)
        #expect(mac2.count == 6)
        #expect(mac1[0] == 0x02) // unicast (bit 0 = 0), locally administered (bit 1 = 1)
        #expect(mac1[1] == 0xAF)
        #expect(mac1[2] == 0x7A)
        #expect(mac1 != mac2)
    }

    // MARK: - Live Localhost UDP Raw L2 Frame & AppleTalk Protocol Exchange

    #if !os(WASI)

    /// Reserves two distinct free localhost UDP ports so tests never collide with other processes.
    private static func reserveTwoFreeUDPPorts() throws -> (UInt16, UInt16) {
        func bindEphemeral() throws -> (Int32, UInt16) {
            #if canImport(Darwin)
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            #elseif canImport(Glibc)
            let fd = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
            #endif
            guard fd >= 0 else {
                throw UDPEthernetError.socketFailed(operation: "test-socket", errno: errno)
            }
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0 else {
                #if canImport(Darwin)
                _ = Darwin.close(fd)
                #elseif canImport(Glibc)
                _ = Glibc.close(fd)
                #endif
                throw UDPEthernetError.socketFailed(operation: "test-bind", errno: errno)
            }
            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    getsockname(fd, sockPtr, &len)
                }
            }
            return (fd, UInt16(bigEndian: bound.sin_port))
        }

        let (fd1, port1) = try bindEphemeral()
        let (fd2, port2) = try bindEphemeral()
        #if canImport(Darwin)
        _ = Darwin.close(fd1)
        _ = Darwin.close(fd2)
        #elseif canImport(Glibc)
        _ = Glibc.close(fd1)
        _ = Glibc.close(fd2)
        #endif
        return (port1, port2)
    }

    @Test("Two UDPEthernetDevice instances exchange raw EtherTalk SNAP frames and filter non-AppleTalk frames")
    func rawFrameExchangeAndSNAPFilter() async throws {
        let (portA, portB) = try Self.reserveTwoFreeUDPPorts()
        let devA = try UDPEthernetDevice(interfaceName: "udp://127.0.0.1:\(portA)@\(portB)", enableSNAPFilter: true)
        let devB = try UDPEthernetDevice(interfaceName: "udp://127.0.0.1:\(portB)@\(portA)", enableSNAPFilter: true)
        defer {
            devA.close()
            devB.close()
        }

        #expect(devA.boundLocalPort == portA)
        #expect(devB.boundLocalPort == portB)
        #expect(devA.hardwareAddress != devB.hardwareAddress)
        #expect((devA.hardwareAddress[0] & 0x03) == 0x02)
        #expect((devB.hardwareAddress[0] & 0x03) == 0x02)

        // Send a non-AppleTalk Ethernet II IPv4 frame (EtherType 0x0800) followed by an AARP Probe.
        var ipv4Frame = Data(repeating: 0, count: 60)
        ipv4Frame.replaceSubrange(0..<6, with: devB.hardwareAddress)
        ipv4Frame.replaceSubrange(6..<12, with: devA.hardwareAddress)
        ipv4Frame[12] = 0x08
        ipv4Frame[13] = 0x00
        try devA.writeFrame(ipv4Frame)

        let aarpPayload = AARPHelper.buildProbe(
            sourceMac: MacAddress(bytes: devA.hardwareAddress),
            sourceProto: [0x00, 0xFF, 0x01, 0x2A]
        )
        let aarpFrame = EtherTalkFramer.buildAARPFrame(
            destination: EtherTalkConstants.broadcastMac,
            source: MacAddress(bytes: devA.hardwareAddress),
            payload: aarpPayload
        )
        try devA.writeFrame(aarpFrame)

        // Wait via event-driven waitForFrames(until:) and verify only the AARP frame passes the SNAP filter.
        let deadline = ContinuousClock.now + .seconds(2)
        var received: [Data] = []
        while received.isEmpty && ContinuousClock.now < deadline {
            let chunk = try devB.readFrames()
            if !chunk.isEmpty {
                received.append(contentsOf: chunk)
                break
            }
            _ = try await devB.waitForFrames(until: deadline)
        }

        #expect(received.count == 1)
        let parsed = try #require(EtherTalkFramer.parse(received[0]))
        #expect(parsed.isAppleTalk == false)
        let aarp = try #require(AARPHelper.parse(parsed.payload))
        #expect(aarp.function == 3)
        #expect(aarp.sourceMac == MacAddress(bytes: devA.hardwareAddress))
        #expect(aarp.sourceProto == [0x00, 0xFF, 0x01, 0x2A])
    }

    @Test("Two LocalAppleTalkService nodes exchange AARP, DDP, NBP, and AEP Echo over localhost UDP")
    func endToEndAARPDDPNBPAEP() async throws {
        let (portA, portB) = try Self.reserveTwoFreeUDPPorts()
        let specA = "udp://127.0.0.1:\(portA)@\(portB)"
        let specB = "udp://127.0.0.1:\(portB)@\(portA)"

        let nodeA = LocalAppleTalkService(autoRespondToAEP: true)
        let nodeB = LocalAppleTalkService(autoRespondToAEP: true)
        try await nodeA.open(interface: specA, promiscuous: true)
        try await nodeB.open(interface: specB, promiscuous: true)
        defer {
            Task {
                await nodeA.close()
                await nodeB.close()
            }
        }

        let macA = try await nodeA.hardwareAddress()
        let macB = try await nodeB.hardwareAddress()
        #expect(macA != macB)
        #expect(macA.prefix(3) == [0x02, 0xAF, 0x7A])
        #expect(macB.prefix(3) == [0x02, 0xAF, 0x7A])

        try await nodeA.setLocalAddress(network: 65280, node: 41)
        try await nodeB.setLocalAddress(network: 65280, node: 42)
        await nodeA.setAARPRequestTiming(count: 5, interval: .milliseconds(50))
        await nodeB.setAARPRequestTiming(count: 5, interval: .milliseconds(50))

        // Background task on nodeB responds to AARP Requests (automatically inside ingest),
        // auto-replies to AEP Echo on socket 4, and replies to an NBP LkUp with an NBP LkUp-Reply.
        let responderTask = Task {
            let stopAt = ContinuousClock.now + .seconds(3)
            while !Task.isCancelled && ContinuousClock.now < stopAt {
                guard let datagram = try? await nodeB.readDDP(until: stopAt) else { continue }
                if datagram.protocolType == DDPConstants.protocolNBP && datagram.destinationSocket == DDPConstants.nisSocket {
                    if let lookup = NBPParser.parseLookupRequest(datagram.payload) {
                        let replyPayload = NBPBuilder.lookupReplyPacket(
                            id: lookup.id,
                            tuples: [
                                NBPTuple(
                                    network: 65280,
                                    node: 42,
                                    socket: 254,
                                    enumerator: 0,
                                    object: "Mac81-UDP",
                                    type: "AFPServer",
                                    zone: "*"
                                )
                            ]
                        )
                        try? await nodeB.sendDDP(
                            destination: AppleTalkAddress(
                                network: datagram.sourceNet,
                                node: datagram.sourceNode,
                                socket: datagram.sourceSocket
                            ),
                            sourceSocket: DDPConstants.nisSocket,
                            protocolType: DDPConstants.protocolNBP,
                            payload: replyPayload
                        )
                    }
                }
            }
        }
        defer { responderTask.cancel() }

        // 1. Broadcast NBP LkUp from nodeA -> nodeB returns NBP LkUp-Reply (exercising DDP + NBP).
        let nbpID: UInt8 = 77
        let nbpReq = NBPBuilder.lookupPacket(
            object: "=",
            type: "AFPServer",
            zone: "*",
            id: nbpID,
            address: AppleTalkAddress(network: 65280, node: 41, socket: 0x20)
        )
        try await nodeA.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: DDPConstants.nisSocket),
            sourceSocket: 0x20,
            protocolType: DDPConstants.protocolNBP,
            payload: nbpReq
        )

        var discoveredName: String?
        let nbpDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < nbpDeadline {
            if let rx = try await nodeA.readDDP(until: nbpDeadline),
               rx.protocolType == DDPConstants.protocolNBP {
                let tuples = NBPParser.parseLookupReply(rx.payload)
                if let first = tuples.first {
                    discoveredName = first.object
                    break
                }
            }
        }
        #expect(discoveredName == "Mac81-UDP")

        // 2. Unicast AEP Echo Request from nodeA -> nodeB (triggers AARP resolution + AEP Echo Reply).
        let echoPayload = Data([AEPConstants.echoRequest] + Array("RootlessL2!".utf8))
        try await nodeA.sendDDP(
            destination: AppleTalkAddress(network: 65280, node: 42, socket: DDPConstants.aepSocket),
            sourceSocket: 0x21,
            protocolType: DDPConstants.protocolAEP,
            payload: echoPayload
        )

        var echoReply: AppleTalkDatagram?
        let aepDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < aepDeadline {
            if let rx = try await nodeA.readDDP(until: aepDeadline),
               rx.protocolType == DDPConstants.protocolAEP,
               rx.destinationSocket == 0x21 {
                echoReply = rx
                break
            }
        }
        let reply = try #require(echoReply)
        #expect(reply.sourceNet == 65280)
        #expect(reply.sourceNode == 42)
        #expect(reply.payload.first == AEPConstants.echoReply)
        #expect(Data(reply.payload.dropFirst()) == Data("RootlessL2!".utf8))
    }

    #endif // !os(WASI)
}
