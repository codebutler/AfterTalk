// PAPConnection.swift
// PAPProtocol
//
// One open PAP connection (*Inside AppleTalk, Second Edition*, Chapter 10), for the client and the server.

public import Foundation
public import AppleTalkCore
import Logging

private let papLogger = Logger(label: "com.codebutler.aftertalk.pap.client")

// MARK: - Shared Bidirectional PAP Connection

/// Symmetric pull-based PAP connection actor used by both `PAPClient` and `PAPServer`.
/// Handles:
/// - Pull-based `SendData` (XO) / `Data` (512B chunks, EOM, EOF, TRel)
/// - Independent `SeqNo` 1..65535 wrap (and legacy 0 unsequenced acceptance)
/// - `Tickle` (ALO, 60s) & 120s dead-peer connection timer
/// - `CloseConn` / `CloseConnReply` teardown and transaction cancellation
public actor PAPConnection {
    public let connID: UInt8
    public let localSocket: UInt8
    public let peerAddress: AppleTalkAddress
    public let localFlowQuantum: UInt8
    public let peerFlowQuantum: UInt8
    public let timing: PAPTiming

    private let io: any AppleTalkDatagramIO
    private let ownsSocket: Bool

    private var isClosed = false
    private var lastHeardAt: ContinuousClock.Instant = .now
    private var lastTickleSentAt: ContinuousClock.Instant = .now
    private var nextTID: UInt16 = UInt16.random(in: 1...UInt16.max)

    // Outbound SendData (when we read from peer)
    private var outboundSeq: UInt16 = 1

    private struct ActiveRead {
        let tid: UInt16
        let maxPackets: Int
        var received: [UInt8: Data] = [:]
        var eomSeq: UInt8?
        var eof: Bool = false
        var responder: AppleTalkAddress?
        var retryTask: Task<Void, Never>?
        let continuation: CheckedContinuation<PAPReadResult, any Error>
    }
    private var activeRead: ActiveRead?

    // Inbound SendData (send credit granted by peer when we write to peer)
    private var expectedInboundSeq: UInt16 = 1

    private struct SendCredit {
        let requester: AppleTalkAddress
        let tid: UInt16
        let sequenceNumber: UInt16
        let bitmap: UInt8
        let isXO: Bool
        let linkSource: [UInt8]?
    }
    private var pendingCredit: SendCredit?
    private var creditWaiter: CheckedContinuation<SendCredit, any Error>?

    private struct CachedXOResponse {
        let requester: AppleTalkAddress
        let tid: UInt16
        let packets: [Data]
    }
    private var lastXOResponse: CachedXOResponse?

    // Pending CloseConnReply waiter
    private var closeReplyTID: UInt16?
    private var closeReplyWaiter: CheckedContinuation<Void, Never>?
    private var closeReplyReceived = false

    private var readerTask: Task<Void, Never>?
    private var maintenanceTask: Task<Void, Never>?

    public init(
        io: any AppleTalkDatagramIO,
        ownsSocket: Bool,
        connID: UInt8,
        localSocket: UInt8,
        peerAddress: AppleTalkAddress,
        localFlowQuantum: UInt8,
        peerFlowQuantum: UInt8,
        timing: PAPTiming = .standard
    ) {
        self.io = io
        self.ownsSocket = ownsSocket
        self.connID = connID
        self.localSocket = localSocket
        self.peerAddress = peerAddress
        self.localFlowQuantum = PAPFlowQuantum.clamp(localFlowQuantum)
        self.peerFlowQuantum = PAPFlowQuantum.clamp(peerFlowQuantum)
        self.timing = timing
    }

    /// Maximum single `write(_:eof:)` payload allowed by the peer's advertised flow quantum.
    public var maxWriteChunkSize: Int {
        Int(peerFlowQuantum) * PAPConstants.maxPacketDataSize
    }

    public func start() {
        guard !isClosed, readerTask == nil else { return }
        lastHeardAt = .now
        lastTickleSentAt = .now
        readerTask = Task { [weak self] in
            guard let self else { return }
            await self.runReaderLoop()
        }
        maintenanceTask = Task { [weak self] in
            guard let self else { return }
            await self.runMaintenanceLoop()
        }
    }

    /// Pull up to `localFlowQuantum * 512` bytes from the peer by issuing a `SendData` XO request.
    public func read() async throws -> PAPReadResult {
        guard !isClosed else { throw PAPError.connectionClosed }
        guard activeRead == nil else { throw PAPError.readAlreadyInProgress }

        let tid = allocateTID()
        let seq = outboundSeq
        let maxPackets = Int(localFlowQuantum)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if isClosed {
                    continuation.resume(throwing: PAPError.connectionClosed)
                    return
                }
                let retryTask = Task { [weak self] in
                    guard let self else { return }
                    await self.runSendDataRetryLoop(tid: tid, seq: seq)
                }
                activeRead = ActiveRead(
                    tid: tid,
                    maxPackets: maxPackets,
                    retryTask: retryTask,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { await self.cancelActiveRead(tid: tid) }
        }
    }

    /// Write up to `peerFlowQuantum * 512` bytes in response to a peer `SendData` request.
    /// Zero-length writes with `eof: true` are valid and signal EOF to the peer.
    public func write(_ data: Data, eof: Bool = false) async throws {
        guard !isClosed else { throw PAPError.connectionClosed }
        let limit = maxWriteChunkSize
        guard data.count <= limit else {
            throw PAPError.writeExceedsFlowQuantum(size: data.count, maxAllowed: limit)
        }
        guard creditWaiter == nil else {
            throw PAPError.writeAlreadyInProgress
        }

        let credit = try await acquireSendCredit()
        guard !isClosed else { throw PAPError.connectionClosed }
        try await sendUsingCredit(data, eof: eof, credit: credit)
    }

    /// Write an arbitrarily sized buffer by chunking according to each incoming `SendData`
    /// transaction's actual ATP response bitmap (capped by `peerFlowQuantum * 512`) and setting
    /// `eof` only on the final chunk (or sending a 0-byte EOF packet when `data` is empty and
    /// `eof == true`).
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 9 (ATP `bitmap`) & Ch. 10 (PAP `SendData`, pp. 10-14–10-18),
    /// `OpenConn`'s `FlowQuantum` is only an upper bound on packet count; individual `PAPRead` calls
    /// (such as Classic Mac OS `LaserWriter 8.5.1` / `PrintingLib` DSC query reads) frequently post
    /// a smaller receive buffer (e.g., `bitmap = 0x01` for 1 × 512-byte packet even when `FlowQuantum = 8`)
    /// and issue follow-up `SendData` requests until `EOF = 1` is received. Slicing against the
    /// live `credit.bitmap` capacity ensures every `SendData` transaction sets `EOM = 1` cleanly and
    /// never truncates multi-packet DSC replies or print streams.
    public func writeAll(
        _ data: Data,
        eof: Bool = true,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws {
        let total = data.count
        if data.isEmpty {
            try await write(Data(), eof: eof)
            progress?(0, 0)
            return
        }

        var offset = data.startIndex
        var sent = 0
        while offset < data.endIndex {
            guard !isClosed else { throw PAPError.connectionClosed }
            guard creditWaiter == nil else {
                throw PAPError.writeAlreadyInProgress
            }
            let credit = try await acquireSendCredit()
            guard !isClosed else { throw PAPError.connectionClosed }

            let creditPackets = max(1, min(Int(peerFlowQuantum), Self.acceptedPacketCount(for: credit.bitmap)))
            let chunkSize = creditPackets * PAPConstants.maxPacketDataSize
            let next = data.index(offset, offsetBy: chunkSize, limitedBy: data.endIndex) ?? data.endIndex
            let isLast = (next == data.endIndex)
            let slice = Data(data[offset..<next])
            try await sendUsingCredit(slice, eof: isLast ? eof : false, credit: credit, maxPackets: creditPackets)
            sent += slice.count
            progress?(sent, total)
            offset = next
        }
    }

    /// Waits until the peer has confirmed the last data that it was sent.
    ///
    /// ``writeAll(_:eof:progress:)`` returns when the packets are on their way. The peer confirms them with an ATP
    /// release, and asks again when some got lost, after 15 seconds (*Inside AppleTalk, 2nd Ed.*, Ch. 9 on exactly-once
    /// transactions and Ch. 10 p. 10-11). The release itself can get lost too, and is not sent again, so the wait ends after the
    /// connection timeout. A peer that has gone silent ends the connection at that time.
    public func waitForReceipt() async throws {
        let end = ContinuousClock.now + timing.connectionTimeout
        while lastXOResponse != nil, !isClosed, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func sendUsingCredit(
        _ data: Data,
        eof: Bool,
        credit: SendCredit,
        maxPackets: Int? = nil
    ) async throws {
        let packetLimit = maxPackets ?? Int(peerFlowQuantum)
        let allPackets = PAPWire.buildDataPackets(
            transactionID: credit.tid,
            connID: connID,
            payload: data,
            eof: eof,
            maxPackets: packetLimit,
            bitmap: 0xFF
        )
        let requestedPackets = filterPackets(allPackets, bitmap: credit.bitmap)

        if credit.isXO {
            lastXOResponse = CachedXOResponse(requester: credit.requester, tid: credit.tid, packets: allPackets)
        }
        if credit.sequenceNumber != 0 {
            expectedInboundSeq = PAPSequenceNumber.next(after: credit.sequenceNumber)
        }

        try await sendReplies(requestedPackets, to: credit.requester, replyingTo: credit.linkSource)
    }

    /// Number of contiguous response buffers offered by an ATP `SendData` request bitmap
    /// starting at sequence 0 (e.g. `0x01` -> 1, `0x03` -> 2, `0x0F` -> 4, `0xFF` -> 8).
    internal static func acceptedPacketCount(for bitmap: UInt8) -> Int {
        var count = 0
        for bit in 0..<Int(PAPConstants.maxFlowQuantum) {
            if (bitmap & UInt8(1 << bit)) != 0 {
                count += 1
            } else {
                break
            }
        }
        return max(1, count)
    }

    private var isClosing = false

    /// Close the connection cleanly, sending `CloseConn` to the peer and cancelling all pending
    /// transactions (`SendData`, `Tickle`).
    public func close() async {
        guard !isClosed, !isClosing else { return }
        isClosing = true
        let tid = allocateTID()
        closeReplyTID = tid

        let pkt = PAPWire.buildCloseConn(transactionID: tid, connID: connID)
        try? await io.sendDDP(
            destination: peerAddress,
            sourceSocket: localSocket,
            protocolType: PAPConstants.ddpProtocolType,
            payload: pkt
        )

        // Wait briefly for CloseConnReply (retrying once halfway through closeTimeout)
        let closeTimeout = timing.closeTimeout
        closeReplyReceived = false
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.waitForCloseReply()
            }
            group.addTask {
                let half = closeTimeout / 2
                try? await Task.sleep(for: half)
                if !(await self.isConnectionClosed) {
                    try? await self.sendRawPacket(pkt, to: self.peerAddress)
                }
                try? await Task.sleep(for: half)
                await self.finishCloseWaiter()
            }
            _ = await group.next()
            group.cancelAll()
            // Ensure any still-parked `waitForCloseReply()` continuation is resumed promptly
            // before exiting the task group (prevents continuation leak / hang on cancellation).
            self.finishCloseWaiter()
        }

        await teardown(error: PAPError.connectionClosed)
    }

    /// Wait until the peer closes the connection or `timeout` elapses, then tear down.
    public func waitForPeerClose(timeout: Duration) async {
        guard !isClosed else { return }
        let deadline = ContinuousClock.now + timeout
        while !isClosed && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        if !isClosed {
            await close()
        }
    }

    public var isConnectionClosed: Bool { isClosed }

    // MARK: - Internal Machinery

    private func allocateTID() -> UInt16 {
        nextTID = nextTID == UInt16.max ? 1 : nextTID &+ 1
        return nextTID
    }

    private func sendRawPacket(_ packet: Data, to destination: AppleTalkAddress) async throws {
        try await io.sendDDP(
            destination: destination,
            sourceSocket: localSocket,
            protocolType: PAPConstants.ddpProtocolType,
            payload: packet
        )
    }

    private func sendReplies(_ packets: [Data], to destination: AppleTalkAddress, replyingTo mac: [UInt8]?) async throws {
        try await io.sendReply(
            packets, to: destination, from: localSocket, protocolType: DDPConstants.protocolATP, replyingTo: mac
        )
    }

    private func acquireSendCredit() async throws -> SendCredit {
        if let existing = pendingCredit {
            pendingCredit = nil
            return existing
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if isClosed {
                    continuation.resume(throwing: PAPError.connectionClosed)
                    return
                }
                if let existing = pendingCredit {
                    pendingCredit = nil
                    continuation.resume(returning: existing)
                    return
                }
                creditWaiter = continuation
            }
        } onCancel: {
            Task { await self.cancelCreditWaiter() }
        }
    }

    private func cancelCreditWaiter() {
        if let waiter = creditWaiter {
            creditWaiter = nil
            waiter.resume(throwing: CancellationError())
        }
    }

    private func cancelActiveRead(tid: UInt16) {
        guard let current = activeRead, current.tid == tid else { return }
        activeRead = nil
        current.retryTask?.cancel()
        current.continuation.resume(throwing: CancellationError())
    }

    private func waitForCloseReply() async {
        guard !isClosed && !closeReplyReceived else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if isClosed || closeReplyReceived {
                    continuation.resume()
                } else {
                    if let previous = closeReplyWaiter {
                        closeReplyWaiter = nil
                        previous.resume()
                    }
                    closeReplyWaiter = continuation
                }
            }
        } onCancel: {
            Task { await self.finishCloseWaiter() }
        }
    }

    private func finishCloseWaiter() {
        closeReplyReceived = true
        if let waiter = closeReplyWaiter {
            closeReplyWaiter = nil
            waiter.resume()
        }
    }

    private func runSendDataRetryLoop(tid: UInt16, seq: UInt16) async {
        while !Task.isCancelled && !isClosed {
            guard let bitmap = currentMissingBitmap(for: tid) else { return }
            let pkt = PAPWire.buildSendData(
                transactionID: tid,
                connID: connID,
                sequenceNumber: seq,
                flowQuantum: localFlowQuantum,
                bitmapOverride: bitmap
            )
            do {
                papLogger.debug("PAP connID=\(connID) TX SendData to \(peerAddress) from sock=\(localSocket) tid=\(tid) seq=\(seq) bmp=0x\(String(bitmap, radix: 16))")
                try await sendRawPacket(pkt, to: peerAddress)
            } catch {
                if !isClosed {
                    papLogger.debug("PAP SendData send failed: \(error)")
                }
            }
            do {
                try await Task.sleep(for: timing.sendDataRetryInterval)
            } catch {
                return
            }
        }
    }

    private func currentMissingBitmap(for tid: UInt16) -> UInt8? {
        guard let current = activeRead, current.tid == tid else { return nil }
        let upper = current.eomSeq.map { Int($0) + 1 } ?? current.maxPackets
        var bitmap: UInt8 = 0
        for idx in 0..<min(upper, Int(PAPConstants.maxFlowQuantum)) {
            if current.received[UInt8(idx)] == nil {
                bitmap |= UInt8(1 << idx)
            }
        }
        return bitmap == 0 ? nil : bitmap
    }

    private func runReaderLoop() async {
        while !Task.isCancelled && !isClosed {
            do {
                if let datagram = try await io.readDDP() {
                    await handleIncoming(datagram)
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            } catch is CancellationError {
                break
            } catch AppleTalkIOError.deviceClosed {
                await teardown(error: PAPError.connectionClosed)
                break
            } catch {
                if !isClosed {
                    papLogger.debug("PAP reader error: \(error)")
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
    }

    private func runMaintenanceLoop() async {
        let slice = min(
            timing.tickleInterval,
            min(timing.connectionTimeout / 4, Duration.seconds(5))
        )
        let sleepStep = max(slice, Duration.milliseconds(25))

        while !Task.isCancelled && !isClosed {
            do {
                try await Task.sleep(for: sleepStep)
            } catch {
                return
            }
            guard !isClosed else { return }

            let now = ContinuousClock.now
            if now - lastHeardAt >= timing.connectionTimeout {
                papLogger.debug("PAP connection \(connID) timed out after \(timing.connectionTimeout)")
                await teardown(error: PAPError.connectionTimedOut)
                return
            }

            if now - lastTickleSentAt >= timing.tickleInterval {
                lastTickleSentAt = now
                let tickle = PAPWire.buildTickle(transactionID: allocateTID(), connID: connID)
                try? await sendRawPacket(tickle, to: peerAddress)
            }
        }
    }

    private func handleIncoming(_ datagram: AppleTalkDatagram) async {
        guard !isClosed else { return }
        guard datagram.protocolType == PAPConstants.ddpProtocolType else { return }
        // Inside AppleTalk, 2nd Ed., Ch. 9 p. 9-28 & Ch. 10 pp. 10-7–10-11: filter to our
        // local PAP socket and peer (network, node) so promiscuous raw transports never feed
        // echoed self-packets or unrelated stations' frames sharing the 8-bit ConnID into
        // this connection. (Network 0 acts as wildcard for unnumbered LocalTalk/short-header.)
        if datagram.destinationSocket != 0, datagram.destinationSocket != localSocket {
            return
        }
        guard let header = ATPHeader(data: datagram.payload) else { return }

        let sender = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )
        let matchesPeerNode = (sender.node == peerAddress.node || sender.node == 0 || peerAddress.node == 0)
            && (sender.network == peerAddress.network || sender.network == 0 || peerAddress.network == 0)
        guard matchesPeerNode else { return }
        // Reject echoed copies of our own outbound packets on promiscuous links (same socket
        // as our local socket when our peer is on another socket, or when peerAddress != sender
        // for same-node loopback).
        if sender.socket == localSocket && peerAddress.socket != localSocket {
            return
        }

        // ATP Release (TRel) has no PAP ConnID in user bytes; match by peer + TID
        if header.isRelease {
            lastHeardAt = .now
            if let cached = lastXOResponse, cached.tid == header.transactionID {
                lastXOResponse = nil
            }
            return
        }

        // All PAP connection packets (functions 3..7) must match our ConnID
        guard header.connID == connID else { return }
        guard let function = header.papFunction else { return }

        // Reset connection timer on ANY valid packet for this connection
        lastHeardAt = .now

        switch function {
        case .tickle:
            // ALO, no reply expected; timer was already reset above
            break

        case .sendData:
            guard let req = PAPWire.parseSendData(header) else { return }
            papLogger.debug("PAP connID=\(connID) RX SendData from \(sender) tid=\(header.transactionID) seq=\(req.sequenceNumber) bmp=0x\(String(req.bitmap, radix: 16))")
            await handleSendData(req, header: header, sender: sender, linkSource: datagram.linkSource)

        case .data:
            guard let pkt = PAPWire.parseData(header) else { return }
            await handleData(pkt, tid: header.transactionID, sender: sender)

        case .closeConn:
            guard header.isRequest else { return }
            papLogger.debug("PAP connID=\(connID) RX CloseConn from \(sender) tid=\(header.transactionID)")
            let reply = PAPWire.buildCloseConnReply(transactionID: header.transactionID, connID: connID)
            try? await sendReplies([reply], to: sender, replyingTo: datagram.linkSource)
            await teardown(error: PAPError.connectionClosed)

        case .closeConnReply:
            guard header.isResponse else { return }
            if closeReplyTID == nil || closeReplyTID == header.transactionID {
                finishCloseWaiter()
            }

        case .openConn, .openConnReply, .sendStatus, .status:
            break
        }
    }

    private func handleSendData(
        _ req: PAPSendDataRequest,
        header: ATPHeader,
        sender: AppleTalkAddress,
        linkSource: [UInt8]?
    ) async {
        // 1. Check XO retransmission cache for the most recently answered SendData
        if let cached = lastXOResponse,
           cached.tid == header.transactionID,
           cached.requester == sender {
            let subset = filterPackets(cached.packets, bitmap: req.bitmap)
            try? await sendReplies(subset, to: sender, replyingTo: linkSource)
            return
        }

        // 2. Duplicate retransmission while previous credit is still queued awaiting write()
        if let pending = pendingCredit,
           pending.tid == header.transactionID,
           pending.requester == sender {
            return
        }

        // 3. Validate PAP sequence number (0 = unsequenced legacy, always accepted)
        guard PAPSequenceNumber.isAccepted(incoming: req.sequenceNumber, expected: expectedInboundSeq) else {
            papLogger.debug("PAP ignoring out-of-sequence SendData seq=\(req.sequenceNumber) expected=\(expectedInboundSeq)")
            return
        }

        let credit = SendCredit(
            requester: sender,
            tid: header.transactionID,
            sequenceNumber: req.sequenceNumber,
            bitmap: req.bitmap,
            isXO: header.isExactlyOnce,
            linkSource: linkSource
        )

        if let waiter = creditWaiter {
            creditWaiter = nil
            waiter.resume(returning: credit)
        } else {
            pendingCredit = credit
        }
    }

    private func handleData(_ packet: PAPDataPacket, tid: UInt16, sender: AppleTalkAddress) async {
        guard var current = activeRead, current.tid == tid else { return }
        guard Int(packet.sequenceIndex) < current.maxPackets else { return }

        current.received[packet.sequenceIndex] = packet.payload
        current.responder = sender
        if packet.eof {
            current.eof = true
        }
        if packet.endOfMessage {
            current.eomSeq = packet.sequenceIndex
        }

        let targetCount: Int?
        if let eom = current.eomSeq {
            targetCount = Int(eom) + 1
        } else if current.received.count >= current.maxPackets {
            targetCount = current.maxPackets
        } else {
            targetCount = nil
        }

        if let count = targetCount {
            var complete = true
            for idx in 0..<count {
                if current.received[UInt8(idx)] == nil {
                    complete = false
                    break
                }
            }
            if complete {
                activeRead = nil
                current.retryTask?.cancel()

                var assembled = Data()
                for idx in 0..<count {
                    if let chunk = current.received[UInt8(idx)] {
                        assembled.append(chunk)
                    }
                }

                // Release responder's XO transaction state
                let trel = PAPWire.buildATPRelease(transactionID: tid)
                try? await sendRawPacket(trel, to: sender)

                outboundSeq = PAPSequenceNumber.next(after: outboundSeq)
                current.continuation.resume(returning: PAPReadResult(data: assembled, eof: current.eof))
                return
            }
        }

        activeRead = current
    }

    private func filterPackets(_ packets: [Data], bitmap: UInt8) -> [Data] {
        var result: [Data] = []
        result.reserveCapacity(packets.count)
        for (idx, packet) in packets.enumerated() where idx < Int(PAPConstants.maxFlowQuantum) {
            if (bitmap & UInt8(1 << idx)) != 0 {
                result.append(packet)
            }
        }
        return result
    }

    private func teardown(error: any Error) async {
        guard !isClosed else { return }
        isClosed = true

        readerTask?.cancel()
        readerTask = nil
        maintenanceTask?.cancel()
        maintenanceTask = nil

        if let current = activeRead {
            activeRead = nil
            current.retryTask?.cancel()
            current.continuation.resume(throwing: error)
        }
        if let waiter = creditWaiter {
            creditWaiter = nil
            waiter.resume(throwing: error)
        }
        finishCloseWaiter()
        pendingCredit = nil
        lastXOResponse = nil

        if ownsSocket {
            await io.close()
        }
    }
}
