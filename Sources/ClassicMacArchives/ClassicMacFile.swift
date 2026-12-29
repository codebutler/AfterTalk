// ClassicMacFile.swift
// ClassicMacArchives
//
// Core model types, CRC/checksum utilities, Classic Mac epoch date helpers, and
// format detection for Classic Mac OS archives and disk images (WASI/Linux/macOS safe).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import Utilities

/// Errors thrown when decoding, decompressing, or inspecting Classic Mac archives and disk images.
///
/// Every parser in `ClassicMacArchives` is a strict binary/state-machine decoder that validates
/// header invariants, payload bounds, and format checksums (CRC-16-CCITT, CRC-16-IBM, CRC-32,
/// or Disk Copy 4.2 ROR-1) rather than relying on unchecked pointer casts or regex heuristics.
public enum ClassicMacArchiveError: Error, LocalizedError, Equatable, Sendable {
    /// Input bytes do not conform to the expected container or header signature.
    case invalidFormat(String)

    /// Input ended before the declared header, fork, block, or B-Tree record completed.
    case truncatedData(String)

    /// A header or fork checksum failed verification against the spec algorithm.
    case checksumMismatch(context: String, expected: UInt32, actual: UInt32)

    /// A StuffIt archive or entry uses a compression algorithm outside the implemented set.
    case unsupportedCompressionMethod(UInt8, name: String)

    /// An archive or entry has its encryption bit set and requires a password.
    case encryptedArchive(String)

    /// A disk image uses a volume or container format other than Classic HFS (`'BD'`).
    case unsupportedDiskImageFormat(String)

    /// An internal data structure (B-Tree chain, extent chain, Huffman tree, LZW table, BWT index) is malformed.
    case corruptedStructure(String)

    /// An archive exceeded a configured recursion depth, file count, or unpacked byte safety limit.
    case archiveLimitExceeded(String)

    /// Human-readable error description suitable for Platinum Finder error alerts.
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
        case .archiveLimitExceeded(let detail):
            return "Archive unpack safety limit exceeded: \(detail)"
        }
    }
}

/// Recognized Classic Mac archive, transport-encoding, and disk image formats.
///
/// Supports both content-based inspection (header magic + CRC/structure checks) and lightweight
/// metadata-based classification (HFS Type/Creator codes and filename extensions) used before
/// downloading a remote AFP file.
///
/// Authoritative format references:
/// - MacBinary I/II/III: Dennis Brothers *MacBinary II Standard* (1987); Leonard Rosenthol *MacBinary III Standard* (1996).
/// - BinHex 4.0: RFC 1741 (*MIME Content Type for BinHex Encoded Files*, Dec 1994).
/// - StuffIt: Raymond Lau StuffIt Classic (`SIT!`/`rLau`, 1.5–4.x) and Aladdin Systems StuffIt 5 (`StuffIt (c)1997-...`).
/// - HFS Disk Images: *Inside Macintosh: Files* (1992) Ch. 2; Apple *Disk Copy 4.2 Image Format Specification*;
///   *Inside Macintosh: Devices* (1994) Ch. 3 (Apple Partition Map).
public enum ClassicMacArchiveFormat: String, Equatable, Hashable, Sendable {
    /// MacBinary I, II, or III binary fork/metadata wrapper (`.bin`, `.macbin`).
    case macBinary
    /// BinHex 4.0 7-bit ASCII transport encoding (`.hqx`, RFC 1741).
    case binHex
    /// StuffIt Classic (`SIT!`) or StuffIt 5 archive (`.sit`, `.sea`).
    case stuffIt
    /// Classic HFS disk image — raw HFS, Disk Copy 4.2, or Apple Partition Map (`.dsk`, `.img`, `.smi`).
    case diskImage
    /// Lossless macOS ZIP archive (`.zip`), optionally carrying `__MACOSX/._*` AppleDouble v2 sidecars.
    case macZip

    /// Detect the format from raw payload bytes and/or filename extension.
    ///
    /// Probes content in descending order of signature specificity (BinHex preamble -> StuffIt magic
    /// -> PKZIP header -> HFS/DC42/APM volume -> MacBinary header + CRC/heuristics), falling back to
    /// the filename extension when `data` is `nil` or unrecognized.
    public static func detect(data: Data? = nil, filename: String? = nil) -> ClassicMacArchiveFormat? {
        if let data {
            if BinHex4.isBinHex(data) {
                return .binHex
            }
            if StuffItArchive.isStuffIt(data) {
                return .stuffIt
            }
            if MacZipArchive.isZip(data) {
                return .macZip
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

    /// Lightweight format detection using only the filename extension.
    ///
    /// Used by Platinum Finder to populate context menus and double-click routing on remote AFP
    /// items before downloading the file's data fork.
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
        if lower.hasSuffix(".zip") {
            return .macZip
        }
        if HFSVolume.isDiskImageFilename(lower) {
            return .diskImage
        }
        return nil
    }

    /// Lightweight format detection combining HFS Type/Creator codes with filename extension fallback.
    ///
    /// Inspects classic Mac OSType/Creator pairs per Apple's Finder Type/Creator registry and
    /// `Disk Copy 6.3.2` (`Disk_Copy_6.3.2.pef`, SHA-256 `0535fe8a...`, resource `hdi6` ID `32`,
    /// `FUN_1003ecf4`, `FUN_100528d4`):
    /// - StuffIt: types `'SITD'`, `'SIT!'`, `'SIT5'`, `'SIT2'`, `'SIT '`, `'SITx'`, or `'disk'` created by `'SIT!'`/`'SITx'`.
    /// - Disk Copy 4.2 / 6.x / NDIF / ShrinkWrap images: types `'dimg'` (NDIF R/W), `'rohd'` (NDIF R/O),
    ///   `'hdro'` (legacy NDIF R/O), `'hdc '` (legacy NDIF compressed), `'hdcm'` (Disk Copy 6.x compressed/SMI),
    ///   `'hdrv'` / `'DDim'` (raw images), `'dImg'` (Disk Copy 4.2), `'UDIF'`, `'ndif'`, or non-StuffIt `'disk'`.
    /// - BinHex 4.0: `'TEXT'` created by `'BnHq'`.
    /// - MacBinary: type `'mBIN'`.
    public static func detect(
        filename: String,
        fileType: Utilities.FourCharCode?,
        creator: Utilities.FourCharCode?
    ) -> ClassicMacArchiveFormat? {
        if let typeStr = fileType?.stringValue {
            let creatorStr = creator?.stringValue ?? ""
            switch typeStr {
            case "SITD", "SIT!", "SIT5", "SIT2", "SIT ", "SITx":
                return .stuffIt
            // Authentic Disk Copy 6.3.2 (hdi6 ID 32) and Disk Copy 4.2 ('dImg') image file types.
            case "dimg", "rohd", "hdro", "hdc ", "hdcm", "hdrv", "DDim", "dImg", "UDIF", "ndif":
                return .diskImage
            // Disk Copy 6.x Self-Mounting Images (.smi: 'APPL' created by 'oneb' or 'sImg', 08-archives-media.md §3.2).
            case "APPL" where creatorStr == "oneb" || creatorStr == "sImg":
                return .diskImage
            case "disk":
                // StuffIt Deluxe self-mounting/archive disk types reuse 'disk' with a StuffIt creator.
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

/// Decoded or extracted Classic Mac OS file carrying both forks and full HFS Finder metadata.
///
/// Mirrors the Classic Mac OS File Manager catalog model (*Inside Macintosh: Files*, Ch. 2,
/// `FInfo` + `FXInfo` = 32-byte FinderInfo, data fork, resource fork, and Desktop Database
/// Get Info comment) so decoded archives and HFS disk image files can be uploaded directly to
/// AFP servers or exported to MacBinary/xattrs without metadata loss.
public struct ClassicMacFile: Equatable, Sendable {
    /// Original Classic Mac filename (decoded from MacRoman, up to 31 bytes on HFS / 63 in MacBinary).
    public var filename: String

    /// 4-byte HFS File Type (`FInfo.fdType`, e.g., `'APPL'`, `'TEXT'`, `'PICT'`).
    public var fileType: Utilities.FourCharCode

    /// 4-byte HFS Creator code (`FInfo.fdCreator`, e.g., `'ttxt'`, `'RSED'`, `'SIT!'`).
    public var creator: Utilities.FourCharCode

    /// 16-bit Finder flags (`FInfo.fdFlags`: invisible, bundle, custom icon, stationery, 3-bit label color).
    public var finderFlags: FinderFlags

    /// Icon coordinates inside the parent Finder window (`FInfo.fdLocation`, big-endian `(v, h)`).
    public var location: (v: Int16, h: Int16)

    /// Legacy folder/window identifier (`FInfo.fdFldr`, preserved for MacBinary round-trips).
    public var folderID: UInt16

    /// File lock/protected attribute (`filFlags` bit 0 in HFS; offset 81 bit 0 in MacBinary).
    public var isProtected: Bool

    /// Filename script code (`FXInfo.fdScript`, MacBinary III offset 106; `0` = Roman).
    public var scriptCode: Int8

    /// Extended Finder flags (`FXInfo.fdXFlags`, MacBinary III offset 107).
    public var extendedFlags: Int8

    /// HFS creation timestamp (converted from seconds since 1904-01-01 00:00:00 UTC).
    public var creationDate: Date?

    /// HFS modification timestamp (converted from seconds since 1904-01-01 00:00:00 UTC).
    public var modificationDate: Date?

    /// Uncompressed data fork payload.
    public var dataFork: Data

    /// Uncompressed Classic Mac Resource Manager fork payload (`ResourceFork`).
    public var resourceFork: Data

    /// Optional Finder Get Info comment (MacRoman; stored after resource fork in MacBinary II/III).
    public var comment: String?

    /// Initialize a `ClassicMacFile` with explicit forks and HFS Finder metadata.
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

    /// Memberwise equality including the `(v, h)` location tuple.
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

    /// Synthesize a 32-byte Classic Mac `FinderInfo` (`FInfo` 16B + `FXInfo` 16B) for AFP or xattr storage.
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

    /// Sanitize a filename to valid MacRoman bytes up to `maxBytes` (63 bytes for MacBinary & BinHex 4.0).
    ///
    /// Replaces path separators (`:`, `/`) with `-`, drops ASCII control characters (`< 0x20`, `0x7F`),
    /// and truncates on a character boundary without exceeding `maxBytes` MacRoman bytes.
    internal static func sanitizeMacRomanBytes(_ name: String, maxBytes: Int = 63) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(min(name.utf8.count, maxBytes))
        for scalar in name.unicodeScalars {
            let mapped: UnicodeScalar
            if scalar == ":" || scalar == "/" {
                mapped = "-"
            } else if scalar.value < 32 || scalar.value == 127 {
                continue
            } else {
                mapped = scalar
            }
            let encoded = MacRomanCodec.encodeWithReplacement(String(mapped))
            if bytes.count + encoded.count > maxBytes {
                break
            }
            bytes.append(contentsOf: encoded)
        }
        let decoded = MacRomanCodec.decode(bytes) ?? ""
        if bytes.isEmpty || decoded == "." || decoded == ".." {
            return Array("Untitled".utf8)
        }
        return bytes
    }
}

/// Classic Mac OS timestamp conversion between HFS/MacBinary/StuffIt unsigned 32-bit timestamps and `Date`.
///
/// Per *Inside Macintosh: Operating System Utilities* (Ch. 4, *Date, Time, and Measurement Utilities*)
/// and *Inside Macintosh: Files* (Ch. 2, p. 2-58), Classic Mac OS timestamps count unsigned seconds
/// since midnight on **January 1, 1904** (`0x00000000` indicates an unset/unknown timestamp).
public enum ClassicMacDate {
    /// Exact number of seconds between 1904-01-01 00:00:00 UTC and 1970-01-01 00:00:00 UTC.
    ///
    /// Derived from 66 years + 17 leap days (1904, 1908, …, 1968) = 24,107 days × 86,400 s/day.
    public static let epochOffset: TimeInterval = 2_082_844_800.0

    /// Convert a Classic Mac 1904-epoch unsigned 32-bit timestamp into a `Date`.
    ///
    /// Returns `nil` when `timestamp == 0`, which Classic Mac OS uses to denote an unset timestamp.
    public static func date(fromMacTimestamp timestamp: UInt32) -> Date? {
        guard timestamp != 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(timestamp) - epochOffset)
    }

    /// Convert an optional `Date` into a Classic Mac 1904-epoch `UInt32` timestamp (clamped to `0...UInt32.max`).
    ///
    /// Returns `0` for `nil` or dates earlier than 1904-01-01 00:00:00 UTC.
    public static func macTimestamp(from date: Date?) -> UInt32 {
        guard let date else { return 0 }
        let seconds = date.timeIntervalSince1970 + epochOffset
        if seconds <= 0 { return 0 }
        if seconds >= Double(UInt32.max) { return UInt32.max }
        return UInt32(seconds.rounded(.towardZero))
    }
}

/// Checksum and CRC algorithms required by Classic Mac archive and disk image specifications.
///
/// Implements four distinct integrity primitives used across vintage Macintosh formats:
/// 1. **CRC-16-CCITT / XMODEM** (`0x1021`, init `0x0000`, MSB-first, unreflected) — MacBinary II/III & BinHex 4.0.
/// 2. **CRC-16-IBM / ARC** (`0x8005`, reflected `0xA001`, init `0x0000`, LSB-first) — StuffIt Classic & StuffIt 5.
/// 3. **CRC-32 IEEE 802.3** (`0x04C11DB7`, reflected `0xEDB88320`, init/xor `0xFFFFFFFF`) — StuffIt Arsenic (Method 15).
/// 4. **Disk Copy 4.2 ROR-1 Word Checksum** — Apple Disk Copy 4.2 data/tag payload verification.
public enum ClassicMacCRC {
    // MARK: - CRC-16-CCITT / XMODEM (poly 0x1021, init 0x0000, non-reflected)

    /// Precomputed 256-entry lookup table for CRC-16/XMODEM (polynomial `x^16 + x^12 + x^5 + 1` = `0x1021`).
    private static let ccittTable: [UInt16] = {
        var table = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt16(i) << 8
            for _ in 0..<8 {
                // Shift MSB out; XOR with generator polynomial 0x1021 when bit 15 was 1.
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

    /// Compute CRC-16-CCITT/XMODEM (poly `0x1021`, init `0x0000`, RefIn=false, RefOut=false, XorOut=`0x0000`).
    ///
    /// Used by:
    /// - **MacBinary II / III** (*MacBinary II Standard*, 1987, bytes `0..<124` stored at `124..125`).
    /// - **BinHex 4.0** (RFC 1741 Section 3: header, data fork, and resource fork CRCs). Note that
    ///   shifting each input byte into the high byte of the accumulator (`crc ^= byte << 8`) produces
    ///   the exact mathematical equivalent of RFC 1741's bit-serial shift followed by two `0x00` flush bytes.
    ///
    /// Standard check value: `ccitt(Data("123456789".utf8)) == 0x31C3`.
    public static func ccitt(_ data: Data, initial: UInt16 = 0) -> UInt16 {
        var crc = initial
        for byte in data {
            let idx = Int((crc >> 8) ^ UInt16(byte))
            crc = (crc << 8) ^ ccittTable[idx]
        }
        return crc
    }

    /// Compute CRC-16-CCITT/XMODEM over a contiguous byte slice.
    ///
    /// Identical parameterization to ``ccitt(_:initial:)`` (`0x1021`, init `0x0000`, unreflected).
    public static func ccitt(_ bytes: ArraySlice<UInt8>, initial: UInt16 = 0) -> UInt16 {
        var crc = initial
        for byte in bytes {
            let idx = Int((crc >> 8) ^ UInt16(byte))
            crc = (crc << 8) ^ ccittTable[idx]
        }
        return crc
    }

    // MARK: - CRC-16-IBM / ARC (poly 0xA001 reflected, init 0x0000)

    /// Precomputed 256-entry lookup table for reflected CRC-16-IBM / ARC (reflected poly `0xA001`).
    private static let ibmTable: [UInt16] = {
        var table = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt16(i)
            for _ in 0..<8 {
                // Reflected LSB-first division against 0xA001 (bit-reversal of 0x8005).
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

    /// Compute CRC-16-IBM / ARC (poly `0x8005`, reflected `0xA001`, init `0x0000`, RefIn=true, RefOut=true).
    ///
    /// Used by **StuffIt Classic (1.5–4.x)** entry headers (bytes `0..<110`) and uncompressed forks,
    /// and by **StuffIt 5** entry headers (CRC field at offset `+32..+33` zeroed) and non-Arsenic forks.
    ///
    /// Standard check value: `ibm(Data("123456789".utf8)) == 0xBB3D`.
    public static func ibm(_ data: Data, initial: UInt16 = 0) -> UInt16 {
        var crc = initial
        for byte in data {
            let idx = Int((crc ^ UInt16(byte)) & 0xFF)
            crc = (crc >> 8) ^ ibmTable[idx]
        }
        return crc
    }

    // MARK: - CRC-32 IEEE 802.3 (used by StuffIt Arsenic Method 15)

    /// Precomputed 256-entry lookup table for reflected IEEE 802.3 CRC-32 (`0xEDB88320`).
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

    /// Compute IEEE 802.3 CRC-32 (reflected poly `0xEDB88320`, init `0xFFFFFFFF`, XorOut `0xFFFFFFFF`).
    ///
    /// Used at the end of **StuffIt 5 Arsenic (Method 15)** compressed streams to verify the
    /// reconstructed uncompressed fork payload.
    ///
    /// Standard check value: `crc32(Data("123456789".utf8)) == 0xCBF43926`.
    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crc32Table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    // MARK: - Disk Copy 4.2 32-bit Rotate-Right-1 Word Checksum

    /// Compute Apple Disk Copy 4.2's 32-bit rotate-right-by-1 16-bit word checksum.
    ///
    /// Per Apple's *Disk Copy 4.2 Image Format Specification* (1991), the data checksum (header
    /// offset `72..75`) sums big-endian `UInt16` words across the payload, rotating the 32-bit
    /// accumulator right by 1 bit (`ROR.L #1`) after every word addition.
    public static func diskCopy42Checksum(_ data: Data) -> UInt32 {
        var sum: UInt32 = 0
        // Process complete 16-bit big-endian words; any odd trailing byte is ignored per spec.
        let count = data.count & ~1
        let base = data.startIndex
        var offset = 0
        while offset < count {
            let word = (UInt32(data[base + offset]) << 8) | UInt32(data[base + offset + 1])
            sum = sum &+ word
            // 68000 ROR.L #1 on the 32-bit running accumulator
            sum = (sum >> 1) | (sum << 31)
            offset += 2
        }
        return sum
    }
}
