import Foundation
import AppleTalkCore
import Logging

/// Parsed incoming packet with optional ATP header
public struct IncomingPacket: Sendable {
    public let datagram: AppleTalkDatagram
    public let atpHeader: ATPHeader?
}

/// Result from a background packet handler
public enum PacketHandlerResult: Sendable {
    case consumed
    case ignored
}

/// Protocol for background packet handlers (AEP, Tickle, CloseSession)
public protocol BackgroundPacketHandler: Sendable {
    func handle(_ packet: IncomingPacket, using dispatcher: AppleTalkPacketDispatcher) async -> PacketHandlerResult
}

/// WriteContinue request info for the Write flow
public struct WriteContinueRequest: Sendable {
    public let transactionID: UInt16
    public let bufferSize: Int
    public let destination: AppleTalkAddress
}

/// Central packet dispatcher that owns the read loop and dispatches to handlers
public actor AppleTalkPacketDispatcher {
    private let logger = Logger(label: "com.classicshare.dispatch")
    private let io: AppleTalkDatagramIO
    public let sourceSocket: UInt8
    public private(set) var localNode: UInt8 = 0
    public private(set) var serverNode: UInt8 = 0
    public private(set) var sessionID: UInt8 = 0

    private var backgroundHandlers: [any BackgroundPacketHandler] = []
    private var responseWaiters: [UInt16: CheckedContinuation<ATPResponse?, Never>] = [:]
    private var earlyResponses: [UInt16: ATPResponse] = [:]

    // For Write flow: pending WriteContinue requests keyed by (sessionID, sequence)
    private var writeContinueQueue: [UInt32: [WriteContinueRequest]] = [:]
    private var writeContinueEnabled = false
    private var expectedWriteSequence: UInt16 = 0

    // Track TRel received for WriteContinue TIDs (implies server got our data)
    private var receivedTRelForWriteContinue: Set<UInt16> = []

    private var isRunning = false
    private var readTask: Task<Void, Never>?

    public init(io: AppleTalkDatagramIO, sourceSocket: UInt8) {
        self.io = io
        self.sourceSocket = sourceSocket
    }

    public func setLocalNode(_ node: UInt8) {
        localNode = node
    }

    public func setServerNode(_ node: UInt8) {
        serverNode = node
    }

    public func setSessionID(_ id: UInt8) {
        sessionID = id
    }

    public func registerBackgroundHandler(_ handler: any BackgroundPacketHandler) {
        backgroundHandlers.append(handler)
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        readTask = Task { await runLoop() }
        logger.info("PacketDispatcher started")
    }

    public func stop() {
        isRunning = false
        readTask?.cancel()
        readTask = nil
        // Cancel all pending waiters
        for (_, continuation) in responseWaiters {
            continuation.resume(returning: nil)
        }
        responseWaiters.removeAll()
        writeContinueQueue.removeAll()
        logger.info("PacketDispatcher stopped")
    }

    /// Send a DDP packet
    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        try await io.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payload: payload
        )
    }

    /// Wait for ATP response matching transaction ID
    public func waitForResponse(transactionID: UInt16, timeoutSeconds: Double) async -> ATPResponse? {
        if let response = earlyResponses.removeValue(forKey: transactionID) {
            return response
        }
        return await withCheckedContinuation { continuation in
            responseWaiters[transactionID] = continuation

            // Set up timeout in a detached task to avoid actor isolation issues
            Task.detached { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                await self?.timeoutResponse(transactionID: transactionID)
            }
        }
    }

    private func timeoutResponse(transactionID: UInt16) {
        if let cont = responseWaiters.removeValue(forKey: transactionID) {
            cont.resume(returning: nil)
        }
    }

    // MARK: - Write Flow Support

    /// Enable WriteContinue capture for a write operation
    public func beginWriteCapture(sequence: UInt16) {
        writeContinueEnabled = true
        expectedWriteSequence = sequence
        let key = makeWriteKey(sessionID: sessionID, sequence: sequence)
        writeContinueQueue[key] = []
    }

    /// Disable WriteContinue capture
    public func endWriteCapture(sequence: UInt16) {
        writeContinueEnabled = false
        let key = makeWriteKey(sessionID: sessionID, sequence: sequence)
        writeContinueQueue.removeValue(forKey: key)
    }

    /// Get next WriteContinue request (non-blocking)
    public func pollWriteContinue(sequence: UInt16) -> WriteContinueRequest? {
        let key = makeWriteKey(sessionID: sessionID, sequence: sequence)
        guard var queue = writeContinueQueue[key], !queue.isEmpty else {
            return nil
        }
        let request = queue.removeFirst()
        writeContinueQueue[key] = queue
        return request
    }

    private func makeWriteKey(sessionID: UInt8, sequence: UInt16) -> UInt32 {
        UInt32(sessionID) << 16 | UInt32(sequence)
    }

    // MARK: - Private

    private func runLoop() async {
        while isRunning && !Task.isCancelled {
            do {
                if let datagram = try await io.readDDP() {
                    await dispatch(datagram)
                } else {
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
            } catch {
                if !Task.isCancelled {
                    logger.warning("read error: \(error)")
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        }
    }

    private func dispatch(_ datagram: AppleTalkDatagram) async {
        // Filter out self-echoed packets (common in broadcast UDP tunnel mode)
        if localNode != 0 && datagram.sourceNode == localNode {
            return
        }

        let atpHeader = parseATPHeader(datagram)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)

        // Log the packet
        let ddpTypeName = DDPHelper.protocolTypeName(datagram.protocolType)
        logger.debug("RX: DDP type=\(datagram.protocolType)(\(ddpTypeName)) src=\(datagram.sourceNode):\(datagram.sourceSocket) dst=\(datagram.destinationNode):\(datagram.destinationSocket) len=\(datagram.payload.count)")

        if let header = atpHeader {
            let ctrlType = DDPHelper.atpControlName(header.control)
            logger.trace("  ATP: ctrl=0x\(String(format: "%02X", header.control))(\(ctrlType)) TID=0x\(String(format: "%04X", header.transactionID)) ub=0x\(String(format: "%08X", header.userBytes))")
        }

        // Try background handlers first
        for handler in backgroundHandlers {
            if await handler.handle(packet, using: self) == .consumed {
                return
            }
        }

        // Check if this is an ATP response we're waiting for
        if let header = atpHeader,
           (header.control & ATPConstants.controlMask) == ATPConstants.responseControl {
            if let continuation = responseWaiters.removeValue(forKey: header.transactionID) {
                logger.trace("  -> Matched response waiter for TID 0x\(String(format: "%04X", header.transactionID))")
                let response = ATPResponse(userBytes: header.userBytes, payload: header.payload)
                continuation.resume(returning: response)
                return
            } else {
                logger.trace("  -> TID not in waiters, caching response")
                if earlyResponses.count > 64 {
                    earlyResponses.removeAll()
                }
                earlyResponses[header.transactionID] = ATPResponse(userBytes: header.userBytes, payload: header.payload)
            }
        }

        // Check if this is a WriteContinue request we should capture
        if let header = atpHeader,
           (header.control & ATPConstants.controlMask) == ATPConstants.requestControl {
            let function = UInt8(header.userBytes >> 24)
            let reqSessionID = UInt8((header.userBytes >> 16) & 0xFF)
            let reqSequence = UInt16(header.userBytes & 0xFFFF)

            // Log WriteContinue matching details
            if function == ASPConstants.functionWriteContinue {
                logger.debug("  WriteContinue RX: from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket) TID=0x\(String(format: "%04X", header.transactionID)) bufSize=\(header.payload.count >= 2 ? (Int(header.payload[0]) << 8 | Int(header.payload[1])) : 0)")
                logger.debug("    ctrl=0x\(String(format: "%02X", header.control)) bitmap=0x\(String(format: "%02X", header.bitmapOrSeq)) userBytes=0x\(String(format: "%08X", header.userBytes))")
                logger.trace("    enabled=\(writeContinueEnabled) reqSess=\(reqSessionID) ourSess=\(sessionID) reqSeq=\(reqSequence) expectedSeq=\(expectedWriteSequence)")
            }

            if writeContinueEnabled,
               function == ASPConstants.functionWriteContinue,
               reqSessionID == sessionID,
               reqSequence == expectedWriteSequence {
                // Queue this WriteContinue request
                let bufferSize = header.payload.count >= 2
                    ? (Int(header.payload[0]) << 8 | Int(header.payload[1]))
                    : 578 // Default ATP buffer size

                let destNode = datagram.sourceNode != 0 ? datagram.sourceNode : serverNode
                let destination = AppleTalkAddress(
                    network: datagram.sourceNet,
                    node: destNode,
                    socket: datagram.sourceSocket
                )

                let request = WriteContinueRequest(
                    transactionID: header.transactionID,
                    bufferSize: bufferSize,
                    destination: destination
                )

                let key = makeWriteKey(sessionID: sessionID, sequence: reqSequence)
                if writeContinueQueue[key] != nil {
                    writeContinueQueue[key]!.append(request)
                } else {
                    writeContinueQueue[key] = [request]
                }

                logger.trace("  -> Queued WriteContinue TID=0x\(String(format: "%04X", header.transactionID)) bufSize=\(bufferSize)")
                return
            }
        }

        // Log unhandled packets
        if datagram.protocolType == ATPConstants.protocolType {
            if let header = atpHeader {
                let function = UInt8(header.userBytes >> 24)
                let aspFuncName = DDPHelper.aspFunctionName(function)
                logger.trace("  ASP: func=\(function)(\(aspFuncName)) - not handled")
            }
        }
    }

    private func parseATPHeader(_ datagram: AppleTalkDatagram) -> ATPHeader? {
        guard datagram.protocolType == ATPConstants.protocolType,
              datagram.payload.count >= ATPConstants.headerSize else {
            return nil
        }

        let data = datagram.payload
        let control = data[0]
        let bitmapOrSeq = data[1]
        let tid = UInt16(data[2]) << 8 | UInt16(data[3])
        let userBytes = UInt32(data[4]) << 24 | UInt32(data[5]) << 16 | UInt32(data[6]) << 8 | UInt32(data[7])
        let payload = data.subdata(in: 8..<data.count)

        return ATPHeader(
            control: control,
            bitmapOrSeq: bitmapOrSeq,
            transactionID: tid,
            userBytes: userBytes,
            payload: payload
        )
    }
}
