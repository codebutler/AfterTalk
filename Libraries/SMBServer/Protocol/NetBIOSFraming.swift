// NetBIOSFraming.swift
// AfterTalk
//
// Pure functions for NetBIOS session message framing
// SMB2/3 uses NetBIOS session service framing over TCP
// These functions are network-independent and fully testable

import Foundation

/// NetBIOS session message types
public enum NetBIOSMessageType: UInt8, Sendable {
    case sessionMessage = 0x00
    case sessionRequest = 0x81
    case positiveResponse = 0x82
    case negativeResponse = 0x83
    case retargetResponse = 0x84
    case keepAlive = 0x85
}

/// Pure functions for parsing NetBIOS frames
public enum NetBIOSFrameParser {

    /// Parsed header result
    public struct Header: Sendable, Equatable {
        public let type: UInt8
        public let length: UInt32

        /// Message type as enum (if recognized)
        public var messageType: NetBIOSMessageType? {
            return NetBIOSMessageType(rawValue: type)
        }

        /// Check if this is an SMB message (type 0x00)
        public var isSMBMessage: Bool {
            return type == NetBIOSMessageType.sessionMessage.rawValue
        }

        /// Check if this is a keep-alive (type 0x85)
        public var isKeepAlive: Bool {
            return type == NetBIOSMessageType.keepAlive.rawValue
        }

        public init(type: UInt8, length: UInt32) {
            self.type = type
            self.length = length
        }
    }

    /// Header size in bytes (1 byte type + 3 bytes length)
    public static let headerSize = 4

    /// Maximum theoretical 24-bit message length in wire format
    public static let maxLength: UInt32 = 0x00FFFFFF

    /// Safe upper bound on accepted SMB frame payload size (4 MiB) to prevent OOM DoS
    public static let maxSafePayloadLength: UInt32 = 4 * 1024 * 1024

    /// Parse a NetBIOS header from data
    /// - Parameter data: At least 4 bytes of data
    /// - Returns: Parsed header, or nil if insufficient data
    public static func parseHeader(_ data: Data) -> Header? {
        guard data.count >= headerSize else {
            return nil
        }

        let type = data[data.startIndex]
        let byte1 = data[data.startIndex + 1]
        let byte2 = data[data.startIndex + 2]
        let byte3 = data[data.startIndex + 3]

        // Length is 3 bytes big-endian (24-bit)
        let length = (UInt32(byte1) << 16) | (UInt32(byte2) << 8) | UInt32(byte3)

        return Header(type: type, length: length)
    }

    /// Calculate total frame size (header + payload)
    public static func frameSize(payloadLength: UInt32) -> Int {
        return headerSize + Int(payloadLength)
    }

    /// Check if a complete frame is available in the buffer
    /// - Parameter buffer: Data buffer to check
    /// - Returns: (headerPresent, completeFrame) tuple
    public static func checkFrameAvailability(_ buffer: Data) -> (headerPresent: Bool, complete: Bool) {
        guard buffer.count >= headerSize else {
            return (false, false)
        }

        guard let header = parseHeader(buffer) else {
            return (false, false)
        }

        let totalNeeded = frameSize(payloadLength: header.length)
        return (true, buffer.count >= totalNeeded)
    }
}

/// Pure functions for encoding NetBIOS frames
public enum NetBIOSFrameEncoder {

    /// Encode a NetBIOS header
    /// - Parameters:
    ///   - messageType: Message type byte
    ///   - payloadLength: Length of the payload
    /// - Returns: 4-byte header data
    public static func encodeHeader(messageType: UInt8, payloadLength: Int) -> Data {
        var header = Data(capacity: 4)
        header.append(messageType)
        // Length is 3 bytes big-endian
        header.append(UInt8((payloadLength >> 16) & 0xFF))
        header.append(UInt8((payloadLength >> 8) & 0xFF))
        header.append(UInt8(payloadLength & 0xFF))
        return header
    }

    /// Encode an SMB session message header (type 0x00)
    /// - Parameter payloadLength: Length of the SMB payload
    /// - Returns: 4-byte header data
    public static func encodeSessionMessageHeader(payloadLength: Int) -> Data {
        return encodeHeader(
            messageType: NetBIOSMessageType.sessionMessage.rawValue,
            payloadLength: payloadLength
        )
    }

    /// Encode a keep-alive message (header only, no payload)
    /// - Returns: 4-byte keep-alive message
    public static func encodeKeepAlive() -> Data {
        return encodeHeader(
            messageType: NetBIOSMessageType.keepAlive.rawValue,
            payloadLength: 0
        )
    }

    /// Encode a complete SMB message frame (header + payload)
    /// - Parameter payload: SMB message payload
    /// - Returns: Complete framed message
    public static func encodeFrame(payload: Data) -> Data {
        var frame = encodeSessionMessageHeader(payloadLength: payload.count)
        frame.append(payload)
        return frame
    }
}

/// Accumulates incoming data and extracts complete NetBIOS frames
public struct NetBIOSFramer: Sendable {
    private var buffer: Data

    /// Result of extracting a frame
    public enum ExtractionResult: Sendable, Equatable {
        /// A complete frame was extracted
        case frame(type: UInt8, payload: Data)
        /// Need more data
        case needMoreData
        /// Keep-alive received (no payload)
        case keepAlive
    }

    public init() {
        self.buffer = Data()
    }

    /// Feed incoming data into the framer
    /// - Parameter data: New data received
    public mutating func feed(_ data: Data) {
        buffer.append(data)
    }

    /// Try to extract the next complete frame
    /// - Returns: Extraction result
    public mutating func extractFrame() -> ExtractionResult {
        guard buffer.count >= NetBIOSFrameParser.headerSize else {
            return .needMoreData
        }

        guard let header = NetBIOSFrameParser.parseHeader(buffer) else {
            return .needMoreData
        }

        // Handle keep-alive (has zero length)
        if header.isKeepAlive {
            buffer.removeFirst(NetBIOSFrameParser.headerSize)
            return .keepAlive
        }

        let totalNeeded = NetBIOSFrameParser.frameSize(payloadLength: header.length)
        guard buffer.count >= totalNeeded else {
            return .needMoreData
        }

        // Extract payload
        let payloadStart = buffer.startIndex + NetBIOSFrameParser.headerSize
        let payloadEnd = buffer.startIndex + totalNeeded
        let payload = Data(buffer[payloadStart..<payloadEnd])

        // Remove processed data
        buffer.removeFirst(totalNeeded)

        return .frame(type: header.type, payload: payload)
    }

    /// Extract all complete frames
    /// - Returns: Array of extraction results
    public mutating func extractAllFrames() -> [ExtractionResult] {
        var results: [ExtractionResult] = []

        while true {
            let result = extractFrame()
            switch result {
            case .needMoreData:
                return results
            case .frame, .keepAlive:
                results.append(result)
            }
        }
    }

    /// Current buffer size (for diagnostics)
    public var pendingBytes: Int {
        return buffer.count
    }

    /// Reset the framer
    public mutating func reset() {
        buffer.removeAll()
    }
}
