// ANACopyWire.swift
// AppleNetworkAssistant
//
// The packets that copy files to a Mac.

public import Foundation
import Utilities
import AppleTalkCore

// MARK: - Authentic Binary-Verified Wire Structs (`0x28`, `0x0F sub=4/5/2/3`, Checksum)

/// Announces a copy to the Mac (opcode `0x28`).
///
/// It has 574 bytes, or 1098 in the extended form (`PROC_1002.bin @ line 2098`, `ARD Agent` `FUN_00027de8`,
/// `FUN_00027f90`, `Handler_0x28 @ 0x0003821c`).
public struct ANACopySessionStart: Sendable, Equatable {
    public let sessionID: UInt16
    public let clientIndex: UInt16
    public let windowMaxPacketIndex: UInt16
    public let targetCount: UInt16
    public let stats: ANACopyTransferStats
    public let destination: ANACopyDestination
    public let copyAndOpen: Bool
    public let replaceMode: Bool
    public let adminAddress: ANANetAddress
    public let topLevelItemName: String
    public let sourceArchitecture: UInt32
    public let transferMode: UInt16
    public let isPackageInstall: Bool

    public init(
        sessionID: UInt16,
        clientIndex: UInt16 = 0,
        windowMaxPacketIndex: UInt16 = UInt16(ANACopyConstants.defaultWindowSize - 1),
        targetCount: UInt16 = 1,
        stats: ANACopyTransferStats,
        destination: ANACopyDestination,
        copyAndOpen: Bool = false,
        replaceMode: Bool = false,
        adminAddress: ANANetAddress = .empty,
        topLevelItemName: String,
        sourceArchitecture: UInt32 = 2, // PowerPC Gestalt 'sysa'
        transferMode: UInt16 = 2,       // 2 = Copy Items, 3 = Copy System Folder
        isPackageInstall: Bool = false
    ) {
        self.sessionID = sessionID
        self.clientIndex = clientIndex
        self.windowMaxPacketIndex = windowMaxPacketIndex
        self.targetCount = max(1, targetCount)
        self.stats = stats
        self.destination = destination
        self.copyAndOpen = copyAndOpen
        self.replaceMode = replaceMode
        self.adminAddress = adminAddress
        self.topLevelItemName = topLevelItemName
        self.sourceArchitecture = sourceArchitecture
        self.transferMode = transferMode
        self.isPackageInstall = isPackageInstall
    }
}

/// Describes the file or folder that is copied next (opcode `0x0F sub=4`).
///
/// It has 112 bytes, or 646 in the extended form (`ARD Agent` `FUN_000157f0`, `FUN_00015a54`, `FUN_0002c0ac`,
/// `FUN_0001a518`, `FUN_00036fac`).
public struct ANACopyMetadataPacket: Sendable, Equatable {
    public let sessionID: UInt16
    public let windowID: Int32
    public let packetIndex: UInt16
    public let maxPacketIndex: UInt16
    public let name: String
    public let isDirectory: Bool
    public let fInfo: Data
    public let resourceForkLength: UInt32
    public let dataForkLength: UInt32
    public let creationDateMac: UInt32
    public let modificationDateMac: UInt32
    public let backupDateMac: UInt32
    public let fxInfo: Data
    public let hfsAttributes: UInt8
    public let directoryDepth: UInt16

    public init(
        sessionID: UInt16,
        windowID: Int32,
        packetIndex: UInt16 = 0,
        maxPacketIndex: UInt16 = 0,
        item: ANACopyItem,
        macName: String,
        directoryDepth: UInt16
    ) {
        self.sessionID = sessionID
        self.windowID = windowID
        self.packetIndex = packetIndex
        self.maxPacketIndex = maxPacketIndex
        self.name = macName
        self.isDirectory = item.isDirectory
        self.fInfo = item.fInfoBytes
        self.resourceForkLength = UInt32(clamping: item.resourceFork.count)
        self.dataForkLength = UInt32(clamping: item.dataForkSize)
        self.creationDateMac = item.creationDateMac
        self.modificationDateMac = item.modificationDateMac
        self.backupDateMac = item.backupDateMac
        self.fxInfo = item.extendedFinderInfo
        self.hfsAttributes = item.hfsAttributes
        self.directoryDepth = directoryDepth
    }

    public init(
        sessionID: UInt16,
        windowID: Int32,
        packetIndex: UInt16,
        maxPacketIndex: UInt16,
        name: String,
        isDirectory: Bool,
        fInfo: Data,
        resourceForkLength: UInt32,
        dataForkLength: UInt32,
        creationDateMac: UInt32,
        modificationDateMac: UInt32,
        backupDateMac: UInt32,
        fxInfo: Data,
        hfsAttributes: UInt8,
        directoryDepth: UInt16
    ) {
        self.sessionID = sessionID
        self.windowID = windowID
        self.packetIndex = packetIndex
        self.maxPacketIndex = maxPacketIndex
        self.name = name
        self.isDirectory = isDirectory
        self.fInfo = fInfo
        self.resourceForkLength = resourceForkLength
        self.dataForkLength = dataForkLength
        self.creationDateMac = creationDateMac
        self.modificationDateMac = modificationDateMac
        self.backupDateMac = backupDateMac
        self.fxInfo = fxInfo
        self.hfsAttributes = hfsAttributes
        self.directoryDepth = directoryDepth
    }
}

/// Wire encoders & decoders for the authentic Copy Items `'TRAN'` packets.
public enum ANACopyWireCodec {

    /// Compute the authentic 16-bit rotating block checksum used in `0x0F` packets when
    /// checksum verification is enabled (`ARD Agent` `FUN_00019afc @ 0x00019afc`).
    ///
    /// Processes 4-byte big-endian words (rotating left by 1 bit after each add), then any
    /// trailing 1–3 bytes, and folds the 32-bit accumulator via `(sum + (Int32(sum) >> 16)) & 0xFFFF`.
    /// Note: The checksum field at `+4..+5` MUST be `0` while computing the checksum (`FUN_0002bd30`).
    public static func computeBlockChecksum(_ packet: Data) -> UInt16 {
        let count = packet.count
        let base = packet.startIndex
        var acc: UInt32 = 0
        var offset = 0

        // 4-byte big-endian word loop (`uVar4 = param_2 >> 2`).
        while offset + 4 <= count {
            let word = (UInt32(packet[base + offset]) << 24)
                | (UInt32(packet[base + offset + 1]) << 16)
                | (UInt32(packet[base + offset + 2]) << 8)
                | UInt32(packet[base + offset + 3])
            let sum = acc &+ word
            acc = (sum << 1) | (sum >> 31)
            offset += 4
        }

        // Remaining 0..3 bytes.
        while offset < count {
            let sum = acc &+ UInt32(packet[base + offset])
            acc = (sum << 1) | (sum >> 31)
            offset += 1
        }

        let signedAcc = Int32(bitPattern: acc)
        let folded = acc &+ UInt32(bitPattern: signedAcc >> 16)
        return UInt16(folded & 0xFFFF)
    }

    /// Encode opcode `0x28` File Transfer Session Start (`574` B Classic or `1098` B Extended;
    /// `PROC_1002.bin @ line 2098`, `ARD Agent` `FUN_00027de8`, `FUN_00027f90`).
    public static func encodeSessionStart(_ start: ANACopySessionStart, extended: Bool = false) -> Data {
        let totalSize = extended ? ANACopyConstants.extendedStartPayloadSize : ANACopyConstants.classicStartPayloadSize
        var out = Data(repeating: 0, count: totalSize)

        // +0x00..+0x15: Header & ARQ window config
        ANAWireCodec.writeBE16(&out, at: 0x00, 0x003C) // subcommand = 60 (init)
        ANAWireCodec.writeBE16(&out, at: 0x02, start.sessionID)
        ANAWireCodec.writeBE16(&out, at: 0x04, start.clientIndex)
        ANAWireCodec.writeBE32(&out, at: 0x0C, 0) // initial windowID = 0
        ANAWireCodec.writeBE16(&out, at: 0x10, start.windowMaxPacketIndex)
        ANAWireCodec.writeBE16(&out, at: 0x12, start.windowMaxPacketIndex)
        ANAWireCodec.writeBE16(&out, at: 0x14, max(1, start.targetCount))

        // +0x16..+0x35: 32-byte transfer size accounting (`FUN_0002a344`, `FUN_00039cac`)
        writeBEDouble(&out, at: 0x16, Double(start.stats.logicalBytes))
        writeBEDouble(&out, at: 0x1E, Double(start.stats.physicalBytes))
        ANAWireCodec.writeBE32(&out, at: 0x26, start.stats.itemCount)
        ANAWireCodec.writeBE32(&out, at: 0x2A, start.stats.forkCount)
        ANAWireCodec.writeBE32(&out, at: 0x2E, 0)
        ANAWireCodec.writeBE32(&out, at: 0x32, start.stats.allocationBlockSize)

        // +0x36..+0x45: Destination folder type, flags, and admin NetAddress
        ANAWireCodec.writeBE32(&out, at: 0x36, start.destination.wireFolderType)
        out[0x3A] = start.copyAndOpen ? 1 : 0
        out[0x3B] = start.replaceMode ? 1 : 0
        let adminWire = start.adminAddress.encode()
        out.replaceSubrange(0x3C..<0x46, with: adminWire)

        // +0x46..+0x209: Relative path Pascal component buffer (length at +0x46, max 450 B)
        let relPath = start.destination.encodeRelativePathComponents().prefix(0x1C2)
        ANAWireCodec.writeBE16(&out, at: 0x46, UInt16(relPath.count))
        for (i, byte) in relPath.enumerated() {
            out[0x48 + i] = byte
        }

        // +0x20A..+0x229: 32-byte Pascal Str31 top-level item name (`FUN_00027de8` `param_1 + 0x105`)
        ANAWireCodec.writePascalStr31(start.topLevelItemName, into: &out, at: 0x20A)

        // +0x22A..+0x23D: Source architecture ('sysa') and transfer mode
        ANAWireCodec.writeBE32(&out, at: 0x22A, start.sourceArchitecture)
        ANAWireCodec.writeBE16(&out, at: 0x23C, start.transferMode)

        if extended {
            // +0x23E..+0x247: Admin NetAddress duplicate
            out.replaceSubrange(0x23E..<0x248, with: adminWire)
            // +0x248: Package install flag (`0` = Copy Items, `1` = Install .pkg)
            out[0x248] = start.isPackageInstall ? 1 : 0
            // +0x24A..+0x449: HFSUniStr255 UTF-16BE filename (`UInt16` charCount + UTF-16BE code units)
            let utf16 = Array(start.topLevelItemName.utf16.prefix(255))
            ANAWireCodec.writeBE16(&out, at: 0x24A, UInt16(utf16.count))
            for (idx, unit) in utf16.enumerated() {
                ANAWireCodec.writeBE16(&out, at: 0x24C + idx * 2, unit)
            }
        }
        return out
    }

    /// Decode opcode `0x28` File Transfer Session Start (`>= 574` bytes; supports both Classic
    /// `0x23E` and Extended `0x44A` payloads).
    public static func decodeSessionStart(_ payload: Data) throws -> ANACopySessionStart {
        guard payload.count >= ANACopyConstants.classicStartPayloadSize else {
            throw ANAWireError.truncatedData(
                expected: ANACopyConstants.classicStartPayloadSize,
                available: payload.count
            )
        }
        let b = payload.startIndex
        let sessionID = ANAWireCodec.readBE16(payload, at: 0x02)
        let clientIndex = ANAWireCodec.readBE16(payload, at: 0x04)
        let maxPkt = ANAWireCodec.readBE16(payload, at: 0x10)
        let targetCount = max(1, ANAWireCodec.readBE16(payload, at: 0x14))
        let logicalBytes = try readByteCount(payload, at: 0x16)
        let physicalBytes = try readByteCount(payload, at: 0x1E)
        let itemCount = ANAWireCodec.readBE32(payload, at: 0x26)
        let forkCount = ANAWireCodec.readBE32(payload, at: 0x2A)
        let allocBlock = ANAWireCodec.readBE32(payload, at: 0x32)
        let folderType = ANAWireCodec.readBE32(payload, at: 0x36)
        let copyAndOpen = payload[b + 0x3A] != 0
        let replaceMode = payload[b + 0x3B] != 0
        let adminAddr = (try? ANANetAddress.decode(from: payload, at: 0x3C)) ?? .empty

        let relLen = min(0x1C2, Int(ANAWireCodec.readBE16(payload, at: 0x46)))
        let relData = Data(payload[(b + 0x48)..<(b + 0x48 + relLen)])
        let destination = decodeDestination(folderType: folderType, relativePathData: relData)

        var itemName = ANAWireCodec.readPascalStr31(payload, at: 0x20A)
        let sysArch = ANAWireCodec.readBE32(payload, at: 0x22A)
        let mode = ANAWireCodec.readBE16(payload, at: 0x23C)
        var isPkg = false

        if payload.count >= ANACopyConstants.extendedStartPayloadSize {
            isPkg = payload[b + 0x248] != 0
            let uCount = min(255, Int(ANAWireCodec.readBE16(payload, at: 0x24A)))
            if uCount > 0 {
                var units: [UInt16] = []
                units.reserveCapacity(uCount)
                for idx in 0..<uCount {
                    units.append(ANAWireCodec.readBE16(payload, at: 0x24C + idx * 2))
                }
                itemName = String(decoding: units, as: UTF16.self)
            }
        }

        return ANACopySessionStart(
            sessionID: sessionID,
            clientIndex: clientIndex,
            windowMaxPacketIndex: maxPkt,
            targetCount: targetCount,
            stats: ANACopyTransferStats(
                logicalBytes: logicalBytes,
                physicalBytes: physicalBytes,
                itemCount: itemCount,
                forkCount: forkCount,
                allocationBlockSize: allocBlock == 0 ? 4096 : allocBlock
            ),
            destination: destination,
            copyAndOpen: copyAndOpen,
            replaceMode: replaceMode,
            adminAddress: adminAddr,
            topLevelItemName: itemName,
            sourceArchitecture: sysArch,
            transferMode: mode,
            isPackageInstall: isPkg
        )
    }

    /// Encode opcode `0x0F sub=4` File or Folder Metadata packet (`112` B Classic or `646` B Extended;
    /// `ARD Agent` `FUN_000157f0`, `FUN_00015a54`, `FUN_0002c0ac`, `FUN_0001a518`).
    public static func encodeMetadataPacket(
        _ meta: ANACopyMetadataPacket,
        extended: Bool = false,
        includeChecksum: Bool = false
    ) -> Data {
        let totalSize = extended ? ANACopyConstants.extendedMetadataPayloadSize : ANACopyConstants.classicMetadataPayloadSize
        var out = Data(repeating: 0, count: totalSize)

        // +0x00..+0x13: Common 20-byte `'TRAN'` metadata header
        ANAWireCodec.writeBE16(&out, at: 0x00, ANACopyConstants.subcommandMetadata)
        ANAWireCodec.writeBE16(&out, at: 0x02, meta.sessionID)
        ANAWireCodec.writeBE16(&out, at: 0x04, 0) // checksum placeholder
        ANAWireCodec.writeBE16(&out, at: 0x06, 0) // flags
        ANAWireCodec.writeBE32(&out, at: 0x08, 0) // blockSequence
        ANAWireCodec.writeBE32(&out, at: 0x0C, UInt32(bitPattern: meta.windowID))
        ANAWireCodec.writeBE16(&out, at: 0x10, meta.packetIndex)
        ANAWireCodec.writeBE16(&out, at: 0x12, meta.maxPacketIndex)

        // +0x14..+0x33 (`param_2 + 0x504`): 32-byte Pascal Str31 item name
        ANAWireCodec.writePascalStr31(meta.name, into: &out, at: 0x14)

        // +0x34 (`param_2 + 0x524`): `isFile` (`0` = directory, `1` = file; `FUN_00015a54`/`FUN_000157f0`)
        out[0x34] = meta.isDirectory ? 0 : 1

        // +0x36..+0x45 (`param_2 + 0x526`): 16-byte Mac `FInfo`
        let fInfoLen = min(16, meta.fInfo.count)
        for i in 0..<fInfoLen {
            out[0x36 + i] = meta.fInfo[meta.fInfo.startIndex + i]
        }

        // +0x46..+0x49 (`param_2 + 0x536`): Resource Fork logical length (`ioFlRLgLen`)
        // +0x4A..+0x4D (`param_2 + 0x53A`): Data Fork logical length (`ioFlLgLen`)
        // Verified in `FUN_000157f0`, `FUN_0001a518`, and `FUN_0002be58`.
        ANAWireCodec.writeBE32(&out, at: 0x46, meta.isDirectory ? 0 : meta.resourceForkLength)
        ANAWireCodec.writeBE32(&out, at: 0x4A, meta.isDirectory ? 0 : meta.dataForkLength)

        // +0x4E..+0x59 (`param_2 + 0x53E`): HFS creation, modification, and backup timestamps
        ANAWireCodec.writeBE32(&out, at: 0x4E, meta.creationDateMac)
        ANAWireCodec.writeBE32(&out, at: 0x52, meta.modificationDateMac)
        ANAWireCodec.writeBE32(&out, at: 0x56, meta.backupDateMac)

        // +0x5A..+0x69 (`param_2 + 0x54A`): 16-byte Mac `FXInfo`
        let fxLen = min(16, meta.fxInfo.count)
        for i in 0..<fxLen {
            out[0x5A + i] = meta.fxInfo[meta.fxInfo.startIndex + i]
        }

        // +0x6A (`param_2 + 0x55A`): `ioFlAttrib` (bit 0 = locked, bit 4 = directory)
        out[0x6A] = meta.hfsAttributes

        // +0x6C..+0x6D (`param_2 + 0x500`): directory depth (`0` = top-level item)
        ANAWireCodec.writeBE16(&out, at: 0x6C, meta.directoryDepth)

        if extended {
            // +0x82..+0x281: `HFSUniStr255` UTF-16BE filename (`FUN_000157f0` `puVar1 + 0x41`)
            let utf16 = Array(meta.name.utf16.prefix(255))
            ANAWireCodec.writeBE16(&out, at: 0x82, UInt16(utf16.count))
            for (idx, unit) in utf16.enumerated() {
                ANAWireCodec.writeBE16(&out, at: 0x84 + idx * 2, unit)
            }
        }

        if includeChecksum {
            let sum = computeBlockChecksum(out)
            ANAWireCodec.writeBE16(&out, at: 0x04, sum)
        }
        return out
    }

    /// Decode opcode `0x0F sub=4` File or Folder Metadata packet (`>= 110` bytes).
    public static func decodeMetadataPacket(_ payload: Data) throws -> ANACopyMetadataPacket {
        guard payload.count >= 0x6E else {
            throw ANAWireError.truncatedData(expected: 0x6E, available: payload.count)
        }
        let b = payload.startIndex
        let sub = ANAWireCodec.readBE16(payload, at: 0x00)
        guard sub == ANACopyConstants.subcommandMetadata else {
            throw ANAWireError.invalidField("Expected 0x0F sub=4 metadata packet, got sub=\(sub)")
        }
        let sessionID = ANAWireCodec.readBE16(payload, at: 0x02)
        let windowID = Int32(bitPattern: ANAWireCodec.readBE32(payload, at: 0x0C))
        let packetIndex = ANAWireCodec.readBE16(payload, at: 0x10)
        let maxPacketIndex = ANAWireCodec.readBE16(payload, at: 0x12)

        var name = ANAWireCodec.readPascalStr31(payload, at: 0x14)
        let isDirectory = (payload[b + 0x34] == 0)
        let fInfo = Data(payload[(b + 0x36)..<(b + 0x46)])
        let rsrcLen = ANAWireCodec.readBE32(payload, at: 0x46)
        let dataLen = ANAWireCodec.readBE32(payload, at: 0x4A)
        let crDat = ANAWireCodec.readBE32(payload, at: 0x4E)
        let mdDat = ANAWireCodec.readBE32(payload, at: 0x52)
        let bkDat = ANAWireCodec.readBE32(payload, at: 0x56)
        let fxInfo = Data(payload[(b + 0x5A)..<(b + 0x6A)])
        let attrib = payload[b + 0x6A]
        let depth = ANAWireCodec.readBE16(payload, at: 0x6C)

        if payload.count >= ANACopyConstants.extendedMetadataPayloadSize {
            let uCount = min(255, Int(ANAWireCodec.readBE16(payload, at: 0x82)))
            if uCount > 0 {
                var units: [UInt16] = []
                units.reserveCapacity(uCount)
                for idx in 0..<uCount {
                    units.append(ANAWireCodec.readBE16(payload, at: 0x84 + idx * 2))
                }
                name = String(decoding: units, as: UTF16.self)
            }
        }

        return ANACopyMetadataPacket(
            sessionID: sessionID,
            windowID: windowID,
            packetIndex: packetIndex,
            maxPacketIndex: maxPacketIndex,
            name: name,
            isDirectory: isDirectory,
            fInfo: fInfo,
            resourceForkLength: rsrcLen,
            dataForkLength: dataLen,
            creationDateMac: crDat,
            modificationDateMac: mdDat,
            backupDateMac: bkDat,
            fxInfo: fxInfo,
            hfsAttributes: attrib,
            directoryDepth: depth
        )
    }

    /// Encode opcode `0x0F sub=5` uncompressed fork data block (`22`-byte header + fork bytes;
    /// `ARD Agent` `FUN_000350ac`, `FUN_0002be58`).
    public static func encodeForkDataBlock(
        sessionID: UInt16,
        windowID: Int32,
        packetIndex: UInt16,
        maxPacketIndex: UInt16,
        blockSequence: Int32,
        forkType: UInt16,
        isLastBlockOfFork: Bool,
        payload: Data,
        includeChecksum: Bool = false
    ) -> Data {
        let block = ANAFileTransferBlock(
            subcommand: ANACopyConstants.subcommandDataBlock,
            sessionID: sessionID,
            checksum: 0,
            flags: isLastBlockOfFork ? 0x00FF : 0x0087,
            blockSequence: blockSequence,
            windowID: windowID,
            packetIndex: packetIndex,
            maxPacketIndex: maxPacketIndex,
            forkType: forkType,
            payload: payload
        )
        var encoded = ANAWireCodec.encodeFileTransferBlock(block)
        if includeChecksum {
            let sum = computeBlockChecksum(encoded)
            ANAWireCodec.writeBE16(&encoded, at: 0x04, sum)
        }
        return encoded
    }

    /// Encode opcode `0x0F sub=2` End-of-Transfer commit packet (`478` B = `0x1DE`;
    /// `ARD Agent` `FUN_0001e244 @ 0x0001e244`, `FUN_00018c64`).
    public static func encodeFinishTransfer(
        sessionID: UInt16,
        windowID: Int32,
        packetIndex: UInt16 = 0,
        maxPacketIndex: UInt16 = 0,
        flagByte: UInt8 = 0
    ) -> Data {
        var out = Data(repeating: 0, count: ANACopyConstants.finishTransferPayloadSize)
        ANAWireCodec.writeBE16(&out, at: 0x00, ANACopyConstants.subcommandFinish)
        ANAWireCodec.writeBE16(&out, at: 0x02, sessionID)
        ANAWireCodec.writeBE32(&out, at: 0x0C, UInt32(bitPattern: windowID))
        ANAWireCodec.writeBE16(&out, at: 0x10, packetIndex)
        ANAWireCodec.writeBE16(&out, at: 0x12, maxPacketIndex)
        out[0x18] = flagByte
        return out
    }

    /// Encode opcode `0x0F sub=3` Abort/Cancel Transfer packet (`20` B = `0x14`;
    /// `ARD Agent` `FUN_00014658 @ 0x00014658`).
    public static func encodeAbortTransfer(sessionID: UInt16, windowID: Int32) -> Data {
        var out = Data(repeating: 0, count: ANACopyConstants.abortTransferPayloadSize)
        ANAWireCodec.writeBE16(&out, at: 0x00, ANACopyConstants.subcommandAbort)
        ANAWireCodec.writeBE16(&out, at: 0x02, sessionID)
        ANAWireCodec.writeBE32(&out, at: 0x0C, UInt32(bitPattern: windowID))
        ANAWireCodec.writeBE16(&out, at: 0x10, 0)
        ANAWireCodec.writeBE16(&out, at: 0x12, 0)
        return out
    }

    // MARK: - Internal Helpers

    private static func writeBEDouble(_ data: inout Data, at offset: Int, _ value: Double) {
        let bits = value.bitPattern
        ANAWireCodec.writeBE32(&data, at: offset, UInt32((bits >> 32) & 0xFFFF_FFFF))
        ANAWireCodec.writeBE32(&data, at: offset + 4, UInt32(bits & 0xFFFF_FFFF))
    }

    /// Reads a size that the protocol sends as a floating-point number. A negative one counts as 0.
    private static func readByteCount(_ data: Data, at offset: Int) throws -> UInt64 {
        let value = readBEDouble(data, at: offset)
        if value < 0 { return 0 }
        guard let count = UInt64(exactly: value.rounded(.towardZero)) else {
            throw ANAWireError.invalidField("Impossible file size \(value)")
        }
        return count
    }

    private static func readBEDouble(_ data: Data, at offset: Int) -> Double {
        let hi = UInt64(ANAWireCodec.readBE32(data, at: offset))
        let lo = UInt64(ANAWireCodec.readBE32(data, at: offset + 4))
        return Double(bitPattern: (hi << 32) | lo)
    }

    private static func decodeDestination(folderType: UInt32, relativePathData: Data) -> ANACopyDestination {
        switch folderType {
        case 0x616D_6E75: return .appleMenuItems
        case 0x6374_726C: return .controlPanels
        case 0x6465_736B: return .desktop
        case 0x646F_6373: return .documents
        case 0x6578_746E: return .extensions
        case 0x666F_6E74: return .fonts
        case 0x7072_6566: return .preferences
        case 0x7368_6466: return .shutdownItems
        case 0x7374_7274: return .startupItems
        case 0x6D61_6373: return .systemFolder
        case 0x0000_0002: return .topOfDisk
        default:
            // Unpack `[volLen, volBytes..., comp1Len, comp1Bytes..., ...]`.
            var comps: [String] = []
            var pos = relativePathData.startIndex
            var volName = ""
            if pos < relativePathData.endIndex {
                let vLen = Int(relativePathData[pos])
                pos += 1
                if vLen > 0, pos + vLen <= relativePathData.endIndex {
                    volName = MacRomanCodec.decode(Data(relativePathData[pos..<(pos + vLen)])) ?? ""
                    pos += vLen
                }
            }
            while pos < relativePathData.endIndex {
                let cLen = Int(relativePathData[pos])
                pos += 1
                guard cLen > 0, pos + cLen <= relativePathData.endIndex else { break }
                if let name = MacRomanCodec.decode(Data(relativePathData[pos..<(pos + cLen)])) {
                    comps.append(name)
                }
                pos += cLen
            }
            if volName.isEmpty {
                return comps.isEmpty ? .sameRelative() : .sameRelative(subfolders: comps)
            }
            let fullPath = ([volName] + comps).joined(separator: ":")
            return .customPath(fullPath)
        }
    }
}
