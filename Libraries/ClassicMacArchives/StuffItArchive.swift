// StuffItArchive.swift
// ClassicMacArchives
//
// Parser and extractor for StuffIt Classic (1.5-4.x: SIT! / rLau) and StuffIt 5
// ("StuffIt (c)1997-...") archives, preserving folder trees, data forks, resource
// forks, Type/Creator, Finder flags, and timestamps (WASI/Linux/macOS safe).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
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
    public let fileType: Utilities.FourCharCode
    /// 4-byte HFS Creator code (`FInfo.fdCreator`), or zero for directories.
    public let creator: Utilities.FourCharCode
    /// 16-bit Classic Mac Finder flags (`FInfo.fdFlags`).
    public let finderFlags: FinderFlags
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

    /// Slash-joined relative path within the archive.
    public var relativePath: String {
        pathComponents.joined(separator: "/")
    }
}

/// Pure-Swift parser and extractor for StuffIt Classic (`.sit`, 1.5–4.x) and StuffIt 5 archives.
///
/// ### StuffIt Classic (1.5–4.x) Binary Layout (Raymond Lau / Aladdin Systems)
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
///   0       1   Resource fork method (bits 0..3 = method, bit 7 = encrypted; 32 = start dir, 33 = end dir)
///   1       1   Data fork method     (bits 0..3 = method, bit 7 = encrypted; 32 = start dir, 33 = end dir)
///   2       1   Filename length (1..63)
///   3..65  63   MacRoman filename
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
/// 104..109  6   Reserved / extended
/// 110..111  2   Header CRC-16-IBM over bytes 0..<110 (UInt16 BE)
/// ```
///
/// ### StuffIt 5 (`"StuffIt (c)1997-..."`) Binary Layout
/// - **100-byte Archive Header:** 80-byte ASCII copyright banner, 4-byte version/flags (`80..83`),
///   4-byte total length (`84..87`), 4-byte root/header field (`88..91`), 2-byte root count (`92..93`),
///   4-byte first entry offset (`94..97`).
/// - **Linked Entry Records (`0xA5A5A5A5`):** 48-byte fixed primary header + MacRoman filename +
///   secondary Finder/resource-fork header (`32B` in v1, `36B` in v3, plus `14B` resource fork header
///   when `flags2 & 0x01 != 0`), followed by compressed resource fork and compressed data fork.
public struct StuffItArchive: Sendable {
    /// Detected archive format version (Classic or StuffIt 5).
    public let version: StuffItFormatVersion
    /// Flattened depth-first list of all folders and files in the archive.
    public let entries: [StuffItEntry]
    private let rawData: Data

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

    /// Parse a StuffIt Classic (1.5–4.x) or StuffIt 5 archive header and directory tree.
    ///
    /// Does not decompress fork payloads eagerly; call ``extract(_:)`` on individual entries to
    /// decompress their data and resource forks.
    ///
    /// - Throws: ``ClassicMacArchiveError/unsupportedCompressionMethod(_:name:)`` for StuffIt X (`.sitx`),
    ///   ``ClassicMacArchiveError/checksumMismatch(context:expected:actual:)`` if an entry header CRC-16-IBM
    ///   fails, or ``ClassicMacArchiveError/invalidFormat(_:)`` / ``ClassicMacArchiveError/truncatedData(_:)``.
    public static func parse(_ data: Data) throws -> StuffItArchive {
        // Reject StuffIt X (.sitx) explicitly with a clear user-facing error.
        if data.count >= 8, data.safeSubdata(offset: 0, length: 8) == stuffItXPrefix {
            throw ClassicMacArchiveError.unsupportedCompressionMethod(
                0xFF,
                name: "StuffIt X (.sitx) archives are not supported"
            )
        }

        // StuffIt 5 ("StuffIt (c)1997-...")
        if data.count >= 100, data.safeSubdata(offset: 0, length: 16) == stuffIt5Prefix {
            return try parseStuffIt5(data)
        }

        // StuffIt Classic (SIT! / rLau)
        if data.count >= 22 {
            let sig = data.readUInt32(at: 0)
            let rLau = data.readUInt32(at: 10)
            if classicSignatures.contains(sig) && rLau == rLauSignature {
                return try parseClassic(data)
            }
        }

        throw ClassicMacArchiveError.invalidFormat("Data does not start with a recognized StuffIt archive signature")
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
    private static func parseClassic(_ data: Data) throws -> StuffItArchive {
        let formatVersion = data.byte(at: 14) ?? 1
        let declaredTopLevelCount = Int(data.readUInt16(at: 4))
        let declaredArchiveLen = Int(data.readUInt32(at: 6))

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

            // Bytes 0..1: resource/data fork method bytes; bit 7 (0x80) flags password encryption.
            let rawRsrcMethod = header[0]
            let rawDataMethod = header[1]
            let isEncrypted = ((rawRsrcMethod & 0x80) != 0) || ((rawDataMethod & 0x80) != 0)
            let rsrcMethod = rawRsrcMethod & 0x7F
            let dataMethod = rawDataMethod & 0x7F

            // Pseudo-method 33 marks the end of the innermost open folder (no payload bytes follow).
            if rsrcMethod == 33 || dataMethod == 33 {
                if !folderStack.isEmpty {
                    folderStack.removeLast()
                }
                cursor += entryHeaderSize
                continue
            }

            // Byte 2: Pascal filename length (1..63); bytes 3..<(3+nameLen): MacRoman name.
            let nameLen = min(63, Int(header[2]))
            let nameData = header.subdata(in: 3..<(3 + nameLen))
            let rawName = MacRomanCodec.decode(nameData) ?? "Untitled"
            let name = rawName.isEmpty ? "Untitled" : rawName

            // Offsets 66..83: HFS Type, Creator, Finder flags, creation & modification dates (1904 epoch).
            let fileType = Utilities.FourCharCode(header.readUInt32(at: 66))
            let creator = Utilities.FourCharCode(header.readUInt32(at: 70))
            let finderFlags = FinderFlags(rawValue: header.readUInt16(at: 74))
            let creationDate = ClassicMacDate.date(fromMacTimestamp: header.readUInt32(at: 76))
            let modificationDate = ClassicMacDate.date(fromMacTimestamp: header.readUInt32(at: 80))

            // Offsets 84..103: uncompressed/compressed lengths and CRC-16-IBM values for both forks.
            let rsrcUncompLen = Int(header.readUInt32(at: 84))
            let dataUncompLen = Int(header.readUInt32(at: 88))
            let rsrcCompLen = Int(header.readUInt32(at: 92))
            let dataCompLen = Int(header.readUInt32(at: 96))
            let rsrcCRC = header.readUInt16(at: 100)
            let dataCRC = header.readUInt16(at: 102)

            cursor += entryHeaderSize

            // Pseudo-method 32 opens a nested folder; subsequent entries belong to this folder until method 33.
            if rsrcMethod == 32 || dataMethod == 32 {
                if folderStack.isEmpty { topLevelCount += 1 }
                let path = folderStack + [name]
                entries.append(StuffItEntry(
                    pathComponents: path,
                    name: name,
                    isDirectory: true,
                    fileType: Utilities.FourCharCode(0),
                    creator: Utilities.FourCharCode(0),
                    finderFlags: finderFlags,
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
            let dataOffset = cursor + rsrcCompLen
            let nextCursor = dataOffset + dataCompLen
            guard nextCursor <= limit else {
                throw ClassicMacArchiveError.truncatedData("StuffIt entry '\(name)' payload extends past end of archive")
            }

            let dMethod = dataMethod & 0x0F
            let rMethod = rsrcMethod & 0x0F
            entries.append(StuffItEntry(
                pathComponents: folderStack + [name],
                name: name,
                isDirectory: false,
                fileType: fileType,
                creator: creator,
                finderFlags: finderFlags,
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
    private static func parseStuffIt5(_ data: Data) throws -> StuffItArchive {
        guard data.count >= 100 else {
            throw ClassicMacArchiveError.truncatedData("StuffIt 5 header requires at least 100 bytes")
        }

        // Offset 94..97: absolute byte offset of the first 0xA5A5A5A5 entry record (per StuffIt 5 header spec).
        let firstEntryOffset = Int(data.readUInt32(at: 94))
        guard firstEntryOffset >= 84 && firstEntryOffset < data.count else {
            throw ClassicMacArchiveError.corruptedStructure("Invalid StuffIt 5 first entry offset \(firstEntryOffset)")
        }

        // Map directory entry offset -> full ancestor path components for child path reconstruction.
        var dirPaths: [Int: [String]] = [:]
        var entries: [StuffItEntry] = []
        var visitedOffsets: Set<Int> = []
        var pendingSiblings: [Int] = []
        var cursor = firstEntryOffset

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

            // Primary header fields: flags (+9: 0x40=dir, 0x20=encrypted), dates (+10..+17),
            // links (+22=next sibling, +26=parent dir), nameLen (+30), fork lengths/CRC (+34..+43).
            let flags = data.byte(at: cursor + 9) ?? 0
            let isDir = (flags & 0x40) != 0
            let isEncrypted = (flags & 0x20) != 0
            let creationDate = ClassicMacDate.date(fromMacTimestamp: data.readUInt32(at: cursor + 10))
            let modificationDate = ClassicMacDate.date(fromMacTimestamp: data.readUInt32(at: cursor + 14))
            let nextOffset = Int(data.readUInt32(at: cursor + 22))
            let parentOffset = Int(data.readUInt32(at: cursor + 26))
            let nameSize = Int(data.readUInt16(at: cursor + 30))
            let dataUncompLen = Int(data.readUInt32(at: cursor + 34))
            let dataCompLen = Int(data.readUInt32(at: cursor + 38))
            let dataCRC = data.readUInt16(at: cursor + 42)

            guard 48 + nameSize <= headerSize,
                  let nameData = data.safeSubdata(offset: cursor + 48, length: nameSize) else {
                throw ClassicMacArchiveError.corruptedStructure("StuffIt 5 filename exceeds header bounds")
            }
            let rawName = MacRomanCodec.decode(nameData) ?? "Untitled"
            let name = rawName.isEmpty ? "Untitled" : rawName

            let parentPath = dirPaths[parentOffset] ?? []
            let fullPath = parentPath + [name]

            // StuffIt 5 sentinel: a directory record with dataUncompLen == 0xFFFFFFFF marks end-of-folder.
            if isDir && data.readUInt32(at: cursor + 34) == 0xFFFF_FFFF {
                cursor = popNextCursor(preferred: nextOffset)
                continue
            }

            // Secondary header begins immediately at cursor + headerSize:
            // flags2 (2B, bit 0 = has resource fork), unknown (2B), Type (4B), Creator (4B), FinderFlags (2B).
            // Base length is 32 bytes for entry version 1, or 36 bytes for version 3.
            let secStart = cursor + headerSize
            var secPos = secStart
            var fileType = Utilities.FourCharCode(0)
            var creator = Utilities.FourCharCode(0)
            var finderFlags = FinderFlags()
            var rsrcUncompLen = 0
            var rsrcCompLen = 0
            var rsrcCRC: UInt16 = 0
            var rsrcMethod: UInt8 = 0
            var hasRsrcFork = false

            if secPos + 2 <= data.count {
                let flags2 = data.readUInt16(at: secPos)
                hasRsrcFork = (flags2 & 0x01) != 0
                let baseSecSize = (version == 1) ? 32 : 36
                if secPos + baseSecSize <= data.count {
                    fileType = Utilities.FourCharCode(data.readUInt32(at: secPos + 4))
                    creator = Utilities.FourCharCode(data.readUInt32(at: secPos + 8))
                    finderFlags = FinderFlags(rawValue: data.readUInt16(at: secPos + 12))
                    secPos += baseSecSize
                }
                // Optional 14-byte resource fork descriptor when flags2 bit 0 is set.
                if !isDir && hasRsrcFork && secPos + 14 <= data.count {
                    rsrcUncompLen = Int(data.readUInt32(at: secPos))
                    rsrcCompLen = Int(data.readUInt32(at: secPos + 4))
                    rsrcCRC = data.readUInt16(at: secPos + 8)
                    rsrcMethod = data.byte(at: secPos + 12) ?? 0
                    let rsrcPassLen = Int(data.byte(at: secPos + 13) ?? 0)
                    secPos += 14 + rsrcPassLen
                }
            }

            if isDir {
                dirPaths[cursor] = fullPath
                entries.append(StuffItEntry(
                    pathComponents: fullPath,
                    name: name,
                    isDirectory: true,
                    fileType: Utilities.FourCharCode(0),
                    creator: Utilities.FourCharCode(0),
                    finderFlags: finderFlags,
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
                // For directory entries, field +38..+41 stores the byte offset of the first child entry.
                let firstChildOffset = Int(data.readUInt32(at: cursor + 38))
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
                let dataOffset = secPos + (hasRsrcFork ? rsrcCompLen : 0)

                entries.append(StuffItEntry(
                    pathComponents: fullPath,
                    name: name,
                    isDirectory: false,
                    fileType: fileType,
                    creator: creator,
                    finderFlags: finderFlags,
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
                    let afterData = dataOffset + dataCompLen
                    if afterData < data.count && data.readUInt32(at: afterData) == stuffIt5EntryMagic {
                        cursor = popNextCursor(preferred: afterData)
                    } else {
                        cursor = popNextCursor(preferred: 0)
                    }
                }
            }
        }

        return StuffItArchive(version: .stuffIt5, entries: entries, rawData: data)
    }
}
