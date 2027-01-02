// ATP response completion and the ASP requests' bitmaps, against a
// responder that behaves like a classic Mac's ATP: EOM only on a response
// shorter than the request asked for (Inside AppleTalk 9-10; Inside
// Macintosh: Networking, PSendResponse).

import Foundation
import Testing
import TestSupport
import AFPSession
import Shared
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
/// delivers whatever it returns via an event-driven continuation (no polling jitter).
private final class RespondingDatagramIO: AppleTalkBoundSocketIO, @unchecked Sendable {
    let boundAddress = AppleTalkAddress(network: 0xFF00, node: 9, socket: 130)
    typealias Responder = @Sendable (SentRequest, Data) -> [(payload: Data, from: AppleTalkAddress)]
    private let lock = NSLock()
    private var queue: [AppleTalkDatagram] = []
    private var waiter: CheckedContinuation<AppleTalkDatagram?, any Error>?
    private var closed = false
    private var sentLog: [SentRequest] = []
    private let respond: Responder

    init(respond: @escaping Responder) { self.respond = respond }

    var sent: [SentRequest] { lock.withLock { sentLog } }

    func deliver(_ payload: Data, from: AppleTalkAddress) {
        let datagram = AppleTalkDatagram(
            sourceNet: from.network, sourceNode: from.node, sourceSocket: from.socket,
            destinationNet: from.network, destinationNode: 9, destinationSocket: 130, protocolType: 3, payload: payload
        )
        let cont: CheckedContinuation<AppleTalkDatagram?, any Error>? = lock.withLock {
            if let existing = waiter {
                waiter = nil
                return existing
            }
            queue.append(datagram)
            return nil
        }
        cont?.resume(returning: datagram)
    }

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {
        let cont: CheckedContinuation<AppleTalkDatagram?, any Error>? = lock.withLock {
            closed = true
            let existing = waiter
            waiter = nil
            return existing
        }
        cont?.resume(returning: nil)
    }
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
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let immediate: (done: Bool, datagram: AppleTalkDatagram?) = lock.withLock {
                    if !queue.isEmpty { return (true, queue.removeFirst()) }
                    if closed || Task.isCancelled { return (true, nil) }
                    waiter = cont
                    return (false, nil)
                }
                if immediate.done {
                    cont.resume(returning: immediate.datagram)
                }
            }
        } onCancel: {
            let cont: CheckedContinuation<AppleTalkDatagram?, any Error>? = lock.withLock {
                let existing = waiter
                waiter = nil
                return existing
            }
            cont?.resume(throwing: CancellationError())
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

/// The server's request for the data of `write` (ASP WriteContinue, function 7), 1,024 bytes at most.
private func writeContinue(for write: SentRequest) -> Data {
    ATPPacketBuilder.requestPacket(
        transactionID: 0x7777,
        userBytes: ASPPacketBuilder.commandUserBytes(function: .writeContinue, sessionID: 1, sequence: UInt16(write.userBytes & 0xFFFF)),
        payload: Data([0x04, 0x00]),
        exactlyOnce: false,
        bitmap: ATPPacketBuilder.bitmapAll
    )
}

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
        let trelDeadline = ContinuousClock.now + .seconds(2)
        while !io.sent.contains(where: { $0.isRelease && $0.transactionID == open.transactionID && $0.destination == sls })
            && ContinuousClock.now < trelDeadline
        {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(io.sent.contains { $0.isRelease && $0.transactionID == open.transactionID && $0.destination == sls })
        await asp.abandon()
    }

    @Test("CloseSess is ALO for one packet with two zero bytes; GetStatus ALO for eight; Tickle ALO with bitmap 0x00, never waited for")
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
        // System 7.6.1 .XPP (DRVR:40, 0x488..0x4b4) & Inside AppleTalk Ch. 11 p. 11-35:
        // ASP Tickle is ALO (0x40) with bitmap = 0x00 (no response packets requested).
        #expect(tickle.control == 0x40 && tickle.bitmap == 0x00 && tickle.destination == sls)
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
        // maxRetries: 0 deterministically guarantees a timeout can never issue the 2nd request;
        // 10s timeout with <8s bound eliminates CI wall-clock flakiness while proving STS fired early.
        let slow = ATPRetryPolicy(maxRetries: 0, baseTimeout: 10, finalAttemptTimeout: 10, strategy: .constant)
        let started = ContinuousClock.now
        let response = try await atp.sendRequest(destination: sss, userBytes: 0, payload: Data(), retryPolicy: slow)
        #expect(ContinuousClock.now - started < .seconds(8), "resent at STS, not after the 10s timeout")
        #expect(response.payload == Data([1, 2]))
        #expect(io.sent.filter(\.isRequest).map(\.bitmap) == [0xFF, 0xFE])
    }

    @Test("Partial TResp resets the ATP retry timer (.ATP 0xf04 / OTLib$atp FUN_10001cb8)")
    func partialTRespResetsRetryTimer() async throws {
        let io = RespondingDatagramIO { _, _ in [] }
        // The retry timers never run out by themselves: the test counts how many were started and
        // stopped. With real time, a runner that stalls for longer than the timeout fails the test.
        let started = Box(0)
        let stopped = Box(0)
        let dispatcher = AppleTalkPacketDispatcher(io: io, sourceSocket: 130, retryTimerSleep: { _ in
            started.update { $0 += 1 }
            defer { stopped.update { $0 += 1 } }
            try await Task.sleep(for: .seconds(3600))
        })
        await dispatcher.setServer(sls)
        await dispatcher.start()
        defer { Task { await dispatcher.stop() } }
        let atp = ATPClient(dispatcher: dispatcher, sourceSocket: 130)
        let policy = ATPRetryPolicy(maxRetries: 0, baseTimeout: 5.0, finalAttemptTimeout: 5.0, strategy: .constant)

        /// Waits until `count` timers have started and all but the newest have stopped.
        /// The suite's time limit ends the wait if a partial TResp does not reset the timer.
        @Sendable func waitForTimer(_ count: Int) async throws {
            while started.get() != count || stopped.get() != count - 1 {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        async let pending = atp.sendRequest(destination: sss, userBytes: 0, payload: Data(), retryPolicy: policy)
        try await waitForTimer(1)
        let request = io.sent.first { $0.isRequest }
        let tid = try #require(request).transactionID
        for seq in 0..<3 {
            io.deliver(tresp(tid, seq: UInt8(seq), [UInt8(0x10 * (seq + 1))]), from: sss)
            try await waitForTimer(seq + 2)
        }
        io.deliver(tresp(tid, seq: 3, eom: true, [0x40]), from: sss)

        let response = try await pending
        #expect(response.payload == Data([0x10, 0x20, 0x30, 0x40]))
        #expect(io.sent.filter(\.isRequest).count == 1)
        #expect(started.get() == 4, "one timer for the request and one for each partial TResp")
    }

    @Test("Inbound ASP Tickle refreshes idle timer without sending ATP TResp (.XPP 0xaa0..0xae2)")
    func inboundTickleDoesNotSendTResp() async throws {
        let io = RespondingDatagramIO { _, _ in [] }
        let dispatcher = await startedDispatcher(io)
        defer { Task { await dispatcher.stop() } }
        await dispatcher.setSessionID(7)
        await dispatcher.setServerSessionSocket(sss)
        await dispatcher.registerBackgroundHandler(TickleHandler())

        let before = await dispatcher.lastHeardFromServer
        try await Task.sleep(for: .milliseconds(20))

        // Deliver server->workstation ASP Tickle (func 5, sess 7, bitmap 0x00, ALO 0x40).
        let tickleReq = ATPPacketBuilder.requestPacket(
            transactionID: 0x2222,
            userBytes: ASPPacketBuilder.tickleUserBytes(sessionID: 7),
            payload: Data(),
            exactlyOnce: false,
            bitmap: ATPPacketBuilder.bitmapNone
        )
        io.deliver(tickleReq, from: sss)
        let tickleDeadline = ContinuousClock.now + .seconds(2)
        var after = await dispatcher.lastHeardFromServer
        while after <= before && ContinuousClock.now < tickleDeadline {
            try await Task.sleep(for: .milliseconds(10))
            after = await dispatcher.lastHeardFromServer
        }

        #expect(after > before, "inbound Tickle must refresh session idle timer")
        #expect(io.sent.isEmpty, "inbound Tickle MUST NOT emit an ATP TResp")
    }

    @Test("ASPWrite sends raw commandBlock (no 2-byte CBSize prefix) and retries lost initial TReq (.XPP 0x6d2..0x744)")
    func aspWriteNoCBSizeAndRetriesInitialTReq() async throws {
        let writeAttempts = Box(0)
        let capturedPayloads = Box<[Data]>([])
        let receivedWriteData = Box(Data())
        let ioRef = Box<RespondingDatagramIO?>(nil)

        let io = RespondingDatagramIO { request, payload in
            if request.isRequest {
                let fn = request.userBytes >> 24
                if fn == 4 {
                    return [(tresp(request.transactionID, seq: 0, userBytes: 0xFB01_0000), sls)]
                }
                if fn == 6 { // ASPWrite
                    capturedPayloads.update { $0.append(Data(payload)) }
                    let n = writeAttempts.update { $0 += 1; return $0 }
                    if n == 1 {
                        // Drop the first ASPWrite TReq to force an ATP retry!
                        return []
                    }
                    // On retry 2: send WriteContinue (func 7, sess 1, seq 0, bufSize = 1024)
                    let seq = UInt16(request.userBytes & 0xFFFF)
                    let wcUserBytes = ASPPacketBuilder.commandUserBytes(function: .writeContinue, sessionID: 1, sequence: seq)
                    let wcPayload = Data([0x04, 0x00]) // 1024 bytes available
                    let wcReq = ATPPacketBuilder.requestPacket(
                        transactionID: 0x7777,
                        userBytes: wcUserBytes,
                        payload: wcPayload,
                        exactlyOnce: false,
                        bitmap: ATPPacketBuilder.bitmapAll
                    )
                    // Schedule final WriteReply after WriteContinue arrives
                    let writeTID = request.transactionID
                    Task {
                        try? await Task.sleep(for: .milliseconds(40))
                        ioRef.get()?.deliver(tresp(writeTID, seq: 0, eom: true, userBytes: 0, [0x00, 0x00, 0x00, 0x05]), from: sss)
                    }
                    return [(wcReq, sss)]
                }
            } else if (request.control & 0xC0) == 0x80, request.transactionID == 0x7777 {
                // Capture WriteContinueReply data sent by client
                receivedWriteData.update { $0.append(payload) }
            }
            return []
        }
        ioRef.update { $0 = io }

        let dispatcher = await startedDispatcher(io)
        defer { Task { await dispatcher.stop() } }
        let asp = ASPClient(dispatcher: dispatcher, serverSLS: sls, sourceSocket: 130)
        try await asp.openSession(retryPolicy: quickRetries)

        let afpCmd = Data([0x21, 0x00, 0x00, 0x01]) // Raw FPWrite command block
        let dataToWrite = Data("Hello".utf8)
        let writeRetry = ATPRetryPolicy(maxRetries: 2, baseTimeout: 0.5, finalAttemptTimeout: 0.5, strategy: .constant)
        let reply = try await asp.sendWrite(afpCmd, writeData: dataToWrite, retryPolicy: writeRetry)

        #expect(reply.resultCode == 0)
        #expect(reply.payload == Data([0x00, 0x00, 0x00, 0x05]))
        #expect(writeAttempts.get() == 2, "initial dropped ASPWrite TReq must be retried")
        #expect(capturedPayloads.get() == [afpCmd, afpCmd], "ASPWrite must send raw commandBlock with NO 2-byte CBSize prefix")
        #expect(receivedWriteData.get() == dataToWrite)
        let writeReqs = io.sent.filter { $0.isRequest && ($0.userBytes >> 24) == 6 }
        #expect(Set(writeReqs.map(\.transactionID)).count == 1, "retries must preserve the same XO TID")
        await asp.abandon()
    }

    @Test("A write no server answers fails once its retries run out, and frees the session for the next command")
    func unansweredWriteTimesOut() async throws {
        let io = RespondingDatagramIO { request, _ in
            guard request.isRequest else { return [] }
            switch request.userBytes >> 24 {
            case 4: return [(tresp(request.transactionID, seq: 0, userBytes: 0xFB01_0000), sls)]
            case 2: return [(tresp(request.transactionID, seq: 0, eom: true), sss)]  // Command
            default: return []
            }
        }
        let dispatcher = await startedDispatcher(io)
        let asp = ASPClient(dispatcher: dispatcher, serverSLS: sls, sourceSocket: 130)
        try await asp.openSession(retryPolicy: quickRetries)

        await #expect(throws: ATPResponseTimeout.self) {
            try await asp.sendWrite(Data([0x21, 0, 0, 1]), writeData: Data("Hello".utf8), retryPolicy: quickRetries)
        }
        let writes = io.sent.filter { $0.isRequest && $0.userBytes >> 24 == 6 }
        #expect(writes.count == quickRetries.totalAttempts)
        #expect(Set(writes.map(\.transactionID)).count == 1)
        #expect(try await asp.sendCommand(Data([0x10, 0])).resultCode == 0)
        await asp.abandon()
        await dispatcher.stop()
    }

    @Test("A lost WriteReply is asked for again with the same TID after the data went out")
    func lostWriteReplyIsRecovered() async throws {
        let writeAttempts = Box(0)
        let received = Box(Data())
        let io = RespondingDatagramIO { request, payload in
            if request.control & 0xC0 == 0x80, request.transactionID == 0x7777 {
                received.update { $0.append(payload) }
            }
            guard request.isRequest else { return [] }
            switch request.userBytes >> 24 {
            case 4:
                return [(tresp(request.transactionID, seq: 0, userBytes: 0xFB01_0000), sls)]
            case 6 where writeAttempts.update({ $0 += 1; return $0 }) == 1:
                // Ask for the data; the WriteReply that follows it is lost.
                return [(writeContinue(for: request), sss)]
            case 6:
                // The server's XO transaction list repeats the reply.
                return [(tresp(request.transactionID, seq: 0, eom: true, [0, 0, 0, 5]), sss)]
            default:
                return []
            }
        }
        let dispatcher = await startedDispatcher(io)
        let asp = ASPClient(dispatcher: dispatcher, serverSLS: sls, sourceSocket: 130)
        try await asp.openSession(retryPolicy: quickRetries)

        let reply = try await asp.sendWrite(Data([0x21, 0, 0, 1]), writeData: Data("Hello".utf8), retryPolicy: quickRetries)
        #expect(reply.payload == Data([0, 0, 0, 5]))
        #expect(received.get() == Data("Hello".utf8), "the data goes out once")
        let writes = io.sent.filter { $0.isRequest && $0.userBytes >> 24 == 6 }
        #expect(writes.count == 2)
        #expect(Set(writes.map(\.transactionID)).count == 1)
        await asp.abandon()
        await dispatcher.stop()
    }

    @Test("A cancelled write still sends its data, so the server is not left waiting; the next one is not sent")
    func cancelledWriteIsFinished() async throws {
        let received = Box(Data()), asked = Box<SentRequest?>(nil), nextSequence = Box<UInt32?>(nil)
        let io = RespondingDatagramIO { request, payload in
            if request.control & 0xC0 == 0x80, request.transactionID == 0x7777 {
                received.update { $0.append(payload) }
                guard let write = asked.get() else { return [] }
                return [(tresp(write.transactionID, seq: 0, eom: true, [0, 0, 0, 5]), sss)]
            }
            guard request.isRequest else { return [] }
            switch request.userBytes >> 24 {
            case 4: return [(tresp(request.transactionID, seq: 0, userBytes: 0xFB01_0000), sls)]
            case 6: asked.update { $0 = request }
            case 2:
                nextSequence.update { $0 = request.userBytes & 0xFFFF }
                return [(tresp(request.transactionID, seq: 0, eom: true), sss)]
            default: break
            }
            return []
        }
        let dispatcher = await startedDispatcher(io)
        let asp = ASPClient(dispatcher: dispatcher, serverSLS: sls, sourceSocket: 130)
        try await asp.openSession(retryPolicy: quickRetries)

        let isNextRefused = Box(false)
        let writing = Task {
            _ = try await asp.sendWrite(Data([0x21, 0, 0, 1]), writeData: Data("Hello".utf8))
            do {
                _ = try await asp.sendWrite(Data([0x21, 0, 0, 1]), writeData: Data("again".utf8))
            } catch is CancellationError {
                isNextRefused.update { $0 = true }
            }
        }
        while asked.get() == nil { try await Task.sleep(for: .milliseconds(5)) }
        writing.cancel()
        try await Task.sleep(for: .milliseconds(50))
        io.deliver(writeContinue(for: try #require(asked.get())), from: sss)
        try await writing.value
        #expect(received.get() == Data("Hello".utf8))
        #expect(isNextRefused.get())
        // The write that was not sent leaves no gap in the numbers.
        _ = try await asp.sendCommand(Data([0x04, 0]))
        #expect(nextSequence.get() == (try #require(asked.get())).userBytes & 0xFFFF + 1)
        await asp.abandon()
        await dispatcher.stop()
    }

    @Test("A write in progress ends when the connection does")
    func writeEndsWithDispatcher() async throws {
        let io = RespondingDatagramIO { request, _ in
            guard request.isRequest else { return [] }
            switch request.userBytes >> 24 {
            case 4: return [(tresp(request.transactionID, seq: 0, userBytes: 0xFB01_0000), sls)]
            case 6: return [(writeContinue(for: request), sss)]
            default: return []
            }
        }
        let dispatcher = await startedDispatcher(io)
        let asp = ASPClient(dispatcher: dispatcher, serverSLS: sls, sourceSocket: 130)
        try await asp.openSession(retryPolicy: quickRetries)

        let slow = ATPRetryPolicy(maxRetries: 0, baseTimeout: 30, finalAttemptTimeout: 30, strategy: .constant)
        let write = Task { try await asp.sendWrite(Data([0x21, 0, 0, 1]), writeData: Data("Hello".utf8), retryPolicy: slow) }
        while !io.sent.contains(where: { $0.control & 0xC0 == 0x80 && $0.transactionID == 0x7777 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        await dispatcher.stop()
        await #expect(throws: AFPError.self) { try await write.value }
        await asp.abandon()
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
        let abandonDeadline = ContinuousClock.now + .seconds(3)
        while await dispatcher.hasAbandonedTransactions && ContinuousClock.now < abandonDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await dispatcher.hasAbandonedTransactions == false)
        io.deliver(tresp(1, seq: 0, userBytes: 0xFB01_0000), from: sls)
        try await Task.sleep(for: .milliseconds(50))
    }

    @Test("A failed login ends the attempt: disconnect sends CloseSess and the server holds no session")
    func failedLoginThenDisconnect() async throws {
        let lan = VirtualEthernet()
        let alpha = try await NodeServer.start(lan.node(1), name: "Alpha", files: ["A": Data("a".utf8)])
        let cNode = lan.node(3)
        defer { [alpha.node, cNode].forEach { $0.close() } }
        let socket = try await cNode.openSocket()
        let transport = AppleTalkTransport(serverSLS: alpha.address, socket: socket)
        let session = AFPSession(config: AFPSessionConfig(transport: .appleTalk(EtherTalkLink(interface: "node"))), transport: transport)
        try await session.connect()
        let openDeadline = ContinuousClock.now + .seconds(5)
        while await alpha.core.sessions().count < 1, ContinuousClock.now < openDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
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

@Suite("AppleTalk sessions that are slow or fail", .timeLimit(.minutes(1)))
struct SlowAndFailedSessionTests {
    /// Opens a session and answers a Command only when `answer` says so.
    private func openSession(
        timing: ASPSessionTiming = .standard,
        answer: @escaping @Sendable (_ attempt: Int) -> Bool
    ) async throws -> AppleTalkTransport {
        let attempts = Box(0)
        let io = RespondingDatagramIO { request, _ in
            guard request.isRequest else { return [] }
            switch request.userBytes >> 24 {
            case 4: return [(tresp(request.transactionID, seq: 0, userBytes: 0xFB01_0000), sls)]
            case 2:
                let attempt = attempts.update { count in
                    count += 1
                    return count
                }
                return answer(attempt) ? [(tresp(request.transactionID, seq: 0, eom: true, [1, 2, 3]), sss)] : []
            default: return []
            }
        }
        let transport = AppleTalkTransport(
            interface: "x", serverSLS: sls, sourceSocket: 130, timing: timing, ioFactory: { io }
        )
        try await transport.connect()
        try await transport.openSession()
        return transport
    }

    @Test("A command waits for a server that is slow, for longer than the usual retries last")
    func slowServer() async throws {
        // The usual policy gives up after the fourth request, 11 seconds in.
        let transport = try await openSession { $0 == 5 }
        #expect(try await transport.sendAFPCommand(Data([0x08, 0])) == Data([1, 2, 3]))
        await transport.closeNow()
    }

    @Test("A command ends with its session when the server is gone")
    func serverGone() async throws {
        let timing = ASPSessionTiming(tickleInterval: .milliseconds(200), maintenanceTimeout: .milliseconds(600))
        let transport = try await openSession(timing: timing) { _ in false }
        await #expect(throws: AFPError.self) { try await transport.sendAFPCommand(Data([0x08, 0])) }
        await transport.closeNow()
    }

    @Test("A command ends when its task is cancelled or the connection is closed", arguments: [false, true])
    func givenUp(byClosing: Bool) async throws {
        let transport = try await openSession { _ in false }
        let command = Task { try await transport.sendAFPCommand(Data([0x08, 0])) }
        try await Task.sleep(for: .milliseconds(100))
        if byClosing { await transport.closeNow() } else { command.cancel() }
        await #expect(throws: (any Error).self) { try await command.value }
        await transport.closeNow()
    }

    @Test("Unlimited retries go out every few seconds")
    func unlimitedPolicy() {
        let policy = ATPRetryPolicy.unlimited
        #expect((0..<7).map(policy.timeout(forAttempt:)) == [1, 2, 3, 4, 5, 5, 5])
        #expect(policy.totalAttempts == .max)
        #expect(policy.maximumTotalTimeout == .infinity)
    }

    @Test("A session that the server opens after the client has given up and hung up is closed")
    func lateReplyAfterDisconnect() async throws {
        let open = Box<SentRequest?>(nil)
        let io = RespondingDatagramIO { request, _ in
            guard request.isRequest else { return [] }
            switch request.userBytes >> 24 {
            case 4: open.update { $0 = request }; return []
            case 1: return [(tresp(request.transactionID, seq: 0), sss)]
            default: return []
            }
        }
        let transport = AppleTalkTransport(serverSLS: sls, socket: io)
        try await transport.connect()
        await #expect(throws: ATPResponseTimeout.self) { try await transport.openSession() }
        await transport.disconnect()
        io.deliver(tresp(try #require(open.get()).transactionID, seq: 0, userBytes: 0xFB07_0000), from: sls)
        await transport.closeAfterLateReplies()
        #expect(io.sent.contains { $0.isRequest && $0.userBytes == 0x0107_0000 && $0.destination == sss })
    }

    @Test("A connect that fails, and one that only asks for the status, let go of the network interface")
    func interfaceIsClosed() async throws {
        let opened = Box(0), closed = Box(0)
        struct SilentIO: AppleTalkDatagramIO {
            let opened: Box<Int>, closed: Box<Int>
            func open(interface: String, promiscuous: Bool) async throws { opened.update { $0 += 1 } }
            func close() async { closed.update { $0 += 1 } }
            func setLocalAddress(network: UInt16, node: UInt8) async throws {}
            func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
                throw AFPError.notConnected
            }
            func sendDDPBatch(
                destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]
            ) async throws {}
            func readDDP() async throws -> AppleTalkDatagram? {
                try await Task.sleep(for: .milliseconds(10))
                return nil
            }
        }
        let transport = AppleTalkTransport(
            interface: "x", serverSLS: sls, ioFactory: { SilentIO(opened: opened, closed: closed) }
        )
        let client = AFPClient(transport: transport)
        await #expect(throws: (any Error).self) { try await client.connect() }
        #expect(opened.get() == 1 && closed.get() == 1)

        // Nothing is left of the failed attempt, so the next one opens the interface again.
        try await transport.connect()
        await transport.disconnect()
        #expect(opened.get() == 2 && closed.get() == 2)
    }

    @Test("A name the server can't store is refused, and no other file is touched")
    func namesThatMacRomanLacks() async throws {
        let lan = VirtualEthernet()
        let server = try await NodeServer.start(lan.node(1), name: "Alpha", files: [:])
        let client = try await NodeClient.open(on: lan.node(2), to: server.address)
        let session = client.session
        try await session.upload(Data("keep".utf8), to: "??.txt")
        for name in ["\u{6771}\u{4EAC}.txt", "\u{5927}\u{962A}.txt"] {
            await #expect(throws: (any Error).self) { try await session.upload(Data("x".utf8), to: name) }
            await #expect(throws: (any Error).self) { try await session.delete(name) }
        }
        #expect(await server.volume.names() == ["??.txt"])
        #expect(try await session.download("??.txt").dataFork == Data("keep".utf8))
        await client.close()
        await server.stop()
    }

    @Test("A damaged resource fork is an error", arguments: [
        [0, 0, 1, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0x32],
        [0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF],
        [0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x32],
    ] as [[UInt8]])
    func damagedResourceFork(header: [UInt8]) async throws {
        let lan = VirtualEthernet()
        let server = try await NodeServer.start(lan.node(1), name: "Alpha", files: [:])
        let client = try await NodeClient.open(on: lan.node(2), to: server.address)
        try await client.session.upload(Data("x".utf8), resourceFork: Data(header), to: "Bad")
        await #expect(throws: (any Error).self) {
            _ = try await ResourceForkInspector.listRemote(session: client.session, path: "Bad")
        }
        await client.close()
        await server.stop()
    }
}
