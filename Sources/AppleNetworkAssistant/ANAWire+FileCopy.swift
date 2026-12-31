// ANAWire+FileCopy.swift
// AppleNetworkAssistant
//
// File copy wire format (`0x29`, `0x28`, `0x0F`, `0x2A`, `0x02`, `0x2B`).
// Sources and binary offsets: see `ANAWire.swift` and `docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`.

public import Foundation
import Utilities

// MARK: - File Copy / Transfer Wire Models (`0x29`, `0x28`, `0x0F`, `0x2A`, `0x02`, `0x2B`)

/// Authentic `'TRAN'` file-transfer data/metadata block header for opcode `0x0F`
/// (`22` bytes = `0x16` header + payload; `ARD Agent` `FUN_000350ac`, `Handler_0x0f @ 0x0002ca24`).
public struct ANAFileTransferBlock: Sendable, Equatable {
    /// Subcommand (`2`=data, `3`=start/reset window, `4`=file/folder metadata, `5`=end file, `6`=NOP, `7`=fork data, `100`=space pre-check).
    public let subcommand: UInt16
    /// Transfer session identifier (`+2..+3`).
    public let sessionID: UInt16
    /// Optional checksum (`+4..+5`, `0` if disabled).
    public let checksum: UInt16
    /// End-of-file / block flag (`+6..+7`: `0x0087` normal, `0x00FF` last/EOF).
    public let flags: UInt16
    /// Absolute block sequence number (`+8..+11`, `Int32` BE).
    public let blockSequence: Int32
    /// ARQ window / transaction ID (`+12..+15`, `Int32` BE).
    public let windowID: Int32
    /// Packet index inside the current window (`+16..+17`, `0..31`).
    public let packetIndex: UInt16
    /// Maximum packet index in the current window (`+18..+19`).
    public let maxPacketIndex: UInt16
    /// Fork selector (`+20..+21`: `1` = resource fork, `2` = data fork).
    public let forkType: UInt16
    /// Payload bytes (`+22..`, up to `512` B DDP or `1400` B UDP).
    public let payload: Data

    public init(
        subcommand: UInt16,
        sessionID: UInt16,
        checksum: UInt16 = 0,
        flags: UInt16 = 0x0087,
        blockSequence: Int32,
        windowID: Int32,
        packetIndex: UInt16,
        maxPacketIndex: UInt16,
        forkType: UInt16 = 2,
        payload: Data = Data()
    ) {
        self.subcommand = subcommand
        self.sessionID = sessionID
        self.checksum = checksum
        self.flags = flags
        self.blockSequence = blockSequence
        self.windowID = windowID
        self.packetIndex = packetIndex
        self.maxPacketIndex = maxPacketIndex
        self.forkType = forkType
        self.payload = payload
    }
}

/// Authentic opcode `0x02` File Transfer ACK / NACK (`28` B) or Init Status (`34` B)
/// (`ARD Agent` `FUN_000363f8`, `FUN_000360d0`).
public struct ANAFileTransferAck: Sendable, Equatable {
    /// Subcommand (`0x003D` = 28 B ACK/NACK, `0x003E` = 34 B Init status).
    public let subcommand: UInt16
    public let sessionID: UInt16
    public let clientIndex: UInt16
    public let windowID: Int32
    /// ARQ status (`0x10`=ACK, `0x11`=Wait, `0x12`=NACK, `0x20`=Error).
    public let status: ANAARQStatus
    public let errorCode: Int16
    /// 32-bit missing-packet bitmask (`1 << idx`).
    public let missingBitmask: UInt32

    public init(
        subcommand: UInt16 = 0x003D,
        sessionID: UInt16,
        clientIndex: UInt16 = 0,
        windowID: Int32,
        status: ANAARQStatus = .ack,
        errorCode: Int16 = 0,
        missingBitmask: UInt32 = 0
    ) {
        self.subcommand = subcommand
        self.sessionID = sessionID
        self.clientIndex = clientIndex
        self.windowID = windowID
        self.status = status
        self.errorCode = errorCode
        self.missingBitmask = missingBitmask
    }
}

/// Authentic opcode `0x29` Copy Items / Package Install control packet (`506` bytes = `0x1FA`;
/// `ARD Agent` `Handler_0x29 @ 0x000347a4`, requires `naprivs & 0x80000004`).
public struct ANAFileCopyControl: Sendable, Equatable {
    public let chunkSequence: UInt16
    public let subcommand: UInt16
    public let targetCount: UInt16
    public let startIndex: UInt16
    public let endIndex: UInt16
    public let isLastChunk: Bool
    public let destinationPath: String
    public let targets: [ANANetAddress]

    public init(
        chunkSequence: UInt16 = 1,
        subcommand: UInt16,
        targetCount: UInt16 = 0,
        startIndex: UInt16 = 0,
        endIndex: UInt16 = 0,
        isLastChunk: Bool = true,
        destinationPath: String = "",
        targets: [ANANetAddress] = []
    ) {
        self.chunkSequence = chunkSequence
        self.subcommand = subcommand
        self.targetCount = targetCount
        self.startIndex = startIndex
        self.endIndex = endIndex
        self.isLastChunk = isLastChunk
        self.destinationPath = destinationPath
        self.targets = targets
    }
}

/// Authentic opcode `0x2B` File Copy / Install Progress (`572` B = `0x23C`) or Conflict (`124` B = `0x7C`)
/// (`ARD Agent` `FUN_00034228`, `FUN_00017a10`).
public struct ANAFileCopyProgress: Sendable, Equatable {
    /// `1` = progress update, `3` = conflict notification.
    public let kind: UInt16
    public let errorCode: Int16
    public let currentFileName: String
    public let itemCount: UInt32
    public let bytesCopied: UInt32

    public init(
        kind: UInt16 = 1,
        errorCode: Int16 = 0,
        currentFileName: String = "",
        itemCount: UInt32 = 0,
        bytesCopied: UInt32 = 0
    ) {
        self.kind = kind
        self.errorCode = errorCode
        self.currentFileName = currentFileName
        self.itemCount = itemCount
        self.bytesCopied = bytesCopied
    }
}

// MARK: - Codec

extension ANAWireCodec {

    // MARK: - File Copy / Transfer Codecs (`0x29`, `0x28`, `0x0F`, `0x2A`, `0x02`, `0x2B`)

    /// Encode opcode `0x29` File Copy Control (`506` bytes = `0x1FA`; `Handler_0x29 @ 0x000347a4`).
    public static func encodeFileCopyControl(_ ctrl: ANAFileCopyControl) -> Data {
        var out = Data(repeating: 0, count: 506)
        writeBE16(&out, at: 0, ctrl.chunkSequence)
        writeBE16(&out, at: 2, ctrl.subcommand)
        writeBE16(&out, at: 4, ctrl.targetCount)
        writeBE16(&out, at: 6, ctrl.startIndex)
        writeBE16(&out, at: 8, ctrl.endIndex)
        out[10] = ctrl.isLastChunk ? 1 : 0
        if ctrl.subcommand == 8 {
            let pathBytes = MacRomanCodec.encodeWithReplacement(ctrl.destinationPath).prefix(490)
            writeBE16(&out, at: 12, UInt16(pathBytes.count))
            for (i, byte) in pathBytes.enumerated() { out[14 + i] = byte }
        } else {
            let listStart = ctrl.chunkSequence == 1 ? 66 : 12
            let maxTargets = (506 - listStart) / ANANetAddress.wireSize
            for (i, target) in ctrl.targets.prefix(maxTargets).enumerated() {
                let off = listStart + i * ANANetAddress.wireSize
                out.replaceSubrange(off..<(off + ANANetAddress.wireSize), with: target.encode())
            }
        }
        return out
    }

    /// Encode opcode `0x0F` File Transfer Data/Metadata Block (`22`-byte header + payload; `Handler_0x0f @ 0x0002ca24`).
    public static func encodeFileTransferBlock(_ block: ANAFileTransferBlock) -> Data {
        var out = Data(repeating: 0, count: 22)
        writeBE16(&out, at: 0, block.subcommand)
        writeBE16(&out, at: 2, block.sessionID)
        writeBE16(&out, at: 4, block.checksum)
        writeBE16(&out, at: 6, block.flags)
        writeBE32(&out, at: 8, UInt32(bitPattern: block.blockSequence))
        writeBE32(&out, at: 12, UInt32(bitPattern: block.windowID))
        writeBE16(&out, at: 16, block.packetIndex)
        writeBE16(&out, at: 18, block.maxPacketIndex)
        writeBE16(&out, at: 20, block.forkType)
        out.append(block.payload)
        return out
    }

    /// Encode opcode `0x2A` File Transfer Probe (`20` bytes = `0x14`; `FUN_00036660`).
    public static func encodeFileTransferProbe(sessionID: UInt16, windowID: Int32, maxPacketIndex: UInt16) -> Data {
        var out = Data(repeating: 0, count: 20)
        writeBE16(&out, at: 0, 0x003C)
        writeBE16(&out, at: 2, sessionID)
        writeBE32(&out, at: 12, UInt32(bitPattern: windowID))
        writeBE16(&out, at: 16, maxPacketIndex)
        writeBE16(&out, at: 18, maxPacketIndex)
        return out
    }

    /// Decode opcode `0x02` File Transfer ACK/NACK.
    public static func decodeFileTransferAck(_ payload: Data) throws -> ANAFileTransferAck {
        guard payload.count >= 28 else {
            throw ANAWireError.truncatedData(expected: 28, available: payload.count)
        }
        let statusRaw = readBE16(payload, at: 20)
        guard let status = ANAARQStatus(rawValue: statusRaw) else {
            throw ANAWireError.invalidField("Unknown 0x02 file transfer ACK status 0x\(String(statusRaw, radix: 16))")
        }
        return ANAFileTransferAck(
            subcommand: readBE16(payload, at: 0),
            sessionID: readBE16(payload, at: 2),
            clientIndex: readBE16(payload, at: 4),
            windowID: Int32(bitPattern: readBE32(payload, at: 12)),
            status: status,
            errorCode: Int16(bitPattern: readBE16(payload, at: 22)),
            missingBitmask: readBE32(payload, at: 24)
        )
    }

    /// Decode opcode `0x2B` File Copy Progress / Conflict.
    public static func decodeFileCopyProgress(_ payload: Data) throws -> ANAFileCopyProgress {
        guard payload.count >= 48 else {
            throw ANAWireError.truncatedData(expected: 48, available: payload.count)
        }
        return ANAFileCopyProgress(
            kind: readBE16(payload, at: 0),
            errorCode: Int16(bitPattern: readBE16(payload, at: 2)),
            currentFileName: readPascalStr31(payload, at: 8),
            itemCount: readBE32(payload, at: 40),
            bytesCopied: readBE32(payload, at: 44)
        )
    }
}
