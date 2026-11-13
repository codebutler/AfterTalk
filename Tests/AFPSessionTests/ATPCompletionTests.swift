// ATP response completion and the ASP requests' bitmaps, against a
// responder that behaves like a classic Mac's ATP: EOM only on a response
// shorter than the request asked for (Inside AppleTalk 9-10; Inside
// Macintosh: Networking, PSendResponse).

import Foundation
import Testing
import AFPSession
@testable import AFPServer
@testable import AFPProtocol
@testable import AppleTalkCore

/// One request the client sent, decoded.
private struct SentRequest: Sendable {
    let destination: AppleTalkAddress
    let control: UInt8
    let bitmap: UInt8
    let transactionID: UInt16
    let userBytes: UInt32
    var isRequest: Bool { control & 0xC0 == 0x40 }
    var isRelease: Bool { control & 0xC0 == 0xC0 }
}

/// An IO that hands each datagram the client sends to `respond`, and
/// delivers whatever it returns (after `delay`, when given).
private final class RespondingDatagramIO: AppleTalkDatagramIO, @unchecked Sendable {
    typealias Responder = @Sendable (SentRequest, Data) -> [(payload: Data, from: AppleTalkAddress)]
    private let lock = NSLock()
    private var queue: [AppleTalkDatagram] = []
    private var sentLog: [SentRequest] = []
    private let respond: Responder

    init(respond: @escaping Responder) { self.respond = respond }

    var sent: [SentRequest] { lock.withLock { sentLog } }

    func deliver(_ payload: Data, from: AppleTalkAddress) {
        let datagram = AppleTalkDatagram(
            sourceNet: from.network, sourceNode: from.node, sourceSocket: from.socket,
            destinationNet: from.network, destinationNode: 9, destinationSocket: 130, protocolType: 3, payload: payload
        )
        lock.withLock { queue.append(datagram) }
    }

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        guard payload.count >= 8 else { return }
        let request = SentRequest(
            destination: destination, control: payload[0], bitmap: payload[1],
            transactionID: UInt16(payload[2]) << 8 | UInt16(payload[3]),
            userBytes: UInt32(payload[4]) << 24 | UInt32(payload[5]) << 16 | UInt32(payload[6]) << 8 | UInt32(payload[7])
        )
        lock.withLock { sentLog.append(request) }
        for reply in respond(request, payload.dropFirst(8)) { deliver(reply.payload, from: reply.from) }
    }
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
        for payload in payloads { try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload) }
    }
    func readDDP() async throws -> AppleTalkDatagram? {
        while true {
            if let next: AppleTalkDatagram = lock.withLock({ queue.isEmpty ? nil : queue.removeFirst() }) { return next }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

/// A TResp packet.
private func tresp(_ tid: UInt16, seq: UInt8, eom: Bool = false, sts: Bool = false, userBytes: UInt32 = 0, _ data: [UInt8] = []) -> Data {
    let control: UInt8 = 0x80 | (eom ? 0x10 : 0) | (sts ? 0x08 : 0)
    return Data([control, seq, UInt8(tid >> 8), UInt8(tid & 0xFF),
                 UInt8(userBytes >> 24), UInt8((userBytes >> 16) & 0xFF), UInt8((userBytes >> 8) & 0xFF), UInt8(userBytes & 0xFF)] + data)
}

/// Thread-safe counter/flag box for responders.
private final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func update<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

private let sls = AppleTalkAddress(network: 0xFF00, node: 236, socket: 252)
private let sss = AppleTalkAddress(network: 0xFF00, node: 236, socket: 0xFB)
private let quickRetries = ATPRetryPolicy(maxRetries: 2, baseTimeout: 0.3, finalAttemptTimeout: 0.3, strategy: .constant)

private func startedDispatcher(_ io: RespondingDatagramIO) async -> AppleTalkPacketDispatcher {
    let dispatcher = AppleTalkPacketDispatcher(io: io, sourceSocket: 130)
    await dispatcher.setServer(sls)
    await dispatcher.start()
    return dispatcher
}

@Suite("ATP completion and ASP bitmaps against a classic-Mac responder", .timeLimit(.minutes(1)))
struct ATPCompletionTests {

    @Test("OpenSess goes out XO for one packet; System 7.5's reply without EOM opens the session; TRel follows")
    func openSessionAgainstSystem75() async throws {
        let io = RespondingDatagramIO { request, _ in
            guard request.isRequest, request.userBytes >> 24 == 4 else { return [] }
            // Recorded: 80 00 <TID> FB 01 00 00 — TResp, no EOM, SSS 0xFB, session 1, error 0.
            return [(tresp(request.transactionID, seq: 0, userBytes: 0xFB01_0000), sls)]
        }
        let dispatcher = await startedDispatcher(io)
        defer { Task { await dispatcher.stop() } }
        let asp = ASPClient(dispatcher: dispatcher, serverSLS: sls, sourceSocket: 130)
        try await asp.openSession(retryPolicy: quickRetries)
        #expect(await dispatcher.sessionID == 1)
        #expect(await dispatcher.serverSessionSocket == sss)
        let open = try #require(io.sent.first)
        #expect(open.control == 0x60)
        #expect(open.bitmap == 0x01)
        #expect(open.userBytes == 0x0482_0100)
        #expect(io.sent.filter(\.isRequest).count == 1, "answered first time, never retried")
        try await Task.sleep(for: .milliseconds(100))
        #expect(io.sent.contains { $0.isRelease && $0.transactionID == open.transactionID && $0.destination == sls })
        await asp.abandon()
    }

    @Test("CloseSess is ALO for one packet with two zero bytes; GetStatus ALO for eight; Tickle ALO for one, never waited for")
    func aspRequestBitmaps() async throws {
        let io = RespondingDatagramIO { request, _ in
            guard request.isRequest else { return [] }
            switch request.userBytes >> 24 {
            case 4: return [(tresp(request.transactionID, seq: 0, userBytes: 0xFB01_0000), sls)]
            case 1: return [(tresp(request.transactionID, seq: 0), sss)]                      // CloseSessReply, no EOM
            case 3: return [(tresp(request.transactionID, seq: 0, eom: true, Array(repeating: 7, count: 40)), sls)]
            default: return []
            }
        }
        let dispatcher = await startedDispatcher(io)
        defer { Task { await dispatcher.stop() } }
        let asp = ASPClient(dispatcher: dispatcher, serverSLS: sls, sourceSocket: 130)
        #expect(try await asp.getStatus().count == 40)
        try await asp.openSession(retryPolicy: quickRetries)
        try await asp.sendTickle()
        try await asp.closeSession()
        let requests = io.sent.filter(\.isRequest)
        let status = try #require(requests.first { $0.userBytes >> 24 == 3 })
        #expect(status.control == 0x40 && status.bitmap == 0xFF)
        let tickle = try #require(requests.first { $0.userBytes >> 24 == 5 })
        #expect(tickle.control == 0x40 && tickle.bitmap == 0x01 && tickle.destination == sls)
        let close = try #require(requests.first { $0.userBytes >> 24 == 1 })
        #expect(close.control == 0x40 && close.bitmap == 0x01)
        #expect(close.userBytes == 0x0101_0000)
        #expect(close.destination == sss)
        #expect(requests.filter { $0.userBytes >> 24 == 1 }.count == 1, "the CloseSessReply without EOM completed it")
    }

    @Test("A multi-packet response completes when every requested packet arrived, without EOM")
    func allRequestedWithoutEOM() async throws {
        let io = RespondingDatagramIO { request, _ in
            guard request.isRequest else { return [] }
            return (0..<8).map { (tresp(request.transactionID, seq: UInt8($0), userBytes: $0 == 0 ? 0x1234 : 0, [UInt8($0)]), sss) }.reversed()
        }
        let dispatcher = await startedDispatcher(io)
        defer { Task { await dispatcher.stop() } }
        let atp = ATPClient(dispatcher: dispatcher, sourceSocket: 130)
        let response = try await atp.sendRequest(destination: sss, userBytes: 0x0201_0001, payload: Data([1]), retryPolicy: quickRetries)
        #expect(response.payload == Data(0..<8))
        #expect(response.userBytes == 0x1234, "user bytes from packet 0, though it arrived last")
        #expect(io.sent.filter(\.isRequest).count == 1)
    }

    @Test("EOM with fewer packets than requested completes")
    func eomWithFewerPackets() async throws {
        let io = RespondingDatagramIO { request, _ in
            guard request.isRequest else { return [] }
            return [(tresp(request.transactionID, seq: 0, [1, 2]), sss), (tresp(request.transactionID, seq: 1, eom: true, [3]), sss)]
        }
        let dispatcher = await startedDispatcher(io)
        defer { Task { await dispatcher.stop() } }
        let atp = ATPClient(dispatcher: dispatcher, sourceSocket: 130)
        let response = try await atp.sendRequest(destination: sss, userBytes: 0, payload: Data(), retryPolicy: quickRetries)
        #expect(response.payload == Data([1, 2, 3]))
    }

    @Test("A missing middle packet is re-requested alone, with the same TID; duplicates are ignored")
    func missingMiddlePacket() async throws {
        let attempt = Box(0)
        let io = RespondingDatagramIO { request, _ in
            guard request.isRequest else { return [] }
            let n = attempt.update { $0 += 1; return $0 }
            if n == 1 {
                // Packet 1 is lost; packet 0 arrives twice (the second copy differs: it must be ignored).
                return [(tresp(request.transactionID, seq: 0, [0xA0]), sss), (tresp(request.transactionID, seq: 0, [0xEE]), sss),
                        (tresp(request.transactionID, seq: 2, eom: true, [0xA2]), sss)]
            }
            // The retry asks for packet 1 only; send everything it asks for.
            return (0..<8).filter { request.bitmap & (1 << $0) != 0 }.map { (tresp(request.transactionID, seq: UInt8($0), [0xA0 + UInt8($0)]), sss) }
        }
        let dispatcher = await startedDispatcher(io)
        defer { Task { await dispatcher.stop() } }
        let atp = ATPClient(dispatcher: dispatcher, sourceSocket: 130)
        let response = try await atp.sendRequest(destination: sss, userBytes: 0, payload: Data(), retryPolicy: quickRetries)
        #expect(response.payload == Data([0xA0, 0xA1, 0xA2]))
        let requests = io.sent.filter(\.isRequest)
        #expect(requests.map(\.bitmap) == [0xFF, 0x02])
        #expect(Set(requests.map(\.transactionID)).count == 1)
    }

    @Test("STS: the request goes out again at once with what is still missing")
    func sendTransmissionStatus() async throws {
        let attempt = Box(0)
        let io = RespondingDatagramIO { request, _ in
            guard request.isRequest else { return [] }
            if attempt.update({ $0 += 1; return $0 }) == 1 {
                return [(tresp(request.transactionID, seq: 0, sts: true, [1]), sss)]
            }
            return [(tresp(request.transactionID, seq: 1, eom: true, [2]), sss)]
        }
        let dispatcher = await startedDispatcher(io)
        defer { Task { await dispatcher.stop() } }
        let atp = ATPClient(dispatcher: dispatcher, sourceSocket: 130)
        let slow = ATPRetryPolicy(maxRetries: 0, baseTimeout: 5, finalAttemptTimeout: 5, strategy: .constant)
        let started = ContinuousClock.now
        let response = try await atp.sendRequest(destination: sss, userBytes: 0, payload: Data(), retryPolicy: slow)
        #expect(ContinuousClock.now - started < .seconds(2), "resent at STS, not after the timeout")
        #expect(response.payload == Data([1, 2]))
        #expect(io.sent.filter(\.isRequest).map(\.bitmap) == [0xFF, 0xFE])
    }

    @Test("Responses to transactions never sent, and from another node, are ignored")
    func unsolicitedResponsesIgnored() async throws {
        let io = RespondingDatagramIO { _, _ in [] }
        let dispatcher = await startedDispatcher(io)
        defer { Task { await dispatcher.stop() } }
        io.deliver(tresp(0x4242, seq: 0, eom: true, [1]), from: sls)
        try await Task.sleep(for: .milliseconds(300))
        await dispatcher.beginTransaction(0x4242, bitmap: 0x01)
        let other = AppleTalkAddress(network: 0xFF00, node: 99, socket: 252)
        io.deliver(tresp(0x4242, seq: 0, [9]), from: other)
        #expect(await dispatcher.waitForResponse(transactionID: 0x4242, timeoutSeconds: 0.2) == nil)
        #expect(await dispatcher.assemblerCount == 0)
    }

    @Test("A late OpenSessReply to an abandoned OpenSess: TRel, then CloseSess for that session from the same socket")
    func lateOpenSessReplyIsClosed() async throws {
        let late = Box<SentRequest?>(nil)
        let io = RespondingDatagramIO { request, _ in
            guard request.isRequest else { return [] }
            switch request.userBytes >> 24 {
            case 4: late.update { $0 = request }; return []           // silent until the client gives up
            case 1: return [(tresp(request.transactionID, seq: 0), sss)]
            default: return []
            }
        }
        let dispatcher = await startedDispatcher(io)
        defer { Task { await dispatcher.stop() } }
        let asp = ASPClient(dispatcher: dispatcher, serverSLS: sls, sourceSocket: 130)
        await #expect(throws: ATPResponseTimeout.self) { try await asp.openSession(retryPolicy: quickRetries) }
        let open = try #require(late.get())
        // The reply the server sent anyway, now: session 7 at SSS 0xFB.
        io.deliver(tresp(open.transactionID, seq: 0, userBytes: 0xFB07_0000), from: sls)
        await asp.settleAbandonedOpenSession()
        let sent = io.sent
        #expect(sent.contains { $0.isRelease && $0.transactionID == open.transactionID })
        let close = try #require(sent.first { $0.isRequest && $0.userBytes >> 24 == 1 })
        #expect(close.userBytes == 0x0107_0000)
        #expect(close.destination == sss)
        #expect(close.control == 0x40 && close.bitmap == 0x01)
        #expect(await dispatcher.hasAbandonedTransactions == false)
    }

    @Test("An abandoned OpenSess that is never answered settles when its window ends; nothing is closed")
    func abandonedOpenSessExpires() async throws {
        let io = RespondingDatagramIO { _, _ in [] }
        let dispatcher = await startedDispatcher(io)
        defer { Task { await dispatcher.stop() } }
        await dispatcher.beginTransaction(1, bitmap: 0x01)
        await dispatcher.abandonTransaction(1, window: .milliseconds(500)) { _ in Issue.record("no late response was sent") }
        #expect(await dispatcher.hasAbandonedTransactions)
        try await Task.sleep(for: .milliseconds(1000))
        #expect(await dispatcher.hasAbandonedTransactions == false)
        io.deliver(tresp(1, seq: 0, userBytes: 0xFB01_0000), from: sls)
        try await Task.sleep(for: .milliseconds(50))
    }

    @Test("A failed login ends the attempt: disconnect sends CloseSess and the server holds no session")
    func failedLoginThenDisconnect() async throws {
        let lan = ClosureSwitch()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("a".utf8)])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        let socket = try await cNode.openSocket()
        let transport = AppleTalkTransport(serverSLS: alpha.address, socket: socket)
        let session = AFPSession(config: AFPSessionConfig(transport: .etherTalk(interface: "node")), transport: transport)
        try await session.connect()
        #expect(await alpha.core.sessions().count == 1)
        await #expect(throws: (any Error).self) { try await session.login(username: "Nobody", password: "wrong") }
        #expect(await alpha.core.sessions().count == 1, "a failed login leaves the session open")
        await session.disconnect()  // what a client does when the failure ends the attempt
        let deadline = ContinuousClock.now + .seconds(5)
        while await alpha.core.sessions().count > 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await alpha.core.sessions().isEmpty)
        await transport.close()
        socket.closeNow()
        await alpha.stop()
    }

    @Test("The server's WriteContinue response follows the same rule: all asked-for packets, or EOM")
    func serverWriteContinueCompletion() {
        var full = ASPServerSessionImpl.WriteContinueResponse(wanted: 0x03)
        _ = full.receive(sequence: 0, data: Data([1]), isEOM: false)
        #expect(!full.isComplete && full.missing == 0x02)
        _ = full.receive(sequence: 1, data: Data([2]), isEOM: false)
        #expect(full.isComplete && full.data == Data([1, 2]))

        var short = ASPServerSessionImpl.WriteContinueResponse(wanted: 0xFF)
        _ = short.receive(sequence: 1, data: Data([2]), isEOM: true)
        #expect(!short.isComplete && short.missing == 0x01)
        _ = short.receive(sequence: 0, data: Data([1]), isEOM: false)
        #expect(short.isComplete && short.data == Data([1, 2]))
    }
}
