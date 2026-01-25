import BinaryParsing
import Foundation
import AppleTalkCore
import Logging

public struct ATPResponse: Sendable {
    public let userBytes: UInt32
    public let payload: Data
}

actor ATPClient {
    private let logger = Logger(label: "com.classicshare.atp")
    private let dispatcher: AppleTalkPacketDispatcher
    private let sourceSocket: UInt8
    private var nextTransactionID: UInt16

    init(dispatcher: AppleTalkPacketDispatcher, sourceSocket: UInt8) {
        self.dispatcher = dispatcher
        self.sourceSocket = sourceSocket
        // Start with random TID to avoid conflicts with cached responses from previous connections
        self.nextTransactionID = UInt16.random(in: 1...65535)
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
        let transactionID = nextTransaction()
        let packet = buildRequestPacket(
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
        let transactionID = nextTransaction()
        let ctrl = ATPConstants.requestControl(exactlyOnce: exactlyOnce)
        logger.debug("TX TReq: dst=\(destination.network).\(destination.node):\(destination.socket) ctrl=0x\(String(format: "%02X", ctrl)) TID=0x\(String(format: "%04X", transactionID)) ub=0x\(String(format: "%08X", userBytes))")
        let payloadHex = payload.prefix(20).map { String(format: "%02X", $0) }.joined(separator: " ")
        logger.debug("  payload (\(payload.count) bytes): \(payloadHex)\(payload.count > 20 ? "..." : "")")

        let packet = buildRequestPacket(
            transactionID: transactionID,
            userBytes: userBytes,
            payload: payload,
            exactlyOnce: exactlyOnce
        )

        // Log the full ATP packet for debugging
        let packetHex = packet.map { String(format: "%02X", $0) }.joined(separator: " ")
        logger.debug("  ATP packet (\(packet.count) bytes): \(packetHex)")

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
        var control = ATPConstants.responseControl
        if endOfMessage {
            control |= ATPConstants.endOfMessageBit
        }
        let header = buildHeader(control: control, bitmapOrSeq: 0, transactionID: transactionID, userBytes: userBytes)
        var packet = Data()
        packet.append(header)
        packet.append(payload)

        // Detailed logging for debugging WriteContinue response
        let headerHex = header.map { String(format: "%02X", $0) }.joined(separator: " ")
        let payloadHex = payload.prefix(40).map { String(format: "%02X", $0) }.joined(separator: " ")
        logger.debug("TX TResp: dst=\(destination.network).\(destination.node):\(destination.socket) ctrl=0x\(String(format: "%02X", control)) TID=0x\(String(format: "%04X", transactionID)) ub=0x\(String(format: "%08X", userBytes))")
        logger.debug("  ATP header: \(headerHex)")
        logger.debug("  payload (\(payload.count) bytes): \(payloadHex)\(payload.count > 40 ? "..." : "")")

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
        let header = buildHeader(
            control: ATPConstants.releaseControl,
            bitmapOrSeq: 0,
            transactionID: transactionID,
            userBytes: 0
        )
        logger.trace("TX: TRel TID=0x\(String(format: "%04X", transactionID)) to \(destination.node):\(destination.socket)")
        try await dispatcher.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: ATPConstants.protocolType,
            payload: header
        )
    }

    private func buildRequestPacket(
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data,
        exactlyOnce: Bool
    ) -> Data {
        // NOTE: Do NOT set EOM bit on TReq - EOM is for TResp only.
        // Mac OS 9 sends TReq with ctrl=0x60 (TReq+XO), not 0x70 (TReq+XO+EOM).
        // Use bitmapAll (0xFF) to request up to 8 packets, allowing responses > 578 bytes
        let header = buildHeader(
            control: ATPConstants.requestControl(exactlyOnce: exactlyOnce),
            bitmapOrSeq: ATPConstants.bitmapAll,
            transactionID: transactionID,
            userBytes: userBytes
        )
        var packet = Data()
        packet.append(header)
        packet.append(payload)
        return packet
    }

    private func buildHeader(control: UInt8, bitmapOrSeq: UInt8, transactionID: UInt16, userBytes: UInt32) -> Data {
        var header = Data(capacity: ATPConstants.headerSize)
        header.append(control)
        header.append(bitmapOrSeq)
        header.append(UInt8((transactionID >> 8) & 0xFF))
        header.append(UInt8(transactionID & 0xFF))
        header.append(UInt8((userBytes >> 24) & 0xFF))
        header.append(UInt8((userBytes >> 16) & 0xFF))
        header.append(UInt8((userBytes >> 8) & 0xFF))
        header.append(UInt8(userBytes & 0xFF))
        return header
    }

    private func nextTransaction() -> UInt16 {
        let tid = nextTransactionID
        nextTransactionID &+= 1
        if nextTransactionID == 0 {
            nextTransactionID = 1
        }
        return tid
    }
}

enum ATPConstants {
    static let protocolType: UInt8 = 0x03
    static let headerSize = 8
    static let requestControl: UInt8 = 0x40
    static let responseControl: UInt8 = 0x80
    static let releaseControl: UInt8 = 0xC0  // TRel - Transaction Release
    static let controlMask: UInt8 = 0xC0
    static let exactlyOnceBit: UInt8 = 0x20
    static let endOfMessageBit: UInt8 = 0x10
    static let bitmapSingle: UInt8 = 0x01  // Request only packet 0
    static let bitmapAll: UInt8 = 0xFF     // Request all 8 packets
    static let maxUserData: Int = 578      // Maximum user data per ATP packet

    static func requestControl(exactlyOnce: Bool) -> UInt8 {
        requestControl | (exactlyOnce ? exactlyOnceBit : 0)
    }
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
        guard data.count >= ATPConstants.headerSize else { return nil }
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
