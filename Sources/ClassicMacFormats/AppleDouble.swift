// AppleDouble.swift
// ClassicMacFormats
//
// AppleDouble format (._filename) for resource forks and FinderInfo

import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// AppleDouble file format parser and builder
/// Used by macOS to store resource forks and extended attributes on non-HFS filesystems
public enum AppleDouble {
    /// Calculate the size of an AppleDouble file without building it
    /// Used to report accurate file sizes for synthesized ._filename entries
    public static func calculatedSize(finderInfoLength: Int = 32, resourceForkLength: Int64) -> Int {
        // Header: magic(4) + version(4) + filler(16) + numEntries(2) = 26 bytes
        // Entry descriptor: id(4) + offset(4) + length(4) = 12 bytes each
        let hasResourceFork = resourceForkLength > 0
        let numEntries = hasResourceFork ? 2 : 1  // FinderInfo always present, resource fork optional

        let headerSize = 26 + (numEntries * 12)
        let finderSize = max(finderInfoLength, 32)  // Padded to at least 32 bytes
        let resourceSize: Int
        if hasResourceFork {
            resourceSize = Int(clamping: resourceForkLength)
        } else {
            resourceSize = 0
        }

        let (sum1, ov1) = headerSize.addingReportingOverflow(finderSize)
        if ov1 { return Int.max }
        let (sum2, ov2) = sum1.addingReportingOverflow(resourceSize)
        return ov2 ? Int.max : sum2
    }
    // AppleDouble magic number (RFC 1740 §3.1)
    private static let magic: UInt32 = 0x00051607

    // AppleDouble version (RFC 1740 §3.1: v2 = 0x00020000)
    private static let version: UInt32 = 0x00020000

    // Entry IDs (RFC 1740 §3.2)
    private static let entryResourceFork: UInt32 = 2
    private static let entryFileDatesInfo: UInt32 = 8
    private static let entryFinderInfo: UInt32 = 9

    /// Seconds between Unix epoch (1970-01-01 00:00:00 UTC) and the AppleDouble
    /// File Dates Info epoch (2000-01-01 00:00:00 UTC) per RFC 1740 §3.2.8.
    ///
    /// 30 years + 7 leap days (1972..1996) = 10,957 days × 86,400 s/day = 946,684,800 s.
    public static let fileDatesEpochOffset: TimeInterval = 946_684_800.0

    /// Sentinel value (`0x80000000` = `Int32.min`) denoting an unset timestamp in
    /// RFC 1740 Entry ID 8 (File Dates Info).
    private static let unknownDateSentinel: Int32 = Int32.min

    /// File Dates Info payload stored in AppleDouble Entry ID 8 (RFC 1740 §3.2.8).
    ///
    /// Wire layout is 16 bytes of four signed 32-bit big-endian integers representing
    /// seconds relative to **January 1, 2000 00:00:00 UTC** (`0x80000000` = unknown):
    /// - Offset 0..3: creation date
    /// - Offset 4..7: modification date
    /// - Offset 8..11: backup date
    /// - Offset 12..15: access date
    public struct FileDates: Equatable, Sendable {
        /// File creation timestamp, or `nil` if unset (`0x80000000`).
        public var creationDate: Date?
        /// File modification timestamp, or `nil` if unset (`0x80000000`).
        public var modificationDate: Date?
        /// File backup timestamp, or `nil` if unset (`0x80000000`).
        public var backupDate: Date?
        /// File access timestamp, or `nil` if unset (`0x80000000`).
        public var accessDate: Date?

        /// Initialize AppleDouble File Dates Info timestamps.
        public init(
            creationDate: Date? = nil,
            modificationDate: Date? = nil,
            backupDate: Date? = nil,
            accessDate: Date? = nil
        ) {
            self.creationDate = creationDate
            self.modificationDate = modificationDate
            self.backupDate = backupDate
            self.accessDate = accessDate
        }

        /// True when at least one timestamp is present.
        public var hasAnyDate: Bool {
            creationDate != nil || modificationDate != nil || backupDate != nil || accessDate != nil
        }

        /// Parse a 16-byte RFC 1740 Entry ID 8 payload.
        public static func parse(_ data: Data) -> FileDates? {
            guard data.count >= 16 else { return nil }
            func decodeDate(at offset: Int) -> Date? {
                let raw = Int32(bitPattern: data.readUInt32(at: offset))
                guard raw != AppleDouble.unknownDateSentinel else { return nil }
                return Date(timeIntervalSince1970: TimeInterval(raw) + AppleDouble.fileDatesEpochOffset)
            }
            return FileDates(
                creationDate: decodeDate(at: 0),
                modificationDate: decodeDate(at: 4),
                backupDate: decodeDate(at: 8),
                accessDate: decodeDate(at: 12)
            )
        }

        /// Encode as a 16-byte RFC 1740 Entry ID 8 payload.
        public func encode() -> Data {
            func encodeDate(_ date: Date?) -> UInt32 {
                guard let date else { return UInt32(bitPattern: AppleDouble.unknownDateSentinel) }
                let delta = (date.timeIntervalSince1970 - AppleDouble.fileDatesEpochOffset).rounded(.towardZero)
                // Clamp strictly inside (Int32.min + 1)...Int32.max so valid dates never collide with unknown sentinel.
                if delta <= Double(Int32.min) {
                    return UInt32(bitPattern: Int32.min + 1)
                }
                if delta >= Double(Int32.max) {
                    return UInt32(bitPattern: Int32.max)
                }
                return UInt32(bitPattern: Int32(delta))
            }
            var out = Data(capacity: 16)
            out.appendUInt32BE(encodeDate(creationDate))
            out.appendUInt32BE(encodeDate(modificationDate))
            out.appendUInt32BE(encodeDate(backupDate))
            out.appendUInt32BE(encodeDate(accessDate))
            return out
        }
    }

    /// Parsed AppleDouble data (RFC 1740 Entry IDs 2, 8, and 9).
    public struct ParsedData: Sendable {
        public let finderInfo: Data?
        public let resourceFork: Data?
        public let dates: FileDates?

        public init(finderInfo: Data?, resourceFork: Data?, dates: FileDates? = nil) {
            self.finderInfo = finderInfo
            self.resourceFork = resourceFork
            self.dates = dates
        }
    }

    /// Parse an AppleDouble file (slice-safe, RFC 1740 v1/v2).
    public static func parse(_ data: Data) -> ParsedData? {
        guard data.count >= 26 else { return nil }

        do {
            return try data.withParserSpan { input in
                // Read and verify header
                let magic = try UInt32(parsingBigEndian: &input)
                guard magic == Self.magic else { return nil }

                let version = try UInt32(parsingBigEndian: &input)
                // Accept both version 1 (0x00010000) and version 2 (0x00020000)
                guard version == 0x00010000 || version == 0x00020000 else { return nil }

                // Skip filler (16 bytes)
                _ = try Data(parsing: &input, byteCount: 16)

                let numEntries = try UInt16(parsingBigEndian: &input)

                // Note where the known entries are and copy each once at the end. A small file can hold 65,535
                // descriptors that all cover the whole file. The first entry with an ID counts.
                var found: [UInt32: (offset: Int, length: Int)] = [:]
                let known: Set<UInt32> = [Self.entryFinderInfo, Self.entryResourceFork, Self.entryFileDatesInfo]
                for _ in 0..<numEntries {
                    // Try to parse entry descriptor, break if truncated
                    guard let entryID = try? UInt32(parsingBigEndian: &input),
                          let entryOffset = try? UInt32(parsingBigEndian: &input),
                          let entryLength = try? UInt32(parsingBigEndian: &input) else {
                        break  // Truncated entry descriptor, stop parsing entries
                    }
                    let offset = Int(clamping: entryOffset)
                    let length = Int(clamping: entryLength)
                    guard known.contains(entryID), found[entryID] == nil,
                          offset <= data.count, length <= data.count - offset else {
                        continue
                    }
                    found[entryID] = (offset, length)
                }

                func entry(_ id: UInt32) -> Data? {
                    found[id].flatMap { data.safeSubdata(offset: $0.offset, length: $0.length) }
                }
                let finderInfo = entry(Self.entryFinderInfo)
                let resourceFork = entry(Self.entryResourceFork)
                let dates = entry(Self.entryFileDatesInfo).flatMap { FileDates.parse($0) }

                return ParsedData(finderInfo: finderInfo, resourceFork: resourceFork, dates: dates)
            }
        } catch {
            return nil
        }
    }

    /// `file` with other Finder information, and everything else in its place.
    ///
    /// Only the first 32 bytes of Entry ID 9 change. macOS keeps extended attributes behind them, whose
    /// table holds offsets from the start of the file (`attr_header` in Apple's copyfile and xnu,
    /// bsd/vfs/vfs_xattr.c), so nothing may move.
    /// - Returns: `nil` when `file` is not AppleDouble or has no room for Finder information.
    public static func replacingFinderInfo(_ finderInfo: Data, in file: Data) -> Data? {
        guard finderInfo.count == 32, parse(file) != nil else { return nil }
        // Header: magic (4), version (4), filler (16), number of entries (2). Then 12 bytes for each entry:
        // ID, offset and length (RFC 1740, section 3.1).
        for index in 0..<Int(file.readUInt16(at: 24)) {
            let descriptor = 26 + index * 12
            guard descriptor + 12 <= file.count else { return nil }
            guard file.readUInt32(at: descriptor) == entryFinderInfo else { continue }
            let offset = Int(clamping: file.readUInt32(at: descriptor + 4))
            let length = Int(clamping: file.readUInt32(at: descriptor + 8))
            guard length >= 32, offset <= file.count, length <= file.count - offset else { return nil }
            var changed = Data(file)
            changed.replaceSubrange(offset..<offset + 32, with: finderInfo)
            return changed
        }
        return nil
    }

    /// Build an AppleDouble v2 file from FinderInfo, optional resource fork, and optional File Dates Info.
    ///
    /// Layout strategy:
    /// - Entry DESCRIPTORS are written in ascending ID order (`2`, `8`, `9` per RFC 1740 §3.1).
    /// - Entry DATA places FinderInfo FIRST (immediately after the header) so macOS Finder and
    ///   `copyfile(3)` can read it in an initial 64 KB request, followed by optional File Dates Info
    ///   (Entry ID 8) and optional Resource Fork (Entry ID 2).
    /// - Note: When `dates` is `nil` (default), the output layout is byte-for-byte identical to macOS
    ///   `copyfile(3)` / `ditto` AppleDouble v2 sidecars (`Mac OS X        ` filler, Entry IDs 9 & 2).
    public static func build(finderInfo: Data?, resourceFork: Data?, dates: FileDates? = nil) -> Data {
        // Prepare FinderInfo (always present, padded to 32 bytes)
        let paddedFinderInfo: Data
        if let fi = finderInfo {
            if fi.count < 32 {
                var padded = Data(fi)
                padded.append(Data(count: 32 - fi.count))
                paddedFinderInfo = padded
            } else {
                paddedFinderInfo = Data(fi)
            }
        } else {
            paddedFinderInfo = Data(count: 32)
        }

        // Determine active entries
        let hasResourceFork = resourceFork != nil && !resourceFork!.isEmpty
        let encodedDates: Data? = (dates?.hasAnyDate == true) ? dates?.encode() : nil
        let hasDates = encodedDates != nil
        let numEntries = 1 + (hasResourceFork ? 1 : 0) + (hasDates ? 1 : 0)

        // Calculate header size: magic(4) + version(4) + filler(16) + numEntries(2) + descriptors(12 each)
        let headerSize = 26 + (numEntries * 12)

        // Data layout: FinderInfo FIRST (at headerSize), then optional Dates (16 B), then Resource Fork.
        let finderInfoOffset = headerSize
        let datesOffset = finderInfoOffset + paddedFinderInfo.count
        let resourceForkOffset = datesOffset + (encodedDates?.count ?? 0)

        // Build the file
        var data = Data()

        // Header
        data.appendUInt32BE(Self.magic)
        data.appendUInt32BE(Self.version)
        // Filler: "Mac OS X" + 8 spaces (what macOS uses)
        data.append(Data("Mac OS X        ".utf8))
        data.appendUInt16BE(UInt16(numEntries))

        // Entry descriptors - written in ascending ID order (2, 8, 9)
        if hasResourceFork, let rf = resourceFork {
            // Entry ID 2 (Resource Fork)
            data.appendUInt32BE(Self.entryResourceFork)
            data.appendUInt32BE(UInt32(clamping: resourceForkOffset))
            data.appendUInt32BE(UInt32(clamping: rf.count))
        }
        if let datesData = encodedDates {
            // Entry ID 8 (File Dates Info)
            data.appendUInt32BE(Self.entryFileDatesInfo)
            data.appendUInt32BE(UInt32(clamping: datesOffset))
            data.appendUInt32BE(UInt32(clamping: datesData.count))
        }
        // Entry ID 9 (FinderInfo) - data is FIRST after header
        data.appendUInt32BE(Self.entryFinderInfo)
        data.appendUInt32BE(UInt32(clamping: finderInfoOffset))
        data.appendUInt32BE(UInt32(clamping: paddedFinderInfo.count))

        // Entry data - FinderInfo FIRST (for quick access), then optional Dates, then Resource Fork
        data.append(paddedFinderInfo)
        if let datesData = encodedDates {
            data.append(datesData)
        }
        if let rf = resourceFork, !rf.isEmpty {
            data.append(rf)
        }

        return data
    }

    /// Build a macOS `copyfile(3)` / `ditto(1)` / Finder Archive Utility compatible AppleDouble v2
    /// sidecar for `__MACOSX/.../._<name>` `.zip` entries.
    ///
    /// Verified against real macOS `/usr/bin/ditto -ck --sequesterRsrc` and `/usr/bin/ditto -xk`:
    /// Apple's `copyfile_unpack` strictly expects `numEntries == 2` with Entry ID `9` (FinderInfo,
    /// `>= 32` bytes) at descriptor index 0 (`offset = 50`) and Entry ID `2` (Resource Fork,
    /// `length >= 0`, even `0` when absent) at descriptor index 1 (`offset = 50 + finderInfo.count`).
    /// Including an RFC 1740 Entry ID `8` descriptor causes `/usr/bin/ditto -xk` to reject the
    /// sidecar with exit status `1`; timestamps are instead preserved in the ZIP `0x5455` (`UT`)
    /// Extended Timestamp extra field.
    public static func buildMacOSCopyfile(finderInfo: Data?, resourceFork: Data?) -> Data {
        let paddedFinderInfo: Data
        if let fi = finderInfo {
            if fi.count < 32 {
                var padded = Data(fi)
                padded.append(Data(count: 32 - fi.count))
                paddedFinderInfo = padded
            } else {
                paddedFinderInfo = Data(fi.prefix(32))
            }
        } else {
            paddedFinderInfo = Data(count: 32)
        }

        let rsrc = resourceFork ?? Data()
        // Header (26 B) + 2 descriptors (24 B) = 50 bytes (0x32)
        let finderInfoOffset: UInt32 = 50
        let resourceForkOffset = UInt32(clamping: 50 + paddedFinderInfo.count)

        var data = Data(capacity: 50 + paddedFinderInfo.count + rsrc.count)
        data.appendUInt32BE(Self.magic)
        data.appendUInt32BE(Self.version)
        data.append(Data("Mac OS X        ".utf8))
        data.appendUInt16BE(2)

        // Descriptor 0: Entry ID 9 (FinderInfo)
        data.appendUInt32BE(Self.entryFinderInfo)
        data.appendUInt32BE(finderInfoOffset)
        data.appendUInt32BE(UInt32(clamping: paddedFinderInfo.count))

        // Descriptor 1: Entry ID 2 (Resource Fork — always emitted, length 0 when empty)
        data.appendUInt32BE(Self.entryResourceFork)
        data.appendUInt32BE(resourceForkOffset)
        data.appendUInt32BE(UInt32(clamping: rsrc.count))

        data.append(paddedFinderInfo)
        if !rsrc.isEmpty {
            data.append(rsrc)
        }
        return data
    }
}
// Note: Now uses BinaryParsing for sequential parsing
