// LinkSupportTests.swift
// AppleTalkCoreTests
//
// The parts that the LToUDP, TashTalk and AURP services share with the router ports, driven with a
// controlled clock: the receive queue, node probing and the recovery of an unplugged TashTalk adapter.

import Foundation
import Testing
import TestSupport
@testable import AppleTalkCore

private func datagram(_ socket: UInt8) -> AppleTalkDatagram {
    AppleTalkDatagram(
        sourceNet: 1, sourceNode: 1, sourceSocket: socket,
        destinationNet: 1, destinationNode: 2, destinationSocket: 9,
        protocolType: 3, payload: Data()
    )
}

@Suite("Receive queue shared by the transports")
struct TimedDatagramQueueTests {
    @Test("Each reader waits for its own time, whatever the others do")
    func readersWithDifferentTimeouts() async throws {
        let clock = ManualSleep()
        let queue = DatagramQueue(capacity: 8, sleep: clock.sleep)
        async let patient = queue.pop(waitingAtMost: .seconds(60))
        #expect(await eventually { queue.waitingReaders == 1 })
        async let hasty = queue.pop(waitingAtMost: .seconds(1))
        #expect(await eventually { queue.waitingReaders == 2 })

        #expect(await clock.finish(.seconds(1)))
        #expect(try await hasty == nil)
        #expect(queue.waitingReaders == 1)

        queue.push(datagram(7))
        #expect(try await patient?.sourceSocket == 7)
        // Its timer is gone too.
        #expect(await eventually { clock.pending.isEmpty })
    }

    @Test("Readers are served in the order they came")
    func readersInTurn() async throws {
        let queue = DatagramQueue(capacity: 8, sleep: ManualSleep().sleep)
        async let first = queue.pop(waitingAtMost: .seconds(1))
        #expect(await eventually { queue.waitingReaders == 1 })
        async let second = queue.pop(waitingAtMost: .seconds(1))
        #expect(await eventually { queue.waitingReaders == 2 })
        queue.push(datagram(1))
        queue.push(datagram(2))
        #expect(try await first?.sourceSocket == 1)
        #expect(try await second?.sourceSocket == 2)
    }

    @Test("A late timer does not end the wait of a later reader")
    func lateTimer() async throws {
        let clock = ManualSleep()
        let queue = DatagramQueue(capacity: 8, sleep: clock.sleep)
        async let first = queue.pop(waitingAtMost: .seconds(1))
        #expect(await eventually { queue.waitingReaders == 1 })
        queue.push(datagram(1))
        #expect(try await first != nil)
        async let second = queue.pop(waitingAtMost: .seconds(2))
        #expect(await eventually { queue.waitingReaders == 1 && clock.pending == [.seconds(2)] })
        queue.push(datagram(2))
        #expect(try await second?.sourceSocket == 2)
    }

    @Test("Resetting ends timed waits without an error, and the queue can be used again")
    func reset() async throws {
        let queue = DatagramQueue(capacity: 8, sleep: ManualSleep().sleep)
        async let waiting = queue.pop(waitingAtMost: .seconds(1))
        #expect(await eventually { queue.waitingReaders == 1 })
        queue.reset()
        #expect(try await waiting == nil)

        queue.push(datagram(1))
        queue.reset()
        #expect(queue.count == 0)
        queue.push(datagram(2))
        #expect(queue.popQueued()?.sourceSocket == 2)
    }

    @Test("Cancelling a reader leaves the others waiting")
    func cancelledReader() async throws {
        let queue = DatagramQueue(capacity: 8, sleep: ManualSleep().sleep)
        let cancelled = Task { try await queue.pop(waitingAtMost: .seconds(1)) }
        #expect(await eventually { queue.waitingReaders == 1 })
        async let other = queue.pop(waitingAtMost: .seconds(1))
        #expect(await eventually { queue.waitingReaders == 2 })
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        queue.push(datagram(5))
        #expect(try await other?.sourceSocket == 5)
    }

    @Test("Closing ends every wait, and what is queued is dropped unless it is to be kept")
    func close() async throws {
        let queue = DatagramQueue(capacity: 8, sleep: ManualSleep().sleep)
        let endless = Task { try await queue.pop() }
        let timed = Task { try await queue.pop(waitingAtMost: .seconds(1)) }
        #expect(await eventually { queue.waitingReaders == 2 })
        queue.close()
        await #expect(throws: AppleTalkIOError.deviceClosed) { _ = try await endless.value }
        await #expect(throws: AppleTalkIOError.deviceClosed) { _ = try await timed.value }
        queue.push(datagram(1))
        #expect(queue.count == 0)

        for keeps in [true, false] {
            let queue = DatagramQueue(capacity: 8)
            queue.push(datagram(1))
            queue.close(keepingQueued: keeps)
            if keeps { #expect(try await queue.pop().sourceSocket == 1) }
            await #expect(throws: AppleTalkIOError.deviceClosed) { try await queue.pop() }
        }
    }

    @Test("A full queue drops the oldest or the newest, as asked")
    func overflow() {
        let cases: [(DatagramQueue.OverflowPolicy, [UInt8])] = [(.dropOldest, [2, 3]), (.dropNewest, [1, 2])]
        for (policy, expected) in cases {
            let queue = DatagramQueue(capacity: 2, whenFull: policy)
            for socket in UInt8(1)...3 { queue.push(datagram(socket)) }
            let kept = [queue.popQueued(), queue.popQueued()].compactMap { $0?.sourceSocket }
            #expect(kept == expected)
            #expect(queue.dropped == 1)
            #expect(queue.popQueued() == nil)
        }
    }
}

@Suite("Inbox of a client that asks several questions", .timeLimit(.minutes(1)))
struct DatagramInboxTests {
    /// A transport whose read cannot be broken off, like that of the macOS helper.
    private final class StubbornIO: AppleTalkDatagramIO, @unchecked Sendable {
        let queue = DatagramQueue(capacity: 8)
        func open(interface: String, promiscuous: Bool) async throws {}
        func close() async { queue.close() }
        func setLocalAddress(network: UInt16, node: UInt8) async throws {}
        func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {}
        func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
        func readDDP() async throws -> AppleTalkDatagram? { try await Task { try await self.queue.pop() }.value }
    }

    @Test("Deadlines and cancellation end a wait, whatever the transport does, and lose nothing")
    func waits() async throws {
        let io = StubbornIO()
        let inbox = AppleTalkDatagramInbox(io: io)
        await inbox.start()
        #expect(await inbox.next(until: .now + .milliseconds(20)) == nil)
        let cancelled = Task { await inbox.next(until: .now + .seconds(50)) }
        try await Task.sleep(for: .milliseconds(20))
        cancelled.cancel()
        #expect(await cancelled.value == nil)

        io.queue.push(datagram(1))
        #expect(await inbox.next(until: .now + .seconds(50))?.sourceSocket == 1)
        #expect(io.queue.waitingReaders <= 1)

        // The end of the transport: what came before can still be read, even after the deadline.
        io.queue.push(datagram(2))
        io.queue.push(datagram(3))
        // Waiting again means that it has handed over both.
        #expect(await eventually { io.queue.count == 0 && io.queue.waitingReaders == 1 })
        await io.close()
        await inbox.stopAndWait()
        #expect(await inbox.next(until: .now - .seconds(1))?.sourceSocket == 2)
        #expect(inbox.drainBuffered().map(\.sourceSocket) == [3])
        #expect(await inbox.next(until: .now + .seconds(50)) == nil)
    }
}

@Suite("LocalTalk node probing")
struct LLAPNodeProberTests {
    private let ack = TashTalkConstants.lapACK, enq = TashTalkConstants.lapENQ
    private let short = TashTalkConstants.lapDDPShort

    /// Nodes probed for, in order.
    private actor Wire {
        private(set) var probes: [UInt8] = []
        func send(_ node: UInt8) { probes.append(node) }
    }

    @Test("A node nobody objects to is taken after all probes")
    func unusedNode() async throws {
        let clock = ManualSleep(), wire = Wire()
        let prober = LLAPNodeProber(
            nodes: LLAPNodeProber.serverNodes, preferredNode: 200, probeCount: 3,
            probeInterval: .milliseconds(20), sleep: clock.sleep
        )
        async let node = prober.acquire { await wire.send($0) }
        for _ in 0..<3 { #expect(await clock.finish(.milliseconds(20))) }
        #expect(try await node == 200)
        #expect(await wire.probes == [200, 200, 200])
        // The search is over, so nothing is a collision any more.
        #expect(!prober.isCollision(lapType: ack, destination: 200, source: 200))
    }

    @Test("Any proof that a node is in use moves the search on at once", arguments: [
        // lapType, destination and source, with node 200 being probed for.
        (TashTalkConstants.lapACK, UInt8(200), UInt8(200)),
        (TashTalkConstants.lapACK, 17, 200),
        (TashTalkConstants.lapENQ, 200, 200),
        (TashTalkConstants.lapDDPShort, 17, 200),
    ])
    func collision(lapType: UInt8, destination: UInt8, source: UInt8) async throws {
        let clock = ManualSleep(), wire = Wire()
        let prober = LLAPNodeProber(
            nodes: LLAPNodeProber.serverNodes, preferredNode: 200, probeCount: 1,
            probeInterval: .milliseconds(20), sleep: clock.sleep
        )
        async let node = prober.acquire { await wire.send($0) }
        #expect(await eventually { clock.pending.count == 1 })
        #expect(prober.isCollision(lapType: lapType, destination: destination, source: source))
        // The next candidate is probed for without waiting for the first interval to end.
        #expect(await eventually { await wire.probes.count == 2 && clock.pending.count == 2 })
        // The first interval ends late. It must not cut the second one short.
        #expect(await clock.finish(.milliseconds(20)))
        #expect(await eventually { clock.pending.count == 1 })
        #expect(await wire.probes.count == 2)
        #expect(await clock.finish(.milliseconds(20)))
        let taken = try await node
        #expect(taken != 200 && LLAPNodeProber.serverNodes.contains(taken))
        #expect(await wire.probes == [200, taken])
    }

    @Test("Traffic that proves nothing about the node is left to the owner")
    func otherTraffic() async throws {
        let clock = ManualSleep()
        let prober = LLAPNodeProber(
            nodes: LLAPNodeProber.userNodes, preferredNode: 50, probeCount: 1,
            probeInterval: .milliseconds(20), sleep: clock.sleep
        )
        async let node = prober.acquire { _ in }
        #expect(await eventually { clock.pending.count == 1 })
        #expect(!prober.isCollision(lapType: ack, destination: 51, source: 51))
        #expect(!prober.isCollision(lapType: enq, destination: 51, source: 51))
        // Broadcasts, such as RTMP Data, are needed while probing.
        #expect(!prober.isCollision(lapType: short, destination: 0xFF, source: 9))
        #expect(await clock.finish(.milliseconds(20)))
        #expect(try await node == 50)
    }

    @Test("When every candidate is taken, the search fails instead of taking a used node")
    func crowdedLink() async throws {
        let prober = LLAPNodeProber(
            nodes: LLAPNodeProber.serverNodes, preferredNode: nil, probeCount: 2, probeInterval: .seconds(60)
        )
        await #expect(throws: AppleTalkIOError.addressAcquisitionFailed) {
            _ = try await prober.acquire { node in
                #expect(prober.isCollision(lapType: TashTalkConstants.lapACK, destination: node, source: node))
            }
        }
    }

    @Test("Closing the link stops the search, and a new one is not disturbed by it")
    func cancelled() async throws {
        let clock = ManualSleep()
        let prober = LLAPNodeProber(
            nodes: LLAPNodeProber.userNodes, preferredNode: 50, probeCount: 1,
            probeInterval: .milliseconds(20), sleep: clock.sleep
        )
        let first = Task { try await prober.acquire { _ in } }
        #expect(await eventually { clock.pending.count == 1 })
        prober.cancel()
        let second = Task { try await prober.acquire { _ in } }
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(await eventually { clock.pending.count == 2 })
        for _ in 0..<2 { #expect(await clock.finish(.milliseconds(20))) }
        #expect(try await second.value == 50)
    }
}

@Suite("LocalTalk station")
struct LocalTalkStationTests {
    private static let elsewhere = AppleTalkAddress(network: 200, node: 55, socket: 9)

    private func router(node: UInt8, zone: String?) -> AppleTalkRouterInfo {
        AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: node, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 100), isExtended: false, defaultZone: zone
        )
    }

    /// RTMP Data from node 254 of network 100.
    private static let routerData = LLAPFrame.fromDDP(
        destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
        source: AppleTalkAddress(network: 100, node: 254, socket: RTMPConstants.socket),
        nextHopNode: 0xFF, protocolType: RTMPConstants.dataProtocolType,
        payload: Data([0, 100, 8, 254, 0, 0, RTMPConstants.version])
    )

    @Test("A silent router is no longer used, and its zone is not passed on to the next one")
    func routerAges() {
        var station = LocalTalkStation()
        station.claim(node: 33)
        station.setRouter(router(node: 253, zone: "Old"), lifetime: .zero)
        #expect(station.activeRouter == nil)
        #expect(station.nextHopNode(for: Self.elsewhere) == 55)
        #expect(station.address?.network == 100)

        #expect(station.receive(Self.routerData) != nil)
        #expect(station.activeRouter == router(node: 254, zone: nil))
        #expect(station.nextHopNode(for: Self.elsewhere) == 254)
    }

    @Test("RTMP Data keeps the zone of a router that was not lost")
    func zoneStays() {
        var station = LocalTalkStation()
        station.claim(node: 33)
        station.setRouter(router(node: 254, zone: "Office"), lifetime: nil)
        #expect(station.receive(Self.routerData) != nil)
        #expect(station.activeRouter?.defaultZone == "Office")
        station.setRouter(nil, lifetime: nil)
        #expect(station.nextHopNode(for: Self.elsewhere) == 55)
    }

    @Test("Without a node ID, a station learns from broadcasts but delivers nothing")
    func beforeNodeID() {
        var station = LocalTalkStation()
        #expect(station.receive(Self.routerData) == nil)
        station.claim(node: 33)
        #expect(station.address == AppleTalkAddress(network: 100, node: 33, socket: 0))
    }

    @Test("Packets for another node that the adapter claims are delivered")
    func claimedNodes() {
        var station = LocalTalkStation()
        station.claim(node: 33)
        let destination = AppleTalkAddress(network: 0, node: 77, socket: 9)
        for short in [true, false] {
            let frame = LLAPFrame.fromDDP(
                destination: destination, source: AppleTalkAddress(network: 0, node: 41, socket: 9),
                nextHopNode: 77, protocolType: 3, payload: Data([1]), preferShortDDP: short
            )
            #expect(station.receive(frame) == nil)
            #expect(station.receive(frame, isClaimed: { $0 == 77 })?.destinationNode == 77)
        }
    }
}

@Suite("TashTalk link recovery")
struct TashTalkSerialLinkTests {
    /// Plugs a new adapter into the bus for each connection, or none while `isPluggedIn` is false.
    private actor Socket {
        let bus: VirtualTashTalkBus
        private(set) var adapters: [VirtualTashTalkPort] = []
        private var isPluggedIn = true

        init(bus: VirtualTashTalkBus) { self.bus = bus }

        func connect() throws -> any SerialByteStream {
            guard isPluggedIn else {
                throw SerialPortError.openFailed(path: "/virtual", errno: ENOENT, message: "unplugged")
            }
            let adapter = bus.attachPort(name: "adapter-\(adapters.count + 1)")
            adapters.append(adapter)
            return adapter
        }

        func unplug() async {
            isPluggedIn = false
            await adapters.last?.simulateDisconnect()
        }

        func plugIn() { isPluggedIn = true }
    }

    private actor Inbox {
        private(set) var sources: [UInt8] = []
        func add(_ frame: LLAPFrame) { sources.append(frame.sourceNode) }
    }

    private static let policy = TashTalkHotplugPolicy(
        initialRetryDelay: .seconds(1), maxRetryDelay: .seconds(4), maxRetries: 4
    )

    private func dataFrame(from source: UInt8, to destination: UInt8) -> LLAPFrame {
        LLAPFrame.fromDDP(
            destination: AppleTalkAddress(network: 0, node: destination, socket: 9),
            source: AppleTalkAddress(network: 0, node: source, socket: 9),
            nextHopNode: destination, protocolType: 3, payload: Data([1, 2]), preferShortDDP: true
        )
    }

    @Test("Unplugged and plugged in again, twice: the node IDs return, and frames flow both ways")
    func replug() async throws {
        let bus = VirtualTashTalkBus(), socket = Socket(bus: bus), clock = ManualSleep(), inbox = Inbox()
        let link = TashTalkSerialLink(
            name: "test", configuration: .tashTalk, hotplugPolicy: Self.policy,
            streamFactory: { try await socket.connect() }, sleep: clock.sleep
        )
        try await link.open(device: "/virtual") { await inbox.add($0) }
        #expect(await link.state == .connected)
        try await link.setNodeIDs(TashTalkNodeBitmap(nodeIDs: [150]))

        for round in 1...2 {
            await socket.unplug()
            #expect(await eventually { await link.state == .reconnecting(attempt: 1) })
            // Lost, like on a disconnected cable.
            try await link.transmit(dataFrame(from: 150, to: 9))
            // Still unplugged at the first attempt.
            #expect(await clock.finish(.seconds(1)))
            #expect(await eventually { await link.state == .reconnecting(attempt: 2) })
            await socket.plugIn()
            #expect(await clock.finish(.seconds(2)))
            #expect(await eventually { await link.state == .connected })
            #expect(await link.reconnectCount == UInt64(round))

            let adapter = try #require(await socket.adapters.last)
            #expect(await bus.nodeBitmap(for: adapter.id)?.contains(150) == true)
            try await bus.injectExternalFrame(dataFrame(from: UInt8(round), to: 150))
            #expect(await eventually { await inbox.sources.count == round })
        }
        #expect(await inbox.sources == [1, 2])

        let other = bus.attachPort(name: "other")
        try await other.open()
        try await link.transmit(dataFrame(from: 150, to: 9))
        var decoder = TashTalkFrameCodec.RXDecoder(), sources: [UInt8] = []
        for await chunk in await other.incomingBytes() {
            for case .frame(let frame) in decoder.feed(chunk) { sources.append(frame.sourceNode) }
            if !sources.isEmpty { break }
        }
        #expect(sources == [150])
        await link.close()
    }

    @Test("Node IDs set while the adapter is unplugged are programmed when it returns")
    func nodeIDsWhileUnplugged() async throws {
        let bus = VirtualTashTalkBus(), socket = Socket(bus: bus), clock = ManualSleep()
        let link = TashTalkSerialLink(
            name: "test", configuration: .tashTalk, hotplugPolicy: Self.policy,
            streamFactory: { try await socket.connect() }, sleep: clock.sleep
        )
        try await link.open(device: "/virtual") { _ in }
        await socket.unplug()
        #expect(await eventually { await link.state == .reconnecting(attempt: 1) })
        await #expect(throws: AppleTalkIOError.deviceNotOpen) {
            try await link.setNodeIDs(TashTalkNodeBitmap(nodeIDs: [77]))
        }
        await socket.plugIn()
        #expect(await clock.finish(.seconds(1)))
        #expect(await eventually { await link.state == .connected })
        let adapter = try #require(await socket.adapters.last)
        #expect(await bus.nodeBitmap(for: adapter.id)?.contains(77) == true)
        await link.close()
    }

    @Test("After the last attempt the link gives up, and can be opened again")
    func givesUp() async throws {
        let socket = Socket(bus: VirtualTashTalkBus()), clock = ManualSleep()
        let link = TashTalkSerialLink(
            name: "test", configuration: .tashTalk, hotplugPolicy: Self.policy,
            streamFactory: { try await socket.connect() }, sleep: clock.sleep
        )
        try await link.open(device: "/virtual") { _ in }
        await socket.unplug()
        // The delay doubles up to the policy's limit.
        for seconds in [1, 2, 4, 4] { #expect(await clock.finish(.seconds(seconds))) }
        #expect(await eventually { await link.state == .disconnected })
        await #expect(throws: AppleTalkIOError.deviceNotOpen) { try await link.transmit(dataFrame(from: 1, to: 2)) }
        await socket.plugIn()
        try await link.open(device: "/virtual") { _ in }
        #expect(await link.state == .connected)
        await link.close()
    }

    @Test("Closing while the adapter is unplugged ends the attempts")
    func closeWhileUnplugged() async throws {
        let socket = Socket(bus: VirtualTashTalkBus()), clock = ManualSleep()
        let link = TashTalkSerialLink(
            name: "test", configuration: .tashTalk, hotplugPolicy: Self.policy,
            streamFactory: { try await socket.connect() }, sleep: clock.sleep
        )
        try await link.open(device: "/virtual") { _ in }
        await socket.unplug()
        #expect(await eventually { clock.pending == [.seconds(1)] })
        await link.close()
        #expect(await eventually { clock.pending.isEmpty })
        #expect(await link.state == .disconnected)
        #expect(await socket.adapters.count == 1)
    }

    /// Takes no more data once `isStuck`, until it is closed.
    private actor StuckStream: SerialByteStream {
        nonisolated let deviceDescription = "stuck"
        var isStuck = false
        private(set) var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func stick() { isStuck = true }
        func open() { isOpen = true }
        func incomingBytes() -> AsyncStream<Data> { AsyncStream { _ in } }
        func write(_ data: Data) async throws {
            if isStuck, isOpen { await withCheckedContinuation { waiting.append($0) } }
            guard isOpen else { throw AppleTalkIOError.deviceClosed }
        }
        func close() {
            isOpen = false
            for writer in waiting { writer.resume() }
            waiting = []
        }
    }

    @Test("An adapter that takes no more data does not keep the link from closing", .timeLimit(.minutes(1)))
    func closeWithStuckAdapter() async throws {
        let stream = StuckStream()
        let link = TashTalkSerialLink(name: "test", configuration: .tashTalk, hotplugPolicy: Self.policy, serialStream: stream)
        try await link.open(device: "/virtual") { _ in }
        await stream.stick()
        await link.close()
        #expect(await !stream.isOpen)
    }

    /// Fails its `failingWrite`th write, as an adapter that is pulled out during setup.
    private actor FailingStream: SerialByteStream {
        nonisolated let deviceDescription = "failing"
        private let failingWrite: Int
        private var writes = 0
        private(set) var isOpen = false
        private(set) var wasOpened = false
        init(failingWrite: Int) { self.failingWrite = failingWrite }
        func open() async throws { (isOpen, wasOpened) = (true, true) }
        func close() async { isOpen = false }
        func incomingBytes() async -> AsyncStream<Data> { AsyncStream { _ in } }
        func write(_ data: Data) async throws {
            writes += 1
            if writes == failingWrite { throw SerialPortError.notOpen }
        }
    }

    @Test("A connection that fails during setup is closed again", arguments: [1, 2])
    func failedSetup(failingWrite: Int) async throws {
        let stream = FailingStream(failingWrite: failingWrite)
        let link = TashTalkSerialLink(
            name: "test", configuration: .tashTalk, hotplugPolicy: Self.policy, streamFactory: { stream }
        )
        await #expect(throws: SerialPortError.self) { try await link.open(device: "/virtual") { _ in } }
        #expect(await !stream.isOpen)
        #expect(await link.state == .disconnected)
    }

    @Test("A reconnect that fails halfway closes its stream before the next attempt")
    func failedRestore() async throws {
        let bus = VirtualTashTalkBus(), socket = Socket(bus: bus), clock = ManualSleep()
        // Reset and clear node IDs succeed; programming the node IDs fails.
        let failing = FailingStream(failingWrite: 3)
        let link = TashTalkSerialLink(
            name: "test", configuration: .tashTalk, hotplugPolicy: Self.policy,
            streamFactory: {
                if await socket.adapters.count == 1, await !failing.wasOpened { return failing }
                return try await socket.connect()
            },
            sleep: clock.sleep
        )
        try await link.open(device: "/virtual") { _ in }
        await socket.adapters.last?.simulateDisconnect()
        #expect(await clock.finish(.seconds(1)))
        #expect(await eventually { await link.state == .reconnecting(attempt: 2) })
        #expect(await !failing.isOpen)
        #expect(await clock.finish(.seconds(2)))
        #expect(await eventually { await link.state == .connected })
        await link.close()
    }
}

@Suite("Echoes of sent frames")
struct SentFramesTests {
    @Test("A sent frame is recognized until its time is over, however often it was sent")
    func window() {
        let sent = SentFrames(), start = ContinuousClock.now
        let frame = Data([1, 2, 3]), other = Data([1, 2, 4])
        #expect(!sent.contains(frame, now: start))
        sent.record(frame, now: start)
        sent.record(frame, now: start + .seconds(5))
        #expect(sent.contains(Data([0, 1, 2, 3]).dropFirst(), now: start + .seconds(1)))
        #expect(!sent.contains(other, now: start + .seconds(1)))
        #expect(sent.contains(frame, now: start + .seconds(14)))
        #expect(!sent.contains(frame, now: start + .seconds(16)))
    }

    @Test("Only the latest frames are kept")
    func capacity() {
        let sent = SentFrames(), now = ContinuousClock.now
        func frame(_ number: Int) -> Data { Data("\(number)".utf8) }
        for number in 0..<(SentFrames.capacity * 3) { sent.record(frame(number), now: now) }
        #expect(sent.contains(frame(SentFrames.capacity * 3 - 1), now: now))
        #expect(sent.contains(frame(SentFrames.capacity * 2), now: now))
        #expect(!sent.contains(frame(SentFrames.capacity * 2 - 1), now: now))
    }
}
