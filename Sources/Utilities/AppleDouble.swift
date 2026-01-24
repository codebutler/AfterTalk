// AppleDouble.swift
// Utilities
//
// AppleDouble format (._filename) for resource forks and FinderInfo

import Foundation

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
        let resourceSize = hasResourceFork ? Int(resourceForkLength) : 0

        return headerSize + finderSize + resourceSize
    }
    // AppleDouble magic number
    private static let magic: UInt32 = 0x00051607

    // AppleDouble version
    private static let version: UInt32 = 0x00020000

    // Entry IDs
    private static let entryResourceFork: UInt32 = 2
    private static let entryFinderInfo: UInt32 = 9

    /// Parsed AppleDouble data
    public struct ParsedData {
        public let finderInfo: Data?
        public let resourceFork: Data?
    }

    /// Parse an AppleDouble file
    public static func parse(_ data: Data) -> ParsedData? {
        guard data.count >= 26 else { return nil }

        // Read header
        let magic = data.readUInt32BE(at: 0)
        guard magic == Self.magic else { return nil }

        let version = data.readUInt32BE(at: 4)
        // Accept both version 1 (0x00010000) and version 2 (0x00020000)
        guard version == 0x00010000 || version == 0x00020000 else { return nil }

        // Skip filler (16 bytes) at offset 8
        let numEntries = data.readUInt16BE(at: 24)

        var finderInfo: Data?
        var resourceFork: Data?

        // Parse entry descriptors (starting at offset 26)
        var offset = 26
        for _ in 0..<numEntries {
            guard offset + 12 <= data.count else { break }

            let entryID = data.readUInt32BE(at: offset)
            let entryOffset = Int(data.readUInt32BE(at: offset + 4))
            let entryLength = Int(data.readUInt32BE(at: offset + 8))

            guard entryOffset + entryLength <= data.count else { continue }

            let entryData = data.subdata(in: entryOffset..<(entryOffset + entryLength))

            switch entryID {
            case Self.entryFinderInfo:
                finderInfo = entryData
            case Self.entryResourceFork:
                resourceFork = entryData
            default:
                break
            }

            offset += 12
        }

        return ParsedData(finderInfo: finderInfo, resourceFork: resourceFork)
    }

    /// Build an AppleDouble file from FinderInfo and/or resource fork
    public static func build(finderInfo: Data?, resourceFork: Data?) -> Data {
        var entries: [(id: UInt32, data: Data)] = []

        // Add FinderInfo entry (padded to 32 bytes for extended FinderInfo)
        if let fi = finderInfo {
            var paddedFI = fi
            if paddedFI.count < 32 {
                paddedFI.append(Data(count: 32 - paddedFI.count))
            }
            entries.append((Self.entryFinderInfo, paddedFI))
        } else {
            // Always include empty FinderInfo
            entries.append((Self.entryFinderInfo, Data(count: 32)))
        }

        // Add resource fork entry if present
        if let rf = resourceFork, !rf.isEmpty {
            entries.append((Self.entryResourceFork, rf))
        }

        // Calculate header size
        let headerSize = 26 + (entries.count * 12)

        // Calculate entry offsets
        var currentOffset = headerSize
        var entryDescriptors: [(id: UInt32, offset: UInt32, length: UInt32)] = []

        for entry in entries {
            entryDescriptors.append((entry.id, UInt32(currentOffset), UInt32(entry.data.count)))
            currentOffset += entry.data.count
        }

        // Debug: log what we're building
        #if DEBUG
        print("AppleDouble: headerSize=\(headerSize), entries=\(entries.count)")
        for (i, desc) in entryDescriptors.enumerated() {
            print("  Entry \(i): id=\(desc.0), offset=\(desc.1), length=\(desc.2)")
        }
        print("  Total size: \(currentOffset)")
        #endif

        // Build the file
        var data = Data()

        // Header
        data.appendUInt32BE(Self.magic)
        data.appendUInt32BE(Self.version)
        data.append(Data(count: 16)) // Filler
        data.appendUInt16BE(UInt16(entries.count))

        // Entry descriptors
        for desc in entryDescriptors {
            data.appendUInt32BE(desc.id)
            data.appendUInt32BE(desc.offset)
            data.appendUInt32BE(desc.length)
        }

        // Entry data
        for entry in entries {
            data.append(entry.data)
        }

        return data
    }
}

// MARK: - Data Extensions

private extension Data {
    func readUInt32BE(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset]) << 24 |
               UInt32(self[offset + 1]) << 16 |
               UInt32(self[offset + 2]) << 8 |
               UInt32(self[offset + 3])
    }

    func readUInt16BE(at offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }

    mutating func appendUInt32BE(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    mutating func appendUInt16BE(_ value: UInt16) {
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }
}
