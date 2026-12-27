// AppleDouble.swift
// Utilities
//
// AppleDouble format (._filename) for resource forks and FinderInfo

import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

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
    // AppleDouble magic number
    private static let magic: UInt32 = 0x00051607

    // AppleDouble version
    private static let version: UInt32 = 0x00020000

    // Entry IDs
    private static let entryResourceFork: UInt32 = 2
    private static let entryFinderInfo: UInt32 = 9

    /// Parsed AppleDouble data
    public struct ParsedData: Sendable {
        public let finderInfo: Data?
        public let resourceFork: Data?

        public init(finderInfo: Data?, resourceFork: Data?) {
            self.finderInfo = finderInfo
            self.resourceFork = resourceFork
        }
    }

    /// Parse an AppleDouble file (slice-safe)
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

                var finderInfo: Data?
                var resourceFork: Data?

                // Parse entry descriptors - gracefully handle truncated data
                for _ in 0..<numEntries {
                    // Try to parse entry descriptor, break if truncated
                    guard let entryID = try? UInt32(parsingBigEndian: &input),
                          let entryOffset = try? UInt32(parsingBigEndian: &input),
                          let entryLength = try? UInt32(parsingBigEndian: &input) else {
                        break  // Truncated entry descriptor, stop parsing entries
                    }

                    guard let entryData = data.safeSubdata(offset: Int(entryOffset), length: Int(entryLength)) else {
                        continue
                    }

                    switch entryID {
                    case Self.entryFinderInfo:
                        finderInfo = entryData
                    case Self.entryResourceFork:
                        resourceFork = entryData
                    default:
                        break
                    }
                }

                return ParsedData(finderInfo: finderInfo, resourceFork: resourceFork)
            }
        } catch {
            return nil
        }
    }

    /// Build an AppleDouble file from FinderInfo and/or resource fork
    ///
    /// Layout strategy:
    /// - Entry DESCRIPTORS are written in ascending ID order (2 before 9) per AppleDouble spec
    /// - Entry DATA is written with FinderInfo FIRST so Finder can read it in initial 64KB request
    /// - Offsets in descriptors point to actual data locations
    public static func build(finderInfo: Data?, resourceFork: Data?) -> Data {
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

        // Check if we have a resource fork
        let hasResourceFork = resourceFork != nil && !resourceFork!.isEmpty
        let numEntries = hasResourceFork ? 2 : 1

        // Calculate header size: magic(4) + version(4) + filler(16) + numEntries(2) + descriptors(12 each)
        let headerSize = 26 + (numEntries * 12)

        // Data layout: FinderInfo FIRST (at headerSize), then Resource Fork
        // This ensures FinderInfo is readable in Finder's initial 64KB read
        let finderInfoOffset = headerSize
        let resourceForkOffset = headerSize + paddedFinderInfo.count

        // Build the file
        var data = Data()

        // Header
        data.appendUInt32BE(Self.magic)
        data.appendUInt32BE(Self.version)
        // Filler: "Mac OS X" + 8 spaces (what macOS uses)
        data.append(Data("Mac OS X        ".utf8))
        data.appendUInt16BE(UInt16(numEntries))

        // Entry descriptors - written in ID order (2 before 9)
        if hasResourceFork, let rf = resourceFork {
            // Entry ID 2 (Resource Fork) - data is AFTER FinderInfo
            data.appendUInt32BE(Self.entryResourceFork)
            data.appendUInt32BE(UInt32(clamping: resourceForkOffset))
            data.appendUInt32BE(UInt32(clamping: rf.count))
        }
        // Entry ID 9 (FinderInfo) - data is FIRST after header
        data.appendUInt32BE(Self.entryFinderInfo)
        data.appendUInt32BE(UInt32(clamping: finderInfoOffset))
        data.appendUInt32BE(UInt32(clamping: paddedFinderInfo.count))

        // Entry data - FinderInfo FIRST (for quick access), then Resource Fork
        data.append(paddedFinderInfo)
        if let rf = resourceFork, !rf.isEmpty {
            data.append(rf)
        }

        return data
    }
}
// Note: Now uses BinaryParsing for sequential parsing
