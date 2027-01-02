import AppleTalkCore
import Foundation
import TestSupport
import Testing
@testable import PPCToolbox

@Suite("Program Linking with a Mac that stops reading", .timeLimit(.minutes(1)))
struct PPCStallTests {
    /// Takes nothing once `limit` bytes have arrived, like a connection whose buffers are full.
    private actor FullStream: EPPCByteStream {
        private var taken = 0
        private let limit: Int
        private let pause: Duration
        private var waiting: CheckedContinuation<Void, Never>?
        private var isClosed = false

        init(limit: Int, pause: Duration) { (self.limit, self.pause) = (limit, pause) }

        func write(_ data: Data) async throws {
            taken += data.count
            try await Task.sleep(for: pause)
            guard taken > limit, !isClosed else { return }
            await withCheckedContinuation { waiting = $0 }
            throw PPCError.sessionClosed
        }

        func read() async throws -> Data? { EPPCHandshake.macOS9.encode() }

        func close() async {
            isClosed = true
            waiting?.resume()
            waiting = nil
        }
    }

    private let block = PPCMessageBlock(
        blockCreator: "test", blockType: "test", userData: 0, more: false, data: Data(repeating: 7, count: 200_000)
    )

    @Test("A Mac on TCP that takes no more data times out, and one that is only slow does not")
    func tcpStall() async throws {
        let full = try await EPPCClient.connect(stream: FullStream(limit: 50_000, pause: .zero))
        await #expect(throws: PPCError.timedOut) {
            try await full.writeBlock(block, stallTimeout: .milliseconds(500))
        }
        // About 13 pieces: together longer than the limit for one.
        let slow = try await EPPCClient.connect(stream: FullStream(limit: .max, pause: .milliseconds(150)))
        try await slow.writeBlock(block, stallTimeout: .milliseconds(1_500))
        await slow.close()
    }

    @Test("Sending a large event to a Mac that takes no more data times out")
    func adspStall() async throws {
        let lan = VirtualEthernet()
        let (mac, me) = (lan.node(1), lan.node(2))
        let address = try await mac.start()
        _ = try await me.start()
        let listener = try await ADSPListener.listen(on: mac, socket: 210)
        let accepting = Task { try await listener.accept() }
        let connection = try await ADSPConnection.connect(
            to: AppleTalkAddress(network: address.network, node: address.node, socket: 210), using: me
        )
        let accepted = try await accepting.value // and never read from
        let session = PPCSession(connection: connection, sessionRefNum: 1, remotePort: .matchAll)
        let event = AppleEvent(
            eventClass: "test", eventID: "test",
            parameters: [AERecordField(keyword: "----", value: .text(String(repeating: "a", count: 200_000)))]
        )
        await #expect(throws: PPCError.timedOut) {
            try await session.sendAppleEvent(event, replyTimeout: .milliseconds(500))
        }
        await accepted.close(abort: true)
    }

    @Test("Canceling ends a write that a Mac on TCP takes no more data from")
    func tcpCancel() async throws {
        let client = try await EPPCClient.connect(stream: FullStream(limit: 50_000, pause: .zero))
        let writing = Task { try await client.writeBlock(block, stallTimeout: .seconds(600)) }
        try await Task.sleep(for: .milliseconds(200))
        writing.cancel()
        // Without the fix this waits until the suite's time limit.
        await #expect(throws: (any Error).self) { try await writing.value }
    }
}
