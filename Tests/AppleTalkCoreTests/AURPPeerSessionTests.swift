// AURPPeerSessionTests.swift
// AppleTalkCoreTests
//
// Two `AURPPeerSession` state machines exchange packets under a virtual clock, with loss, restarts
// and late starts (RFC 1504; `docs/reverse-engineering/09-appletalk-core-aurp.md` §3). These are
// in-process codec and state tests, not interoperability tests.

#if !os(WASI)

import Foundation
import Testing
@testable import AppleTalkCore

@Suite("AURP peer session", .timeLimit(.minutes(1)))
struct AURPPeerSessionTests {
    /// A session with its routes, driven by hand.
    private struct Peer {
        var session: AURPPeerSession
        var exports: AURPPeerSession.Exports
        var events: [AURPPeerSession.Event] = []
        var sent: [AURPPacket] = []

        init(
            _ last: UInt8,
            to other: UInt8,
            networks: ClosedRange<UInt16>,
            now: ContinuousClock.Instant,
            initiates: Bool = true,
            maxPacketSize: Int = 1024
        ) {
            session = AURPPeerSession(
                configuration: .init(initiates: initiates, maxPacketSize: maxPacketSize),
                localDI: .ipv4(10, 0, 0, last),
                peerDI: .ipv4(10, 0, 0, other),
                now: now
            )
            exports = .init(
                routes: networks.map { AURPRouteTuple(rangeStart: $0, rangeEnd: $0) },
                zones: Dictionary(uniqueKeysWithValues: networks.map { ($0, ["Zone \($0)"]) })
            )
        }

        mutating func absorb(_ output: AURPPeerSession.Output) -> [AURPPacket] {
            events += output.events
            sent += output.packets
            return output.packets
        }

        mutating func receive(_ packet: AURPPacket, now: ContinuousClock.Instant) -> [AURPPacket] {
            guard case .routing(let header, let command) = AURPPacket.decode(packet.encode())?.body else { return [] }
            return absorb(session.receive(header: header, command: command, exports: exports, now: now))
        }
    }

    /// Deliver packets both ways until neither side has more to say.
    private func exchange(
        _ a: inout Peer, _ b: inout Peer,
        aToB: [AURPPacket] = [], bToA: [AURPPacket] = [],
        now: ContinuousClock.Instant,
        drop: (AURPCommand) -> Bool = { _ in false }
    ) {
        func delivered(_ packets: [AURPPacket]) -> [AURPPacket] {
            packets.filter { packet in
                guard case .routing(_, let command) = packet.body else { return false }
                return !drop(command)
            }
        }
        var (toB, toA) = (aToB, bToA)
        while !toB.isEmpty || !toA.isEmpty {
            let fromB = delivered(toB).flatMap { b.receive($0, now: now) }
            let fromA = delivered(toA).flatMap { a.receive($0, now: now) }
            (toB, toA) = (fromA, fromB)
        }
    }

    private func runTimers(
        _ a: inout Peer, _ b: inout Peer,
        until end: ContinuousClock.Instant,
        drop: (AURPCommand) -> Bool = { _ in false }
    ) {
        while let next = [a.session.nextDeadline, b.session.nextDeadline].compactMap({ $0 }).min(), next <= end {
            let fromA = a.absorb(a.session.tick(now: next))
            let fromB = b.absorb(b.session.tick(now: next))
            exchange(&a, &b, aToB: fromA, bToA: fromB, now: next, drop: drop)
        }
    }

    private func sequence(_ packet: AURPPacket) -> UInt16? {
        guard case .routing(let header, _) = packet.body else { return nil }
        return header.sequenceNumber
    }

    @Test("Routes and zones are learned in both directions")
    func handshake() {
        let now = ContinuousClock.now
        var a = Peer(1, to: 2, networks: 100...102, now: now)
        var b = Peer(2, to: 1, networks: 200...201, now: now)
        exchange(&a, &b, aToB: a.absorb(a.session.start(now: now)), bToA: b.absorb(b.session.start(now: now)), now: now)
        #expect(a.session.routes.keys.sorted() == [200, 201])
        #expect(b.session.routes.keys.sorted() == [100, 101, 102])
        #expect(b.session.zones[101] == ["Zone 101"])
        #expect(a.session.hasAllZones && b.session.hasAllZones)
    }

    @Test("A lost RI-Rsp and a lost RI-Upd are sent again with the same sequence number")
    func lostSequencedPacketsAreResent() throws {
        var now = ContinuousClock.now
        var a = Peer(1, to: 2, networks: 100...100, now: now)
        var b = Peer(2, to: 1, networks: 200...200, now: now, initiates: false)
        exchange(&a, &b, aToB: a.absorb(a.session.start(now: now)), now: now) {
            if case .riRsp = $0 { true } else { false }
        }
        #expect(a.session.routes.isEmpty)
        now += .seconds(5)
        runTimers(&a, &b, until: now)
        #expect(a.session.routes.keys.sorted() == [200])

        let update = AURPEventTuple(eventCode: .netAdded, route: AURPRouteTuple(rangeStart: 300, rangeEnd: 300))
        b.sent.removeAll()
        exchange(&a, &b, bToA: b.absorb(b.session.push([update], now: now)), now: now) { _ in true }
        #expect(a.session.routes[300] == nil)
        runTimers(&a, &b, until: now + .seconds(5))
        #expect(a.session.routes[300] != nil)
        let updates = b.sent.filter { if case .routing(_, .riUpd) = $0.body { true } else { false } }
        #expect(updates.count == 2)
        #expect(Set(updates.compactMap(sequence)).count == 1)
    }

    @Test("A sequenced packet that is neither expected nor a repeat is not acknowledged")
    func unexpectedSequenceIsIgnored() throws {
        let now = ContinuousClock.now
        var a = Peer(1, to: 2, networks: 100...100, now: now)
        var b = Peer(2, to: 1, networks: 200...200, now: now, initiates: false)
        exchange(&a, &b, aToB: a.absorb(a.session.start(now: now)), now: now)
        guard case .routing(let riReq, _) = try #require(a.sent.first(where: {
            if case .routing(_, .riReq) = $0.body { true } else { false }
        })).body else { return }

        let command = AURPCommand.riUpd(events: [
            AURPEventTuple(eventCode: .netAdded, route: AURPRouteTuple(rangeStart: 300, rangeEnd: 300)),
        ])
        let early = AURPHeader(connectionID: riReq.connectionID, sequenceNumber: 7, commandCode: .riUpd)
        #expect(a.session.receive(header: early, command: command, now: now).packets.isEmpty)
        #expect(a.session.routes[300] == nil)

        let repeated = AURPHeader(connectionID: riReq.connectionID, sequenceNumber: 1, commandCode: .riUpd)
        let answer = a.session.receive(header: repeated, command: command, now: now).packets
        #expect(answer.compactMap(sequence) == [1])
        #expect(a.session.routes[300] == nil)
    }

    @Test("A peer that restarts gets a new connection and its routes are learned again")
    func peerRestart() {
        let now = ContinuousClock.now
        var a = Peer(1, to: 2, networks: 100...100, now: now)
        var b = Peer(2, to: 1, networks: 200...200, now: now)
        exchange(&a, &b, aToB: a.absorb(a.session.start(now: now)), bToA: b.absorb(b.session.start(now: now)), now: now)

        let later = now + .seconds(20)
        b = Peer(2, to: 1, networks: 210...210, now: later)
        a.events.removeAll()
        exchange(&a, &b, bToA: b.absorb(b.session.start(now: later)), now: later)
        runTimers(&a, &b, until: later + .seconds(40))
        #expect(a.events.contains(.receiverLost))
        #expect(a.session.routes.keys.sorted() == [210])
        #expect(b.session.routes.keys.sorted() == [100])
    }

    @Test("A peer that lost only one connection gets a new one, and the other stays")
    func oneConnectionLost() throws {
        let now = ContinuousClock.now
        var a = Peer(1, to: 2, networks: 100...100, now: now)
        var b = Peer(2, to: 1, networks: 200...200, now: now)
        // A takes a stranger's request for B's, so B's own finds the connection taken.
        let stray = AURPPacket.routing(
            destinationDI: .ipv4(10, 0, 0, 1), sourceDI: .ipv4(10, 0, 0, 2),
            connectionID: 0x7777, sequenceNumber: 0, flags: .allSUI,
            command: .openReq(version: AURPConstants.aurpVersion, options: [])
        )
        _ = a.receive(stray, now: now)
        exchange(&a, &b, aToB: a.absorb(a.session.start(now: now)), bToA: b.absorb(b.session.start(now: now)), now: now)
        runTimers(&a, &b, until: now + .seconds(120))
        #expect(a.session.routes.keys.sorted() == [200])
        #expect(b.session.routes.keys.sorted() == [100])
        #expect(!(a.events + b.events).contains(.receiverLost))
    }

    @Test("A side whose peer starts minutes later connects as soon as the peer calls")
    func peerStartsLater() {
        let now = ContinuousClock.now
        var a = Peer(1, to: 2, networks: 100...100, now: now)
        var b = Peer(2, to: 1, networks: 200...200, now: now)
        _ = a.absorb(a.session.start(now: now))
        runTimers(&a, &b, until: now + .seconds(290)) { _ in true }
        #expect(!a.session.isReceiverOpen)

        let later = now + .seconds(300)
        exchange(&a, &b, bToA: b.absorb(b.session.start(now: later)), now: later)
        #expect(a.session.routes.keys.sorted() == [200])
        #expect(b.session.routes.keys.sorted() == [100])
    }

    @Test("A silent peer's routes expire even while it still talks on the other connection")
    func lastHeardIsPerConnection() {
        let now = ContinuousClock.now
        var a = Peer(1, to: 2, networks: 100...100, now: now)
        var b = Peer(2, to: 1, networks: 200...200, now: now)
        exchange(&a, &b, aToB: a.absorb(a.session.start(now: now)), bToA: b.absorb(b.session.start(now: now)), now: now)
        // b no longer answers on the connection that carries its routes to a.
        runTimers(&a, &b, until: now + .seconds(100)) {
            if case .tickleAck = $0 { true } else { false }
        }
        #expect(a.events.contains(.receiverLost))
        #expect(a.session.isSenderOpen)
    }

    @Test("Large tables are split into packets within the limit and arrive complete")
    func packetLimit() {
        let now = ContinuousClock.now
        var a = Peer(1, to: 2, networks: 100...100, now: now, maxPacketSize: 200)
        var b = Peer(2, to: 1, networks: 1000...1149, now: now, maxPacketSize: 200)
        exchange(&a, &b, aToB: a.absorb(a.session.start(now: now)), bToA: b.absorb(b.session.start(now: now)), now: now)
        #expect(a.session.routes.count == 150)
        #expect(a.session.hasAllZones)
        #expect((a.sent + b.sent).allSatisfy { $0.encode().count <= 200 })
    }

    @Test("The rest of a repeated zone list does not mix with the list after a rename")
    func renameAfterPartialList() {
        let now = ContinuousClock.now
        let old = (0..<90).map { "Long zone name number \($0)" }
        var a = Peer(1, to: 2, networks: 100...100, now: now), b = Peer(2, to: 1, networks: 200...200, now: now)
        b.exports.zones[200] = old
        exchange(&a, &b, aToB: a.absorb(a.session.start(now: now)), bToA: b.absorb(b.session.start(now: now)), now: now)
        #expect(Set(a.session.zones[200] ?? []) == Set(old))

        // One packet of a second copy arrives, the others are lost.
        let list = b.sent.first { packet in
            guard case .routing(_, .ziRsp(let isExtended, _, _)) = packet.body else { return false }
            return isExtended
        }
        #expect(list != nil)
        _ = list.map { a.receive($0, now: now) }
        b.exports.zones[200]?[3] = "Renamed"
        let event = AURPEventTuple(eventCode: .netZoneChange, route: b.exports.routes[0])
        exchange(&a, &b, bToA: b.absorb(b.session.push([event], now: now)), now: now)
        #expect(Set(a.session.zones[200] ?? []) == Set(b.exports.zones[200] ?? []))
    }

    @Test("A passive link goes by the name that its peer calls it")
    func passiveDomainIdentifier() throws {
        let now = ContinuousClock.now
        var session = AURPPeerSession(
            configuration: .init(initiates: false, awaitsPeer: true), localDI: .ipv4(127, 0, 0, 1), peerDI: .null, now: now
        )
        let header = AURPHeader(connectionID: 5, sequenceNumber: 0, commandCode: .openReq)
        let open = AURPPacket.routing(
            destinationDI: .ipv4(192, 168, 1, 5), sourceDI: .ipv4(192, 168, 1, 9), connectionID: 5, sequenceNumber: 0,
            flags: [], command: .openReq(version: 1, options: [])
        )
        session.adoptPeerIdentifier(from: open)
        let answer = try #require(session.receive(
            header: header, command: .openReq(version: 1, options: []), now: now
        ).packets.first)
        #expect(answer.domainHeader.sourceDI == .ipv4(192, 168, 1, 5))
        #expect(answer.domainHeader.destinationDI == .ipv4(192, 168, 1, 9))
    }

    // MARK: - UDP link

    /// A plain UDP socket on loopback.
    private final class LoopbackPeer {
        let descriptor: Int32

        private(set) var port: UInt16 = 0

        init(address: String = "127.0.0.1") throws {
            #if canImport(Glibc)
            descriptor = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
            #else
            descriptor = socket(AF_INET, SOCK_DGRAM, 0)
            #endif
            _ = try #require(descriptor >= 0 ? descriptor : nil)
            _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
            var local = sockaddr_in()
            local.sin_family = sa_family_t(AF_INET)
            inet_pton(AF_INET, address, &local.sin_addr)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let status = withUnsafeMutablePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, length) == 0 ? getsockname(descriptor, $0, &length) : -1
                }
            }
            try #require(status == 0)
            port = UInt16(bigEndian: local.sin_port)
        }

        deinit { close(descriptor) }

        func send(_ data: Data, to port: UInt16) {
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            _ = data.withUnsafeBytes { bytes in
                withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        /// Receives one datagram, or `nil` if none comes within `timeout`.
        func receive(within timeout: Duration) async throws -> Data? {
            var buffer = [UInt8](repeating: 0, count: 2048)
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                let count = recv(descriptor, &buffer, buffer.count, 0)
                if count > 0 { return Data(buffer.prefix(count)) }
                try await Task.sleep(for: .milliseconds(5))
            }
            return nil
        }
    }

    private static func freeUDPPort() throws -> UInt16 {
        let probe = try UDPEthernetDevice(interfaceName: "udp://127.0.0.1:9")
        defer { probe.close() }
        return probe.boundLocalPort
    }

    /// Opens a link on a free port. Another test may take the port between the search and the opening;
    /// then another one is tried.
    private static func openOnFreePort(
        peerHost: String, peerPort: UInt16 = AURPConstants.defaultPort, onPacket: @escaping @Sendable (Data) -> Void
    ) async throws -> (link: AURPUDPWireLink, port: UInt16) {
        for _ in 0..<20 {
            let port = try freeUDPPort()
            let link = AURPUDPWireLink(peerHost: peerHost, peerPort: peerPort, localPort: port)
            if (try? await link.open(onPacket: onPacket)) != nil { return (link, port) }
        }
        let port = try freeUDPPort()
        let link = AURPUDPWireLink(peerHost: peerHost, peerPort: peerPort, localPort: port)
        _ = try await link.open(onPacket: onPacket)
        return (link, port)
    }

    @Test("Without a configured peer, only an Open-Req selects one, and others cannot take over")
    func wildcardPeerCannotBeHijacked() async throws {
        let (received, continuation) = AsyncStream<Data>.makeStream()
        let (link, port) = try await Self.openOnFreePort(peerHost: "*") { continuation.yield($0) }
        var packets = received.makeAsyncIterator()

        func packet(_ command: AURPCommand) -> Data {
            AURPPacket(
                domainHeader: AURPDomainHeader(destinationDI: .null, sourceDI: .ipv4(127, 0, 0, 1), packetType: AURPConstants.packetTypeAURP),
                body: .routing(AURPHeader(connectionID: 5, sequenceNumber: 0, commandCode: command.commandCode), command)
            ).encode()
        }
        let open = packet(.openReq(version: 1, options: []))
        let peer = try LoopbackPeer()
        let attacker = try LoopbackPeer()

        attacker.send(packet(.tickle), to: port)
        try await Task.sleep(for: .milliseconds(50))
        peer.send(open, to: port)
        #expect(await packets.next() == open)

        attacker.send(open, to: port)
        attacker.send(packet(.tickle), to: port)
        try await Task.sleep(for: .milliseconds(50))
        peer.send(packet(.riReq), to: port)
        #expect(await packets.next() == packet(.riReq))

        try await link.send(Data("reply".utf8))
        #expect(try await peer.receive(within: .seconds(5)) == Data("reply".utf8))
        #expect(try await attacker.receive(within: .milliseconds(100)) == nil)

        await link.releaseLearnedPeer()
        attacker.send(open, to: port)
        #expect(await packets.next() == open)
        await link.close()
        continuation.finish()
    }

    /// macOS has only 127.0.0.1 on its loopback interface.
    #if os(Linux)
    private static let secondPeerAddresses = ["127.0.0.1", "127.0.0.2"]
    #else
    private static let secondPeerAddresses = ["127.0.0.1"]
    #endif

    @Test("Several peers share the one local port", arguments: secondPeerAddresses)
    func severalPeersOnOnePort(secondAddress: String) async throws {
        let peers = try [LoopbackPeer(), LoopbackPeer(address: secondAddress)]
        let (toFirst, firstContinuation) = AsyncStream<Data>.makeStream()
        let (first, port) = try await Self.openOnFreePort(peerHost: "127.0.0.1", peerPort: peers[0].port) { firstContinuation.yield($0) }
        let second = AURPUDPWireLink(peerHost: secondAddress, peerPort: peers[1].port, localPort: port)
        let (toSecond, secondContinuation) = AsyncStream<Data>.makeStream()
        _ = try await second.open { secondContinuation.yield($0) }

        for index in UInt8(0)..<3 {
            peers[0].send(Data([1, index]), to: port)
            peers[1].send(Data([2, index]), to: port)
        }
        var atFirst = toFirst.makeAsyncIterator(), atSecond = toSecond.makeAsyncIterator()
        for index in UInt8(0)..<3 {
            #expect(await atFirst.next() == Data([1, index]))
            #expect(await atSecond.next() == Data([2, index]))
        }
        try await first.send(Data([9]))
        #expect(try await peers[0].receive(within: .seconds(5)) == Data([9]))

        // One link's end leaves the port to the other, and the last one's end frees it.
        await first.close()
        peers[1].send(Data([3]), to: port)
        #expect(await atSecond.next() == Data([3]))
        await second.close()
        let next = AURPUDPWireLink(peerHost: "127.0.0.1", peerPort: peers[0].port, localPort: port)
        _ = try await next.open { firstContinuation.yield($0) }
        peers[0].send(Data([4]), to: port)
        #expect(await atFirst.next() == Data([4]))
        await next.close()
    }

    @Test("A passive link keeps its peer when another link is configured for the same address")
    func passiveAndConfiguredPeer() async throws {
        let peers = try [LoopbackPeer(), LoopbackPeer()]
        let (toPassive, passiveContinuation) = AsyncStream<Data>.makeStream()
        let (passive, port) = try await Self.openOnFreePort(peerHost: "*") { passiveContinuation.yield($0) }
        let configured = AURPUDPWireLink(peerHost: "127.0.0.1", peerPort: peers[1].port, localPort: port)
        let (toConfigured, configuredContinuation) = AsyncStream<Data>.makeStream()
        let request = AURPPacket.routing(
            destinationDI: .null, sourceDI: .ipv4(127, 0, 0, 1),
            connectionID: 7, sequenceNumber: 0, flags: .allSUI,
            command: .openReq(version: AURPConstants.aurpVersion, options: [])
        ).encode()
        peers[0].send(request, to: port)
        var atPassive = toPassive.makeAsyncIterator(), atConfigured = toConfigured.makeAsyncIterator()
        #expect(await atPassive.next() == request)

        _ = try await configured.open { configuredContinuation.yield($0) }
        peers[0].send(Data([1]), to: port)
        peers[1].send(Data([2]), to: port)
        #expect(await atPassive.next() == Data([1]))
        #expect(await atConfigured.next() == Data([2]))
        await passive.close()
        await configured.close()
    }

    @Test("A port that another program uses is not taken from it")
    func portOfAnotherProgram() async throws {
        let other = try LoopbackPeer(address: "0.0.0.0")
        let link = AURPUDPWireLink(peerHost: "127.0.0.1", localPort: other.port)
        await #expect(throws: AURPError.self) { _ = try await link.open { _ in } }
    }

    // MARK: - Limits

    private func packet(_ id: UInt16, _ sequence: UInt16, _ command: AURPCommand) -> AURPPacket {
        .routing(
            destinationDI: .ipv4(10, 0, 0, 1), sourceDI: .ipv4(10, 0, 0, 2), connectionID: id, sequenceNumber: sequence,
            flags: [], command: command
        )
    }

    private func bytes(_ packets: [AURPPacket]) -> Int { packets.reduce(0) { $0 + $1.encode().count } }

    @Test("A network named twice in a zone request is answered once, and the answers have a limit")
    func zoneRequestLimit() {
        let now = ContinuousClock.now
        var peer = Peer(1, to: 2, networks: 100...100, now: now, initiates: false)
        peer.exports.zones[100] = (0..<10).map { "A zone with a longer name \($0)" }
        _ = peer.receive(packet(77, 0, .openReq(version: 1, options: [])), now: now)
        let once = bytes(peer.receive(packet(77, 0, .ziReq(networks: [100])), now: now))
        #expect(once > 300)
        let repeated = [UInt16](repeating: 100, count: 2000)
        #expect(bytes(peer.receive(packet(77, 0, .ziReq(networks: repeated)), now: now)) == once)

        var total = 0
        for _ in 0..<10_000 { total += bytes(peer.receive(packet(77, 0, .ziReq(networks: [100])), now: now)) }
        #expect(total < 700_000)
        // A real peer that asks again later gets its answer.
        #expect(bytes(peer.receive(packet(77, 0, .ziReq(networks: [100])), now: now + .seconds(5))) == once)
    }

    @Test("Zone lists of networks that the peer never offered are not kept")
    func unknownNetworks() throws {
        let now = ContinuousClock.now
        var peer = Peer(1, to: 2, networks: 100...100, now: now)
        guard case .routing(let request, _) = try #require(peer.absorb(peer.session.start(now: now)).first).body else {
            Issue.record("No Open-Req")
            return
        }
        let id = request.connectionID
        _ = peer.receive(packet(id, 0, .openRsp(updateRateOrError: 1, options: [])), now: now)
        for network in UInt16(1000)..<3000 {
            let tuple = AURPZoneTuple(network: network, zoneName: "Nowhere")
            _ = peer.receive(packet(id, 0, .ziRsp(isExtended: true, declaredCount: 65_535, tuples: [tuple])), now: now)
            _ = peer.receive(packet(id, 0, .ziRsp(isExtended: false, declaredCount: 1, tuples: [tuple])), now: now)
        }
        #expect(peer.session.zones.isEmpty)
        #expect(peer.session.partialZoneListCount == 0)
    }

}

#endif
