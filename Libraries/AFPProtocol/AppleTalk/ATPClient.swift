import BinaryParsing
import Foundation
import AppleTalkCore
import Logging
import Utilities

public struct ATPResponse: Sendable {
    public let userBytes: UInt32
    public let payload: Data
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
        timeoutSeconds: Double = 10.0  // Kept for API compatibility, internally uses retry logic
    ) async throws -> ATPResponse {
        // Retry with shorter timeouts instead of single long timeout
        // Use 1s base timeout - Classic Mac should respond quickly to single requests
        let maxRetries = 3
        let baseTimeout: Double = 1.0

        // Use single transaction ID for all retries (XO semantics ensure idempotency)
        let transactionID = tidGenerator.next()
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: transactionID,
            userBytes: userBytes,
            payload: payload,
            exactlyOnce: exactlyOnce
        )
        let ctrl = packet[0]

        for attempt in 0..<maxRetries {
            logger.debug("TX: DDP type=3(ATP) dst=\(destination.node):\(destination.socket) src=\(sourceSocket)\(attempt > 0 ? " (retry \(attempt))" : "")")
            logger.trace("  ATP: ctrl=0x\(String(format: "%02X", ctrl)) TID=0x\(String(format: "%04X", transactionID)) ub=0x\(String(format: "%08X", userBytes))")

            try await dispatcher.sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: ATPConstants.protocolType,
                payload: packet
            )

            // Increasing timeouts: 1s, 2s, 3s
            let timeout = baseTimeout * Double(attempt + 1)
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

            logger.warning("ATP timeout after \(String(format: "%.1f", timeout))s (attempt \(attempt + 1)/\(maxRetries + 1))")
        }

        // Final attempt with longer timeout
        logger.debug("TX: DDP type=3(ATP) dst=\(destination.node):\(destination.socket) src=\(sourceSocket) (final attempt)")
        try await dispatcher.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: ATPConstants.protocolType,
            payload: packet
        )

        guard let response = await dispatcher.waitForResponse(
            transactionID: transactionID,
            timeoutSeconds: 5.0
        ) else {
            throw AFPError.protocolError("ATP response timeout after \(maxRetries + 1) attempts")
        }

        if exactlyOnce {
            Task { try? await self.sendTRel(destination: destination, transactionID: transactionID) }
        }
        return response
    }

    func sendRequestWithoutWait(
        destination: AppleTalkAddress,
        userBytes: UInt32,
        payload: Data,
        exactlyOnce: Bool = true
    ) async throws -> UInt16 {
        let transactionID = tidGenerator.next()
        let ctrl = ATPPacketBuilder.requestControlByte(exactlyOnce: exactlyOnce)
        logger.debug("TX TReq: dst=\(destination.network).\(destination.node):\(destination.socket) ctrl=0x\(String(format: "%02X", ctrl)) TID=0x\(String(format: "%04X", transactionID)) ub=0x\(String(format: "%08X", userBytes))")
        logger.debug("  payload (\(payload.count) bytes): \(payload.hexString(maxBytes: 20))")

        let packet = ATPPacketBuilder.requestPacket(
            transactionID: transactionID,
            userBytes: userBytes,
            payload: payload,
            exactlyOnce: exactlyOnce
        )

        // Log the full ATP packet for debugging
        logger.debug("  ATP packet (\(packet.count) bytes): \(packet.hexString())")

        try await dispatcher.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: ATPConstants.protocolType,
            payload: packet
        )
        return transactionID
    }

    func sendResponse(
        destination: AppleTalkAddress,
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data,
        endOfMessage: Bool = true
    ) async throws {
        // Use ATPPacketBuilder for response construction (no code duplication)
        let control = ATPPacketBuilder.responseControlByte(endOfMessage: endOfMessage)
        let header = ATPPacketBuilder.header(control: control, bitmapOrSeq: 0, transactionID: transactionID, userBytes: userBytes)
        var packet = Data()
        packet.append(header)
        packet.append(payload)

        // Detailed logging for debugging WriteContinue response
        logger.debug("TX TResp: dst=\(destination.network).\(destination.node):\(destination.socket) ctrl=0x\(String(format: "%02X", control)) TID=0x\(String(format: "%04X", transactionID)) ub=0x\(String(format: "%08X", userBytes))")
        logger.debug("  ATP header: \(header.hexString())")
        logger.debug("  payload (\(payload.count) bytes): \(payload.hexString(maxBytes: 40))")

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
        logger.trace("TX: TRel TID=0x\(String(format: "%04X", transactionID)) to \(destination.node):\(destination.socket)")
        try await dispatcher.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: ATPConstants.protocolType,
            payload: packet
        )
    }

}

/// DDP protocol type for ATP - not in ATPPacketBuilder since it's a DDP layer concept
enum ATPConstants {
    static let protocolType: UInt8 = 0x03
}

enum AEPConstants {
    static let protocolType: UInt8 = 0x04  // DDP type for AEP
    static let echoerSocket: UInt8 = 4     // Well-known Echoer socket
    static let echoRequest: UInt8 = 1      // AEP function: Echo Request
    static let echoReply: UInt8 = 2        // AEP function: Echo Reply
}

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
