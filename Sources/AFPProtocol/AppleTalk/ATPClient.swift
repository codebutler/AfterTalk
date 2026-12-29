public import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore
import Logging
import Utilities

/// How a wait for a transaction's response ended.
public enum ATPWaitResult: Sendable {
    case response(ATPResponse)
    /// A response packet carried STS: send the request again now.
    case resendRequested
    case timedOut
}

/// Response received from an ATP transaction (*Inside AppleTalk, 2nd Ed.*, Ch. 9 p. 9-23).
public struct ATPResponse: Sendable {
    public let userBytes: UInt32
    public let payload: Data
    /// The responder's AppleTalk source address (`TResp.source`), used to address XO `TRel`
    /// packets to the responding ATP socket (*Inside AppleTalk, 2nd Ed.*, Ch. 9 p. 9-23 Step 7).
    public var source: AppleTalkAddress? = nil
    /// The hardware address the response's (first) packet came from, when
    /// the link has one.
    public var linkSource: [UInt8]? = nil
}

actor ATPClient {
    private let logger = Logger(label: "com.codebutler.aftertalk.atp")
    private let dispatcher: AppleTalkPacketDispatcher
    private let sourceSocket: UInt8
    private var tidGenerator: ATPTransactionIDGenerator

    init(dispatcher: AppleTalkPacketDispatcher, sourceSocket: UInt8) {
        self.dispatcher = dispatcher
        self.sourceSocket = sourceSocket
        // Start with random TID to avoid conflicts with cached responses from previous connections
        self.tidGenerator = ATPTransactionIDGenerator()
    }

    /// STS-forced resends of one transaction, at most (a responder that
    /// keeps setting STS cannot hold a requester in a send loop).
    static let maxStatusResends = 8

    /// Send a request and wait for its complete response (Inside AppleTalk
    /// 9-22): `bitmap` asks for that many response packets; each retry asks
    /// only for the packets still missing, with the same TID. When every
    /// attempt times out the transaction ends, unless `onLateResponse` is
    /// given: then a response still completing within `lateResponseWindow`
    /// goes to it (after TRel for XO).
    func sendRequest(
        destination: AppleTalkAddress,
        userBytes: UInt32,
        payload: Data,
        exactlyOnce: Bool = true,
        bitmap: UInt8 = ATPPacketBuilder.bitmapAll,
        retryPolicy: ATPRetryPolicy = .default,
        lateResponseWindow: Duration = .zero,
        onLateResponse: (@Sendable (ATPResponse) async -> Void)? = nil
    ) async throws -> ATPResponse {
        // Use single transaction ID for all retries (XO semantics ensure idempotency)
        let transactionID = tidGenerator.next()
        // Registered before the request goes out: the response may arrive
        // before we wait for it.
        await dispatcher.beginTransaction(transactionID, bitmap: bitmap)
        var wanted = bitmap
        var statusResends = 0

        // Use pure retry state for tracking attempts
        var retryState = ATPRetryState(policy: retryPolicy)

        while case .retry(let timeout, let attempt, let isFinal) = retryState.evaluateRetry() {
            var sendAgain = true
            while sendAgain {
                sendAgain = false
                let packet = ATPPacketBuilder.requestPacket(
                    transactionID: transactionID,
                    userBytes: userBytes,
                    payload: payload,
                    exactlyOnce: exactlyOnce,
                    bitmap: wanted
                )
                let retryInfo = attempt > 0 ? " (retry \(attempt))" : ""
                let finalInfo = isFinal ? " (final attempt)" : ""
                logger.debug("TX: DDP type=3(ATP) dst=\(destination.node):\(destination.socket) src=\(sourceSocket)\(retryInfo)\(finalInfo)")
                logger.trace("  ATP: ctrl=0x\(packet[0].hex(2)) bitmap=0x\(wanted.hex(2)) TID=0x\(transactionID.hex(4)) ub=0x\(userBytes.hex(8))")

                do {
                    try await dispatcher.sendDDP(
                        destination: destination,
                        sourceSocket: sourceSocket,
                        protocolType: ATPConstants.protocolType,
                        payload: packet
                    )
                } catch {
                    await dispatcher.endTransaction(transactionID)
                    throw error
                }

                switch await dispatcher.waitForTransaction(transactionID, timeoutSeconds: timeout) {
                case .response(let response):
                    // Inside AppleTalk, 2nd Ed., Ch. 9 p. 9-23 Step 7: send XO TRel to the
                    // responder's ATP socket (`TResp.source`), falling back to `destination`.
                    if exactlyOnce {
                        let trelDestination = response.source ?? destination
                        Task { try? await self.sendTRel(destination: trelDestination, transactionID: transactionID) }
                    }
                    return response
                case .resendRequested where statusResends < Self.maxStatusResends:
                    // STS: send the TReq again now, with what is still missing.
                    statusResends += 1
                    wanted = await dispatcher.missingBitmap(for: transactionID) ?? wanted
                    sendAgain = true
                case .resendRequested, .timedOut:
                    break
                }
            }

            wanted = await dispatcher.missingBitmap(for: transactionID) ?? wanted
            logger.warning("ATP timeout after \(timeout.fixed(1))s (attempt \(attempt + 1)/\(retryPolicy.totalAttempts)), TID=0x\(transactionID.hex(4)) still wants bitmap 0x\(wanted.hex(2)) of 0x\(bitmap.hex(2))")
            // The responder may have a new hardware address (a restarted
            // Mac on the same node): verify the mapping before retrying.
            await dispatcher.deliveryFailed(to: destination)
        }

        if let onLateResponse, lateResponseWindow > .zero {
            await dispatcher.abandonTransaction(transactionID, window: lateResponseWindow) { [weak self] response in
                if exactlyOnce {
                    let trelDestination = response.source ?? destination
                    try? await self?.sendTRel(destination: trelDestination, transactionID: transactionID)
                }
                await onLateResponse(response)
            }
        } else {
            await dispatcher.endTransaction(transactionID)
        }
        throw ATPResponseTimeout(attempts: retryPolicy.totalAttempts)
    }

    /// Allocate the next non-zero 16-bit ATP transaction identifier for a caller managing
    /// its own transaction registration and retry loop (e.g., ``ASPClient`` `SPWrite` retries).
    func allocateTransactionID() -> UInt16 {
        tidGenerator.next()
    }

    /// Transmit an ATP `TReq` for an already-registered `transactionID` without allocating a
    /// new TID, preserving XO idempotency across retries (*Inside AppleTalk, 2nd Ed.* Ch. 9,
    /// p. 9-22; System 7.6.1 `.XPP` `DRVR:40` `0x724`).
    func sendExistingTransactionRequest(
        destination: AppleTalkAddress,
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data,
        exactlyOnce: Bool = true,
        bitmap: UInt8 = ATPPacketBuilder.bitmapAll,
        tRelTimeout: ATPReleaseTimeout = .seconds30
    ) async throws {
        let ctrl = ATPPacketBuilder.requestControlByte(exactlyOnce: exactlyOnce, tRelTimeout: tRelTimeout)
        logger.debug("TX TReq: dst=\(destination.network).\(destination.node):\(destination.socket) ctrl=0x\(ctrl.hex(2)) bitmap=0x\(bitmap.hex(2)) TID=0x\(transactionID.hex(4)) ub=0x\(userBytes.hex(8)) payload=\(payload.count) bytes")
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: transactionID,
            userBytes: userBytes,
            payload: payload,
            exactlyOnce: exactlyOnce,
            bitmap: bitmap,
            tRelTimeout: tRelTimeout
        )
        try await dispatcher.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: ATPConstants.protocolType,
            payload: packet
        )
    }

    /// Send a request once without waiting. With `expectsResponse` the
    /// transaction is registered (wait with `waitForResponse`); without it
    /// (a Tickle, a CloseSess sent once) any response is ignored.
    func sendRequestWithoutWait(
        destination: AppleTalkAddress,
        userBytes: UInt32,
        payload: Data,
        exactlyOnce: Bool = true,
        bitmap: UInt8 = ATPPacketBuilder.bitmapAll,
        expectsResponse: Bool = true
    ) async throws -> UInt16 {
        let transactionID = tidGenerator.next()
        let ctrl = ATPPacketBuilder.requestControlByte(exactlyOnce: exactlyOnce)
        // Lengths only: a request payload may be an AFP command block that
        // carries a password (FPLogin, FPLoginCont, FPOpenVol).
        logger.debug("TX TReq: dst=\(destination.network).\(destination.node):\(destination.socket) ctrl=0x\(ctrl.hex(2)) bitmap=0x\(bitmap.hex(2)) TID=0x\(transactionID.hex(4)) ub=0x\(userBytes.hex(8)) payload=\(payload.count) bytes")

        let packet = ATPPacketBuilder.requestPacket(
            transactionID: transactionID,
            userBytes: userBytes,
            payload: payload,
            exactlyOnce: exactlyOnce,
            bitmap: bitmap
        )

        if expectsResponse { await dispatcher.beginTransaction(transactionID, bitmap: bitmap) }
        do {
            try await dispatcher.sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: ATPConstants.protocolType,
                payload: packet
            )
        } catch {
            if expectsResponse { await dispatcher.endTransaction(transactionID) }
            throw error
        }
        return transactionID
    }

    /// Send `payload` as a transaction response, split into packets of at
    /// most `ATPPacketBuilder.maxUserData` bytes with ascending sequence
    /// numbers and EOM on the last. An empty payload is one empty packet.
    /// Rejects payloads exceeding the 8-packet ATP TResp maximum (Inside
    /// AppleTalk, Chapter 9).
    /// Transmits an ATP multi-packet `TResp` sequence (up to 8 packets of 578 bytes each;
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 9 pp. 9-12–9-15).
    ///
    /// When responding to a retransmitted XO `TReq` (such as an ASP `WriteContinue` retry after
    /// a lost packet), only the packets whose sequence bits are set in `bitmap` are transmitted,
    /// while preserving `EOM` exclusively on the final packet of the response (`sequence == count - 1`).
    func sendResponsePackets(
        destination: AppleTalkAddress,
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data,
        bitmap: UInt8 = ATPPacketBuilder.bitmapAll
    ) async throws {
        let size = ATPPacketBuilder.maxUserData
        let count = max(1, (payload.count + size - 1) / size)
        guard count <= ATPConstants.maxResponsePackets else {
            throw AFPError.protocolError(
                "an ATP response of \(payload.count) bytes needs \(count) packets, "
                    + "more than the \(ATPConstants.maxResponsePackets) the protocol allows"
            )
        }
        // Per Inside AppleTalk Ch. 9 p. 9-13, a zero bitmap means the requester still expects
        // packet 0 (or no selective mask); default to transmitting all packets when bitmap == 0.
        let effectiveBitmap = bitmap == 0 ? ATPPacketBuilder.bitmapAll : bitmap
        for sequence in 0..<count {
            guard (effectiveBitmap & (UInt8(1) << UInt8(sequence))) != 0 else { continue }
            let start = payload.startIndex + sequence * size
            let end = min(payload.endIndex, start + size)
            try await sendResponse(
                destination: destination,
                transactionID: transactionID,
                userBytes: userBytes,
                payload: payload.subdata(in: start..<end),
                sequenceNumber: UInt8(sequence),
                endOfMessage: sequence == count - 1
            )
        }
    }

    func sendResponse(
        destination: AppleTalkAddress,
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data,
        sequenceNumber: UInt8 = 0,
        endOfMessage: Bool = true
    ) async throws {
        // Use ATPPacketBuilder for response construction (no code duplication)
        let control = ATPPacketBuilder.responseControlByte(endOfMessage: endOfMessage)
        let header = ATPPacketBuilder.header(control: control, bitmapOrSeq: sequenceNumber, transactionID: transactionID, userBytes: userBytes)
        var packet = Data()
        packet.append(header)
        packet.append(payload)

        // Detailed logging for debugging WriteContinue response
        logger.debug("TX TResp: dst=\(destination.network).\(destination.node):\(destination.socket) ctrl=0x\(control.hex(2)) TID=0x\(transactionID.hex(4)) ub=0x\(userBytes.hex(8))")
        logger.trace("  ATP header: \(header.hexString()) payload=\(payload.count) bytes")

        try await dispatcher.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: ATPConstants.protocolType,
            payload: packet
        )
    }

    nonisolated func parseHeader(_ data: Data) -> ATPHeader? {
        return ATPHeader(data: data)
    }

    // MARK: - Private

    func sendTRel(destination: AppleTalkAddress, transactionID: UInt16) async throws {
        // Use ATPPacketBuilder for release packet construction (no code duplication)
        let packet = ATPPacketBuilder.releasePacket(transactionID: transactionID)
        logger.trace("TX: TRel TID=0x\(transactionID.hex(4)) to \(destination.node):\(destination.socket)")
        try await dispatcher.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: ATPConstants.protocolType,
            payload: packet
        )
    }

}

/// Nothing answered an ATP request after every retry: the responder is
/// gone, unreachable or too slow. Distinct from an AFP error so a caller can
/// report a timeout rather than a protocol failure.
public struct ATPResponseTimeout: Error, CustomStringConvertible, Sendable {
    public let attempts: Int
    public init(attempts: Int) { self.attempts = attempts }
    public var description: String { "no ATP response after \(attempts) attempts" }
}

/// DDP protocol type for ATP - not in ATPPacketBuilder since it's a DDP layer concept
enum ATPConstants {
    static let protocolType: UInt8 = 0x03
    /// Inside AppleTalk, Chapter 9: a TResp message is limited to 8 packets (seq 0-7).
    static let maxResponsePackets = 8
}

// Note: AEPConstants is now defined in AEPPacketBuilder.swift

struct ATPParsedResponse {
    let sequence: UInt8
    let userBytes: UInt32
    let payload: Data
    let isEndOfMessage: Bool
}

public struct ATPHeader: Sendable {
    public let control: UInt8
    public let bitmapOrSeq: UInt8
    public let transactionID: UInt16
    public let userBytes: UInt32
    public let payload: Data

    public init(control: UInt8, bitmapOrSeq: UInt8, transactionID: UInt16, userBytes: UInt32, payload: Data) {
        self.control = control
        self.bitmapOrSeq = bitmapOrSeq
        self.transactionID = transactionID
        self.userBytes = userBytes
        self.payload = payload
    }

    /// Parse an ATP header from raw data using BinaryParsing
    public init?(data: Data) {
        guard data.count >= ATPPacketBuilder.headerSize else { return nil }
        do {
            self = try data.withParserSpan { span in
                try ATPHeader(parsing: &span)
            }
        } catch {
            return nil
        }
    }

    /// Parse from a ParserSpan (swift-binary-parsing)
    public init(parsing input: inout ParserSpan) throws {
        self.control = try UInt8(parsing: &input)
        self.bitmapOrSeq = try UInt8(parsing: &input)
        self.transactionID = try UInt16(parsingBigEndian: &input)
        self.userBytes = try UInt32(parsingBigEndian: &input)
        // Payload is the remaining data after the 8-byte header
        self.payload = try Data(parsing: &input, byteCount: input.count)
    }
}
