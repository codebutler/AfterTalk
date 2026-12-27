// DSIPacketBuilder.swift
// AfterTalk
//
// Pure functions for building DSI protocol packets
// These functions are network-independent and fully testable

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Pure functions for building DSI packets
public enum DSIPacketBuilder {

    // MARK: - Header Construction

    /// Build a DSI header (16 bytes)
    /// - Parameters:
    ///   - flags: 0x00 for request, 0x01 for reply
    ///   - command: DSI command code
    ///   - requestID: Request identifier
    ///   - errorOrOffset: Error code (for replies) or write offset (for write requests)
    ///   - payloadLength: Length of payload following the header
    /// - Returns: 16-byte header data
    public static func header(
        flags: UInt8,
        command: DSICommand,
        requestID: UInt16,
        errorOrOffset: UInt32,
        payloadLength: UInt32
    ) -> Data {
        var header = Data(capacity: DSIHeader.size)
        header.append(flags)
        header.append(command.rawValue)
        header.append(contentsOf: requestID.bigEndianBytes)
        header.append(contentsOf: errorOrOffset.bigEndianBytes)
        header.append(contentsOf: payloadLength.bigEndianBytes)
        header.append(contentsOf: UInt32(0).bigEndianBytes)  // Reserved
        return header
    }

    /// Build a request header (flags = 0x00)
    public static func requestHeader(
        command: DSICommand,
        requestID: UInt16,
        writeOffset: UInt32 = 0,
        payloadLength: UInt32
    ) -> Data {
        return header(
            flags: 0x00,
            command: command,
            requestID: requestID,
            errorOrOffset: writeOffset,
            payloadLength: payloadLength
        )
    }

    /// Build a reply header (flags = 0x01)
    public static func replyHeader(
        command: DSICommand,
        requestID: UInt16,
        errorCode: UInt32,
        payloadLength: UInt32
    ) -> Data {
        return header(
            flags: 0x01,
            command: command,
            requestID: requestID,
            errorOrOffset: errorCode,
            payloadLength: payloadLength
        )
    }

    // MARK: - Open Session Options

    /// Build OpenSession options payload
    /// - Parameter requestedQuantum: Requested attention quantum size (typically 1024)
    /// - Returns: Options data with type-length-value encoding
    public static func openSessionOptions(requestedQuantum: UInt32 = 1024) -> Data {
        var options = Data()

        // Option 0x01: Request Attention Quantum
        options.append(0x01)                                      // Option type
        options.append(0x04)                                      // Option length
        options.append(contentsOf: requestedQuantum.bigEndianBytes)   // Requested quantum

        return options
    }

    // MARK: - Complete Packets

    /// Build a complete DSI command packet (header + payload)
    /// - Parameters:
    ///   - requestID: Request identifier
    ///   - command: DSI command
    ///   - payload: Command payload
    /// - Returns: Complete packet data
    public static func commandPacket(
        requestID: UInt16,
        command: DSICommand,
        payload: Data
    ) -> Data {
        var packet = requestHeader(
            command: command,
            requestID: requestID,
            payloadLength: UInt32(payload.count)
        )
        packet.append(payload)
        return packet
    }

    /// Build an OpenSession packet
    public static func openSessionPacket(requestID: UInt16, requestedQuantum: UInt32 = 1024) -> Data {
        let options = openSessionOptions(requestedQuantum: requestedQuantum)
        return commandPacket(requestID: requestID, command: .openSession, payload: options)
    }

    /// Build a Tickle packet (no payload)
    public static func ticklePacket(requestID: UInt16) -> Data {
        return requestHeader(
            command: .tickle,
            requestID: requestID,
            payloadLength: 0
        )
    }

    /// Build a CloseSession packet (no payload)
    public static func closeSessionPacket(requestID: UInt16 = 0) -> Data {
        return requestHeader(
            command: .closeSession,
            requestID: requestID,
            payloadLength: 0
        )
    }

    /// Build a 16-byte `DSIAttention` reply packet (`flags=0x01, cmd=0x08, reqID=serverReqID,
    /// err=0, len=0, reserved=0`).
    ///
    /// Verified from AppleShare Client 3.8.8 (`AppleShare` `mDog 128` `AppleShareCFM`,
    /// `TSession::DoSendAttnReply @ 10003724` & `TSession::DoReadPacket @ 10000c10`):
    /// authentic Classic Mac OS clients immediately send this 16-byte DSI Reply upon receiving
    /// a server-initiated `DSIAttention` request (`flags=0x00, cmd=0x08`).
    public static func attentionReplyPacket(requestID: UInt16) -> Data {
        return replyHeader(
            command: .attention,
            requestID: requestID,
            errorCode: 0,
            payloadLength: 0
        )
    }

    /// Build a 16-byte `DSICloseSession` reply packet (`flags=0x01, cmd=0x01, reqID=serverReqID,
    /// err=0, len=0, reserved=0`).
    ///
    /// Verified from AppleShare Client 3.8.8 (`AppleShare` `mDog 128` `AppleShareCFM`,
    /// `TSession::DoReadPacket @ 10000c10` → `DoSendCloseReply`): authentic Classic Mac OS
    /// clients immediately send this 16-byte DSI Reply upon receiving a server-initiated
    /// `DSICloseSession` request (`flags=0x00, cmd=0x01`).
    public static func closeSessionReplyPacket(requestID: UInt16) -> Data {
        return replyHeader(
            command: .closeSession,
            requestID: requestID,
            errorCode: 0,
            payloadLength: 0
        )
    }

    /// Build a GetStatus packet (no payload)
    public static func getStatusPacket(requestID: UInt16) -> Data {
        return requestHeader(
            command: .getStatus,
            requestID: requestID,
            payloadLength: 0
        )
    }

    /// Build an AFP Command packet
    public static func afpCommandPacket(requestID: UInt16, afpPayload: Data) -> Data {
        return commandPacket(requestID: requestID, command: .command, payload: afpPayload)
    }

    /// Build a DSI Write packet
    /// - Parameters:
    ///   - requestID: Request identifier
    ///   - commandData: AFP command data (e.g., FPWrite command)
    ///   - writeData: Data to write
    /// - Returns: Complete DSI Write packet
    public static func writePacket(
        requestID: UInt16,
        commandData: Data,
        writeData: Data
    ) -> Data {
        var payload = Data()
        payload.append(commandData)
        payload.append(writeData)

        var packet = requestHeader(
            command: .write,
            requestID: requestID,
            writeOffset: UInt32(commandData.count),
            payloadLength: UInt32(payload.count)
        )
        packet.append(payload)
        return packet
    }
}
