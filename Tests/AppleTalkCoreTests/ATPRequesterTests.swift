import Dispatch
import Foundation
import Testing

@testable import AppleTalkCore

/// Answers each request as the test says, and remembers what was sent.
private actor ScriptedIO: AppleTalkDatagramIO {
    private(set) var sent: [Data] = []
    private var incoming: [AppleTalkDatagram] = []
    /// `true`: `readDDP()` waits until something arrives, like the socket of an `AppleTalkNode`.
    private let parks: Bool
    private let answer: @Sendable (_ sendCount: Int) -> [AppleTalkDatagram]

    init(parks: Bool = false, answer: @escaping @Sendable (Int) -> [AppleTalkDatagram]) {
        self.parks = parks
        self.answer = answer
    }

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        sent.append(payload)
        incoming += answer(sent.count)
    }
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
    func readDDP() async throws -> AppleTalkDatagram? {
        while parks && incoming.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        return incoming.isEmpty ? nil : incoming.removeFirst()
    }
}

/// Its one read ignores cancellation, like a call to the macOS helper.
private actor StubbornIO: AppleTalkDatagramIO {
    private(set) var sendCount = 0
    private var answer: AppleTalkDatagram?
    private let delay: DispatchTimeInterval

    init(answer: AppleTalkDatagram, after delay: DispatchTimeInterval) {
        self.answer = answer
        self.delay = delay
    }

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        sendCount += 1
    }
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
    func readDDP() async throws -> AppleTalkDatagram? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { continuation.resume() }
        }
        defer { answer = nil }
        return answer
    }
}

@Suite("ATP requester", .timeLimit(.minutes(1)))
struct ATPRequesterTests {
    private static let server = AppleTalkAddress(network: 10, node: 5, socket: 200)

    private static func request(exactlyOnce: Bool = false) -> Data {
        ATPPacketBuilder.requestPacket(
            transactionID: 77, userBytes: 1, payload: Data(), exactlyOnce: exactlyOnce, bitmap: 1
        )
    }

    private static func response(
        _ userBytes: UInt32, id: UInt16 = 77, sequence: UInt8 = 0,
        network: UInt16 = 10, node: UInt8 = 5, socket: UInt8 = 200, to destination: UInt8 = 130
    ) -> AppleTalkDatagram {
        AppleTalkDatagram(
            sourceNet: network, sourceNode: node, sourceSocket: socket,
            destinationNet: 10, destinationNode: 9, destinationSocket: destination,
            protocolType: DDPConstants.protocolATP,
            payload: ATPPacketBuilder.responsePacket(
                transactionID: id, sequenceNumber: sequence, userBytes: userBytes, payload: Data()
            )
        )
    }

    @Test("only the answer of the server that was asked, to this request, counts")
    func othersAreIgnored() async throws {
        let io = ScriptedIO { _ in
            [
                Self.response(2, node: 6), Self.response(2, socket: 201), Self.response(2, network: 11),
                Self.response(2, id: 78), Self.response(2, sequence: 1), Self.response(2, to: 131),
                Self.response(1), Self.response(2),
            ]
        }
        let answer = try await io.atpRequest(Self.request(), to: Self.server, from: 130, timeout: .seconds(30))
        #expect(answer.userBytes == 1)
        #expect(await io.sent == [Self.request()])
    }

    @Test("the request is repeated unchanged until the answer arrives, then released if exactly-once", arguments: [false, true])
    func retries(parks: Bool) async throws {
        let io = ScriptedIO(parks: parks) { $0 == 3 ? [Self.response(1)] : [] }
        let request = Self.request(exactlyOnce: true)
        _ = try await io.atpRequest(
            request, to: Self.server, from: 130, retryInterval: .milliseconds(10), timeout: .seconds(30)
        )
        // On a busy machine one more retry can go out before the answer is read.
        let sent = await io.sent
        #expect(sent.count >= 4 && sent.dropLast().allSatisfy { $0 == request })
        #expect(sent.last == ATPPacketBuilder.releasePacket(transactionID: 77))
    }

    @Test("a read that can't be broken off neither holds up the retry nor loses the answer")
    func stubbornRead() async throws {
        // The answer to the first request arrives after the retry interval.
        let io = StubbornIO(answer: Self.response(1), after: .milliseconds(200))
        let answer = try await io.atpRequest(
            Self.request(), to: Self.server, from: 130, retryInterval: .milliseconds(20), timeout: .seconds(30)
        )
        #expect(answer.userBytes == 1)
        #expect(await io.sendCount > 1)

        // No more requests go out after the deadline, however long the read lasts.
        let silent = StubbornIO(answer: Self.response(1, id: 78), after: .milliseconds(300))
        await #expect(throws: ATPRequesterError.timeout) {
            try await silent.atpRequest(
                Self.request(), to: Self.server, from: 130, retryInterval: .milliseconds(20), timeout: .milliseconds(50)
            )
        }
        #expect(await silent.sendCount <= 3)

        // A datagram is delivered also when the deadline has passed before the read returns.
        let late = StubbornIO(answer: Self.response(1), after: .milliseconds(100))
        #expect(try await late.nextDatagram(before: .now + .milliseconds(10)) != nil)
    }

    @Test("no answer is a timeout, also on a transport that waits as long as it takes", arguments: [false, true])
    func timeout(parks: Bool) async throws {
        let io = ScriptedIO(parks: parks) { _ in [] }
        await #expect(throws: ATPRequesterError.timeout) {
            try await io.atpRequest(Self.request(), to: Self.server, from: 130, timeout: .milliseconds(30))
        }
        await #expect(throws: ATPRequesterError.notARequest) {
            try await io.atpRequest(Data([0x80]), to: Self.server, from: 130, timeout: .milliseconds(30))
        }
    }
}
