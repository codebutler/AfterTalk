// PAPWire.swift
// PAPProtocol
//
// Printer Access Protocol (PAP) wire constants, ATP framing, and packet
// builders/parsers per Inside AppleTalk, 2nd Ed., Chapter 10 (pp. 10-1 to 10-21).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import AppleTalkCore
import Utilities

// MARK: - Protocol Constants

public enum PAPConstants {
    /// NBP entity type advertised by PostScript printers and spoolers.
    public static let nbpType = "LaserWriter"
    /// PAP rides inside ATP (DDP protocol type 3).
    public static let ddpProtocolType: UInt8 = DDPConstants.protocolATP
    /// Fixed ATP header size (control, bitmap/seq, 2-byte TID, 4 user bytes).
    public static let atpHeaderSize = 8
    /// PAP caps each Data TResp payload at 512 bytes (NOT ATP's 578-byte limit).
    public static let maxPacketDataSize = 512
    /// Minimum flow quantum (1 x 512B = 512B).
    public static let minFlowQuantum: UInt8 = 1
    /// Maximum flow quantum (8 x 512B = 4096B).
    public static let maxFlowQuantum: UInt8 = 8
    /// Default LaserWriter flow quantum (8 packets = 4096B).
    public static let defaultFlowQuantum: UInt8 = 8
    /// Maximum status string length (1-byte Pascal length).
    public static let maxStatusStringLength = 255
    /// Standard OpenConn ATP retry count (Ch. 10 p. 10-7).
    public static let openConnRetryCount = 5
    /// Standard OpenConn ATP retry interval (2s).
    public static let openConnRetryInterval: Duration = .seconds(2)
    /// Standard wait before retrying OpenConn after PrinterBusy (~2s).
    public static let printerBusyRetryInterval: Duration = .seconds(2)
    /// Standard server arbitration window (2s, Ch. 10 p. 10-6).
    public static let arbitrationDuration: Duration = .seconds(2)
    /// Standard SendData retry interval (15s, Ch. 10 p. 10-11).
    public static let sendDataRetryInterval: Duration = .seconds(15)
    /// Standard Tickle interval (60s, half of connection timeout).
    public static let tickleInterval: Duration = .seconds(60)
    /// Standard half-open connection timeout (120s, Ch. 10 p. 10-14).
    public static let connectionTimeout: Duration = .seconds(120)
    /// Default SLS socket used when running standalone without AppleTalkNode.
    public static let defaultSLSSocket: UInt8 = 251
}

/// Configurable PAP protocol timers (defaults match Inside AppleTalk Ch. 10;
/// tests may use shorter durations for fast deterministic verification).
public struct PAPTiming: Sendable, Equatable {
    public var openConnRetryInterval: Duration
    public var printerBusyRetryInterval: Duration
    public var arbitrationDuration: Duration
    public var sendDataRetryInterval: Duration
    public var tickleInterval: Duration
    public var connectionTimeout: Duration
    public var statusTimeout: Duration
    public var statusRetryInterval: Duration
    public var closeTimeout: Duration

    public init(
        openConnRetryInterval: Duration = PAPConstants.openConnRetryInterval,
        printerBusyRetryInterval: Duration = PAPConstants.printerBusyRetryInterval,
        arbitrationDuration: Duration = PAPConstants.arbitrationDuration,
        sendDataRetryInterval: Duration = PAPConstants.sendDataRetryInterval,
        tickleInterval: Duration = PAPConstants.tickleInterval,
        connectionTimeout: Duration = PAPConstants.connectionTimeout,
        statusTimeout: Duration = .seconds(3),
        statusRetryInterval: Duration = .seconds(1),
        closeTimeout: Duration = .milliseconds(800)
    ) {
        self.openConnRetryInterval = openConnRetryInterval
        self.printerBusyRetryInterval = printerBusyRetryInterval
        self.arbitrationDuration = arbitrationDuration
        self.sendDataRetryInterval = sendDataRetryInterval
        self.tickleInterval = tickleInterval
        self.connectionTimeout = connectionTimeout
        self.statusTimeout = statusTimeout
        self.statusRetryInterval = statusRetryInterval
        self.closeTimeout = closeTimeout
    }

    public static let standard = PAPTiming()
}

// MARK: - PAP Function & Result Codes

public enum PAPFunction: UInt8, Sendable, Equatable, CaseIterable {
    case openConn = 1
    case openConnReply = 2
    case sendData = 3
    case data = 4
    case tickle = 5
    case closeConn = 6
    case closeConnReply = 7
    case sendStatus = 8
    case status = 9
}

public enum PAPResultCode: UInt16, Sendable, Equatable {
    case noError = 0x0000
    case printerBusy = 0xFFFF
}

// MARK: - ATP Control Helpers

public enum PAPATPControl {
    public static let tReq: UInt8 = 0x40
    public static let tResp: UInt8 = 0x80
    public static let tRel: UInt8 = 0xC0
    public static let functionMask: UInt8 = 0xC0
    public static let xoBit: UInt8 = 0x20
    public static let eomBit: UInt8 = 0x10
    public static let stsBit: UInt8 = 0x08

    public static func requestControl(exactlyOnce: Bool) -> UInt8 {
        tReq | (exactlyOnce ? xoBit : 0)
    }

    public static func responseControl(endOfMessage: Bool) -> UInt8 {
        tResp | (endOfMessage ? eomBit : 0)
    }

    public static func releaseControl() -> UInt8 {
        tRel
    }

    /// Clamp a flow quantum to 1...8.
    public static func clampFlowQuantum(_ quantum: UInt8) -> UInt8 {
        max(PAPConstants.minFlowQuantum, min(PAPConstants.maxFlowQuantum, quantum))
    }

    /// Build the ATP expected-response bitmap for a PAP flow quantum (`1..8`).
    /// For example, quantum 8 -> `0xFF`, quantum 1 -> `0x01`, quantum 4 -> `0x0F`.
    public static func bitmap(forFlowQuantum quantum: UInt8) -> UInt8 {
        let q = Int(clampFlowQuantum(quantum))
        return UInt8((1 << q) - 1)
    }
}

// MARK: - Sequence Numbering

public enum PAPSequenceNumber {
    /// Increment a PAP SendData sequence number: 1..65535, wrapping 65535 -> 1 (never 0).
    public static func next(after current: UInt16) -> UInt16 {
        if current == 0 || current == UInt16.max {
            return 1
        }
        return current &+ 1
    }

    /// Per Inside AppleTalk Ch. 10 p. 10-11:
    /// Sequence number 0 indicates an unsequenced legacy sender and is always accepted.
    /// Otherwise, incoming must match the next expected sequence number.
    public static func isAccepted(incoming: UInt16, expected: UInt16) -> Bool {
        if incoming == 0 {
            return true
        }
        return incoming == expected
    }
}

// MARK: - ATP Envelope

public struct PAPATPHeader: Equatable, Sendable {
    public let control: UInt8
    public let bitmapOrSeq: UInt8
    public let transactionID: UInt16
    public let userByte0: UInt8
    public let userByte1: UInt8
    public let userByte2: UInt8
    public let userByte3: UInt8
    public let payload: Data

    public init(
        control: UInt8,
        bitmapOrSeq: UInt8,
        transactionID: UInt16,
        userBytes: (UInt8, UInt8, UInt8, UInt8),
        payload: Data = Data()
    ) {
        self.control = control
        self.bitmapOrSeq = bitmapOrSeq
        self.transactionID = transactionID
        self.userByte0 = userBytes.0
        self.userByte1 = userBytes.1
        self.userByte2 = userBytes.2
        self.userByte3 = userBytes.3
        self.payload = payload
    }

    public var isRequest: Bool { (control & PAPATPControl.functionMask) == PAPATPControl.tReq }
    public var isResponse: Bool { (control & PAPATPControl.functionMask) == PAPATPControl.tResp }
    public var isRelease: Bool { (control & PAPATPControl.functionMask) == PAPATPControl.tRel }
    public var isExactlyOnce: Bool { (control & PAPATPControl.xoBit) != 0 }
    public var isEndOfMessage: Bool { (control & PAPATPControl.eomBit) != 0 }

    /// PAP ConnID is always ATP user byte 0 (0 for SendStatus/Status).
    public var connID: UInt8 { userByte0 }
    /// PAP Function code is always ATP user byte 1.
    public var papFunction: PAPFunction? { PAPFunction(rawValue: userByte1) }

    public func encode() -> Data {
        var out = Data(capacity: PAPConstants.atpHeaderSize + payload.count)
        out.append(control)
        out.append(bitmapOrSeq)
        out.append(UInt8((transactionID >> 8) & 0xFF))
        out.append(UInt8(transactionID & 0xFF))
        out.append(userByte0)
        out.append(userByte1)
        out.append(userByte2)
        out.append(userByte3)
        out.append(payload)
        return out
    }

    public static func parse(_ data: Data) -> PAPATPHeader? {
        guard data.count >= PAPConstants.atpHeaderSize else { return nil }
        let s = data.startIndex
        let control = data[s]
        let bitmapOrSeq = data[s + 1]
        let tid = (UInt16(data[s + 2]) << 8) | UInt16(data[s + 3])
        let u0 = data[s + 4]
        let u1 = data[s + 5]
        let u2 = data[s + 6]
        let u3 = data[s + 7]
        let body = data.count > PAPConstants.atpHeaderSize
            ? Data(data[(s + PAPConstants.atpHeaderSize)..<data.endIndex])
            : Data()
        return PAPATPHeader(
            control: control,
            bitmapOrSeq: bitmapOrSeq,
            transactionID: tid,
            userBytes: (u0, u1, u2, u3),
            payload: body
        )
    }
}

// MARK: - Parsed PAP Messages

public struct PAPOpenConnRequest: Equatable, Sendable {
    public let connID: UInt8
    public let workstationSocket: UInt8
    public let flowQuantum: UInt8
    public let waitTime: UInt16

    public init(connID: UInt8, workstationSocket: UInt8, flowQuantum: UInt8, waitTime: UInt16) {
        self.connID = connID
        self.workstationSocket = workstationSocket
        self.flowQuantum = flowQuantum
        self.waitTime = waitTime
    }
}

/// Parsed PAP `OpenConnReply` (Function 2, ATP TResp) payload per
/// *Inside AppleTalk, 2nd Ed.*, Ch. 10 (p. 10-8, Fig. 10-4).
///
/// Preserves both the MacRoman-decoded ``status`` string (used by LaserWriter and DeskWriter)
/// and the exact raw status payload bytes ``rawStatus`` (required for ImageWriter II/LQ 2-byte
/// binary hardware bitmasks tested via `_BitTst` in `PDEF 5` `FUN_0000137a`).
public struct PAPOpenConnReply: Equatable, Sendable {
    public let connID: UInt8
    public let serverSocket: UInt8
    public let flowQuantum: UInt8
    public let result: PAPResultCode
    public let status: String
    /// Exact raw bytes carried inside the Pascal-length-prefixed status field.
    public let rawStatus: Data

    public init(
        connID: UInt8,
        serverSocket: UInt8,
        flowQuantum: UInt8,
        result: PAPResultCode,
        status: String,
        rawStatus: Data? = nil
    ) {
        self.connID = connID
        self.serverSocket = serverSocket
        self.flowQuantum = flowQuantum
        self.result = result
        self.status = status
        self.rawStatus = rawStatus ?? Data(AppleTalkNameCodec.encode(status, maxBytes: PAPConstants.maxStatusStringLength))
    }
}

public struct PAPSendDataRequest: Equatable, Sendable {
    public let connID: UInt8
    public let sequenceNumber: UInt16
    public let bitmap: UInt8

    public init(connID: UInt8, sequenceNumber: UInt16, bitmap: UInt8) {
        self.connID = connID
        self.sequenceNumber = sequenceNumber
        self.bitmap = bitmap
    }
}

public struct PAPDataPacket: Equatable, Sendable {
    public let connID: UInt8
    public let sequenceIndex: UInt8
    public let eof: Bool
    public let endOfMessage: Bool
    public let payload: Data

    public init(connID: UInt8, sequenceIndex: UInt8, eof: Bool, endOfMessage: Bool, payload: Data) {
        self.connID = connID
        self.sequenceIndex = sequenceIndex
        self.eof = eof
        self.endOfMessage = endOfMessage
        self.payload = payload
    }
}

/// Parsed PAP `Status` (Function 9, connectionless ATP TResp) reply per
/// *Inside AppleTalk, 2nd Ed.*, Ch. 10 (p. 10-12).
///
/// Preserves both the MacRoman-decoded ``status`` string (LaserWriter, DeskWriter) and the
/// exact raw ``rawStatus`` bytes (ImageWriter II/LQ binary bitmask `[0x80, 0x00]` / `[0x80, 0x80]`).
public struct PAPStatusReply: Equatable, Sendable {
    public let status: String
    /// Exact raw bytes carried inside the Pascal-length-prefixed status field.
    public let rawStatus: Data

    public init(status: String, rawStatus: Data? = nil) {
        self.status = status
        self.rawStatus = rawStatus ?? Data(AppleTalkNameCodec.encode(status, maxBytes: PAPConstants.maxStatusStringLength))
    }
}

// MARK: - PAP Wire Builders & Parsers

public enum PAPWire {
    // MARK: Status Field (Pascal Length + MacRoman or Binary Bitmask)

    /// Encode a MacRoman PAP status string as `[length: UInt8][bytes...]`
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 10 p. 10-12).
    public static func encodePascalStatus(_ status: String) -> Data {
        let bytes = Data(AppleTalkNameCodec.encode(status, maxBytes: PAPConstants.maxStatusStringLength))
        return encodePascalStatusBytes(bytes)
    }

    /// Encode raw PAP status bytes (such as ImageWriter II/LQ 2-byte binary bitmasks from
    /// `PDEF 5` `FUN_0000137a`) as `[length: UInt8][rawBytes...]`, clamped to 255 bytes.
    public static func encodePascalStatusBytes(_ bytes: Data) -> Data {
        let bounded = bytes.count > PAPConstants.maxStatusStringLength
            ? bytes.prefix(PAPConstants.maxStatusStringLength)
            : bytes[...]
        var data = Data(capacity: 1 + bounded.count)
        data.append(UInt8(bounded.count))
        data.append(contentsOf: bounded)
        return data
    }

    /// Decode the raw bytes from a 1-byte Pascal-length-prefixed PAP status field.
    public static func decodePascalStatusBytes(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let s = data.startIndex
        let len = Int(data[s])
        guard 1 + len <= data.count else { return nil }
        return Data(data[(s + 1)..<(s + 1 + len)])
    }

    /// Decode a MacRoman string from a 1-byte Pascal-length-prefixed PAP status field.
    public static func decodePascalStatus(_ data: Data) -> String? {
        guard let raw = decodePascalStatusBytes(data) else { return nil }
        return AppleTalkNameCodec.decode(raw)
    }

    // MARK: OpenConn / OpenConnReply

    /// Build `OpenConn` (Function 1, TReq to SLS).
    /// U = [ConnID, 0x01, 0, 0], Data(4B) = [Rw (1B), FlowQuantum (1B), WaitTime (uint16 BE)].
    public static func buildOpenConn(
        transactionID: UInt16,
        connID: UInt8,
        workstationSocket: UInt8,
        flowQuantum: UInt8 = PAPConstants.defaultFlowQuantum,
        waitTime: UInt16 = 0,
        exactlyOnce: Bool = false
    ) -> Data {
        let q = PAPATPControl.clampFlowQuantum(flowQuantum)
        var payload = Data(capacity: 4)
        payload.append(workstationSocket)
        payload.append(q)
        payload.append(UInt8((waitTime >> 8) & 0xFF))
        payload.append(UInt8(waitTime & 0xFF))
        return PAPATPHeader(
            control: PAPATPControl.requestControl(exactlyOnce: exactlyOnce),
            bitmapOrSeq: 0x01,
            transactionID: transactionID,
            userBytes: (connID, PAPFunction.openConn.rawValue, 0, 0),
            payload: payload
        ).encode()
    }

    public static func parseOpenConn(_ header: PAPATPHeader) -> PAPOpenConnRequest? {
        guard header.isRequest,
              header.papFunction == .openConn,
              header.payload.count >= 4 else {
            return nil
        }
        let s = header.payload.startIndex
        let rw = header.payload[s]
        let q = header.payload[s + 1]
        let waitTime = (UInt16(header.payload[s + 2]) << 8) | UInt16(header.payload[s + 3])
        return PAPOpenConnRequest(
            connID: header.connID,
            workstationSocket: rw,
            flowQuantum: PAPATPControl.clampFlowQuantum(q),
            waitTime: waitTime
        )
    }

    /// Build `OpenConnReply` (Function 2, TResp) carrying a MacRoman status string.
    /// U = [ConnID, 0x02, 0, 0], Data = [Rs (1B), FlowQuantum (1B), Result (uint16 BE), PascalStatus].
    public static func buildOpenConnReply(
        transactionID: UInt16,
        connID: UInt8,
        serverSocket: UInt8,
        flowQuantum: UInt8 = PAPConstants.defaultFlowQuantum,
        result: PAPResultCode,
        status: String
    ) -> Data {
        buildOpenConnReply(
            transactionID: transactionID,
            connID: connID,
            serverSocket: serverSocket,
            flowQuantum: flowQuantum,
            result: result,
            statusBytes: Data(AppleTalkNameCodec.encode(status, maxBytes: PAPConstants.maxStatusStringLength))
        )
    }

    /// Build `OpenConnReply` (Function 2, TResp) carrying raw status bytes (used for
    /// ImageWriter II/LQ 2-byte binary status bitmasks per `PDEF 5` `FUN_0000137a` as well as
    /// ASCII/MacRoman status strings).
    public static func buildOpenConnReply(
        transactionID: UInt16,
        connID: UInt8,
        serverSocket: UInt8,
        flowQuantum: UInt8 = PAPConstants.defaultFlowQuantum,
        result: PAPResultCode,
        statusBytes: Data
    ) -> Data {
        let q = PAPATPControl.clampFlowQuantum(flowQuantum)
        let statusData = encodePascalStatusBytes(statusBytes)
        var payload = Data(capacity: 4 + statusData.count)
        payload.append(serverSocket)
        payload.append(q)
        payload.append(UInt8((result.rawValue >> 8) & 0xFF))
        payload.append(UInt8(result.rawValue & 0xFF))
        payload.append(statusData)
        return PAPATPHeader(
            control: PAPATPControl.responseControl(endOfMessage: true),
            bitmapOrSeq: 0,
            transactionID: transactionID,
            userBytes: (connID, PAPFunction.openConnReply.rawValue, 0, 0),
            payload: payload
        ).encode()
    }

    public static func parseOpenConnReply(_ header: PAPATPHeader) -> PAPOpenConnReply? {
        guard header.isResponse,
              header.papFunction == .openConnReply,
              header.payload.count >= 5 else {
            return nil
        }
        let s = header.payload.startIndex
        let rs = header.payload[s]
        let q = header.payload[s + 1]
        let rawResult = (UInt16(header.payload[s + 2]) << 8) | UInt16(header.payload[s + 3])
        guard let result = PAPResultCode(rawValue: rawResult) else {
            return nil
        }
        let statusSlice = Data(header.payload[(s + 4)..<header.payload.endIndex])
        guard let rawStatus = decodePascalStatusBytes(statusSlice) else {
            return nil
        }
        let status = AppleTalkNameCodec.decode(rawStatus)
        return PAPOpenConnReply(
            connID: header.connID,
            serverSocket: rs,
            flowQuantum: PAPATPControl.clampFlowQuantum(q),
            result: result,
            status: status,
            rawStatus: rawStatus
        )
    }

    // MARK: SendData / Data

    /// Build `SendData` (Function 3, TReq XO).
    /// U = [ConnID, 0x03, SeqNo_Hi, SeqNo_Lo], Data = 0B.
    public static func buildSendData(
        transactionID: UInt16,
        connID: UInt8,
        sequenceNumber: UInt16,
        flowQuantum: UInt8 = PAPConstants.defaultFlowQuantum,
        bitmapOverride: UInt8? = nil
    ) -> Data {
        let bitmap = bitmapOverride ?? PAPATPControl.bitmap(forFlowQuantum: flowQuantum)
        return PAPATPHeader(
            control: PAPATPControl.requestControl(exactlyOnce: true),
            bitmapOrSeq: bitmap,
            transactionID: transactionID,
            userBytes: (
                connID,
                PAPFunction.sendData.rawValue,
                UInt8((sequenceNumber >> 8) & 0xFF),
                UInt8(sequenceNumber & 0xFF)
            ),
            payload: Data()
        ).encode()
    }

    public static func parseSendData(_ header: PAPATPHeader) -> PAPSendDataRequest? {
        guard header.isRequest, header.papFunction == .sendData else {
            return nil
        }
        let seq = (UInt16(header.userByte2) << 8) | UInt16(header.userByte3)
        return PAPSendDataRequest(connID: header.connID, sequenceNumber: seq, bitmap: header.bitmapOrSeq)
    }

    /// Build `Data` TResp packets (Function 4), chunking `payload` into <= 512-byte packets.
    /// Sets ATP EOM on the final packet only. Supports 0-byte payload with `eof = true`.
    public static func buildDataPackets(
        transactionID: UInt16,
        connID: UInt8,
        payload: Data,
        eof: Bool,
        maxPackets: Int = Int(PAPConstants.maxFlowQuantum),
        bitmap: UInt8 = 0xFF
    ) -> [Data] {
        let packetCap = max(1, min(Int(PAPConstants.maxFlowQuantum), maxPackets))
        let maxTotal = packetCap * PAPConstants.maxPacketDataSize
        let bounded = payload.count > maxTotal ? payload.prefix(maxTotal) : payload[...]

        var chunks: [Data] = []
        if bounded.isEmpty {
            chunks.append(Data())
        } else {
            var cursor = bounded.startIndex
            while cursor < bounded.endIndex {
                let end = bounded.index(cursor, offsetBy: PAPConstants.maxPacketDataSize, limitedBy: bounded.endIndex)
                    ?? bounded.endIndex
                chunks.append(Data(bounded[cursor..<end]))
                cursor = end
            }
        }

        let eofByte: UInt8 = eof ? 0x01 : 0x00
        var packets: [Data] = []
        packets.reserveCapacity(chunks.count)
        for (index, chunk) in chunks.enumerated() {
            let bit = UInt8(1 << index)
            guard (bitmap & bit) != 0 else { continue }
            let isLast = (index == chunks.count - 1)
            packets.append(
                PAPATPHeader(
                    control: PAPATPControl.responseControl(endOfMessage: isLast),
                    bitmapOrSeq: UInt8(index),
                    transactionID: transactionID,
                    userBytes: (connID, PAPFunction.data.rawValue, eofByte, 0),
                    payload: chunk
                ).encode()
            )
        }
        return packets
    }

    public static func parseData(_ header: PAPATPHeader) -> PAPDataPacket? {
        guard header.isResponse,
              header.papFunction == .data,
              header.bitmapOrSeq < PAPConstants.maxFlowQuantum,
              header.payload.count <= PAPConstants.maxPacketDataSize else {
            return nil
        }
        return PAPDataPacket(
            connID: header.connID,
            sequenceIndex: header.bitmapOrSeq,
            eof: header.userByte2 != 0,
            endOfMessage: header.isEndOfMessage,
            payload: header.payload
        )
    }

    // MARK: Tickle

    /// Build `Tickle` (Function 5, TReq ALO, no response expected).
    /// U = [ConnID, 0x05, 0, 0], Data = 0B.
    public static func buildTickle(transactionID: UInt16, connID: UInt8) -> Data {
        PAPATPHeader(
            control: PAPATPControl.requestControl(exactlyOnce: false),
            bitmapOrSeq: 0x00,
            transactionID: transactionID,
            userBytes: (connID, PAPFunction.tickle.rawValue, 0, 0),
            payload: Data()
        ).encode()
    }

    // MARK: CloseConn / CloseConnReply

    /// Build `CloseConn` (Function 6, TReq).
    /// U = [ConnID, 0x06, 0, 0], Data = 0B.
    public static func buildCloseConn(transactionID: UInt16, connID: UInt8) -> Data {
        PAPATPHeader(
            control: PAPATPControl.requestControl(exactlyOnce: false),
            bitmapOrSeq: 0x01,
            transactionID: transactionID,
            userBytes: (connID, PAPFunction.closeConn.rawValue, 0, 0),
            payload: Data()
        ).encode()
    }

    /// Build `CloseConnReply` (Function 7, TResp).
    /// U = [ConnID, 0x07, 0, 0], Data = 0B.
    public static func buildCloseConnReply(transactionID: UInt16, connID: UInt8) -> Data {
        PAPATPHeader(
            control: PAPATPControl.responseControl(endOfMessage: true),
            bitmapOrSeq: 0,
            transactionID: transactionID,
            userBytes: (connID, PAPFunction.closeConnReply.rawValue, 0, 0),
            payload: Data()
        ).encode()
    }

    // MARK: SendStatus / Status

    /// Build `SendStatus` (Function 8, connectionless TReq to SLS).
    /// U = [0x00, 0x08, 0, 0] (U0 MUST be 0), Data = 0B.
    public static func buildSendStatus(transactionID: UInt16) -> Data {
        PAPATPHeader(
            control: PAPATPControl.requestControl(exactlyOnce: false),
            bitmapOrSeq: 0x01,
            transactionID: transactionID,
            userBytes: (0x00, PAPFunction.sendStatus.rawValue, 0, 0),
            payload: Data()
        ).encode()
    }

    /// Build `Status` (Function 9, connectionless TResp from SLS) carrying a MacRoman status string.
    /// U = [0x00, 0x09, 0, 0], Data = [0, 0, 0, 0, PascalStatus].
    public static func buildStatus(transactionID: UInt16, status: String) -> Data {
        buildStatus(
            transactionID: transactionID,
            statusBytes: Data(AppleTalkNameCodec.encode(status, maxBytes: PAPConstants.maxStatusStringLength))
        )
    }

    /// Build `Status` (Function 9, connectionless TResp from SLS) carrying raw status bytes
    /// (required for ImageWriter II/LQ 2-byte binary bitmasks per `PDEF 5` `FUN_0000137a`).
    /// U = [0x00, 0x09, 0, 0], Data = [0, 0, 0, 0, len, statusBytes...].
    public static func buildStatus(transactionID: UInt16, statusBytes: Data) -> Data {
        let statusData = encodePascalStatusBytes(statusBytes)
        var payload = Data(capacity: 4 + statusData.count)
        payload.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        payload.append(statusData)
        return PAPATPHeader(
            control: PAPATPControl.responseControl(endOfMessage: true),
            bitmapOrSeq: 0,
            transactionID: transactionID,
            userBytes: (0x00, PAPFunction.status.rawValue, 0, 0),
            payload: payload
        ).encode()
    }

    public static func parseStatus(_ header: PAPATPHeader) -> PAPStatusReply? {
        guard header.isResponse,
              header.userByte0 == 0x00,
              header.papFunction == .status,
              header.payload.count >= 5 else {
            return nil
        }
        let s = header.payload.startIndex
        let statusSlice = Data(header.payload[(s + 4)..<header.payload.endIndex])
        guard let rawStatus = decodePascalStatusBytes(statusSlice) else {
            return nil
        }
        return PAPStatusReply(status: AppleTalkNameCodec.decode(rawStatus), rawStatus: rawStatus)
    }

    // MARK: ATP Release (TRel)

    public static func buildATPRelease(transactionID: UInt16) -> Data {
        PAPATPHeader(
            control: PAPATPControl.releaseControl(),
            bitmapOrSeq: 0,
            transactionID: transactionID,
            userBytes: (0, 0, 0, 0),
            payload: Data()
        ).encode()
    }
}
