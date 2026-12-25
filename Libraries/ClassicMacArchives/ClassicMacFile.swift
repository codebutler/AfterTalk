// ClassicMacFile.swift
// ClassicMacArchives
//
// Core model types, CRC utilities, Mac epoch date helpers, and format detection
// for Classic Mac OS archives and disk images (WASI/Linux/macOS safe).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// Errors thrown when decoding, decompressing, or inspecting Classic Mac archives and disk images.
public enum ClassicMacArchiveError: Error, LocalizedError, Equatable, Sendable {
    case invalidFormat(String)
    case truncatedData(String)
    case checksumMismatch(context: String, expected: UInt32, actual: UInt32)
    case unsupportedCompressionMethod(UInt8, name: String)
    case encryptedArchive(String)
    case unsupportedDiskImageFormat(String)
    case corruptedStructure(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFormat(let detail):
            return "Invalid Classic Mac archive format: \(detail)"
        case .truncatedData(let detail):
            return "Truncated archive data: \(detail)"
        case .checksumMismatch(let context, let expected, let actual):
            return "Checksum mismatch in \(context) (expected 0x\(String(expected, radix: 16, uppercase: true)), got 0x\(String(actual, radix: 16, uppercase: true)))"
        case .unsupportedCompressionMethod(let method, let name):
            return "Unsupported StuffIt compression method \(method) (\(name))"
        case .encryptedArchive(let detail):
            return "Encrypted archive is not supported: \(detail)"
        case .unsupportedDiskImageFormat(let detail):
            return "Unsupported disk image format: \(detail)"
        case .corruptedStructure(let detail):
            return "Corrupted archive or filesystem structure: \(detail)"
        }
    }
}

/// Recognized Classic Mac archive and disk image formats.
public enum ClassicMacArchiveFormat: String, Equatable, Hashable, Sendable {
    case macBinary
    case binHex
    case stuffIt
    case diskImage

    /// Detect format from raw bytes and/or filename extension.
    public static func detect(data: Data? = nil, filename: String? = nil) -> ClassicMacArchiveFormat? {
        if let data {
            if BinHex4.isBinHex(data) {
                return .binHex
            }
            if StuffItArchive.isStuffIt(data) {
                return .stuffIt
            }
            if HFSVolume.isSupportedDiskImage(data) {
                return .diskImage
            }
            if MacBinary.detectVersion(data) != nil {
                return .macBinary
            }
        }
        if let filename {
            return detect(filename: filename)
        }
        return nil
    }

    /// Lightweight detection by filename extension (useful before downloading a remote AFP file).
    public static func detect(filename: String) -> ClassicMacArchiveFormat? {
        let lower = filename.lowercased()
        if lower.hasSuffix(".hqx") {
            return .binHex
        }
        if lower.hasSuffix(".bin") || lower.hasSuffix(".macbin") {
            return .macBinary
        }
        if lower.hasSuffix(".sit") || lower.hasSuffix(".sitx") || lower.hasSuffix(".sea") {
            return .stuffIt
        }
        if lower.hasSuffix(".dsk") || lower.hasSuffix(".img") || lower.hasSuffix(".smi") || lower.hasSuffix(".hfv") {
            return .diskImage
        }
        return nil
    }

    /// Lightweight detection using HFS Type/Creator codes and filename.
    public static func detect(filename: String, fileType: Utilities.FourCharCode?, creator: Utilities.FourCharCode?) -> ClassicMacArchiveFormat? {
        if let typeStr = fileType?.stringValue {
            let creatorStr = creator?.stringValue ?? ""
            switch typeStr {
            case "SITD", "SIT!", "SIT5", "SIT2", "SIT ", "SITx":
                return .stuffIt
            case "dImg", "ROhd", "rohd", "UDIF", "ndif":
                return .diskImage
            case "disk":
                if ["SIT!", "SITx", "SIT2", "STi0"].contains(creatorStr) {
                    return .stuffIt
                }
                return .diskImage
            case "TEXT" where creatorStr == "BnHq":
                return .binHex
            case "mBIN":
                return .macBinary
            default:
                break
            }
        }
        return detect(filename: filename)
    }
}

/// Decoded/extracted Classic Mac file carrying both forks and full HFS Finder metadata.
public struct ClassicMacFile: Equatable, Sendable {
    public var filename: String
    public var fileType: Utilities.FourCharCode
    public var creator: Utilities.FourCharCode
    public var finderFlags: FinderFlags
    public var location: (v: Int16, h: Int16)
    public var folderID: UInt16
    public var isProtected: Bool
    public var scriptCode: Int8
    public var extendedFlags: Int8
    public var creationDate: Date?
    public var modificationDate: Date?
    public var dataFork: Data
    public var resourceFork: Data
    public var comment: String?

    public init(
        filename: String,
        fileType: Utilities.FourCharCode = Utilities.FourCharCode(0),
        creator: Utilities.FourCharCode = Utilities.FourCharCode(0),
        finderFlags: FinderFlags = FinderFlags(),
        location: (v: Int16, h: Int16) = (0, 0),
        folderID: UInt16 = 0,
        isProtected: Bool = false,
        scriptCode: Int8 = 0,
        extendedFlags: Int8 = 0,
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        dataFork: Data = Data(),
        resourceFork: Data = Data(),
        comment: String? = nil
    ) {
        self.filename = filename
        self.fileType = fileType
        self.creator = creator
        self.finderFlags = finderFlags
        self.location = location
        self.folderID = folderID
        self.isProtected = isProtected
        self.scriptCode = scriptCode
        self.extendedFlags = extendedFlags
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.dataFork = dataFork
        self.resourceFork = resourceFork
        self.comment = comment
    }

    public static func == (lhs: ClassicMacFile, rhs: ClassicMacFile) -> Bool {
        lhs.filename == rhs.filename
            && lhs.fileType == rhs.fileType
            && lhs.creator == rhs.creator
            && lhs.finderFlags == rhs.finderFlags
            && lhs.location.v == rhs.location.v
            && lhs.location.h == rhs.location.h
            && lhs.folderID == rhs.folderID
            && lhs.isProtected == rhs.isProtected
            && lhs.scriptCode == rhs.scriptCode
            && lhs.extendedFlags == rhs.extendedFlags
            && lhs.creationDate == rhs.creationDate
            && lhs.modificationDate == rhs.modificationDate
            && lhs.dataFork == rhs.dataFork
            && lhs.resourceFork == rhs.resourceFork
            && lhs.comment == rhs.comment
    }

    /// Synthesize a 32-byte Classic Mac FinderInfo structure for this file.
    public var finderInfo: FinderInfo {
        var fi = FinderInfo(isDirectory: false)
        fi.fileType = fileType
        fi.creator = creator
        fi.finderFlags = finderFlags
        fi.location = location
        fi.reservedFolder = folderID
        fi.scriptCode = scriptCode
        fi.extendedFlags = extendedFlags
        return fi
    }
}

/// Classic Mac OS (HFS / MacBinary / StuffIt) timestamp conversion (epoch: Jan 1, 1904 00:00:00 UTC).
public enum ClassicMacDate {
    /// Seconds between 1904-01-01 00:00:00 UTC and 1970-01-01 00:00:00 UTC.
    public static let epochOffset: TimeInterval = 2_082_844_800.0

    public static func date(fromMacTimestamp timestamp: UInt32) -> Date? {
        guard timestamp != 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(timestamp) - epochOffset)
    }

    public static func macTimestamp(from date: Date?) -> UInt32 {
        guard let date else { return 0 }
        let seconds = date.timeIntervalSince1970 + epochOffset
        if seconds <= 0 { return 0 }
        if seconds >= Double(UInt32.max) { return UInt32.max }
        return UInt32(seconds.rounded(.towardZero))
    }
}

/// Checksum algorithms used across Classic Mac archive and disk image formats.
public enum ClassicMacCRC {
    // MARK: - CRC-16-CCITT / XMODEM (poly 0x1021, init 0x0000, non-reflected)
    // Used by MacBinary II/III headers and BinHex 4.0 headers & forks.

    private static let ccittTable: [UInt16] = {
        var table = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt16(i) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
            table[i] = crc
        }
        return table
    }()

    public static func ccitt(_ data: Data, initial: UInt16 = 0) -> UInt16 {
        var crc = initial
        for byte in data {
            let idx = Int((crc >> 8) ^ UInt16(byte))
            crc = (crc << 8) ^ ccittTable[idx]
        }
        return crc
    }

    public static func ccitt(_ bytes: ArraySlice<UInt8>, initial: UInt16 = 0) -> UInt16 {
        var crc = initial
        for byte in bytes {
            let idx = Int((crc >> 8) ^ UInt16(byte))
            crc = (crc << 8) ^ ccittTable[idx]
        }
        return crc
    }

    // MARK: - CRC-16-IBM / ARC (poly 0xA001 reflected, init 0x0000)
    // Used by StuffIt Classic (1.5-4.x) and StuffIt 5 headers & forks.

    private static let ibmTable: [UInt16] = {
        var table = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt16(i)
            for _ in 0..<8 {
                if (crc & 0x0001) != 0 {
                    crc = (crc >> 1) ^ 0xA001
                } else {
                    crc >>= 1
                }
            }
            table[i] = crc
        }
        return table
    }()

    public static func ibm(_ data: Data, initial: UInt16 = 0) -> UInt16 {
        var crc = initial
        for byte in data {
            let idx = Int((crc ^ UInt16(byte)) & 0xFF)
            crc = (crc >> 8) ^ ibmTable[idx]
        }
        return crc
    }

    // MARK: - CRC-32 IEEE 802.3 (used by StuffIt Arsenic Method 15)

    private static let crc32Table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB8_8320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            table[i] = c
        }
        return table
    }()

    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crc32Table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    // MARK: - Disk Copy 4.2 32-bit Rotate-Right-1 Word Checksum

    public static func diskCopy42Checksum(_ data: Data) -> UInt32 {
        var sum: UInt32 = 0
        let count = data.count & ~1
        let base = data.startIndex
        var offset = 0
        while offset < count {
            let word = (UInt32(data[base + offset]) << 8) | UInt32(data[base + offset + 1])
            sum = sum &+ word
            sum = (sum >> 1) | (sum << 31)
            offset += 2
        }
        return sum
    }
}
