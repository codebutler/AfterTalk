// DSIHeader.swift
// AFPProtocol
//
// Data Stream Interface (DSI) 16-byte TCP framing header parser and value type
// per Apple Filing Protocol (AFP) Specification (AFP 2.2 / 3.x, "AFP Over TCP / DSI").
//
// Wire layout (16 bytes, all multi-byte integers big-endian / network byte order):
// ```
// Offset  Size  Field
// 0       1     Flags       (0x00 = Request, 0x01 = Reply)
// 1       1     Command     (DSICommand: 1=CloseSession, 2=Command, 3=GetStatus,
//                            4=OpenSession, 5=Tickle, 6=Write, 8=Attention)
// 2       2     RequestID   (UInt16 BE: monotonically incremented per request, echoed in reply)
// 4       4     ErrorCode / WriteOffset (UInt32 BE: AFP Int32 error in replies,
//                            or AFP command header byte offset in DSIWrite requests)
// 8       4     TotalDataLength (UInt32 BE: byte count of payload following this 16-byte header)
// 12      4     Reserved    (UInt32 BE: must be 0x00000000)
// ```

public import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Parsed 16-byte Data Stream Interface (DSI) packet header used for AFP-over-TCP (TCP port 548)
/// per Apple Filing Protocol Specification (AFP 2.2 / 3.x, *DSI Packet Format*).
public struct DSIHeader: Sendable, Equatable {
    /// Byte 0: Packet direction flag (`0x00` = Request, `0x01` = Reply).
    public let flags: UInt8
    /// Byte 1: DSI command code (``DSICommand``: `DSICloseSession`, `DSICommand`, `DSIGetStatus`,
    /// `DSIOpenSession`, `DSITickle`, `DSIWrite`, or `DSIAttention`).
    public let command: DSICommand
    /// Bytes 2–3: 16-bit big-endian request identifier echoed verbatim in the matching reply.
    public let requestID: UInt16
    /// Bytes 4–7: Dual-purpose 32-bit big-endian field — carries signed AFP `Int32` result code in
    /// DSI replies (`flags == 0x01`), or the AFP command-block byte offset in `DSIWrite` requests.
    public let errorCode: UInt32
    /// Bytes 8–11: 32-bit big-endian byte length of the DSI payload immediately following byte 15.
    public let totalLength: UInt32
    /// Bytes 12–15: 32-bit reserved field (always `0` on the wire).
    public let reserved: UInt32

    /// True if `flags == 0x00` (client or server-initiated DSI Request).
    public var isRequest: Bool { flags == 0x00 }
    /// True if `flags == 0x01` (DSI Reply).
    public var isReply: Bool { flags == 0x01 }

    /// Fixed size of a DSI packet header in bytes (`16`).
    public static let size = 16

    /// Parse a 16-byte DSI header from raw network bytes.
    /// Throws ``DSIError/invalidHeader`` if fewer than 16 bytes or invalid flags, or
    /// ``DSIError/unknownCommand(_:)`` if byte 1 is not a known ``DSICommand``.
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

    /// Parse a 16-byte DSI header sequentially from a `swift-binary-parsing` `ParserSpan`.
    public init(parsing input: inout ParserSpan) throws {
        // Byte 0: Flags — AFP/DSI spec permits only 0x00 (Request) or 0x01 (Reply).
        let parsedFlags = try UInt8(parsing: &input)
        guard parsedFlags == 0x00 || parsedFlags == 0x01 else {
            throw DSIError.invalidHeader
        }
        self.flags = parsedFlags

        // Byte 1: DSI Command code (1..6, 8).
        let commandByte = try UInt8(parsing: &input)
        guard let cmd = DSICommand(rawValue: commandByte) else {
            throw DSIError.unknownCommand(commandByte)
        }
        self.command = cmd

        // Bytes 2..15: big-endian RequestID (2B), ErrorCode/DataOffset (4B), TotalDataLength (4B), Reserved (4B).
        self.requestID = try UInt16(parsingBigEndian: &input)
        self.errorCode = try UInt32(parsingBigEndian: &input)
        self.totalLength = try UInt32(parsingBigEndian: &input)
        self.reserved = try UInt32(parsingBigEndian: &input)
    }

    /// Memberwise initializer for constructing outbound DSI request/reply headers.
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
