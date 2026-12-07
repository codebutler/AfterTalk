// DSIHeader.swift
// AfterTalk
//
// DSI header parsing for the Data Stream Interface protocol

import BinaryParsing
#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Parsed DSI header (16 bytes)
public struct DSIHeader: Sendable, Equatable {
    public let flags: UInt8
    public let command: DSICommand
    public let requestID: UInt16
    public let errorCode: UInt32      // Also used as write offset for write requests
    public let totalLength: UInt32
    public let reserved: UInt32

    public var isRequest: Bool { flags == 0x00 }
    public var isReply: Bool { flags == 0x01 }

    /// Size of DSI header in bytes
    public static let size = 16

    /// Parse from raw data
    public init(data: Data) throws {
        guard data.count >= DSIHeader.size else {
            throw DSIError.invalidHeader
        }

        do {
            self = try data.withParserSpan { span in
                try DSIHeader(parsing: &span)
            }
        } catch let error as DSIError {
            throw error
        } catch {
            throw DSIError.invalidHeader
        }
    }

    /// Parse from a ParserSpan (swift-binary-parsing)
    public init(parsing input: inout ParserSpan) throws {
        let parsedFlags = try UInt8(parsing: &input)
        // Per AFP/DSI spec, flags byte MUST be 0x00 (request) or 0x01 (reply)
        guard parsedFlags == 0x00 || parsedFlags == 0x01 else {
            throw DSIError.invalidHeader
        }
        self.flags = parsedFlags

        let commandByte = try UInt8(parsing: &input)
        guard let cmd = DSICommand(rawValue: commandByte) else {
            throw DSIError.unknownCommand(commandByte)
        }
        self.command = cmd

        self.requestID = try UInt16(parsingBigEndian: &input)
        self.errorCode = try UInt32(parsingBigEndian: &input)
        self.totalLength = try UInt32(parsingBigEndian: &input)
        self.reserved = try UInt32(parsingBigEndian: &input)
    }

    /// Memberwise initializer for building headers programmatically
    public init(
        flags: UInt8,
        command: DSICommand,
        requestID: UInt16,
        errorCode: UInt32,
        totalLength: UInt32,
        reserved: UInt32 = 0
    ) {
        self.flags = flags
        self.command = command
        self.requestID = requestID
        self.errorCode = errorCode
        self.totalLength = totalLength
        self.reserved = reserved
    }
}
