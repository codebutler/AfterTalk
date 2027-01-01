// TunnelReaderTests.swift
// AfterTalkDaemonTests
//
// How the client side of a protocol tunnel behaves when its reader gives up, falls behind or outlives
// the channel.

#if !os(WASI)

import AppleNetworkAssistant
import AppleTalkCore
import Foundation
import Synchronization
import Testing
import TestSupport
@testable import AfterTalkDaemon

/// Two ends of a tunnel in one process. The far end of each channel is handed to the test.
private final class TunnelPair: Sendable {
    let client: BinaryTunnelMultiplexer
    private let farEnds: AsyncStream<BinaryTunnelChannel>
    private let pumps: [Task<Void, Never>]

    init() {
        let (toServer, serverIn) = AsyncStream.makeStream(of: Data.self)
        let (toClient, clientIn) = AsyncStream.makeStream(of: Data.self)
        let (farEnds, opened) = AsyncStream.makeStream(of: BinaryTunnelChannel.self)
        let server = BinaryTunnelMultiplexer(
            isClient: false,
            sendRawFrame: { clientIn.yield($0) },
            onOpenChannel: { channel, _ in
                opened.yield(channel)
                return BinaryTunnelOpenAck(ok: true)
            }
        )
        let client = BinaryTunnelMultiplexer(isClient: true, sendRawFrame: {
            serverIn.yield($0)
            await Task.yield() // A real connection lets other tasks run here.
        })
        self.client = client
        self.farEnds = farEnds
        pumps = [
            Task { for await frame in toServer { await server.handleIncomingFrame(frame) } },
            Task { for await frame in toClient { await client.handleIncomingFrame(frame) } },
        ]
    }

    deinit { pumps.forEach { $0.cancel() } }

    func farEnd() async throws -> BinaryTunnelChannel {
        try #require(await farEnds.first { _ in true })
    }
}

/// Starts `read`, cancels it while it waits, and tells whether it ended.
private func endsWhenCancelled(_ read: @escaping @Sendable () async -> Void) async throws -> Bool {
    let ended = Flag()
    let task = Task {
        await read()
        ended.set()
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(!ended.isSet)
    task.cancel()
    return await eventually(within: .seconds(3)) { ended.isSet }
}

private final class Flag: Sendable {
    private let value = Atomic(false)
    var isSet: Bool { value.load(ordering: .acquiring) }
    func set() { value.store(true, ordering: .releasing) }
}

@Suite("Writers of protocol tunnels", .timeLimit(.minutes(1)))
struct TunnelWriterTests {
    @Test("Messages that several tasks send at once arrive whole, and the end comes last")
    func simultaneousSends() async throws {
        let pair = TunnelPair()
        let (near, _) = try await pair.client.openChannel(kind: .timbuktu)
        let far = try await pair.farEnd()
        let size = 200_000
        async let sent: Void = {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for value in 1...8 { group.addTask { try await near.send(Data(repeating: UInt8(value), count: size)) } }
                try await group.waitForAll()
            }
            try await near.sendEOF()
        }()
        var received = Data()
        while let chunk = try await far.nextChunk() { received.append(chunk) }
        try await sent
        #expect(received.count == 8 * size)
        for start in stride(from: 0, to: received.count, by: size) {
            #expect(Set(received[start..<min(start + size, received.count)]).count == 1)
        }
    }
}

@Suite("Readers of protocol tunnels", .timeLimit(.minutes(1)))
struct TunnelReaderTests {
    private func datagram(_ number: Int) throws -> Data {
        TunnelMessageFraming.encode(try CBORCodableEncoder().encode(TunneledDDPMessage.datagram(
            sourceNet: 1, sourceNode: 2, sourceSocket: 3, destNet: 4, destNode: 5, destSocket: 6,
            protocolType: 4, payload: Data([UInt8(number >> 8), UInt8(number & 0xFF)])
        )))
    }

    @Test("A cancelled AppleTalk read ends, and takes no datagram with it")
    func cancelledDatagramRead() async throws {
        let pair = TunnelPair()
        let io = TunneledAppleTalkDatagramIO(mux: pair.client)
        try await io.open(interface: "eth0", promiscuous: false)
        let far = try await pair.farEnd()

        #expect(try await endsWhenCancelled { _ = try? await io.readDDP() })
        // A read with a time limit is a cancelled read when nothing comes.
        let late = Task { try await io.nextDatagram(before: .now + .milliseconds(50)) }
        #expect(try await late.value == nil)

        try await far.send(try datagram(7))
        #expect(try await io.readDDP()?.payload == Data([0, 7]))
        await io.close()
    }

    @Test("Unread AppleTalk datagrams are limited, and those left can be read after the end")
    func unreadDatagrams() async throws {
        let pair = TunnelPair()
        let io = TunneledAppleTalkDatagramIO(mux: pair.client)
        try await io.open(interface: "eth0", promiscuous: false)
        let far = try await pair.farEnd()

        let limit = 1024, extra = 50
        for number in 0..<(limit + extra) { try await far.send(try datagram(number)) }
        try await far.sendEOF()
        // Sending fails once the end of the channel was seen, so everything has arrived by then.
        let everythingArrived = await eventually {
            do {
                try await io.sendDDP(
                    destination: AppleTalkAddress(network: 1, node: 2, socket: 4), sourceSocket: 6, protocolType: 4, payload: Data()
                )
                return false
            } catch {
                return true
            }
        }
        #expect(everythingArrived)

        var numbers: [Int] = []
        while let datagram = try await io.readDDP() { numbers.append(Int(datagram.payload[0]) << 8 | Int(datagram.payload[1])) }
        #expect(numbers.count == limit)
        #expect(numbers.first == extra)
        #expect(numbers.last == limit + extra - 1)
    }

    @Test("A cancelled read of a byte stream ends, and the stream can still be read")
    func cancelledStreamReads() async throws {
        let pair = TunnelPair()

        let (first, _) = try await pair.client.openChannel(kind: .timbuktu)
        let timbuktu = TunneledTimbuktuStreamTransport(channel: first)
        let timbuktuFar = try await pair.farEnd()
        #expect(try await endsWhenCancelled { _ = try? await timbuktu.receive(maxBytes: 10) })
        try await timbuktuFar.send(Data("screen".utf8))
        #expect(try await timbuktu.receive(maxBytes: 4) == Data("scre".utf8))
        #expect(try await timbuktu.receive(maxBytes: 4) == Data("en".utf8))
        await timbuktu.close()

        let (second, _) = try await pair.client.openChannel(kind: .eppc)
        let eppc = TunneledEPPCByteStream(channel: second)
        let eppcFar = try await pair.farEnd()
        #expect(try await endsWhenCancelled { _ = try? await eppc.read() })
        try await eppcFar.send(Data("event".utf8))
        #expect(try await eppc.read() == Data("event".utf8))
        try await eppcFar.sendEOF()
        #expect(try await eppc.read() == nil)
        await eppc.close()
    }

    @Test("A cancelled read of a message stream ends, and the stream can still be read")
    func cancelledMessageRead() async throws {
        let pair = TunnelPair()
        let (channel, _) = try await pair.client.openChannel(kind: .anaUDP)
        let ana = TunneledANADatagramTransport(channel: channel, localNetAddress: .ipv4(address: 0x7F00_0001, port: 1))
        let far = try await pair.farEnd()
        #expect(try await endsWhenCancelled { _ = try? await ana.receive() })
        let wire = TunnelMessageFraming.encode(Data([0, 9, 1, 2, 3]))
        // In two parts: the first alone is not a message yet.
        try await far.send(wire.prefix(6))
        #expect(try await endsWhenCancelled { _ = try? await ana.receive() })
        try await far.send(Data(wire.dropFirst(6)))
        let received = try await ana.receive()
        #expect(received?.handlerID == 9)
        #expect(received?.payload == Data([1, 2, 3]))
        await ana.close()
        #expect(try await ana.receive() == nil)
    }
}

@Suite("Tunnels whose other end does not read")
struct StalledTunnelTests {
    private final class Counter: Sendable { let value = Mutex(0) }

    /// What a daemon's channel sends when its client asks for an unlimited window.
    /// - Returns: The bytes that went out before the channel made its sender wait.
    private func sentBytes(ackIsRead: Bool) async throws -> Int {
        let sent = Counter(), isReading = Flag()
        let daemon = BinaryTunnelMultiplexer(isClient: false, sendRawFrame: { _ in
            // The acknowledgement is the first frame. Without a reader, it stays on its way.
            while !ackIsRead, !isReading.isSet { try await Task.sleep(for: .milliseconds(10)) }
        }, onOpenChannel: { channel, _ in
            _ = Task {
                let chunk = Data(count: BinaryTunnelFrame.defaultChunkSize)
                for _ in 0..<1000 {
                    try await channel.send(chunk)
                    sent.value.withLock { $0 += chunk.count }
                }
            }
            return BinaryTunnelOpenAck(ok: true)
        })
        let request = BinaryTunnelOpenRequest(kind: .fileDownload, initialWindowBytes: .max)
        let open = BinaryTunnelFrame(channelID: 1, opcode: .open, payload: try CBORCodableEncoder().encode(request))
        let opening = Task { await daemon.handleIncomingFrame(open.encode()) }
        var last = -1
        while last <= 0 || sent.value.withLock({ $0 }) != last {
            last = sent.value.withLock { $0 }
            try await Task.sleep(for: .milliseconds(300))
        }
        isReading.set()
        await opening.value
        await daemon.closeAll()
        return last
    }

    @Test("Data that nobody reads stays in the sender", .timeLimit(.minutes(1)), arguments: [true, false])
    func unreadData(ackIsRead: Bool) async throws {
        let sent = try await sentBytes(ackIsRead: ackIsRead)
        #expect(sent > 0)
        #expect(sent <= (ackIsRead ? BinaryTunnelFrame.maximumSendWindow : 128 * 1024))
    }
}

#endif
