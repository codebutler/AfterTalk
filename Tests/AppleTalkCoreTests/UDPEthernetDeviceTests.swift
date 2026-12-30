// UDPEthernetDeviceTests.swift
// AppleTalkCoreTests
//
// Unit and loopback tests for UDPEthernetSpec parsing, locally administered MAC
// derivation, raw Ethernet L2 frame transport over localhost UDP, and full
// LocalAppleTalkService AARP + DDP + NBP + AEP Echo exchange between two
// UDPEthernetDevice endpoints with zero privileges.

import Dispatch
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

        let ephemeralPeer = UDPEthernetSpec.parse("udp://127.0.0.1:0@15000")
        #expect(ephemeralPeer == UDPEthernetSpec(remoteHost: "127.0.0.1", remotePort: 15000, localHost: "127.0.0.1", localPort: 0))
        #expect(ephemeralPeer?.canonicalString == "udp://127.0.0.1:15000")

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

    /// Rootless localhost UDP L2 forwarding hub bound directly to an OS-assigned ephemeral
    /// port (`127.0.0.1:0`).
    ///
    /// Eliminates probe-close-rebind TOCTOU `EADDRINUSE` races under parallel `swift test`
    /// runs: the hub socket and every `UDPEthernetDevice` client bind port `0` directly and
    /// keep their sockets open for the entire test lifetime. Mirrors `scripts/vm-lab/l2_hub.py`
    /// (`AFTL2REG` registration, `AFTL2BYE` deregistration, raw L2 frame flooding) using
    /// `O_NONBLOCK` + `DispatchSource.makeReadSource` off Swift's cooperative thread pool.
    private final class LoopbackUDPL2Hub: @unchecked Sendable {
        private struct PeerWaiter {
            let target: Int
            let continuation: CheckedContinuation<Bool, Never>
        }

        let port: UInt16

        private let queue: DispatchQueue
        private let source: any DispatchSourceRead
        private let lock = NSLock()
        private var stopped = false
        private var peers: [UInt16: sockaddr_in] = [:]
        private var nextWaiterID: UInt64 = 0
        private var peerWaiters: [UInt64: PeerWaiter] = [:]
        private var cancelledWaiters: Set<UInt64> = []

        init() throws {
            #if canImport(Darwin)
            let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            #elseif canImport(Glibc)
            let fd = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
            #endif
            guard fd >= 0 else {
                throw UDPEthernetError.socketFailed(operation: "hub-socket", errno: errno)
            }

            do {
                var addr = sockaddr_in()
                #if canImport(Darwin)
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                #endif
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = 0
                addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)

                let bindRes = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        #if canImport(Darwin)
                        Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        #elseif canImport(Glibc)
                        Glibc.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        #endif
                    }
                }
                guard bindRes == 0 else {
                    throw UDPEthernetError.socketFailed(operation: "hub-bind", errno: errno)
                }

                var bound = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let nameRes = withUnsafeMutablePointer(to: &bound) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        #if canImport(Darwin)
                        Darwin.getsockname(fd, sockPtr, &len)
                        #elseif canImport(Glibc)
                        Glibc.getsockname(fd, sockPtr, &len)
                        #endif
                    }
                }
                guard nameRes == 0 else {
                    throw UDPEthernetError.socketFailed(operation: "hub-getsockname", errno: errno)
                }
                let assignedPort = UInt16(bigEndian: bound.sin_port)

                let flags = fcntl(fd, F_GETFL, 0)
                guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                    throw UDPEthernetError.socketFailed(operation: "hub-nonblock", errno: errno)
                }

                let q = DispatchQueue(label: "com.codebutler.aftertalk.test.udphub.\(assignedPort)", qos: .userInteractive)
                let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
                self.port = assignedPort
                self.queue = q
                self.source = src

                src.setEventHandler { [weak self] in
                    self?.drainReadable(fd: fd)
                }
                src.setCancelHandler {
                    #if canImport(Darwin)
                    _ = Darwin.close(fd)
                    #elseif canImport(Glibc)
                    _ = Glibc.close(fd)
                    #endif
                }
                src.resume()
            } catch {
                #if canImport(Darwin)
                _ = Darwin.close(fd)
                #elseif canImport(Glibc)
                _ = Glibc.close(fd)
                #endif
                throw error
            }
        }

        deinit {
            stop()
        }

        /// Suspends until at least `target` peers have registered with the hub (via `AFTL2REG`
        /// or a data frame), or `timeout` elapses.
        func waitForPeerCount(_ target: Int, timeout: Duration = .seconds(3)) async -> Bool {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    await self.waitUntilPeerCount(target)
                }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    return false
                }
                let result = await group.next() ?? false
                group.cancelAll()
                return result
            }
        }

        func stop() {
            let (shouldCancel, woken): (Bool, [CheckedContinuation<Bool, Never>]) = withStateLock {
                guard !stopped else { return (false, []) }
                stopped = true
                let pending = peerWaiters.values.map(\.continuation)
                peerWaiters.removeAll()
                cancelledWaiters.removeAll()
                return (true, pending)
            }
            for cont in woken {
                cont.resume(returning: false)
            }
            if shouldCancel {
                source.cancel()
            }
        }

        private func withStateLock<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        private func waitUntilPeerCount(_ target: Int) async -> Bool {
            let id: UInt64 = withStateLock {
                nextWaiterID += 1
                return nextWaiterID
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: Bool? = withStateLock {
                        if peers.count >= target { return true }
                        if stopped || cancelledWaiters.remove(id) != nil { return false }
                        peerWaiters[id] = PeerWaiter(target: target, continuation: continuation)
                        return nil
                    }
                    if let immediate {
                        continuation.resume(returning: immediate)
                    }
                }
            } onCancel: {
                let pending: CheckedContinuation<Bool, Never>? = withStateLock {
                    if let waiter = peerWaiters.removeValue(forKey: id) {
                        return waiter.continuation
                    }
                    cancelledWaiters.insert(id)
                    return nil
                }
                pending?.resume(returning: false)
            }
        }

        private func drainReadable(fd: Int32) {
            var buffer = [UInt8](repeating: 0, count: UDPEthernetSpec.maxReceiveBufferSize)
            while true {
                var sender = sockaddr_in()
                var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return withUnsafeMutablePointer(to: &sender) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            #if canImport(Darwin)
                            Darwin.recvfrom(fd, base, rawBuf.count, 0, sockPtr, &senderLen)
                            #elseif canImport(Glibc)
                            Glibc.recvfrom(fd, base, rawBuf.count, 0, sockPtr, &senderLen)
                            #endif
                        }
                    }
                }
                if n < 0 {
                    break
                }
                let senderPort = UInt16(bigEndian: sender.sin_port)
                guard senderPort > 0 else { continue }
                let packet = Data(buffer.prefix(n))

                if packet == UDPEthernetSpec.deregistrationMagic {
                    withStateLock { _ = peers.removeValue(forKey: senderPort) }
                    continue
                }

                let (targets, woken): ([sockaddr_in], [CheckedContinuation<Bool, Never>]) = withStateLock {
                    guard !stopped else { return ([], []) }
                    peers[senderPort] = sender
                    var toWake: [CheckedContinuation<Bool, Never>] = []
                    for (id, waiter) in peerWaiters where peers.count >= waiter.target {
                        peerWaiters.removeValue(forKey: id)
                        toWake.append(waiter.continuation)
                    }
                    if packet == UDPEthernetSpec.registrationMagic || n < UDPEthernetSpec.minimumEthernetFrameLength {
                        return ([], toWake)
                    }
                    let others = peers.compactMap { (p, addr) in p == senderPort ? nil : addr }
                    return (others, toWake)
                }

                for cont in woken {
                    cont.resume(returning: true)
                }

                guard !targets.isEmpty else { continue }
                buffer.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    for var dest in targets {
                        _ = withUnsafePointer(to: &dest) { ptr in
                            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                                #if canImport(Darwin)
                                Darwin.sendto(fd, base, n, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                                #elseif canImport(Glibc)
                                Glibc.sendto(fd, base, n, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                                #endif
                            }
                        }
                    }
                }
            }
        }
    }

    @Test("Two UDPEthernetDevice instances exchange raw EtherTalk SNAP frames and filter non-AppleTalk frames")
    func rawFrameExchangeAndSNAPFilter() async throws {
        // Bind a localhost hub and two devices that target it, all on ephemeral ports (zero TOCTOU). The
        // devices only accept frames from the hub, so they cannot address each other directly.
        let hub = try LoopbackUDPL2Hub()
        defer { hub.stop() }

        let devB = try UDPEthernetDevice(interfaceName: "udp://127.0.0.1:\(hub.port)", enableSNAPFilter: true)
        let devA = try UDPEthernetDevice(interfaceName: "udp://127.0.0.1:\(hub.port)", enableSNAPFilter: true)
        defer {
            devA.close()
            devB.close()
        }

        #expect(devA.boundLocalPort > 0)
        #expect(devB.boundLocalPort > 0)
        #expect(devA.boundLocalPort != devB.boundLocalPort)
        #expect(devA.hardwareAddress != devB.hardwareAddress)
        #expect((devA.hardwareAddress[0] & 0x03) == 0x02)
        #expect((devB.hardwareAddress[0] & 0x03) == 0x02)

        try #require(await hub.waitForPeerCount(2))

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

        // Wait via event-driven waitForFrames(until:) and verify only the AARP frame passes the SNAP filter
        // (both devA's 8-byte AFTL2REG control datagram and the IPv4 frame are discarded).
        // Retransmit periodically on silence so a transient loopback UDP drop / ENOBUFS under
        // parallel CI load cannot flake the test. The deadline is only reached on a real failure.
        let deadline = ContinuousClock.now + .seconds(30)
        let retryInterval: Duration = .milliseconds(300)
        var nextRetry = ContinuousClock.now + retryInterval
        var received: [Data] = []
        while received.isEmpty && ContinuousClock.now < deadline {
            let chunk = try devB.readFrames()
            if !chunk.isEmpty {
                received.append(contentsOf: chunk)
                break
            }
            if ContinuousClock.now >= nextRetry {
                try devA.writeFrame(ipv4Frame)
                try devA.writeFrame(aarpFrame)
                nextRetry = ContinuousClock.now + retryInterval
            }
            let stepDeadline = min(deadline, nextRetry)
            _ = try await devB.waitForFrames(until: stepDeadline)
        }

        let firstFrame = try #require(received.first)
        // A slow first read can also pick up a retransmitted copy, but never another kind of frame.
        #expect(received.allSatisfy { $0 == firstFrame })
        let parsed = try #require(EtherTalkFramer.parse(firstFrame))
        #expect(parsed.isAppleTalk == false)
        let aarp = try #require(AARPHelper.parse(parsed.payload))
        #expect(aarp.function == 3)
        #expect(aarp.sourceMac == MacAddress(bytes: devA.hardwareAddress))
        #expect(aarp.sourceProto == [0x00, 0xFF, 0x01, 0x2A])
    }

    @Test("Two LocalAppleTalkService nodes exchange AARP, DDP, NBP, and AEP Echo over localhost UDP")
    func endToEndAARPDDPNBPAEP() async throws {
        // Hub and both LocalAppleTalkService nodes bind ephemeral port 0 directly (zero TOCTOU).
        let hub = try LoopbackUDPL2Hub()
        defer { hub.stop() }
        let hubSpec = "udp://127.0.0.1:\(hub.port)"

        let nodeA = LocalAppleTalkService(autoRespondToAEP: true)
        let nodeB = LocalAppleTalkService(autoRespondToAEP: true)
        try await nodeA.open(interface: hubSpec, promiscuous: true)
        try await nodeB.open(interface: hubSpec, promiscuous: true)
        defer {
            Task {
                await nodeA.close()
                await nodeB.close()
            }
        }

        // Wait for both AFTL2REG control datagrams to register with the hub before transmitting.
        #expect(await hub.waitForPeerCount(2, timeout: .seconds(5)))

        let macA = try await nodeA.hardwareAddress()
        let macB = try await nodeB.hardwareAddress()
        #expect(macA != macB)
        #expect(macA.prefix(3) == [0x02, 0xAF, 0x7A])
        #expect(macB.prefix(3) == [0x02, 0xAF, 0x7A])

        try await nodeA.setLocalAddress(network: 65280, node: 41)
        try await nodeB.setLocalAddress(network: 65280, node: 42)
        await nodeA.setAARPRequestTiming(count: 10, interval: .milliseconds(50))
        await nodeB.setAARPRequestTiming(count: 10, interval: .milliseconds(50))

        // Background task on nodeB responds to AARP Requests (automatically inside ingest),
        // auto-replies to AEP Echo on socket 4, and replies to an NBP LkUp with an NBP LkUp-Reply.
        let responderTask = Task {
            let stopAt = ContinuousClock.now + .seconds(5)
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
        var discoveredName: String?
        let nbpDeadline = ContinuousClock.now + .seconds(5)
        let nbpRetry: Duration = .milliseconds(400)
        var nextNBPSend = ContinuousClock.now
        while ContinuousClock.now < nbpDeadline {
            if ContinuousClock.now >= nextNBPSend {
                try await nodeA.sendDDP(
                    destination: AppleTalkAddress(network: 0, node: 0xFF, socket: DDPConstants.nisSocket),
                    sourceSocket: 0x20,
                    protocolType: DDPConstants.protocolNBP,
                    payload: nbpReq
                )
                nextNBPSend = ContinuousClock.now + nbpRetry
            }
            let stepDeadline = min(nbpDeadline, nextNBPSend)
            if let rx = try await nodeA.readDDP(until: stepDeadline),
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
        var echoReply: AppleTalkDatagram?
        let aepDeadline = ContinuousClock.now + .seconds(5)
        let aepRetry: Duration = .milliseconds(400)
        var nextAEPSend = ContinuousClock.now
        while ContinuousClock.now < aepDeadline {
            if ContinuousClock.now >= nextAEPSend {
                try await nodeA.sendDDP(
                    destination: AppleTalkAddress(network: 65280, node: 42, socket: DDPConstants.aepSocket),
                    sourceSocket: 0x21,
                    protocolType: DDPConstants.protocolAEP,
                    payload: echoPayload
                )
                nextAEPSend = ContinuousClock.now + aepRetry
            }
            let stepDeadline = min(aepDeadline, nextAEPSend)
            if let rx = try await nodeA.readDDP(until: stepDeadline),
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

        responderTask.cancel()
        await responderTask.value
        await nodeA.close()
        await nodeB.close()
        hub.stop()
    }

    #endif // !os(WASI)
}
