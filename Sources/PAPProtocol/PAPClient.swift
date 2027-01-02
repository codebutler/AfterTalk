// PAPClient.swift
// PAPProtocol
//
// Bidirectional PAP connection engine and workstation client implementation
// per Inside AppleTalk, 2nd Ed., Chapter 10 (pp. 10-1 to 10-21).

public import Foundation
public import AppleTalkCore

// MARK: - Errors & Result Types

/// Reasons a print connection cannot be opened or used.
public enum PAPError: Error, Sendable, Equatable, CustomStringConvertible {
    case notConnected
    case alreadyConnected
    case connectionClosed
    case connectionTimedOut
    case printerBusy(status: String)
    /// The printer's interpreter gave up on the job, with what it said about the reason.
    case jobFailed(message: String)
    case openTimedOut
    case statusTimedOut
    case writeExceedsFlowQuantum(size: Int, maxAllowed: Int)
    case readAlreadyInProgress
    case writeAlreadyInProgress
    case invalidResponse(String)

    public var description: String {
        switch self {
        case .notConnected:
            return "PAP connection is not open."
        case .alreadyConnected:
            return "PAP connection is already open."
        case .connectionClosed:
            return "PAP connection was closed."
        case .connectionTimedOut:
            return "PAP connection timed out (no response from peer)."
        case .printerBusy(let status):
            return ["", "Busy"].contains(status) ? "Printer is busy." : "Printer is busy (\(status))."
        case .jobFailed(let message):
            return "The printer could not print the job: \(message)"
        case .openTimedOut:
            return "Printer did not respond to OpenConn."
        case .statusTimedOut:
            return "Printer did not respond to status request."
        case .writeExceedsFlowQuantum(let size, let maxAllowed):
            return "PAP write of \(size) bytes exceeds peer flow quantum limit of \(maxAllowed) bytes."
        case .readAlreadyInProgress:
            return "A PAP read is already in progress."
        case .writeAlreadyInProgress:
            return "A PAP write is already in progress."
        case .invalidResponse(let detail):
            return "Invalid PAP response: \(detail)"
        }
    }
}

/// What the printer answered to `OpenConn`: its socket, flow quantum and status string (*Inside
/// AppleTalk, 2nd Ed.*, Ch. 10).
public struct PAPOpenResult: Equatable, Sendable {
    public let connID: UInt8
    public let serverSocket: UInt8
    public let serverFlowQuantum: UInt8
    public let status: String

    public init(connID: UInt8, serverSocket: UInt8, serverFlowQuantum: UInt8, status: String) {
        self.connID = connID
        self.serverSocket = serverSocket
        self.serverFlowQuantum = serverFlowQuantum
        self.status = status
    }
}

/// Data from one `PAPRead` and whether it was the last (*Inside AppleTalk, 2nd Ed.*, Ch. 10).
public struct PAPReadResult: Equatable, Sendable {
    public let data: Data
    public let eof: Bool

    public init(data: Data, eof: Bool) {
        self.data = data
        self.eof = eof
    }
}

// MARK: - PAP Client

/// Prints to an AppleTalk printer and asks for its status.
///
/// It opens the connection again while the printer is busy (`PrinterBusy`, `WaitTime`), and can ask the
/// printer questions between writing and reading (*Inside AppleTalk, Second Edition*, Chapter 10).
public actor PAPClient {
    private enum TransportSource {
        case node(AppleTalkNode)
        case datagramIO(any AppleTalkDatagramIO, localSocket: UInt8)
    }

    private let source: TransportSource
    public let timing: PAPTiming

    private var connection: PAPConnection?
    private var nextConnID: UInt8 = UInt8.random(in: 1...254)
    private var nextTID: UInt16 = UInt16.random(in: 1...UInt16.max)

    /// Create a PAP client that dynamically allocates sockets on an `AppleTalkNode`.
    public init(node: AppleTalkNode, timing: PAPTiming = .standard) {
        self.source = .node(node)
        self.timing = timing
    }

    /// Create a PAP client over an already-opened `AppleTalkDatagramIO` (e.g.
    /// `LocalAppleTalkService`, `XPCDDPDatagramIO`, `LToUDPService`, or `AURPTunnelService`).
    public init(io: any AppleTalkDatagramIO, localSocket: UInt8 = 0x22, timing: PAPTiming = .standard) {
        self.source = .datagramIO(io, localSocket: localSocket)
        self.timing = timing
    }

    // MARK: - Connectionless Status

    /// Query a PAP printer's live status string via connectionless `SendStatus` / `Status`.
    public func getStatus(at sls: AppleTalkAddress) async throws -> String {
        try await getStatusReply(at: sls).status
    }

    /// Query a PAP printer's raw binary status payload bytes via connectionless `SendStatus` / `Status`.
    ///
    /// Required for inspecting ImageWriter II / LQ 2-byte binary status bitmasks
    /// (`AppleTalk ImageWriter` v7.0.1 `PDEF 5` `FUN_0000137a`, `[0x80, 0x00]` idle color)
    /// without lossy string conversion.
    public func getRawStatus(at sls: AppleTalkAddress) async throws -> Data {
        try await getStatusReply(at: sls).rawStatus
    }

    /// Query a PAP printer's full ``PAPStatusReply`` (both MacRoman text and raw bytes)
    /// via connectionless `SendStatus` / `Status` (*Inside AppleTalk*, Ch. 10 p. 10-12).
    public func getStatusReply(at sls: AppleTalkAddress) async throws -> PAPStatusReply {
        let (io, localSocket, ownsSocket) = try await acquireSocket()
        defer {
            if ownsSocket {
                Task { await io.close() }
            }
        }

        let tid = allocateTID()
        let request = PAPWire.buildSendStatus(transactionID: tid)
        let deadline = ContinuousClock.now + timing.statusTimeout
        var nextRetry = ContinuousClock.now

        while !Task.isCancelled && ContinuousClock.now < deadline {
            if ContinuousClock.now >= nextRetry {
                try await io.sendDDP(
                    destination: sls,
                    sourceSocket: localSocket,
                    protocolType: PAPConstants.ddpProtocolType,
                    payload: request
                )
                nextRetry = ContinuousClock.now + timing.statusRetryInterval
            }

            let stepDeadline = min(deadline, nextRetry)
            if let datagram = try await io.nextDatagram(before: stepDeadline) {
                let matchesSocket = (datagram.destinationSocket == 0 || datagram.destinationSocket == localSocket)
                let matchesPeer = (datagram.sourceNode == sls.node || datagram.sourceNode == 0 || sls.node == 0)
                    && (datagram.sourceNet == sls.network || datagram.sourceNet == 0 || sls.network == 0)
                if matchesSocket, matchesPeer,
                   datagram.protocolType == PAPConstants.ddpProtocolType,
                   let header = ATPHeader(data: datagram.payload),
                   header.transactionID == tid,
                   let statusReply = PAPWire.parseStatus(header) {
                    return statusReply
                }
            } else if ContinuousClock.now < stepDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        throw PAPError.statusTimedOut
    }

    // MARK: - Open / Read / Write / Close

    private var isOpening = false
    private var openGeneration: UInt64 = 0

    /// Open a PAP connection to `sls`, handling `OpenConn` retries (5x at 2s) and
    /// `PrinterBusy` backoff with incrementing `WaitTime` and live status callbacks.
    @discardableResult
    public func openConnection(
        to sls: AppleTalkAddress,
        flowQuantum: UInt8 = PAPConstants.defaultFlowQuantum,
        maxRetries: Int = PAPConstants.openConnRetryCount,
        maxBusyRetries: Int = 15,
        statusHandler: (@Sendable (String) -> Void)? = nil
    ) async throws -> PAPOpenResult {
        guard connection == nil, !isOpening else { throw PAPError.alreadyConnected }
        isOpening = true
        openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                isOpening = false
            }
        }

        let clampedQuantum = PAPFlowQuantum.clamp(flowQuantum)
        let (io, localSocket, ownsSocket) = try await acquireSocket()
        let connID = allocateConnID()
        let startInstant = ContinuousClock.now
        var busyCount = 0
        var lastBusyStatus = ""

        do {
            while !Task.isCancelled {
                let elapsedSec = max(0, (ContinuousClock.now - startInstant).components.seconds)
                let waitTime = UInt16(clamping: max(Int64(busyCount), elapsedSec))
                let tid = allocateTID()
                let openPacket = PAPWire.buildOpenConn(
                    transactionID: tid,
                    connID: connID,
                    workstationSocket: localSocket,
                    flowQuantum: clampedQuantum,
                    waitTime: waitTime
                )

                let reply = try await requestOpen(
                    openPacket, transactionID: tid, connID: connID,
                    from: localSocket, to: sls, over: io, maxRetries: maxRetries
                )
                guard let openReply = reply else {
                    throw PAPError.openTimedOut
                }

                statusHandler?(openReply.status)

                switch openReply.result {
                case .noError:
                    let peerAddr = AppleTalkAddress(
                        network: sls.network,
                        node: sls.node,
                        socket: openReply.serverSocket
                    )
                    let conn = PAPConnection(
                        io: io,
                        ownsSocket: ownsSocket,
                        connID: connID,
                        localSocket: localSocket,
                        peerAddress: peerAddr,
                        localFlowQuantum: clampedQuantum,
                        peerFlowQuantum: openReply.flowQuantum,
                        timing: timing
                    )
                    await conn.start()
                    guard openGeneration == gen, connection == nil else {
                        await conn.close()
                        throw PAPError.connectionClosed
                    }
                    self.connection = conn
                    return PAPOpenResult(
                        connID: connID,
                        serverSocket: openReply.serverSocket,
                        serverFlowQuantum: openReply.flowQuantum,
                        status: openReply.status
                    )

                case .printerBusy:
                    lastBusyStatus = openReply.status
                    busyCount += 1
                    if busyCount > maxBusyRetries {
                        throw PAPError.printerBusy(status: lastBusyStatus)
                    }
                    try await Task.sleep(for: timing.printerBusyRetryInterval)
                }
            }
            throw CancellationError()
        } catch {
            if ownsSocket {
                await io.close()
            }
            throw error
        }
    }

    /// Sends an `OpenConn` up to `maxRetries` times until its reply arrives. Returns nil if none does.
    private func requestOpen(
        _ openPacket: Data,
        transactionID tid: UInt16,
        connID: UInt8,
        from localSocket: UInt8,
        to sls: AppleTalkAddress,
        over io: any AppleTalkDatagramIO,
        maxRetries: Int
    ) async throws -> PAPOpenConnReply? {
        for _ in 0..<max(1, maxRetries) {
            try Task.checkCancellation()
            try await io.sendDDP(
                destination: sls,
                sourceSocket: localSocket,
                protocolType: PAPConstants.ddpProtocolType,
                payload: openPacket
            )

            let retryDeadline = ContinuousClock.now + timing.openConnRetryInterval
            while !Task.isCancelled && ContinuousClock.now < retryDeadline {
                if let datagram = try await io.nextDatagram(before: retryDeadline) {
                    let matchesSocket = (datagram.destinationSocket == 0 || datagram.destinationSocket == localSocket)
                    let matchesPeer = (datagram.sourceNode == sls.node || datagram.sourceNode == 0 || sls.node == 0)
                        && (datagram.sourceNet == sls.network || datagram.sourceNet == 0 || sls.network == 0)
                    if matchesSocket, matchesPeer,
                       datagram.protocolType == PAPConstants.ddpProtocolType,
                       let header = ATPHeader(data: datagram.payload),
                       header.transactionID == tid,
                       header.connID == connID,
                       let reply = PAPWire.parseOpenConnReply(header) {
                        return reply
                    }
                } else if ContinuousClock.now < retryDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
        }
        return nil
    }

    public func read() async throws -> PAPReadResult {
        guard let conn = connection else { throw PAPError.notConnected }
        return try await conn.read()
    }

    public func write(_ data: Data, eof: Bool = false) async throws {
        guard let conn = connection else { throw PAPError.notConnected }
        try await conn.write(data, eof: eof)
    }

    public func close() async {
        openGeneration &+= 1
        isOpening = false
        guard let conn = connection else { return }
        connection = nil
        await conn.close()
    }

    // MARK: - High-Level Job & Query Helpers

    /// What ``sendJob(_:to:flowQuantum:endOfJobWait:statusHandler:progress:)`` waits for.
    private enum JobStep {
        /// The printer has the whole job.
        case sent
        /// The connection closed before the printer had the whole job.
        case cutOff
        /// The printer ended its side, or took too long to. With the error that stopped the job, if it reported one.
        case ended(error: String?)
    }

    /// Send a complete PostScript print job over PAP.
    /// If `sls` is provided and no connection is open, opens a connection and closes it upon completion.
    ///
    /// Throws ``PAPError/jobFailed(message:)`` if the printer reports an error in the job (``PrinterMessages``).
    /// Conditions that the user can end, such as an empty paper tray, go to `statusHandler`.
    ///
    /// - Parameter endOfJobWait: How long the printer may take to end its side of the connection (EOF) once it has
    ///   the whole job. `nil` waits for as long as the connection lives, because a LaserWriter reports errors of
    ///   the job until then.
    public func sendJob(
        _ data: Data,
        to sls: AppleTalkAddress? = nil,
        flowQuantum: UInt8 = PAPConstants.defaultFlowQuantum,
        endOfJobWait: Duration? = nil,
        statusHandler: (@Sendable (String) -> Void)? = nil,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws {
        var openedHere = false
        if connection == nil {
            guard let sls else { throw PAPError.notConnected }
            _ = try await openConnection(to: sls, flowQuantum: flowQuantum, statusHandler: statusHandler)
            openedHere = true
        }
        guard let conn = connection else { throw PAPError.notConnected }

        do {
            try await withThrowingTaskGroup(of: JobStep.self) { group in
                group.addTask {
                    do {
                        try await conn.writeAll(data, eof: true, progress: progress)
                        if endOfJobWait != nil {
                            // Until then, a printer that lost a packet still needs this connection.
                            try await conn.waitForReceipt()
                        }
                        return .sent
                    } catch PAPError.connectionClosed {
                        // The printer may have said why.
                        return .cutOff
                    }
                }
                group.addTask {
                    // Read what the printer says until it sends EOF.
                    var messages = PrinterMessages()
                    while true {
                        do {
                            let res = try await conn.read()
                            for condition in messages.append(res.data, isLast: res.eof) { statusHandler?(condition) }
                            if res.eof { return .ended(error: messages.error) }
                        } catch PAPError.connectionClosed {
                            for condition in messages.append(Data(), isLast: true) { statusHandler?(condition) }
                            return .ended(error: messages.error)
                        }
                    }
                }
                var isSent = false
                var isEnded = false
                var isCutOff = false
                while !((isSent || isCutOff) && isEnded), let step = try await group.next() {
                    switch step {
                    case .sent:
                        isSent = true
                        if let endOfJobWait {
                            group.addTask {
                                try await Task.sleep(for: endOfJobWait)
                                return .ended(error: nil)
                            }
                        }
                    case .cutOff:
                        isCutOff = true
                    case .ended(let error):
                        if let error { throw PAPError.jobFailed(message: error) }
                        isEnded = true
                    }
                }
                // Stops the wait, or the read that the printer never answered.
                group.cancelAll()
                if isCutOff { throw PAPError.connectionClosed }
            }
            if openedHere {
                await close()
            }
        } catch {
            if openedHere {
                await close()
            }
            throw error
        }
    }

    /// Send a PostScript DSC 2.0 query job (`%!PS-Adobe-2.0 Query`) and return the printer's reply.
    /// If `sls` is provided and no connection is open, opens a connection and closes it upon completion.
    public func sendQuery(
        _ query: Data,
        to sls: AppleTalkAddress? = nil,
        flowQuantum: UInt8 = PAPConstants.defaultFlowQuantum,
        statusHandler: (@Sendable (String) -> Void)? = nil
    ) async throws -> Data {
        try await sendQuery(
            query,
            to: sls,
            flowQuantum: flowQuantum,
            statusHandler: statusHandler,
            progress: nil
        )
    }

    /// Send a bidirectional PostScript query or `exitserver` administrative payload over PAP
    /// with optional upload progress reporting, returning the printer's `%stdout`/`%stderr` reply.
    public func sendQuery(
        _ query: Data,
        to sls: AppleTalkAddress? = nil,
        flowQuantum: UInt8 = PAPConstants.defaultFlowQuantum,
        statusHandler: (@Sendable (String) -> Void)? = nil,
        progress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> Data {
        var openedHere = false
        if connection == nil {
            guard let sls else { throw PAPError.notConnected }
            _ = try await openConnection(to: sls, flowQuantum: flowQuantum, statusHandler: statusHandler)
            openedHere = true
        }
        guard let conn = connection else { throw PAPError.notConnected }

        do {
            let response: Data = try await withThrowingTaskGroup(of: Data?.self) { group in
                group.addTask {
                    try await conn.writeAll(query, eof: true, progress: progress)
                    return nil
                }
                group.addTask {
                    var reply = Data()
                    while true {
                        do {
                            let chunk = try await conn.read()
                            reply.append(chunk.data)
                            if chunk.eof { break }
                        } catch PAPError.connectionClosed {
                            break
                        }
                    }
                    return reply
                }
                var collected = Data()
                for try await part in group {
                    if let part {
                        collected = part
                    }
                }
                return collected
            }
            if openedHere {
                await close()
            }
            return response
        } catch {
            if openedHere {
                await close()
            }
            throw error
        }
    }

    // MARK: - Helpers

    private func acquireSocket() async throws -> (io: any AppleTalkDatagramIO, localSocket: UInt8, ownsSocket: Bool) {
        switch source {
        case .node(let node):
            let socket = try await node.openSocket()
            return (socket, socket.number, true)
        case .datagramIO(let io, let localSocket):
            return (io, localSocket, false)
        }
    }

    private func allocateConnID() -> UInt8 {
        nextConnID = nextConnID == 255 ? 1 : nextConnID &+ 1
        return nextConnID
    }

    private func allocateTID() -> UInt16 {
        nextTID = nextTID == UInt16.max ? 1 : nextTID &+ 1
        return nextTID
    }
}
