// MacZipArchive.swift
// ClassicMacArchives
//
// Pure-Swift lossless macOS `.zip` (`__MACOSX` AppleDouble v2) archive reader & writer.
// Preserves Classic Mac data forks, resource forks (Entry ID 2), 32-byte FinderInfo (Entry ID 9),
// and file dates (Entry ID 8 + Info-ZIP 0x5455 Extended Timestamp) across macOS, Linux, and WASI.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import Utilities

/// A single file or directory entry inside a ``MacZipArchive``.
///
/// Mirrors the Classic Mac OS catalog model (*Inside Macintosh: Files*, Ch. 2) so both
/// single files and nested folder trees round-trip losslessly between AFP volumes,
/// local macOS/Linux filesystems, and WASI `/demo/` browser downloads.
public struct MacZipEntry: Equatable, Sendable {
    /// Relative path components from the archive root (e.g., `["Utilities", "ResEdit"]`).
    /// Never contains empty segments, `"."`, `".."`, or path separators.
    public var pathComponents: [String]

    /// True for a directory entry, false for a file entry.
    public var isDirectory: Bool

    /// Uncompressed data fork bytes (always empty for directories).
    public var dataFork: Data

    /// Uncompressed Classic Mac Resource Manager fork bytes (from `__MACOSX/.../._<name>` Entry ID 2).
    public var resourceFork: Data

    /// Optional 32-byte Classic Mac FinderInfo (`FInfo`+`FXInfo` for files, `DInfo`+`DXInfo` for folders;
    /// from `__MACOSX/.../._<name>` Entry ID 9).
    public var finderInfo: FinderInfo?

    /// Creation timestamp (from AppleDouble Entry ID 8 or Info-ZIP `0x5455` `UT` extra field).
    public var creationDate: Date?

    /// Modification timestamp (from AppleDouble Entry ID 8, Info-ZIP `0x5455` `UT`, or DOS header time).
    public var modificationDate: Date?

    /// True if this entry was paired with a `__MACOSX/.../._<name>` AppleDouble sidecar when parsed.
    public var hasAppleDoubleMetadata: Bool

    /// POSIX-style relative path joined with `"/"` (e.g., `"Utilities/ResEdit"`).
    public var relativePath: String {
        pathComponents.joined(separator: "/")
    }

    /// Final path component (the file or folder name).
    public var name: String {
        pathComponents.last ?? ""
    }

    /// Initialize a ``MacZipEntry`` with explicit path, forks, FinderInfo, and timestamps.
    public init(
        pathComponents: [String],
        isDirectory: Bool = false,
        dataFork: Data = Data(),
        resourceFork: Data = Data(),
        finderInfo: FinderInfo? = nil,
        creationDate: Date? = nil,
        modificationDate: Date? = nil,
        hasAppleDoubleMetadata: Bool = false
    ) {
        self.pathComponents = pathComponents
        self.isDirectory = isDirectory
        self.dataFork = dataFork
        self.resourceFork = resourceFork
        self.finderInfo = finderInfo
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.hasAppleDoubleMetadata = hasAppleDoubleMetadata
    }

    /// Convenience initializer wrapping a ``ClassicMacFile`` at `pathComponents`.
    ///
    /// If `pathComponents` is empty, uses `[file.filename]`.
    public init(pathComponents: [String] = [], file: ClassicMacFile) {
        let resolvedPath = pathComponents.isEmpty ? [file.filename] : pathComponents
        self.init(
            pathComponents: resolvedPath,
            isDirectory: false,
            dataFork: file.dataFork,
            resourceFork: file.resourceFork,
            finderInfo: file.finderInfo,
            creationDate: file.creationDate,
            modificationDate: file.modificationDate,
            hasAppleDoubleMetadata: !file.resourceFork.isEmpty || file.finderInfo.data.contains(where: { $0 != 0 })
        )
    }

    /// Convert a file entry into a ``ClassicMacFile`` ready for AFP upload or MacBinary/local export.
    public func toClassicMacFile() -> ClassicMacFile {
        let fi = finderInfo ?? FinderInfo(isDirectory: false)
        return ClassicMacFile(
            filename: name,
            fileType: fi.fileType,
            creator: fi.creator,
            finderFlags: fi.finderFlags,
            location: fi.location,
            folderID: fi.reservedFolder,
            isProtected: false,
            scriptCode: fi.scriptCode,
            extendedFlags: fi.extendedFlags,
            creationDate: creationDate,
            modificationDate: modificationDate,
            dataFork: dataFork,
            resourceFork: resourceFork
        )
    }

    /// True when this entry carries a non-empty resource fork or non-zero 32-byte FinderInfo
    /// requiring a `__MACOSX/.../._<name>` AppleDouble v2 sidecar in the `.zip` archive.
    public var needsAppleDoubleSidecar: Bool {
        if !resourceFork.isEmpty { return true }
        if let fi = finderInfo, fi.data.contains(where: { $0 != 0 }) {
            return true
        }
        return false
    }

    /// Memberwise equality comparing optional `FinderInfo` by its 32-byte wire representation.
    public static func == (lhs: MacZipEntry, rhs: MacZipEntry) -> Bool {
        lhs.pathComponents == rhs.pathComponents
            && lhs.isDirectory == rhs.isDirectory
            && lhs.dataFork == rhs.dataFork
            && lhs.resourceFork == rhs.resourceFork
            && lhs.finderInfo?.isDirectory == rhs.finderInfo?.isDirectory
            && lhs.finderInfo?.data == rhs.finderInfo?.data
            && lhs.creationDate == rhs.creationDate
            && lhs.modificationDate == rhs.modificationDate
            && lhs.hasAppleDoubleMetadata == rhs.hasAppleDoubleMetadata
    }
}

/// Pure-Swift lossless macOS `.zip` (`__MACOSX` AppleDouble v2) archive reader and writer.
///
/// Implements standard PKWARE ZIP archives (**APPNOTE 6.3.10**) with macOS Finder / `ditto(1)`
/// AppleDouble metadata preservation (**RFC 1740**):
/// - **Compression methods**: Store (`0`) and Deflate (`8`, RFC 1951 via ``DeflateCodec``).
/// - **ZIP framing**: Parses Central Directory (`0x02014B50`), Local File Headers (`0x04034B50`),
///   End of Central Directory (`0x06054B50`), ZIP64 extra fields (`0x0001`), streaming Data
///   Descriptors (general purpose bit 3, emitted by macOS `ditto -ck`), and Info-ZIP Extended
///   Timestamp extra fields (`0x5455`, `"UT"`).
/// - **AppleDouble pairing**: Matches regular entries `a/b/File` with `__MACOSX/a/b/._File`
///   AppleDouble v2 (`0x00051607`) sidecars to extract and emit full Resource Forks (Entry ID `2`),
///   32-byte Classic Mac FinderInfo (Entry ID `9`, truncating any trailing macOS `ATTR` xattr
///   trailer), and File Dates Info (Entry ID `8`, RFC 1740 §3.2.8).
/// - **Security**: Strictly rejects absolute paths, `".."` traversal components, NUL bytes,
///   encrypted entries (bit 0), CRC-32 mismatches, and decompression bombs.
public struct MacZipArchive: Equatable, Sendable {
    // MARK: - PKWARE APPNOTE 6.3.10 Signatures & Constants

    /// Local File Header signature (`"PK\x03\x04"`, APPNOTE §4.3.7).
    private static let localHeaderSignature: UInt32 = 0x0403_4B50
    /// Central Directory File Header signature (`"PK\x01\x02"`, APPNOTE §4.3.12).
    private static let centralDirSignature: UInt32 = 0x0201_4B50
    /// End of Central Directory Record signature (`"PK\x05\x06"`, APPNOTE §4.3.16).
    private static let eocdSignature: UInt32 = 0x0605_4B50
    /// ZIP64 End of Central Directory Locator signature (`"PK\x06\x07"`, APPNOTE §4.3.15).
    private static let zip64LocatorSignature: UInt32 = 0x0706_4B50
    /// ZIP64 End of Central Directory Record signature (`"PK\x06\x06"`, APPNOTE §4.3.14).
    private static let zip64EOCDSignature: UInt32 = 0x0606_4B50

    /// Compression method 0: Store (no compression, APPNOTE §4.4.5).
    private static let methodStore: UInt16 = 0
    /// Compression method 8: Deflate (RFC 1951, APPNOTE §4.4.5).
    private static let methodDeflate: UInt16 = 8

    /// General purpose bit 0: entry is encrypted (APPNOTE §4.4.4).
    private static let flagEncrypted: UInt16 = 0x0001
    /// General purpose bit 11: filename and comment are UTF-8 encoded (APPNOTE Appendix D).
    private static let flagUTF8: UInt16 = 0x0800

    /// Extra field header ID `0x0001`: ZIP64 Extended Information (APPNOTE §4.5.3).
    private static let extraIDZip64: UInt16 = 0x0001
    /// Extra field header ID `0x5455`: Info-ZIP Extended Timestamp (`"UT"`, APPNOTE / Info-ZIP `extrafld.txt`).
    private static let extraIDExtendedTimestamp: UInt16 = 0x5455

    /// Default per-entry uncompressed safety limit (128 MiB).
    public static let defaultMaxEntryBytes = 128 * 1024 * 1024
    /// Default total archive uncompressed safety limit (256 MiB).
    public static let defaultMaxTotalBytes = 256 * 1024 * 1024
    /// Default maximum number of ZIP entries permitted during parse.
    public static let defaultMaxEntries = 10_000

    /// User-visible file and directory entries extracted from the archive (excluding `__MACOSX/` sidecars).
    public let entries: [MacZipEntry]

    /// True if the archive contained one or more `__MACOSX/` AppleDouble metadata sidecar entries.
    public let hasMacOSXMetadata: Bool

    /// Initialize an archive model directly from entries (primarily for tests or programmatic construction).
    public init(entries: [MacZipEntry], hasMacOSXMetadata: Bool? = nil) {
        self.entries = entries
        self.hasMacOSXMetadata = hasMacOSXMetadata ?? entries.contains(where: \.hasAppleDoubleMetadata)
    }

    // MARK: - Signature & Metadata Probing

    /// Lightweight check whether `data` starts with a valid PKZIP local file header (`PK\x03\x04`)
    /// or empty-archive End of Central Directory (`PK\x05\x06`).
    public static func isZip(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let base = data.startIndex
        let b0 = data[base]
        let b1 = data[base + 1]
        let b2 = data[base + 2]
        let b3 = data[base + 3]
        guard b0 == 0x50 && b1 == 0x4B else { return false }
        return (b2 == 0x03 && b3 == 0x04) || (b2 == 0x05 && b3 == 0x06)
    }

    /// Inspect a `.zip` archive's Central Directory to check whether it contains any
    /// `__MACOSX/.../._*` AppleDouble metadata sidecars without inflating file payloads.
    public static func containsMacOSXMetadata(_ data: Data) -> Bool {
        guard isZip(data),
              let cd = try? locateCentralDirectory(in: data) else {
            return false
        }
        var offset = cd.offset
        let end = cd.offset + cd.size
        var count = 0
        while offset + 46 <= end && count < defaultMaxEntries {
            guard readUInt32LE(data, at: offset) == centralDirSignature else { break }
            let flags = readUInt16LE(data, at: offset + 8)
            let nameLen = Int(readUInt16LE(data, at: offset + 28))
            let extraLen = Int(readUInt16LE(data, at: offset + 30))
            let commentLen = Int(readUInt16LE(data, at: offset + 32))
            let nameStart = offset + 46
            guard nameStart + nameLen + extraLen + commentLen <= end else { break }
            let rawName = decodeEntryName(
                data.subdata(in: (data.startIndex + nameStart)..<(data.startIndex + nameStart + nameLen)),
                isUTF8: (flags & flagUTF8) != 0
            )
            if rawName.hasPrefix("__MACOSX/") && !rawName.hasSuffix("/") {
                let last = rawName.split(separator: "/").last.map(String.init) ?? ""
                if last.hasPrefix("._") && last.count > 2 {
                    return true
                }
            }
            offset = nameStart + nameLen + extraLen + commentLen
            count += 1
        }
        return false
    }

    // MARK: - Reader / Unpacker

    /// Parse a `.zip` archive (with or without `__MACOSX/` AppleDouble v2 sidecars).
    ///
    /// Reads the Central Directory and Local File Headers per PKWARE APPNOTE 6.3.10,
    /// decompresses Store (`0`) and Deflate (`8`) payloads, validates IEEE 802.3 CRC-32
    /// checksums, rejects path-traversal entries (`../`, leading `/`, `\`, NUL), and pairs
    /// each regular file or directory with its matching `__MACOSX/.../._<name>` sidecar.
    ///
    /// - Parameters:
    ///   - data: Raw `.zip` archive bytes.
    ///   - maxEntryBytes: Maximum uncompressed bytes permitted for any single entry (default 128 MiB).
    ///   - maxTotalBytes: Maximum cumulative uncompressed bytes across all entries (default 256 MiB).
    ///   - maxEntries: Maximum number of Central Directory entries permitted (default 10,000).
    /// - Returns: A parsed ``MacZipArchive`` containing all user entries with merged metadata.
    /// - Throws: ``ClassicMacArchiveError`` on malformed headers, path traversal, encryption,
    ///   unsupported compression methods, CRC-32 mismatches, or size-limit breaches.
    public static func parse(
        _ data: Data,
        maxEntryBytes: Int = defaultMaxEntryBytes,
        maxTotalBytes: Int = defaultMaxTotalBytes,
        maxEntries: Int = defaultMaxEntries
    ) throws -> MacZipArchive {
        guard data.count >= 22 else {
            throw ClassicMacArchiveError.truncatedData("ZIP archive is shorter than 22-byte EOCD record")
        }

        let cd = try locateCentralDirectory(in: data)
        guard cd.entryCount <= maxEntries else {
            throw ClassicMacArchiveError.corruptedStructure("ZIP entry count \(cd.entryCount) exceeds limit \(maxEntries)")
        }

        struct RawZipItem {
            let pathComponents: [String]
            let isDirectory: Bool
            let payload: Data
            let creationDate: Date?
            let modificationDate: Date?
        }

        var regularItems: [RawZipItem] = []
        var sidecarMap: [[String]: AppleDouble.ParsedData] = [:]
        var sawMacOSXSidecar = false
        var totalUncompressed = 0

        var cdOffset = cd.offset
        let cdEnd = cd.offset + cd.size
        var parsedCount = 0

        while cdOffset < cdEnd && parsedCount < cd.entryCount {
            guard cdOffset + 46 <= cdEnd else {
                throw ClassicMacArchiveError.truncatedData("Truncated ZIP central directory header")
            }
            guard readUInt32LE(data, at: cdOffset) == centralDirSignature else {
                throw ClassicMacArchiveError.invalidFormat("Invalid ZIP central directory signature at offset \(cdOffset)")
            }

            let flags = readUInt16LE(data, at: cdOffset + 8)
            let method = readUInt16LE(data, at: cdOffset + 10)
            let dosTime = readUInt16LE(data, at: cdOffset + 12)
            let dosDate = readUInt16LE(data, at: cdOffset + 14)
            let expectedCRC = readUInt32LE(data, at: cdOffset + 16)
            let compSize32 = readUInt32LE(data, at: cdOffset + 20)
            let uncompSize32 = readUInt32LE(data, at: cdOffset + 24)
            let nameLen = Int(readUInt16LE(data, at: cdOffset + 28))
            let extraLen = Int(readUInt16LE(data, at: cdOffset + 30))
            let commentLen = Int(readUInt16LE(data, at: cdOffset + 32))
            let externalAttrs = readUInt32LE(data, at: cdOffset + 38)
            let localHeaderOffset32 = readUInt32LE(data, at: cdOffset + 42)

            let nameStart = cdOffset + 46
            let extraStart = nameStart + nameLen
            let commentStart = extraStart + extraLen
            let nextCDOffset = commentStart + commentLen
            guard nextCDOffset <= cdEnd else {
                throw ClassicMacArchiveError.truncatedData("Truncated ZIP central directory entry metadata")
            }

            // Reject encrypted entries immediately (APPNOTE §4.4.4 bit 0).
            guard (flags & flagEncrypted) == 0 else {
                throw ClassicMacArchiveError.encryptedArchive("Encrypted ZIP entries are not supported")
            }

            let rawNameData = slice(data, offset: nameStart, length: nameLen)
            let rawName = decodeEntryName(rawNameData, isUTF8: (flags & flagUTF8) != 0)
            let cdExtraData = slice(data, offset: extraStart, length: extraLen)

            // Resolve ZIP64 64-bit sizes/offsets when sentinel 0xFFFFFFFF is present (APPNOTE §4.5.3).
            let zip64 = parseZip64Extra(
                cdExtraData,
                needUncompressed: uncompSize32 == 0xFFFF_FFFF,
                needCompressed: compSize32 == 0xFFFF_FFFF,
                needLocalOffset: localHeaderOffset32 == 0xFFFF_FFFF
            )
            let compressedSizeU64 = zip64.compressedSize ?? UInt64(compSize32)
            let uncompressedSizeU64 = zip64.uncompressedSize ?? UInt64(uncompSize32)
            let localHeaderOffsetU64 = zip64.localHeaderOffset ?? UInt64(localHeaderOffset32)

            guard uncompressedSizeU64 <= UInt64(maxEntryBytes) else {
                throw ClassicMacArchiveError.corruptedStructure(
                    "ZIP entry '\(rawName)' uncompressed size \(uncompressedSizeU64) exceeds \(maxEntryBytes)-byte limit"
                )
            }
            guard compressedSizeU64 <= UInt64(data.count),
                  localHeaderOffsetU64 <= UInt64(data.count) else {
                throw ClassicMacArchiveError.truncatedData("ZIP entry '\(rawName)' offsets exceed archive bounds")
            }

            let compressedSize = Int(compressedSizeU64)
            let uncompressedSize = Int(uncompressedSizeU64)
            let localHeaderOffset = Int(localHeaderOffsetU64)

            guard uncompressedSize <= maxTotalBytes - totalUncompressed else {
                throw ClassicMacArchiveError.corruptedStructure(
                    "ZIP total uncompressed size exceeds \(maxTotalBytes)-byte safety limit"
                )
            }

            // Validate path safety before touching payload (reject absolute paths, .., \, NUL).
            let (components, hasTrailingSlash) = try validateAndSplitZipPath(rawName)
            let isUnixDir = ((externalAttrs >> 16) & 0o170000) == 0o040000
            let isDOSDir = (externalAttrs & 0x10) != 0
            let isDirectory = hasTrailingSlash || isUnixDir || (isDOSDir && uncompressedSize == 0)

            // Validate and skip Local File Header (APPNOTE §4.3.7) to locate compressed payload.
            // Rely on Central Directory sizes/CRC32 so streaming bit-3 data-descriptor ZIPs
            // (including those written by macOS `ditto -ck`) decode cleanly.
            guard localHeaderOffset + 30 <= data.count else {
                throw ClassicMacArchiveError.truncatedData("Truncated ZIP local file header for '\(rawName)'")
            }
            guard readUInt32LE(data, at: localHeaderOffset) == localHeaderSignature else {
                throw ClassicMacArchiveError.invalidFormat("Invalid ZIP local header signature for '\(rawName)'")
            }
            let localNameLen = Int(readUInt16LE(data, at: localHeaderOffset + 26))
            let localExtraLen = Int(readUInt16LE(data, at: localHeaderOffset + 28))
            let localExtraStart = localHeaderOffset + 30 + localNameLen
            let payloadStart = localExtraStart + localExtraLen
            guard payloadStart <= data.count, compressedSize <= data.count - payloadStart else {
                throw ClassicMacArchiveError.truncatedData("Truncated ZIP payload for '\(rawName)'")
            }

            // Parse Info-ZIP 0x5455 Extended Timestamp from local header first (carries mtime + crtime),
            // falling back to Central Directory 0x5455 and finally MS-DOS date/time.
            let localExtraData = slice(data, offset: localExtraStart, length: localExtraLen)
            let localTS = parseExtendedTimestampExtra(localExtraData)
            let cdTS = parseExtendedTimestampExtra(cdExtraData)
            let dosModDate = dateFromDOSTime(time: dosTime, date: dosDate)
            let modDate = localTS.modificationDate ?? cdTS.modificationDate ?? dosModDate
            let createDate = localTS.creationDate ?? cdTS.creationDate

            // Decompress payload for non-directories.
            let payload: Data
            if isDirectory {
                payload = Data()
            } else {
                let compressedPayload = slice(data, offset: payloadStart, length: compressedSize)
                switch method {
                case methodStore:
                    guard compressedPayload.count == uncompressedSize else {
                        throw ClassicMacArchiveError.corruptedStructure(
                            "ZIP stored entry '\(rawName)' size mismatch (\(compressedPayload.count) vs \(uncompressedSize))"
                        )
                    }
                    payload = compressedPayload
                case methodDeflate:
                    let inflated = try DeflateCodec.inflateRaw(
                        compressedPayload,
                        maxOutputBytes: min(maxEntryBytes, maxTotalBytes - totalUncompressed)
                    )
                    guard inflated.count == uncompressedSize else {
                        throw ClassicMacArchiveError.corruptedStructure(
                            "ZIP deflated entry '\(rawName)' size mismatch (\(inflated.count) vs \(uncompressedSize))"
                        )
                    }
                    payload = inflated
                default:
                    let methodName = method <= UInt16(UInt8.max) ? "ZIP method \(method)" : "ZIP method \(method)"
                    throw ClassicMacArchiveError.unsupportedCompressionMethod(
                        UInt8(clamping: method),
                        name: methodName
                    )
                }

                // Verify IEEE 802.3 CRC-32 against the Central Directory record (APPNOTE §4.4.7).
                let actualCRC = ClassicMacCRC.crc32(payload)
                guard actualCRC == expectedCRC else {
                    throw ClassicMacArchiveError.checksumMismatch(
                        context: "ZIP entry '\(rawName)'",
                        expected: expectedCRC,
                        actual: actualCRC
                    )
                }
                totalUncompressed += payload.count
            }

            // Classify `__MACOSX/` metadata entries vs regular user files/folders.
            if !components.isEmpty && components[0] == "__MACOSX" {
                if !isDirectory && components.count >= 2 {
                    let tail = components[components.count - 1]
                    if tail.hasPrefix("._") && tail.count > 2 {
                        let targetName = String(tail.dropFirst(2))
                        var targetPath = Array(components.dropFirst().dropLast())
                        targetPath.append(targetName)
                        if let parsedAD = AppleDouble.parse(payload) {
                            sidecarMap[targetPath] = parsedAD
                            sawMacOSXSidecar = true
                        }
                    }
                }
            } else if !components.isEmpty {
                regularItems.append(RawZipItem(
                    pathComponents: components,
                    isDirectory: isDirectory,
                    payload: payload,
                    creationDate: createDate,
                    modificationDate: modDate
                ))
            }

            cdOffset = nextCDOffset
            parsedCount += 1
        }

        // Assemble final entries, merging any paired `__MACOSX/.../._<name>` AppleDouble metadata.
        var entries: [MacZipEntry] = []
        entries.reserveCapacity(regularItems.count)

        for item in regularItems {
            let sidecar = sidecarMap[item.pathComponents]
            let finderInfo: FinderInfo?
            if let rawFI = sidecar?.finderInfo, rawFI.count >= 32 {
                // macOS `ditto` appends an `ATTR` extended-attributes trailer after byte 32 inside
                // AppleDouble Entry ID 9; `FinderInfo(parsing:isDirectory:)` safely reads bytes 0..<32.
                finderInfo = FinderInfo(parsing: rawFI, isDirectory: item.isDirectory)
            } else {
                finderInfo = nil
            }
            let resourceFork = item.isDirectory ? Data() : (sidecar?.resourceFork ?? Data())
            let creationDate = sidecar?.dates?.creationDate ?? item.creationDate
            let modificationDate = sidecar?.dates?.modificationDate ?? item.modificationDate

            entries.append(MacZipEntry(
                pathComponents: item.pathComponents,
                isDirectory: item.isDirectory,
                dataFork: item.isDirectory ? Data() : item.payload,
                resourceFork: resourceFork,
                finderInfo: finderInfo,
                creationDate: creationDate,
                modificationDate: modificationDate,
                hasAppleDoubleMetadata: sidecar != nil
            ))
        }

        return MacZipArchive(entries: entries, hasMacOSXMetadata: sawMacOSXSidecar)
    }

    // MARK: - Writer / Exporter

    /// Encode a single ``ClassicMacFile`` into a lossless macOS-Finder-compatible `.zip` archive.
    ///
    /// - Parameters:
    ///   - file: Classic Mac file carrying data fork, optional resource fork, FinderInfo, and timestamps.
    ///   - compress: When `true` (default), compresses entries with RFC 1951 DEFLATE (method 8)
    ///     whenever smaller than Store (method 0).
    /// - Returns: Standards-compliant `.zip` bytes with `__MACOSX/._<filename>` sidecar when metadata exists.
    public static func encode(_ file: ClassicMacFile, compress: Bool = true) throws -> Data {
        try encode([MacZipEntry(file: file)], compress: compress)
    }

    /// Encode a list of file and folder ``MacZipEntry`` items into a lossless macOS-Finder-compatible `.zip`.
    ///
    /// Emits:
    /// - Regular files and directories with UTF-8 flag (`0x0800`), UNIX permissions in external
    ///   attributes, MS-DOS timestamps, and Info-ZIP `0x5455` Extended Timestamp (`UT`) extra fields
    ///   preserving both modification and creation dates.
    /// - `__MACOSX/` parent directories and `__MACOSX/.../._<name>` AppleDouble v2 (`0x00051607`)
    ///   sidecars whenever an entry has a non-empty resource fork or non-zero 32-byte FinderInfo
    ///   (matching macOS Finder / `ditto -ck --sequesterRsrc` so double-clicking on macOS restores
    ///   runnable Classic Mac apps and documents with full Type/Creator and resource forks).
    ///
    /// - Parameters:
    ///   - entries: Files and/or directories to archive.
    ///   - compress: When `true` (default), compresses payloads using DEFLATE (method 8) if it
    ///     reduces byte size; otherwise stores uncompressed (method 0).
    /// - Returns: Complete `.zip` archive bytes.
    /// - Throws: ``ClassicMacArchiveError/invalidFormat(_:)`` if any entry has an unsafe/empty path.
    public static func encode(_ entries: [MacZipEntry], compress: Bool = true) throws -> Data {
        struct PendingZipRecord {
            let entryName: String
            let isDirectory: Bool
            let payload: Data
            let creationDate: Date?
            let modificationDate: Date?
        }

        var records: [PendingZipRecord] = []
        var sidecarRecords: [PendingZipRecord] = []
        var emittedMacOSXDirs: Set<String> = []
        var emittedRegularPaths: Set<String> = []

        for entry in entries {
            let cleanComponents = try validateEncodeComponents(entry.pathComponents)
            let basePath = cleanComponents.joined(separator: "/")
            let zipName = entry.isDirectory ? "\(basePath)/" : basePath

            if emittedRegularPaths.insert(zipName).inserted {
                records.append(PendingZipRecord(
                    entryName: zipName,
                    isDirectory: entry.isDirectory,
                    payload: entry.isDirectory ? Data() : entry.dataFork,
                    creationDate: entry.creationDate,
                    modificationDate: entry.modificationDate
                ))
            }

            // Emit `__MACOSX/.../._<name>` AppleDouble v2 sidecar when resource fork, FinderInfo,
            // or explicit Classic Mac dates beyond DOS/UT are present.
            if entry.needsAppleDoubleSidecar {
                // Emit `__MACOSX/` and intermediate `__MACOSX/<parent>/` directory entries once,
                // mirroring macOS Finder / `ditto -ck --sequesterRsrc`.
                if emittedMacOSXDirs.insert("__MACOSX/").inserted {
                    sidecarRecords.append(PendingZipRecord(
                        entryName: "__MACOSX/",
                        isDirectory: true,
                        payload: Data(),
                        creationDate: nil,
                        modificationDate: entry.modificationDate
                    ))
                }
                var prefix = "__MACOSX"
                for parentComp in cleanComponents.dropLast() {
                    prefix += "/\(parentComp)"
                    let dirName = "\(prefix)/"
                    if emittedMacOSXDirs.insert(dirName).inserted {
                        sidecarRecords.append(PendingZipRecord(
                            entryName: dirName,
                            isDirectory: true,
                            payload: Data(),
                            creationDate: nil,
                            modificationDate: entry.modificationDate
                        ))
                    }
                }

                let fiData = entry.finderInfo?.data
                let rsrcData = entry.isDirectory || entry.resourceFork.isEmpty ? nil : entry.resourceFork
                // Emit exact 2-entry macOS `copyfile(3)` / `ditto` AppleDouble v2 layout (ID 9 then ID 2)
                // so macOS Finder Archive Utility and `/usr/bin/ditto -xk` restore FinderInfo and
                // ResourceFork natively. Creation & modification timestamps are carried in ZIP `0x5455` (`UT`).
                let adPayload = AppleDouble.buildMacOSCopyfile(
                    finderInfo: fiData,
                    resourceFork: rsrcData
                )
                let sidecarName = "\(prefix)/._\(cleanComponents[cleanComponents.count - 1])"
                sidecarRecords.append(PendingZipRecord(
                    entryName: sidecarName,
                    isDirectory: false,
                    payload: adPayload,
                    creationDate: entry.creationDate,
                    modificationDate: entry.modificationDate
                ))
            }
        }

        let allRecords = records + sidecarRecords
        guard allRecords.count <= Int(UInt16.max) else {
            throw ClassicMacArchiveError.corruptedStructure("ZIP entry count exceeds 65,535 limit")
        }

        var archive = Data()
        var centralDirectory = Data()

        for rec in allRecords {
            let nameBytes = Data(rec.entryName.utf8)
            guard nameBytes.count <= Int(UInt16.max) else {
                throw ClassicMacArchiveError.invalidFormat("ZIP entry path exceeds 65,535 UTF-8 bytes")
            }

            let uncompressed = rec.payload
            let crc32 = ClassicMacCRC.crc32(uncompressed)

            // Compress with RFC 1951 DEFLATE (method 8) if enabled and strictly smaller than Store.
            let method: UInt16
            let storedBytes: Data
            if compress && !rec.isDirectory && !uncompressed.isEmpty {
                let deflated = DeflateCodec.deflateRaw(uncompressed)
                if deflated.count < uncompressed.count {
                    method = methodDeflate
                    storedBytes = deflated
                } else {
                    method = methodStore
                    storedBytes = uncompressed
                }
            } else {
                method = methodStore
                storedBytes = uncompressed
            }

            guard storedBytes.count <= Int(UInt32.max),
                  uncompressed.count <= Int(UInt32.max),
                  archive.count <= Int(UInt32.max) else {
                throw ClassicMacArchiveError.corruptedStructure("ZIP archive exceeds 4 GiB standard ZIP limit")
            }

            let localHeaderOffset = UInt32(archive.count)
            let (dosTime, dosDate) = dosTimeDate(from: rec.modificationDate ?? rec.creationDate)
            let localExtra = buildExtendedTimestampExtra(
                modificationDate: rec.modificationDate,
                creationDate: rec.creationDate,
                isCentralDirectory: false
            )
            let cdExtra = buildExtendedTimestampExtra(
                modificationDate: rec.modificationDate,
                creationDate: rec.creationDate,
                isCentralDirectory: true
            )

            // Version needed: 20 (2.0) for Deflate or directories, 10 (1.0) for plain stored files.
            let versionNeeded: UInt16 = (method == methodDeflate || rec.isDirectory) ? 20 : 10
            // Version made by: UNIX (3 << 8) | ZIP 2.0 (20) = 0x0314.
            let versionMadeBy: UInt16 = (3 << 8) | 20
            // External attributes: UNIX mode in high 16 bits + MS-DOS directory bit (0x10) in low byte.
            let externalAttrs: UInt32 = rec.isDirectory
                ? ((UInt32(0o040755) << 16) | 0x10)
                : (UInt32(0o100644) << 16)

            // Local File Header (30 bytes + filename + extra, APPNOTE §4.3.7).
            appendUInt32LE(&archive, localHeaderSignature)
            appendUInt16LE(&archive, versionNeeded)
            appendUInt16LE(&archive, flagUTF8)
            appendUInt16LE(&archive, method)
            appendUInt16LE(&archive, dosTime)
            appendUInt16LE(&archive, dosDate)
            appendUInt32LE(&archive, crc32)
            appendUInt32LE(&archive, UInt32(storedBytes.count))
            appendUInt32LE(&archive, UInt32(uncompressed.count))
            appendUInt16LE(&archive, UInt16(nameBytes.count))
            appendUInt16LE(&archive, UInt16(localExtra.count))
            archive.append(nameBytes)
            archive.append(localExtra)
            archive.append(storedBytes)

            // Central Directory File Header (46 bytes + filename + extra, APPNOTE §4.3.12).
            appendUInt32LE(&centralDirectory, centralDirSignature)
            appendUInt16LE(&centralDirectory, versionMadeBy)
            appendUInt16LE(&centralDirectory, versionNeeded)
            appendUInt16LE(&centralDirectory, flagUTF8)
            appendUInt16LE(&centralDirectory, method)
            appendUInt16LE(&centralDirectory, dosTime)
            appendUInt16LE(&centralDirectory, dosDate)
            appendUInt32LE(&centralDirectory, crc32)
            appendUInt32LE(&centralDirectory, UInt32(storedBytes.count))
            appendUInt32LE(&centralDirectory, UInt32(uncompressed.count))
            appendUInt16LE(&centralDirectory, UInt16(nameBytes.count))
            appendUInt16LE(&centralDirectory, UInt16(cdExtra.count))
            appendUInt16LE(&centralDirectory, 0) // comment length
            appendUInt16LE(&centralDirectory, 0) // disk number start
            appendUInt16LE(&centralDirectory, 0) // internal file attributes
            appendUInt32LE(&centralDirectory, externalAttrs)
            appendUInt32LE(&centralDirectory, localHeaderOffset)
            centralDirectory.append(nameBytes)
            centralDirectory.append(cdExtra)
        }

        guard archive.count <= Int(UInt32.max), centralDirectory.count <= Int(UInt32.max) else {
            throw ClassicMacArchiveError.corruptedStructure("ZIP central directory exceeds 4 GiB standard ZIP limit")
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        let totalEntries = UInt16(allRecords.count)

        archive.append(centralDirectory)

        // End of Central Directory Record (22 bytes, APPNOTE §4.3.16).
        appendUInt32LE(&archive, eocdSignature)
        appendUInt16LE(&archive, 0) // disk number
        appendUInt16LE(&archive, 0) // disk with CD start
        appendUInt16LE(&archive, totalEntries)
        appendUInt16LE(&archive, totalEntries)
        appendUInt32LE(&archive, cdSize)
        appendUInt32LE(&archive, cdOffset)
        appendUInt16LE(&archive, 0) // archive comment length

        return archive
    }

    // MARK: - Central Directory & ZIP64 Locator (APPNOTE §4.3.14–4.3.16)

    private struct CentralDirectoryLocation {
        let offset: Int
        let size: Int
        let entryCount: Int
    }

    /// Scan backwards from the end of `data` for the End of Central Directory record (and optional ZIP64 EOCD).
    private static func locateCentralDirectory(in data: Data) throws -> CentralDirectoryLocation {
        guard data.count >= 22 else {
            throw ClassicMacArchiveError.truncatedData("ZIP archive smaller than 22 bytes")
        }
        // EOCD comment length is UInt16 (max 65,535 bytes), so EOCD begins within the last 65,557 bytes.
        let minPos = max(0, data.count - 22 - 65_535)
        var pos = data.count - 22

        while pos >= minPos {
            if readUInt32LE(data, at: pos) == eocdSignature {
                let commentLen = Int(readUInt16LE(data, at: pos + 20))
                if pos + 22 + commentLen == data.count {
                    let entries16 = readUInt16LE(data, at: pos + 10)
                    let cdSize32 = readUInt32LE(data, at: pos + 12)
                    let cdOffset32 = readUInt32LE(data, at: pos + 16)

                    // Handle ZIP64 EOCD Locator immediately preceding EOCD when sentinel values appear.
                    if entries16 == 0xFFFF || cdSize32 == 0xFFFF_FFFF || cdOffset32 == 0xFFFF_FFFF,
                       pos >= 20,
                       readUInt32LE(data, at: pos - 20) == zip64LocatorSignature {
                        let zip64EOCDOffset64 = readUInt64LE(data, at: pos - 12)
                        guard zip64EOCDOffset64 <= UInt64(data.count),
                              Int(zip64EOCDOffset64) + 56 <= data.count else {
                            throw ClassicMacArchiveError.truncatedData("Truncated ZIP64 EOCD record")
                        }
                        let zPos = Int(zip64EOCDOffset64)
                        guard readUInt32LE(data, at: zPos) == zip64EOCDSignature else {
                            throw ClassicMacArchiveError.invalidFormat("Invalid ZIP64 EOCD signature")
                        }
                        let zEntries = readUInt64LE(data, at: zPos + 32)
                        let zCDSize = readUInt64LE(data, at: zPos + 40)
                        let zCDOffset = readUInt64LE(data, at: zPos + 48)
                        guard zCDOffset <= UInt64(zPos),
                              zCDSize <= UInt64(zPos) - zCDOffset,
                              zEntries <= UInt64(Int.max) else {
                            throw ClassicMacArchiveError.corruptedStructure("ZIP64 central directory bounds invalid")
                        }
                        return CentralDirectoryLocation(
                            offset: Int(zCDOffset),
                            size: Int(zCDSize),
                            entryCount: Int(zEntries)
                        )
                    }

                    let cdOffset = Int(cdOffset32)
                    let cdSize = Int(cdSize32)
                    guard cdOffset <= pos, cdSize <= pos - cdOffset else {
                        throw ClassicMacArchiveError.corruptedStructure("ZIP central directory extends past EOCD")
                    }
                    return CentralDirectoryLocation(
                        offset: cdOffset,
                        size: cdSize,
                        entryCount: Int(entries16)
                    )
                }
            }
            if pos == 0 { break }
            pos -= 1
        }

        throw ClassicMacArchiveError.invalidFormat("ZIP End of Central Directory signature not found")
    }

    // MARK: - Path Validation & Extra Field Codecs

    /// Validate a raw ZIP entry path against directory traversal and split into safe components.
    ///
    /// Rejects leading `/` or `\`, backslashes anywhere, NUL bytes, and `.` / `..` components.
    private static func validateAndSplitZipPath(_ rawPath: String) throws -> (components: [String], isTrailingSlash: Bool) {
        guard !rawPath.isEmpty else {
            throw ClassicMacArchiveError.invalidFormat("ZIP entry has an empty path")
        }
        guard !rawPath.contains("\0") else {
            throw ClassicMacArchiveError.invalidFormat("ZIP entry path contains NUL byte")
        }
        guard !rawPath.hasPrefix("/"), !rawPath.hasPrefix("\\") else {
            throw ClassicMacArchiveError.invalidFormat("ZIP entry has forbidden absolute path '\(rawPath)'")
        }
        guard !rawPath.contains("\\") else {
            throw ClassicMacArchiveError.invalidFormat("ZIP entry contains forbidden backslash path separator '\(rawPath)'")
        }

        let isTrailingSlash = rawPath.hasSuffix("/")
        let trimmed = isTrailingSlash ? String(rawPath.dropLast()) : rawPath
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)

        var components: [String] = []
        components.reserveCapacity(parts.count)
        for part in parts {
            if part.isEmpty {
                // Reject embedded empty components like "a//b" or bare "/".
                throw ClassicMacArchiveError.invalidFormat("ZIP entry contains empty path segment '\(rawPath)'")
            }
            if part == "." || part == ".." {
                throw ClassicMacArchiveError.invalidFormat("ZIP entry contains forbidden traversal segment '\(rawPath)'")
            }
            components.append(part)
        }
        return (components, isTrailingSlash)
    }

    /// Validate caller-supplied path components before writing a ZIP archive.
    private static func validateEncodeComponents(_ components: [String]) throws -> [String] {
        guard !components.isEmpty else {
            throw ClassicMacArchiveError.invalidFormat("ZIP entry must have at least one path component")
        }
        for comp in components {
            guard !comp.isEmpty,
                  comp != ".",
                  comp != "..",
                  !comp.contains("/"),
                  !comp.contains("\\"),
                  !comp.contains("\0") else {
                throw ClassicMacArchiveError.invalidFormat("Unsafe ZIP path component '\(comp)'")
            }
        }
        return components
    }

    /// Decode a ZIP entry filename using UTF-8 (when general purpose bit 11 is set or bytes are
    /// valid UTF-8), falling back to MacRoman for legacy Classic Mac archives.
    private static func decodeEntryName(_ data: Data, isUTF8: Bool) -> String {
        if isUTF8, let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return MacRomanCodec.decode(data) ?? String(decoding: data, as: UTF8.self)
    }

    /// Parse optional ZIP64 Extended Information extra field (`0x0001`, APPNOTE §4.5.3).
    private static func parseZip64Extra(
        _ extra: Data,
        needUncompressed: Bool,
        needCompressed: Bool,
        needLocalOffset: Bool
    ) -> (uncompressedSize: UInt64?, compressedSize: UInt64?, localHeaderOffset: UInt64?) {
        guard needUncompressed || needCompressed || needLocalOffset else {
            return (nil, nil, nil)
        }
        var offset = 0
        while offset + 4 <= extra.count {
            let headerID = readUInt16LE(extra, at: offset)
            let dataSize = Int(readUInt16LE(extra, at: offset + 2))
            offset += 4
            guard dataSize <= extra.count - offset else { break }
            if headerID == extraIDZip64 {
                var pos = offset
                let end = offset + dataSize
                var uncomp: UInt64?
                var comp: UInt64?
                var localOff: UInt64?
                if needUncompressed, pos + 8 <= end {
                    uncomp = readUInt64LE(extra, at: pos)
                    pos += 8
                }
                if needCompressed, pos + 8 <= end {
                    comp = readUInt64LE(extra, at: pos)
                    pos += 8
                }
                if needLocalOffset, pos + 8 <= end {
                    localOff = readUInt64LE(extra, at: pos)
                }
                return (uncomp, comp, localOff)
            }
            offset += dataSize
        }
        return (nil, nil, nil)
    }

    /// Parse Info-ZIP Extended Timestamp extra field (`0x5455`, `"UT"`).
    ///
    /// Format: `[flags: UInt8][mtime?: Int32 LE][atime?: Int32 LE][ctime?: Int32 LE]`.
    /// Note that Central Directory `UT` fields contain only `mtime` even if `flags` sets
    /// the `atime` or `ctime` bits; bounds checks handle both local and central variants safely.
    private static func parseExtendedTimestampExtra(
        _ extra: Data
    ) -> (modificationDate: Date?, creationDate: Date?) {
        var offset = 0
        while offset + 4 <= extra.count {
            let headerID = readUInt16LE(extra, at: offset)
            let dataSize = Int(readUInt16LE(extra, at: offset + 2))
            offset += 4
            guard dataSize <= extra.count - offset else { break }
            if headerID == extraIDExtendedTimestamp && dataSize >= 1 {
                let flags = extra[extra.startIndex + offset]
                var pos = offset + 1
                let end = offset + dataSize
                var modDate: Date?
                var createDate: Date?
                if (flags & 0x01) != 0, pos + 4 <= end {
                    let secs = Int32(bitPattern: readUInt32LE(extra, at: pos))
                    modDate = Date(timeIntervalSince1970: TimeInterval(secs))
                    pos += 4
                }
                if (flags & 0x02) != 0, pos + 4 <= end {
                    // Skip access time (atime)
                    pos += 4
                }
                if (flags & 0x04) != 0, pos + 4 <= end {
                    let secs = Int32(bitPattern: readUInt32LE(extra, at: pos))
                    createDate = Date(timeIntervalSince1970: TimeInterval(secs))
                }
                return (modDate, createDate)
            }
            offset += dataSize
        }
        return (nil, nil)
    }

    /// Build an Info-ZIP Extended Timestamp (`0x5455`, `"UT"`) extra field carrying Unix timestamps.
    private static func buildExtendedTimestampExtra(
        modificationDate: Date?,
        creationDate: Date?,
        isCentralDirectory: Bool
    ) -> Data {
        var flags: UInt8 = 0
        var body = Data()

        if let mod = modificationDate {
            flags |= 0x01
            appendInt32LE(&body, clampUnixInt32(mod))
        }
        if !isCentralDirectory, let cr = creationDate {
            flags |= 0x04
            appendInt32LE(&body, clampUnixInt32(cr))
        } else if isCentralDirectory, creationDate != nil {
            // Per Info-ZIP `UT` spec, CD flags mirror local flags while omitting atime/ctime payload.
            flags |= 0x04
        }

        guard flags != 0 else { return Data() }
        var out = Data(capacity: 5 + body.count)
        appendUInt16LE(&out, extraIDExtendedTimestamp)
        appendUInt16LE(&out, UInt16(1 + body.count))
        out.append(flags)
        out.append(body)
        return out
    }

    // MARK: - Pure-Arithmetic UTC MS-DOS Date/Time (WASI / ICU-Free)

    /// Convert a `Date` to an MS-DOS `(time, date)` pair (APPNOTE §4.4.6, 2-second resolution, years 1980–2107).
    private static func dosTimeDate(from date: Date?) -> (time: UInt16, date: UInt16) {
        guard let date else {
            // 1980-01-01 00:00:00 (minimum valid MS-DOS date)
            return (0, (1 << 5) | 1)
        }
        let secs = Int64(date.timeIntervalSince1970.rounded(.towardZero))
        let days = secs >= 0 ? (secs / 86_400) : ((secs - 86_399) / 86_400)
        let sod = Int(secs - days * 86_400)
        let civil = civilFromDays(days)

        let year = max(1980, min(2107, civil.year))
        let month = max(1, min(12, civil.month))
        let day = max(1, min(31, civil.day))
        let hour = sod / 3600
        let minute = (sod % 3600) / 60
        let second = sod % 60

        let dosTime = UInt16((hour << 11) | (minute << 5) | (second >> 1))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }

    /// Convert an MS-DOS `(time, date)` pair into a UTC `Date` (APPNOTE §4.4.6).
    private static func dateFromDOSTime(time: UInt16, date: UInt16) -> Date? {
        guard date != 0 else { return nil }
        let year = Int((date >> 9) & 0x7F) + 1980
        let month = Int((date >> 5) & 0x0F)
        let day = Int(date & 0x1F)
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }

        let hour = min(23, Int((time >> 11) & 0x1F))
        let minute = min(59, Int((time >> 5) & 0x3F))
        let second = min(59, Int(time & 0x1F) * 2)

        let days = daysFromCivil(year: year, month: month, day: day)
        let unixSeconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second)
        return Date(timeIntervalSince1970: TimeInterval(unixSeconds))
    }

    /// Howard Hinnant's civil-from-days algorithm (days since 1970-01-01 -> proleptic Gregorian UTC date).
    private static func civilFromDays(_ z: Int64) -> (year: Int, month: Int, day: Int) {
        let z0 = z + 719_468
        let era = (z0 >= 0 ? z0 : z0 - 146_096) / 146_097
        let doe = z0 - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        return (Int(y + (m <= 2 ? 1 : 0)), Int(m), Int(d))
    }

    /// Howard Hinnant's days-from-civil algorithm (proleptic Gregorian UTC date -> days since 1970-01-01).
    private static func daysFromCivil(year y: Int, month m: Int, day d: Int) -> Int64 {
        let yr = Int64(y - (m <= 2 ? 1 : 0))
        let era = (yr >= 0 ? yr : yr - 399) / 400
        let yoe = yr - era * 400
        let mAdj = Int64(m + (m > 2 ? -3 : 9))
        let doy = (153 * mAdj + 2) / 5 + Int64(d) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func clampUnixInt32(_ date: Date) -> Int32 {
        let secs = date.timeIntervalSince1970.rounded(.towardZero)
        if secs <= Double(Int32.min) { return Int32.min }
        if secs >= Double(Int32.max) { return Int32.max }
        return Int32(secs)
    }

    // MARK: - Little-Endian Binary Helpers

    private static func slice(_ data: Data, offset: Int, length: Int) -> Data {
        guard length > 0 else { return Data() }
        let start = data.startIndex + offset
        return data.subdata(in: start..<(start + length))
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(data, at: offset))
        let hi = UInt64(readUInt32LE(data, at: offset + 4))
        return lo | (hi << 32)
    }

    private static func appendUInt16LE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendUInt32LE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func appendInt32LE(_ data: inout Data, _ value: Int32) {
        appendUInt32LE(&data, UInt32(bitPattern: value))
    }
}
