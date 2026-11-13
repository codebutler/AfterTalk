import BinaryParsing
#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore
import Logging
import Utilities

public struct ATPResponse: Sendable {
    public let userBytes: UInt32
    public let payload: Data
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

    func sendRequest(
        destination: AppleTalkAddress,
        userBytes: UInt32,
        payload: Data,
        exactlyOnce: Bool = true,
        timeoutSeconds: Double = 10.0,  // Kept for API compatibility, internally uses retry policy
        retryPolicy: ATPRetryPolicy = .default
    ) async throws -> ATPResponse {
        // Use single transaction ID for all retries (XO semantics ensure idempotency)
        let transactionID = tidGenerator.next()
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: transactionID,
            userBytes: userBytes,
            payload: payload,
            exactlyOnce: exactlyOnce
        )
        let ctrl = packet[0]

        // Use pure retry state for tracking attempts
        var retryState = ATPRetryState(policy: retryPolicy)

        while case .retry(let timeout, let attempt, let isFinal) = retryState.evaluateRetry() {
            let retryInfo = attempt > 0 ? " (retry \(attempt))" : ""
            let finalInfo = isFinal ? " (final attempt)" : ""
            logger.debug("TX: DDP type=3(ATP) dst=\(destination.node):\(destination.socket) src=\(sourceSocket)\(retryInfo)\(finalInfo)")
            logger.trace("  ATP: ctrl=0x\(ctrl.hex(2)) TID=0x\(transactionID.hex(4)) ub=0x\(userBytes.hex(8))")

            try await dispatcher.sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: ATPConstants.protocolType,
                payload: packet
            )

            if let response = await dispatcher.waitForResponse(
                transactionID: transactionID,
                timeoutSeconds: timeout
            ) {
                // Success - send TRel and return
                if exactlyOnce {
                    Task { try? await self.sendTRel(destination: destination, transactionID: transactionID) }
                }
                return response
            }

            logger.warning("ATP timeout after \(timeout.fixed(1))s (attempt \(attempt + 1)/\(retryPolicy.totalAttempts))")
            // The responder may have a new hardware address (a restarted
            // Mac on the same node): verify the mapping before retrying.
            await dispatcher.deliveryFailed(to: destination)
        }

        throw ATPResponseTimeout(attempts: retryPolicy.totalAttempts)
    }

    func sendRequestWithoutWait(
        destination: AppleTalkAddress,
        userBytes: UInt32,
        payload: Data,
        exactlyOnce: Bool = true
    ) async throws -> UInt16 {
        let transactionID = tidGenerator.next()
        let ctrl = ATPPacketBuilder.requestControlByte(exactlyOnce: exactlyOnce)
        // Lengths only: a request payload may be an AFP command block that
        // carries a password (FPLogin, FPLoginCont, FPOpenVol).
        logger.debug("TX TReq: dst=\(destination.network).\(destination.node):\(destination.socket) ctrl=0x\(ctrl.hex(2)) TID=0x\(transactionID.hex(4)) ub=0x\(userBytes.hex(8)) payload=\(payload.count) bytes")

        let packet = ATPPacketBuilder.requestPacket(
            transactionID: transactionID,
            userBytes: userBytes,
            payload: payload,
            exactlyOnce: exactlyOnce
        )

        try await dispatcher.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: ATPConstants.protocolType,
            payload: packet
        )
        return transactionID
    }

    /// Send `payload` as a transaction response, split into packets of at
    /// most `ATPPacketBuilder.maxUserData` bytes with ascending sequence
    /// numbers and EOM on the last. An empty payload is one empty packet.
    func sendResponsePackets(
        destination: AppleTalkAddress,
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data
    ) async throws {
        let size = ATPPacketBuilder.maxUserData
        let count = max(1, (payload.count + size - 1) / size)
        for sequence in 0..<count {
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
