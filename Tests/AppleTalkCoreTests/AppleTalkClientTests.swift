// AppleTalkClientTests.swift
// AppleTalkCoreTests
//
// A client's connection is closed once, whatever happens, and before the next one opens.

import AppleTalkCore
import Foundation
import Synchronization
import Testing

/// A DDP socket that, like one of the macOS helper, belongs to one connection at a time.
private final class OneSocket: Sendable {
    struct State {
        var isOpen = false
        var opens = 0
        var closes = 0
    }

    struct InUse: Error {}

    private let state = Mutex(State())

    var counts: (opens: Int, closes: Int) { state.withLock { ($0.opens, $0.closes) } }

    func open() throws {
        try state.withLock {
            guard !$0.isOpen else { throw InUse() }
            $0.isOpen = true
            $0.opens += 1
        }
    }

    func close() {
        state.withLock {
            $0.isOpen = false
            $0.closes += 1
        }
    }
}

private struct Broken: Error {}

/// A connection to an empty network. Without an `address`, it refuses every address it is given.
private final class QuietIO: AppleTalkSelfAddressingIO {
    let socket: OneSocket
    let openError: (any Error)?
    let address: AppleTalkAddress?
    private let nodes = Mutex<[UInt8]>([])
    private let read: @Sendable () async throws -> AppleTalkDatagram?

    init(_ socket: OneSocket, openError: (any Error)? = nil, address: AppleTalkAddress? = AppleTalkAddress(network: 65280, node: 9, socket: 0), read: @escaping @Sendable () async throws -> AppleTalkDatagram? = {
        try await Task.sleep(for: .milliseconds(1))
        return nil
    }) {
        self.read = read
        self.socket = socket
        self.openError = openError
        self.address = address
    }

    var nodesSet: [UInt8] { nodes.withLock { $0 } }

    func open(interface: String, promiscuous: Bool) async throws {
        if let openError { throw openError }
        try socket.open()
    }

    func close() async {
        // Gives a caller that does not wait for this time to go on.
        await Task.yield()
        socket.close()
    }

    func acquiredLocalAddress() async -> AppleTalkAddress? { address }
    func setLocalAddress(network: UInt16, node: UInt8) async throws {
        if address == nil { throw Broken() }
        nodes.withLock { $0.append(node) }
    }
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {}
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
    func readDDP() async throws -> AppleTalkDatagram? { try await read() }
}

@Suite("AppleTalk client connections")
struct AppleTalkClientTests {
    private let socket = OneSocket()
    private let quick = AppleTalkClientSetup(probeTimeout: .milliseconds(5), queryTimeout: .milliseconds(5))

    @Test("A connection is closed when the work is done, and the socket can be opened again at once")
    func success() async throws {
        for _ in 0..<20 {
            let value = try await withAppleTalkClient(
                QuietIO(socket), interface: "test", replySocket: 0x25, setup: quick
            ) { client in
                #expect(client.interface == "test")
                #expect(client.address == AppleTalkAddress(network: 65280, node: 9, socket: 0x25))
                #expect(socket.counts.opens == socket.counts.closes + 1, "open while it is used")
                return 7
            }
            #expect(value == 7)
        }
        #expect(socket.counts == (20, 20))
    }

    @Test("A connection is closed when the work fails")
    func failure() async throws {
        await #expect(throws: Broken.self) {
            try await withAppleTalkClient(QuietIO(socket), interface: "test", replySocket: 0x25, setup: quick) { _ in
                throw Broken()
            }
        }
        #expect(socket.counts == (1, 1))
    }

    @Test("A connection is closed when the work is cancelled")
    func cancellation() async throws {
        let (started, continuation) = AsyncStream.makeStream(of: Void.self)
        let task = Task { [socket, quick] in
            try await withAppleTalkClient(QuietIO(socket), interface: "test", replySocket: 0x25, setup: quick) { _ in
                continuation.finish()
                try await Task.sleep(for: .seconds(60))
            }
        }
        for await _ in started {}
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(socket.counts == (1, 1))
    }

    @Test("A connection that gets no address is closed")
    func noAddress() async throws {
        await #expect(throws: Broken.self) {
            try await AppleTalkClient.open(
                QuietIO(socket, address: nil), interface: "test", replySocket: 0x25, setup: quick
            )
        }
        #expect(socket.counts == (1, 1))
    }

    @Test("A connection that can't be opened is closed, for what it had opened already")
    func failedOpen() async throws {
        await #expect(throws: Broken.self) {
            try await withAppleTalkClient(
                QuietIO(socket, openError: Broken()), interface: "test", replySocket: 0x25, setup: quick
            ) { _ in Issue.record("must not run") }
        }
        #expect(socket.counts == (0, 1))
    }

    @Test("A client opens on a quiet cable, although the helper's read waits for ever", .timeLimit(.minutes(1)))
    func quietHelper() async throws {
        let (closed, close) = AsyncStream.makeStream(of: Void.self)
        let pump = DatagramPump {
            // Like a request to the helper, this ignores that its task is cancelled.
            await Task.detached { for await _ in closed {} }.value
            throw Broken()
        }
        let io = QuietIO(socket, read: { try await pump.next() })
        try await withAppleTalkClient(io, interface: "test", replySocket: 0x25, setup: quick) {
            #expect($0.router == nil)
        }
        close.finish()
        await #expect(throws: AppleTalkIOError.self) {
            while true { _ = try await pump.next() }
        }
    }

    @Test("Datagrams from the helper arrive in order")
    func pumpedDatagrams() async throws {
        let (source, send) = AsyncStream.makeStream(of: AppleTalkDatagram.self)
        let pump = DatagramPump {
            for await datagram in source { return datagram }
            throw Broken()
        }
        for number in UInt8(1)...50 {
            send.yield(AppleTalkDatagram(
                sourceNet: 1, sourceNode: 2, sourceSocket: 3, destinationNet: 0, destinationNode: 0,
                destinationSocket: 0, protocolType: 3, payload: Data([number])
            ))
        }
        var received: [UInt8] = []
        while received.count < 50 {
            if let datagram = try await pump.next() { received += datagram.payload }
        }
        #expect(received == Array(1...50))
        pump.stop()
    }

    @Test("The helper's own socket is used instead of the one asked for")
    func boundSocket() async throws {
        let io = QuietIO(socket, address: AppleTalkAddress(network: 65280, node: 9, socket: 0x91))
        try await withAppleTalkClient(io, interface: "test", replySocket: 0x25, setup: quick) {
            #expect($0.socket == 0x91)
        }
    }

    @Test("A transport that finds its own address ignores the wanted node number")
    func wantedNode() async throws {
        let io = QuietIO(socket)
        var setup = quick
        setup.node = 77
        try await withAppleTalkClient(io, interface: "test", replySocket: 0x25, setup: setup) {
            #expect($0.address.node == 9)
        }
        #expect(io.nodesSet.isEmpty)
    }
}
