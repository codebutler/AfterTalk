// StuffItArchive.swift
// ClassicMacArchives
//
// Parser and extractor for StuffIt Classic (1.5-4.x: SIT! / rLau) and StuffIt 5
// ("StuffIt (c)1997-...") archives, preserving folder trees, data forks, resource
// forks, Type/Creator, Finder flags, and timestamps (WASI/Linux/macOS safe).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import ClassicMacFormats
import Utilities

/// Archive container generation detected in a StuffIt (`.sit`) stream.
///
/// - `classic`: Raymond Lau StuffIt 1.5–4.x (`SIT!`/`ST46`/`ST50`/… + `rLau` 22-byte header,
///   112-byte sequential entry headers with method `32`/`33` folder delimiters).
/// - `stuffIt5`: Aladdin Systems StuffIt 5 (`"StuffIt (c)1997-..."` 80-byte banner + 20-byte
///   header, `0xA5A5A5A5`-prefixed linked entry headers with parent/next/child offsets).
public enum StuffItFormatVersion: Equatable, Sendable {
    /// StuffIt Classic (1.5–4.x), carrying the 1-byte header format version at archive offset 14.
    case classic(UInt8)
    /// StuffIt 5.x (`"StuffIt (c)1997-..."`).
    case stuffIt5
}

/// Position of an icon in its Finder window (`FInfo.fdLocation`).
public struct FinderLocation: Equatable, Sendable {
    public var v: Int16 = 0
    public var h: Int16 = 0
}

/// A parsed file or directory entry inside a StuffIt Classic or StuffIt 5 archive.
///
/// Captures both the hierarchical path within the archive and all Classic Mac Finder metadata
/// (`fileType`, `creator`, `finderFlags`, 1904-epoch timestamps) plus internal fork offsets,
/// compression method IDs, and CRC-16-IBM checksums needed for on-demand extraction.
public struct StuffItEntry: Equatable, Sendable {
    /// Relative path components from the archive root (e.g., `["Software", "SimpleText"]`).
    public let pathComponents: [String]
    /// Leaf filename or folder name (decoded from MacRoman).
    public let name: String
    /// `true` if this entry represents a directory rather than a file.
    public let isDirectory: Bool
    /// 4-byte HFS File Type (`FInfo.fdType`), or zero for directories.
    public let fileType: ClassicMacFormats.FourCharCode
    /// 4-byte HFS Creator code (`FInfo.fdCreator`), or zero for directories.
    public let creator: ClassicMacFormats.FourCharCode
    /// 16-bit Classic Mac Finder flags (`FInfo.fdFlags`).
    public let finderFlags: FinderFlags
    /// Position of the icon in its window (`FInfo.fdLocation`), or zero for directories.
    public let location: FinderLocation
    /// File/folder creation timestamp (from Mac 1904-epoch seconds).
    public let creationDate: Date?
    /// File/folder modification timestamp (from Mac 1904-epoch seconds).
    public let modificationDate: Date?
    /// StuffIt compression method identifier for the data fork (low 4 bits in Classic; full byte in v5).
    public let dataMethod: UInt8
    /// StuffIt compression method identifier for the resource fork.
    public let resourceMethod: UInt8
    /// Expected uncompressed byte count of the data fork.
    public let dataUncompressedLength: Int
    /// Expected uncompressed byte count of the resource fork.
    public let resourceUncompressedLength: Int
    /// `true` if the entry has its password/encryption flag set (bit 7 in Classic, bit 5 in v5).
    public let isEncrypted: Bool

    internal let dataOffset: Int
    internal let dataCompressedLength: Int
    internal let dataCRC: UInt16
    internal let resourceOffset: Int
    internal let resourceCompressedLength: Int
    internal let resourceCRC: UInt16
    internal let verifyDataCRC: Bool
    internal let verifyResourceCRC: Bool

    /// Bytes of both forks once they are unpacked, as the header says. Each length can be the largest `Int` of a
    /// 32-bit system (WebAssembly), so add them only as `Int64`.
    public var unpackedByteCount: Int64 {
        Int64(dataUncompressedLength) + Int64(resourceUncompressedLength)
    }

    /// Slash-joined relative path within the archive.
    public var relativePath: String {
        pathComponents.joined(separator: "/")
    }
}

/// Pure-Swift parser and extractor for StuffIt Classic (`.sit`, 1.5–4.x) and StuffIt 5 archives.
///
/// ### StuffIt Classic (1.5–4.x) Binary Layout (Raymond Lau / Aladdin Systems)
/// Verified against `StuffIt Expander 5.5` (`UnStuffEnginePPC.pef`, SHA-256 `3f72716e...`,
/// `FUN_1000f8c0` archive header & `FUN_1000ce6c` 112-byte entry decoder).
/// **22-byte Archive Header:**
/// ```
/// Offset  Size  Field
///   0..3    4   Signature ("SIT!", "ST46", "ST50", "ST60", "ST65", "STin", "STi2"-"STi4")
///   4..5    2   Top-level entry count (UInt16 BE)
///   6..9    4   Total archive byte length (UInt32 BE)
///  10..13   4   Author signature "rLau" (0x724C6175)
///  14       1   Format version (1 = 1.5, 2 = 1.5.1–4.x)
///  15..21   7   Reserved
/// ```
/// **112-byte Entry Header** (followed immediately by compressed resource fork, then compressed data fork):
/// ```
/// Offset  Size  Field
///   0       1   Resource fork method (bits 0..3 = method, bit 4 (0x10) & bit 7 (0x80) = encrypted;
///               32 (0x20) = start dir, 33 (0x21) = end dir, 48 (0x30) = encrypted start dir,
///               49 (0x31) = encrypted end dir)
///   1       1   Data fork method     (same bit flags and folder markers)
///   2       1   Filename length (1..63; Classic HFS uses 1..31)
///   3..65  63   MacRoman filename (34..65 may hold StuffIt 2+/3+ extended metadata)
///  66..69   4   HFS File Type
///  70..73   4   HFS File Creator
///  74..75   2   Finder flags (UInt16 BE)
///  76..79   4   Creation date (Mac 1904 epoch, UInt32 BE)
///  80..83   4   Modification date (Mac 1904 epoch, UInt32 BE)
///  84..87   4   Resource fork uncompressed length (UInt32 BE)
///  88..91   4   Data fork uncompressed length (UInt32 BE)
///  92..95   4   Resource fork compressed length (UInt32 BE)
///  96..99   4   Data fork compressed length (UInt32 BE)
/// 100..101  2   Resource fork CRC-16-IBM (UInt16 BE)
/// 102..103  2   Data fork CRC-16-IBM (UInt16 BE)
/// 104..109  6   Encryption metadata / reserved
/// 110..111  2   Header CRC-16-IBM over bytes 0..<110 (UInt16 BE)
/// ```
///
/// ### StuffIt 5 (`"StuffIt (c)1997-..."`) Binary Layout
/// Verified against `StuffIt Expander 5.5` (`UnStuffEnginePPC.pef`, `FUN_1000f8c0`,
/// `FUN_1000d334`, `FUN_1000dc44`, `FUN_1000ef30`):
/// - **100+ byte Archive Header:** 80-byte ASCII copyright banner, 4-byte version/flags (`80..83`),
///   4-byte total length (`84..87`), 4-byte header/root field (`88..91`), 2-byte root count (`92..93`),
///   4-byte `firstEntryOffset` (`94..97`), and 2-byte Archive Header CRC-16-IBM (`98..99`, over
///   `0..<firstEntryOffset` with bytes `98..99` zeroed).
/// - **Linked Entry Records (`0xA5A5A5A5`):** 48-byte fixed primary header (for files: `dataPassInfoLen`
///   at `+44` precedes the filename at `+48`; for folders: `firstChildOffset` at `+34` or `0xFFFFFFFF`
///   EndFolder sentinel, `uncompressedFolderSize` at `+38`, `compressedFolderSize` at `+42`,
///   `itemCount` at `+46`) + filename + optional comment, followed by the OS-specific secondary header:
///   - `version == 1` (Classic Mac OS): `36` bytes (`+0..+1` `flags2`, `+2..+3` secondary CRC-16-IBM,
///     `+4..+19` `FInfo`, `+20..+35` `FXInfo`) + optional `14 + rsrcPassInfoLen` (`+36+10`) byte
///     resource fork descriptor when `(flags2 & 0x01) != 0`.
///   - `version == 2` (DOS/Windows): `4` bytes.
///   - `version == 3` (Unix/POSIX): `32` bytes.
///   - `version == 4` (Win32): `14` bytes.
public struct StuffItArchive: Sendable {
    /// Detected archive format version (Classic or StuffIt 5).
    public let version: StuffItFormatVersion
    /// Flattened depth-first list of all folders and files in the archive.
    public let entries: [StuffItEntry]
    /// Set when the file ends before the archive does, for example after an interrupted download, or when
    /// the list of entries leads to a place that holds none. ``entries`` then holds what was found.
    public let truncation: ClassicMacArchiveError?
    private let rawData: Data

    private init(
        version: StuffItFormatVersion, entries: [StuffItEntry], truncation: ClassicMacArchiveError? = nil, rawData: Data
    ) {
        self.version = version
        self.entries = entries
        self.truncation = truncation
        self.rawData = rawData
    }

    /// Valid 4-byte primary magic signatures for StuffIt Classic 1.5–4.x archives.
    private static let classicSignatures: Set<UInt32> = [
        0x5349_5421, // "SIT!"
        0x5354_3436, // "ST46"
        0x5354_3530, // "ST50"
        0x5354_3630, // "ST60"
        0x5354_3635, // "ST65"
        0x5354_696E, // "STin"
        0x5354_6932, // "STi2"
        0x5354_6933, // "STi3"
        0x5354_6934, // "STi4"
    ]
    /// Raymond Lau secondary signature `"rLau"` (`0x724C6175`) at archive offset `10..13`.
    private static let rLauSignature: UInt32 = 0x724C_6175
    /// StuffIt 5 per-entry magic word `0xA5A5A5A5`.
    private static let stuffIt5EntryMagic: UInt32 = 0xA5A5_A5A5
    /// StuffIt X (`.sitx`) magic prefix `"StuffIt!"`.
    private static let stuffItXPrefix = Data("StuffIt!".utf8)
    /// StuffIt 5 copyright banner prefix `"StuffIt (c)1997-"`.
    private static let stuffIt5Prefix = Data("StuffIt (c)1997-".utf8)

    /// Quick signature check for StuffIt Classic, StuffIt 5, or StuffIt X archives.
    public static func isStuffIt(_ data: Data) -> Bool {
        if data.count >= 22 {
            let sig = data.readUInt32(at: 0)
            let rLau = data.readUInt32(at: 10)
            if classicSignatures.contains(sig) && rLau == rLauSignature {
                return true
            }
        }
        if data.count >= 100, let head = data.safeSubdata(offset: 0, length: 16), head == stuffIt5Prefix {
            return true
        }
        if data.count >= 16, let head = data.safeSubdata(offset: 0, length: 8), head == stuffItXPrefix {
            return true
        }
        return false
    }

    /// Most entries (files plus folders) listed from one archive by default; same as
    /// ``MacZipArchive/defaultMaxEntries`` and well above any classic Mac software archive.
    public static let defaultMaxEntries = MacZipArchive.defaultMaxEntries

    /// Deepest folder nesting accepted.
    ///
    /// Same 64-level limit ``ClassicMacUnpacker`` applies to HFS volumes, which is where the archived
    /// folders came from. Every entry stores its whole folder path, so unlimited nesting makes a file of
    /// bare folder headers use memory quadratic in its size.
    static let maxFolderDepth = 64

    /// Throw ``ClassicMacArchiveError/archiveLimitExceeded(_:)`` if one more entry inside `folderDepth` folders would
    /// exceed `maxEntries` or ``maxFolderDepth``.
    private static func checkLimits(entryCount: Int, folderDepth: Int, maxEntries: Int) throws {
        guard entryCount < maxEntries else {
            throw ClassicMacArchiveError.archiveLimitExceeded(
                "StuffIt archive contains more than \(maxEntries) entries"
            )
        }
        guard folderDepth <= maxFolderDepth else {
            throw ClassicMacArchiveError.archiveLimitExceeded(
                "StuffIt folder nesting exceeds \(maxFolderDepth) levels"
            )
        }
    }

    /// Parse a StuffIt Classic (1.5–4.x) or StuffIt 5 archive header and directory tree.
    ///
    /// Does not decompress fork payloads eagerly; call ``extract(_:)`` on individual entries to
    /// decompress their data and resource forks.
    ///
    /// - Parameter maxEntries: Most files plus folders to list before throwing
    ///   ``ClassicMacArchiveError/archiveLimitExceeded(_:)``.
    /// - Throws: ``ClassicMacArchiveError/unsupportedCompressionMethod(_:name:)`` for StuffIt X (`.sitx`),
    ///   ``ClassicMacArchiveError/checksumMismatch(context:expected:actual:)`` if an entry header CRC-16-IBM
    ///   fails, or ``ClassicMacArchiveError/invalidFormat(_:)`` / ``ClassicMacArchiveError/truncatedData(_:)``.
    public static func parse(_ data: Data, maxEntries: Int = defaultMaxEntries) throws -> StuffItArchive {
        // Reject StuffIt X (.sitx) explicitly with a clear user-facing error.
        if data.count >= 8, data.safeSubdata(offset: 0, length: 8) == stuffItXPrefix {
            throw ClassicMacArchiveError.unsupportedCompressionMethod(
                0xFF,
                name: "StuffIt X (.sitx) archives are not supported"
            )
        }

        // StuffIt 5 ("StuffIt (c)1997-...")
        if data.count >= 100, data.safeSubdata(offset: 0, length: 16) == stuffIt5Prefix {
            return try parseStuffIt5(data, maxEntries: maxEntries)
        }

        // StuffIt Classic (SIT! / rLau)
        if data.count >= 22 {
            let sig = data.readUInt32(at: 0)
            let rLau = data.readUInt32(at: 10)
            if classicSignatures.contains(sig) && rLau == rLauSignature {
                return try parseClassic(data, maxEntries: maxEntries)
            }
        }

        throw ClassicMacArchiveError.invalidFormat("Data does not start with a recognized StuffIt archive signature")
    }

    /// Bytes that all files together have once they are unpacked, as their headers say.
    public var unpackedByteCount: Int64 {
        entries.reduce(0) { $0 + $1.unpackedByteCount }
    }

    /// Throws when the files together are larger than a real archive of this size would hold.
    ///
    /// For callers that extract one entry after another: each entry has its own limit, but thousands of them could
    /// still fill a disk. The limit is the one of ``ClassicMacUnpacker``, or 16 times the archive if that is more.
    ///
    /// - Parameter maxTotalBytes: A limit to use instead.
    public func checkUnpackedSize(maxTotalBytes: Int64? = nil) throws {
        let limit = maxTotalBytes ?? max(ClassicMacUnpackOptions.defaultOptions.maxTotalBytes, Int64(rawData.count) * 16)
        guard unpackedByteCount <= limit else {
            throw ClassicMacArchiveError.archiveLimitExceeded(
                "the files need \(unpackedByteCount) bytes, and at most \(limit) are allowed for this archive"
            )
        }
    }

    /// Decompress and extract a single file entry into a `ClassicMacFile` with both forks and FinderInfo.
    ///
    /// Dispatches each fork through ``StuffItDecompressor/decompress(_:method:uncompressedLength:)``
    /// and verifies the entry's CRC-16-IBM fork checksums (Arsenic Method 15 verifies its own
    /// internal IEEE 802.3 CRC-32 instead of CRC-16-IBM).
    ///
    /// - Throws: ``ClassicMacArchiveError/encryptedArchive(_:)`` for password-protected entries,
    ///   ``ClassicMacArchiveError/unsupportedCompressionMethod(_:name:)``,
    ///   ``ClassicMacArchiveError/checksumMismatch(context:expected:actual:)``, or decompression errors.
    public func extract(_ entry: StuffItEntry) throws -> ClassicMacFile {
        guard !entry.isDirectory else {
            throw ClassicMacArchiveError.invalidFormat("Cannot extract directory entry '\(entry.name)' as a file")
        }
        if entry.isEncrypted {
            throw ClassicMacArchiveError.encryptedArchive("Entry '\(entry.name)' is password-protected")
        }

        // Decompress resource fork first (stored ahead of data fork on disk in both Classic and v5).
        let rsrcFork: Data
        if entry.resourceUncompressedLength > 0 {
            guard let comp = rawData.safeSubdata(offset: entry.resourceOffset, length: entry.resourceCompressedLength) else {
                throw ClassicMacArchiveError.truncatedData("Resource fork truncated for '\(entry.name)'")
            }
            rsrcFork = try StuffItDecompressor.decompress(
                comp,
                method: entry.resourceMethod,
                uncompressedLength: entry.resourceUncompressedLength
            )
            if entry.verifyResourceCRC && entry.resourceCRC != 0 {
                let actual = ClassicMacCRC.ibm(rsrcFork)
                if actual != entry.resourceCRC {
                    throw ClassicMacArchiveError.checksumMismatch(
                        context: "StuffIt resource fork '\(entry.name)'",
                        expected: UInt32(entry.resourceCRC),
                        actual: UInt32(actual)
                    )
                }
            }
        } else {
            rsrcFork = Data()
        }

        // Decompress data fork and verify CRC-16-IBM when applicable.
        let dataFork: Data
        if entry.dataUncompressedLength > 0 {
            guard let comp = rawData.safeSubdata(offset: entry.dataOffset, length: entry.dataCompressedLength) else {
                throw ClassicMacArchiveError.truncatedData("Data fork truncated for '\(entry.name)'")
            }
            dataFork = try StuffItDecompressor.decompress(
                comp,
                method: entry.dataMethod,
                uncompressedLength: entry.dataUncompressedLength
            )
            if entry.verifyDataCRC && entry.dataCRC != 0 {
                let actual = ClassicMacCRC.ibm(dataFork)
                if actual != entry.dataCRC {
                    throw ClassicMacArchiveError.checksumMismatch(
                        context: "StuffIt data fork '\(entry.name)'",
                        expected: UInt32(entry.dataCRC),
                        actual: UInt32(actual)
                    )
                }
            }
        } else {
            dataFork = Data()
        }

        return ClassicMacFile(
            filename: entry.name,
            fileType: entry.fileType,
            creator: entry.creator,
            finderFlags: entry.finderFlags,
            location: (v: entry.location.v, h: entry.location.h),
            creationDate: entry.creationDate,
            modificationDate: entry.modificationDate,
            dataFork: dataFork,
            resourceFork: rsrcFork
        )
    }

    // MARK: - StuffIt Classic (1.5 - 4.x)

    /// Parse sequential 112-byte StuffIt Classic entry headers starting at byte offset 22.
    ///
    /// Tracks folder nesting via pseudo-methods `32` (start folder) and `33` (end folder) and
    /// validates each entry header's CRC-16-IBM over bytes `0..<110`.
    private static func parseClassic(_ data: Data, maxEntries: Int) throws -> StuffItArchive {
        let formatVersion = data.byte(at: 14) ?? 1
        let declaredTopLevelCount = Int(data.readUInt16(at: 4))
        let declaredArchiveLen = data.readLength(at: 6)

        // Validate declared archive length when present so truncated archives fail instead of silently returning partial lists.
        if declaredArchiveLen > data.count {
            throw ClassicMacArchiveError.truncatedData(
                "StuffIt archive truncated (declared \(declaredArchiveLen) bytes, got \(data.count))"
            )
        }
        let limit = (declaredArchiveLen >= 22) ? declaredArchiveLen : data.count

        var entries: [StuffItEntry] = []
        var folderStack: [String] = []
        var topLevelCount = 0
        var cursor = 22
        let entryHeaderSize = 112

        while cursor < limit {
            guard cursor + entryHeaderSize <= limit,
                  let header = data.safeSubdata(offset: cursor, length: entryHeaderSize) else {
                throw ClassicMacArchiveError.truncatedData(
                    "Incomplete StuffIt classic entry header at offset \(cursor) (\(limit - cursor) trailing bytes)"
                )
            }

            // Offset 110..111: CRC-16-IBM over header bytes 0..<110.
            let storedHeaderCRC = header.readUInt16(at: 110)
            let computedHeaderCRC = ClassicMacCRC.ibm(header.subdata(in: 0..<110))
            if storedHeaderCRC != 0 && storedHeaderCRC != computedHeaderCRC {
                throw ClassicMacArchiveError.checksumMismatch(
                    context: "StuffIt classic entry header at offset \(cursor)",
                    expected: UInt32(storedHeaderCRC),
                    actual: UInt32(computedHeaderCRC)
                )
            }

            // Bytes 0..1: resource/data fork method bytes (UnStuffEnginePPC.pef FUN_1000ce6c):
            // Both bit 4 (0x10, StuffIt 1.5–4.x encryption) and bit 7 (0x80, StuffIt 3+ extended encryption)
            // mark an entry as encrypted.
            let rawRsrcMethod = header[0]
            let rawDataMethod = header[1]
            let isEncrypted = ((rawRsrcMethod & 0x90) != 0) || ((rawDataMethod & 0x90) != 0)
            let rsrcMethod = rawRsrcMethod & 0x7F
            let dataMethod = rawDataMethod & 0x7F

            // Pseudo-methods 33 (0x21) and 49 (0x31, encrypted) mark the end of the innermost open folder
            // (UnStuffEnginePPC.pef FUN_1000ce6c; no payload bytes follow).
            if rsrcMethod == 33 || rsrcMethod == 49 || dataMethod == 33 || dataMethod == 49 {
                if !folderStack.isEmpty {
                    folderStack.removeLast()
                }
                cursor += entryHeaderSize
                continue
            }

            // `folderStack` holds the open folders, so an entry here sits at depth folderStack.count.
            try checkLimits(entryCount: entries.count, folderDepth: folderStack.count, maxEntries: maxEntries)

            // Byte 2: Pascal filename length (1..63); bytes 3..<(3+nameLen): MacRoman name.
            let nameLen = min(63, Int(header[2]))
            let nameData = header.subdata(in: 3..<(3 + nameLen))
            let rawName = MacRomanCodec.decode(nameData) ?? "Untitled"
            let name = rawName.isEmpty ? "Untitled" : rawName

            // Offsets 66..83: HFS Type, Creator, Finder flags, creation & modification dates (1904 epoch).
            let fileType = ClassicMacFormats.FourCharCode(header.readUInt32(at: 66))
            let creator = ClassicMacFormats.FourCharCode(header.readUInt32(at: 70))
            let finderFlags = FinderFlags(rawValue: header.readUInt16(at: 74))
            // Offset 62 (0x3E): `fdLocation`. Older archives have only the name field here, so it counts only
            // if the checksum at offset 34 (0x22) over the 32 bytes before it is right.
            let hasExtendedInfo = header.readUInt16(at: 34) == ClassicMacCRC.ibm(header.subdata(in: 2..<34))
            let location = hasExtendedInfo ? FinderLocation(
                v: Int16(bitPattern: header.readUInt16(at: 62)), h: Int16(bitPattern: header.readUInt16(at: 64))
            ) : FinderLocation()
            let creationDate = ClassicMacDate.date(fromMacTimestamp: header.readUInt32(at: 76))
            let modificationDate = ClassicMacDate.date(fromMacTimestamp: header.readUInt32(at: 80))

            // Offsets 84..103: uncompressed/compressed lengths and CRC-16-IBM values for both forks.
            let rsrcUncompLen = header.readLength(at: 84)
            let dataUncompLen = header.readLength(at: 88)
            let rsrcCompLen = header.readLength(at: 92)
            let dataCompLen = header.readLength(at: 96)
            let rsrcCRC = header.readUInt16(at: 100)
            let dataCRC = header.readUInt16(at: 102)

            cursor += entryHeaderSize

            // Pseudo-methods 32 (0x20) and 48 (0x30, encrypted) open a nested folder
            // (UnStuffEnginePPC.pef FUN_1000ce6c); subsequent entries belong to this folder until 33/49.
            if rsrcMethod == 32 || rsrcMethod == 48 || dataMethod == 32 || dataMethod == 48 {
                if folderStack.isEmpty { topLevelCount += 1 }
                let path = folderStack + [name]
                entries.append(StuffItEntry(
                    pathComponents: path,
                    name: name,
                    isDirectory: true,
                    fileType: ClassicMacFormats.FourCharCode(0),
                    creator: ClassicMacFormats.FourCharCode(0),
                    finderFlags: finderFlags,
                    location: FinderLocation(),
                    creationDate: creationDate,
                    modificationDate: modificationDate,
                    dataMethod: 0,
                    resourceMethod: 0,
                    dataUncompressedLength: 0,
                    resourceUncompressedLength: 0,
                    isEncrypted: isEncrypted,
                    dataOffset: 0,
                    dataCompressedLength: 0,
                    dataCRC: 0,
                    resourceOffset: 0,
                    resourceCompressedLength: 0,
                    resourceCRC: 0,
                    verifyDataCRC: false,
                    verifyResourceCRC: false
                ))
                folderStack.append(name)
                continue
            }

            if folderStack.isEmpty { topLevelCount += 1 }

            // Compressed resource fork immediately precedes compressed data fork.
            let rsrcOffset = cursor
            guard rsrcCompLen <= limit - cursor, dataCompLen <= limit - cursor - rsrcCompLen else {
                throw ClassicMacArchiveError.truncatedData("StuffIt entry '\(name)' payload extends past end of archive")
            }
            let dataOffset = cursor + rsrcCompLen
            let nextCursor = dataOffset + dataCompLen

            let dMethod = dataMethod & 0x0F
            let rMethod = rsrcMethod & 0x0F
            entries.append(StuffItEntry(
                pathComponents: folderStack + [name],
                name: name,
                isDirectory: false,
                fileType: fileType,
                creator: creator,
                finderFlags: finderFlags,
                location: location,
                creationDate: creationDate,
                modificationDate: modificationDate,
                dataMethod: dMethod,
                resourceMethod: rMethod,
                dataUncompressedLength: dataUncompLen,
                resourceUncompressedLength: rsrcUncompLen,
                isEncrypted: isEncrypted,
                dataOffset: dataOffset,
                dataCompressedLength: dataCompLen,
                dataCRC: dataCRC,
                resourceOffset: rsrcOffset,
                resourceCompressedLength: rsrcCompLen,
                resourceCRC: rsrcCRC,
                verifyDataCRC: dMethod != 15,
                verifyResourceCRC: rMethod != 15
            ))

            cursor = nextCursor
        }

        guard folderStack.isEmpty else {
            throw ClassicMacArchiveError.truncatedData(
                "StuffIt archive truncated with \(folderStack.count) unclosed folder(s)"
            )
        }
        if declaredTopLevelCount > 0 && topLevelCount < declaredTopLevelCount {
            throw ClassicMacArchiveError.truncatedData(
                "StuffIt archive truncated (expected \(declaredTopLevelCount) top-level entries, found \(topLevelCount))"
            )
        }

        return StuffItArchive(version: .classic(formatVersion), entries: entries, rawData: data)
    }

    // MARK: - StuffIt 5 ("StuffIt (c)1997-...")

    /// Parse StuffIt 5 linked entry blocks (`0xA5A5A5A5`) starting from header offset `94..97`.
    ///
    /// Maintains a visited-offset cycle guard and an explicit `pendingSiblings` stack so nested
    /// directories with both `firstChildOffset` and `nextOffset` siblings are traversed completely
    /// even when an archive omits explicit `0xFFFFFFFF` end-of-folder markers.
    private static func parseStuffIt5(_ data: Data, maxEntries: Int) throws -> StuffItArchive {
        guard data.count >= 100 else {
            throw ClassicMacArchiveError.truncatedData("StuffIt 5 header requires at least 100 bytes")
        }

        // Offset 94..97: absolute byte offset of the first 0xA5A5A5A5 entry record
        // (UnStuffEnginePPC.pef FUN_1000f8c0).
        let firstEntryOffset = data.readLength(at: 94)
        guard firstEntryOffset >= 84 && firstEntryOffset < data.count else {
            throw ClassicMacArchiveError.corruptedStructure("Invalid StuffIt 5 first entry offset \(firstEntryOffset)")
        }

        // Offset 98..99: Archive Header CRC-16-IBM over 0..<firstEntryOffset with bytes 98..99 zeroed
        // (UnStuffEnginePPC.pef FUN_1000f8c0). Verify when non-zero.
        if firstEntryOffset >= 100 {
            let storedArchiveCRC = data.readUInt16(at: 98)
            if storedArchiveCRC != 0, var archiveHeaderCopy = data.safeSubdata(offset: 0, length: firstEntryOffset) {
                archiveHeaderCopy[98] = 0
                archiveHeaderCopy[99] = 0
                let computedArchiveCRC = ClassicMacCRC.ibm(archiveHeaderCopy)
                if computedArchiveCRC != storedArchiveCRC {
                    throw ClassicMacArchiveError.checksumMismatch(
                        context: "StuffIt 5 archive header",
                        expected: UInt32(storedArchiveCRC),
                        actual: UInt32(computedArchiveCRC)
                    )
                }
            }
        }

        // Map directory entry offset -> full ancestor path components for child path reconstruction.
        var dirPaths: [Int: [String]] = [:]
        var entries: [StuffItEntry] = []
        var visitedOffsets: Set<Int> = []
        var pendingSiblings: [Int] = []
        var cursor = firstEntryOffset
        // Compressed bytes of all forks that are in the archive.
        var payloadBytes = 0

        func popNextCursor(preferred: Int) -> Int {
            if preferred > 0 && preferred < data.count && !visitedOffsets.contains(preferred) {
                return preferred
            }
            while let next = pendingSiblings.popLast() {
                if next > 0 && next < data.count && !visitedOffsets.contains(next) {
                    return next
                }
            }
            return 0
        }

        while cursor > 0 && cursor + 48 <= data.count {
            guard visitedOffsets.insert(cursor).inserted else {
                throw ClassicMacArchiveError.corruptedStructure("Cycle detected in StuffIt 5 entry chain at \(cursor)")
            }

            let magic = data.readUInt32(at: cursor)
            guard magic == stuffIt5EntryMagic else {
                break
            }

            let version = data.byte(at: cursor + 4) ?? 1
            let headerSize = Int(data.readUInt16(at: cursor + 6))
            guard headerSize >= 48, cursor + headerSize <= data.count else {
                throw ClassicMacArchiveError.truncatedData("StuffIt 5 entry header truncated at \(cursor)")
            }

            // StuffIt 5 entry header CRC-16-IBM covers the entire primary header with bytes +32..+33 zeroed.
            let storedHeaderCRC = data.readUInt16(at: cursor + 32)
            if storedHeaderCRC != 0, var headerCopy = data.safeSubdata(offset: cursor, length: headerSize) {
                headerCopy[32] = 0
                headerCopy[33] = 0
                let computed = ClassicMacCRC.ibm(headerCopy)
                if computed != storedHeaderCRC {
                    throw ClassicMacArchiveError.checksumMismatch(
                        context: "StuffIt 5 entry header at offset \(cursor)",
                        expected: UInt32(storedHeaderCRC),
                        actual: UInt32(computed)
                    )
                }
            }

            // Primary header fields (UnStuffEnginePPC.pef FUN_1000d334 / FUN_1000dc44):
            // flags (+9: 0x40=dir, 0x20=encrypted), dates (+10..+17), links (+18=prev, +22=next sibling,
            // +26=parent dir), nameSize (+30), and type-dependent fields at +34..+47:
            // - Files: +34 dataUncompLen, +38 dataCompLen, +42 dataCRC, +44 dataPassInfoLen, +46 dataMethod.
            // - Folders: +34 firstChildOffset (0xFFFFFFFF = EndFolder), +38 uncompSize, +42 compSize, +46 itemCount.
            let flags = data.byte(at: cursor + 9) ?? 0
            let isDir = (flags & 0x40) != 0
            let isEncrypted = (flags & 0x20) != 0
            // Archives made on DOS and Unix (versions 2 and 3) hold UTC, the others local time
            // (docs/reverse-engineering/08-archives-media.md, section 2.2).
            let timeZone: TimeZone = version == 2 || version == 3 ? .gmt : .current
            let creationDate = ClassicMacDate.date(fromMacTimestamp: data.readUInt32(at: cursor + 10), in: timeZone)
            let modificationDate = ClassicMacDate.date(
                fromMacTimestamp: data.readUInt32(at: cursor + 14), in: timeZone)
            let nextOffset = data.readLength(at: cursor + 22)
            let parentOffset = data.readLength(at: cursor + 26)
            let nameSize = Int(data.readUInt16(at: cursor + 30))
            let field34 = data.readUInt32(at: cursor + 34)
            let dataUncompLen = data.readLength(at: cursor + 34)
            let dataCompLen = data.readLength(at: cursor + 38)
            let dataCRC = data.readUInt16(at: cursor + 42)

            // StuffIt 5 EndFolder sentinel: directory record with +34 == 0xFFFFFFFF has no name or secondary header.
            if isDir && field34 == 0xFFFF_FFFF {
                cursor = popNextCursor(preferred: nextOffset)
                continue
            }

            // For file records, non-zero dataPassInfoLen at +44 places encryption info bytes at +48
            // immediately BEFORE the filename (UnStuffEnginePPC.pef FUN_1000dc44 / FUN_1000ef30).
            let dataPassInfoLen = isDir ? 0 : Int(data.byte(at: cursor + 44) ?? 0)
            // No system that StuffIt 5 runs on has longer names. Every entry stores its whole path.
            guard nameSize <= 255 else {
                throw ClassicMacArchiveError.corruptedStructure("StuffIt 5 filename of \(nameSize) bytes")
            }
            let nameStart = 48 + dataPassInfoLen
            guard nameStart + nameSize <= headerSize,
                  let nameData = data.safeSubdata(offset: cursor + nameStart, length: nameSize) else {
                throw ClassicMacArchiveError.corruptedStructure("StuffIt 5 filename exceeds header bounds")
            }
            let rawName = MacRomanCodec.decode(nameData) ?? "Untitled"
            let name = rawName.isEmpty ? "Untitled" : rawName

            let parentPath = dirPaths[parentOffset] ?? []
            try checkLimits(entryCount: entries.count, folderDepth: parentPath.count, maxEntries: maxEntries)
            let fullPath = parentPath + [name]

            // Secondary header begins immediately at cursor + headerSize
            // (UnStuffEnginePPC.pef FUN_1000d334 / FUN_1000dc44 / FUN_1000ef30):
            // Base length by entry OS version (+4):
            //   1 (Classic Mac OS) = 36 B (0x24): +0 flags2, +2 secCRC, +4..+19 FInfo, +20..+35 FXInfo
            //   2 (DOS/Windows)    =  4 B (0x04)
            //   3 (Unix/POSIX)     = 32 B (0x20)
            //   4 (Win32)          = 14 B (0x0E)
            let secStart = cursor + headerSize
            var secPos = secStart
            var fileType = ClassicMacFormats.FourCharCode(0)
            var creator = ClassicMacFormats.FourCharCode(0)
            var finderFlags = FinderFlags()
            var location = FinderLocation()
            var rsrcUncompLen = 0
            var rsrcCompLen = 0
            var rsrcCRC: UInt16 = 0
            var rsrcMethod: UInt8 = 0
            var hasRsrcFork = false

            let baseSecSize: Int
            switch version {
            case 1: baseSecSize = 36
            case 2: baseSecSize = 4
            case 3: baseSecSize = 32
            case 4: baseSecSize = 14
            default: baseSecSize = 36
            }

            if version == 1 {
                if secStart + baseSecSize <= data.count {
                    let flags2 = data.readUInt16(at: secStart)
                    hasRsrcFork = !isDir && ((flags2 & 0x01) != 0)

                    // Determine full secondary header span so secondary CRC-16-IBM covers
                    // both the 36-byte Mac header and any 14 + rsrcPassInfoLen resource fork descriptor.
                    var secTotalLen = baseSecSize
                    var rsrcPassInfoLen = 0
                    if hasRsrcFork {
                        guard secStart + baseSecSize + 14 <= data.count else {
                            throw ClassicMacArchiveError.truncatedData(
                                "StuffIt 5 resource fork descriptor truncated at offset \(secStart)"
                            )
                        }
                        // Resource descriptor +10 (secStart + 46 = +0x2E) is rsrcPassInfoLen, NOT +13 (rsrcPassLen).
                        rsrcPassInfoLen = Int(data.byte(at: secStart + baseSecSize + 10) ?? 0)
                        secTotalLen = baseSecSize + 14 + rsrcPassInfoLen
                        guard secStart + secTotalLen <= data.count else {
                            throw ClassicMacArchiveError.truncatedData(
                                "StuffIt 5 secondary header truncated at offset \(secStart)"
                            )
                        }
                    }

                    // Verify secondary header CRC-16-IBM at +2..+3 (zeroed over 0..<secTotalLen) when non-zero
                    // (UnStuffEnginePPC.pef FUN_1000dc44).
                    let storedSecCRC = data.readUInt16(at: secStart + 2)
                    if storedSecCRC != 0, var secCopy = data.safeSubdata(offset: secStart, length: secTotalLen) {
                        secCopy[2] = 0
                        secCopy[3] = 0
                        let computedSecCRC = ClassicMacCRC.ibm(secCopy)
                        if computedSecCRC != storedSecCRC {
                            throw ClassicMacArchiveError.checksumMismatch(
                                context: "StuffIt 5 secondary header at offset \(secStart)",
                                expected: UInt32(storedSecCRC),
                                actual: UInt32(computedSecCRC)
                            )
                        }
                    }

                    fileType = ClassicMacFormats.FourCharCode(data.readUInt32(at: secStart + 4))
                    creator = ClassicMacFormats.FourCharCode(data.readUInt32(at: secStart + 8))
                    finderFlags = FinderFlags(rawValue: data.readUInt16(at: secStart + 12))
                    location = FinderLocation(
                        v: Int16(bitPattern: data.readUInt16(at: secStart + 14)),
                        h: Int16(bitPattern: data.readUInt16(at: secStart + 16))
                    )

                    if hasRsrcFork {
                        let rsrcDesc = secStart + baseSecSize
                        rsrcUncompLen = data.readLength(at: rsrcDesc)
                        rsrcCompLen = data.readLength(at: rsrcDesc + 4)
                        rsrcCRC = data.readUInt16(at: rsrcDesc + 8)
                        rsrcMethod = data.byte(at: rsrcDesc + 12) ?? 0
                    }
                    secPos = secStart + secTotalLen
                }
            } else if secStart + baseSecSize <= data.count {
                secPos = secStart + baseSecSize
            }

            if isDir {
                dirPaths[cursor] = fullPath
                entries.append(StuffItEntry(
                    pathComponents: fullPath,
                    name: name,
                    isDirectory: true,
                    fileType: ClassicMacFormats.FourCharCode(0),
                    creator: ClassicMacFormats.FourCharCode(0),
                    finderFlags: finderFlags,
                    location: FinderLocation(),
                    creationDate: creationDate,
                    modificationDate: modificationDate,
                    dataMethod: 0,
                    resourceMethod: 0,
                    dataUncompressedLength: 0,
                    resourceUncompressedLength: 0,
                    isEncrypted: isEncrypted,
                    dataOffset: 0,
                    dataCompressedLength: 0,
                    dataCRC: 0,
                    resourceOffset: 0,
                    resourceCompressedLength: 0,
                    resourceCRC: 0,
                    verifyDataCRC: false,
                    verifyResourceCRC: false
                ))
                // For directory entries, field +34..+37 (+0x22) stores firstChildOffset
                // (UnStuffEnginePPC.pef FUN_1000d334; +38..+41 is uncompressedFolderSize).
                let firstChildOffset = data.readLength(at: cursor + 34)
                if firstChildOffset > cursor && firstChildOffset < data.count {
                    if nextOffset > 0 && nextOffset < data.count {
                        pendingSiblings.append(nextOffset)
                    }
                    cursor = firstChildOffset
                } else {
                    cursor = popNextCursor(preferred: nextOffset)
                }
            } else {
                let dataMethod = data.byte(at: cursor + 46) ?? 0
                let rsrcOffset = secPos
                let dataOffset = secPos.saturatingAdd(hasRsrcFork ? rsrcCompLen : 0)

                // Every file has its own data. Entries that share it would unpack a small archive into any amount,
                // and the work would repeat for each of them. What lies past the end of a cut-off archive is not
                // counted.
                let payloadEnd = min(data.count, dataOffset.saturatingAdd(dataCompLen))
                payloadBytes += max(0, payloadEnd - rsrcOffset)
                guard payloadBytes <= data.count else {
                    throw ClassicMacArchiveError.corruptedStructure("StuffIt 5 entries share their data")
                }

                entries.append(StuffItEntry(
                    pathComponents: fullPath,
                    name: name,
                    isDirectory: false,
                    fileType: fileType,
                    creator: creator,
                    finderFlags: finderFlags,
                    location: location,
                    creationDate: creationDate,
                    modificationDate: modificationDate,
                    dataMethod: dataMethod,
                    resourceMethod: rsrcMethod,
                    dataUncompressedLength: dataUncompLen,
                    resourceUncompressedLength: hasRsrcFork ? rsrcUncompLen : 0,
                    isEncrypted: isEncrypted,
                    dataOffset: dataOffset,
                    dataCompressedLength: dataCompLen,
                    dataCRC: dataCRC,
                    resourceOffset: rsrcOffset,
                    resourceCompressedLength: hasRsrcFork ? rsrcCompLen : 0,
                    resourceCRC: rsrcCRC,
                    // Skip CRC-16 independently only for the specific fork compressed with Arsenic (Method 15),
                    // since Arsenic carries its own trailing 32-bit IEEE CRC inside the stream.
                    verifyDataCRC: dataMethod != 15,
                    verifyResourceCRC: rsrcMethod != 15
                ))

                if nextOffset > 0 {
                    cursor = popNextCursor(preferred: nextOffset)
                } else {
                    let afterData = dataOffset.saturatingAdd(dataCompLen)
                    if afterData < data.count && data.readUInt32(at: afterData) == stuffIt5EntryMagic {
                        cursor = popNextCursor(preferred: afterData)
                    } else {
                        cursor = popNextCursor(preferred: 0)
                    }
                }
            }
        }

        // Offset 84..87: total archive length (`docs/reverse-engineering/08-archives-media.md` §2.1).
        let declaredLength = data.readLength(at: 84)
        let truncation: ClassicMacArchiveError?
        if declaredLength > data.count {
            truncation = .truncatedData("StuffIt 5 archive has \(data.count) of \(declaredLength) bytes, so files are missing")
        } else if cursor > 0 {
            truncation = .truncatedData("StuffIt 5 archive has no entry at offset \(cursor), so files may be missing")
        } else {
            truncation = nil
        }
        return StuffItArchive(version: .stuffIt5, entries: entries, truncation: truncation, rawData: data)
    }
}
