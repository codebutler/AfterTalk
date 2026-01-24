// AFPInfoStream.swift
// Utilities
//
// AFP_AfpInfo stream structure (60-byte metadata) used by SMB for Mac metadata

import Foundation

/// 60-byte AFP_AfpInfo stream structure
/// Used by macOS Finder to read/write FinderInfo metadata via SMB alternate data streams
///
/// Structure layout (60 bytes total):
/// - Bytes 0-3: Magic "AFP\0"
/// - Bytes 4-7: Version (0x00010000)
/// - Bytes 8-11: File ID (AFP node ID)
/// - Bytes 12-15: Backup time (HFS+ date format)
/// - Bytes 16-47: FinderInfo (32 bytes)
/// - Bytes 48-49: ProDOS file info
/// - Bytes 50-59: Reserved (10 bytes)
public struct AFPInfoStream: Sendable {
    /// Size of the AFP_AfpInfo stream
    public static let size: Int = 60

    /// Magic bytes "AFP\0"
    public static let magic: [UInt8] = [0x41, 0x46, 0x50, 0x00]

    /// Version (0x00010000 = version 1.0)
    public static let version: [UInt8] = [0x00, 0x01, 0x00, 0x00]

    /// AFP node/file ID
    public let fileID: UInt32

    /// Backup time in HFS+ date format (seconds since Jan 1, 2000)
    public let backupTime: UInt32

    /// FinderInfo data (32 bytes)
    public let finderInfo: Data

    /// ProDOS file info (2 bytes)
    public let proDOSInfo: UInt16

    // MARK: - Initializers

    /// Create an AFP_AfpInfo stream from components
    /// - Parameters:
    ///   - fileID: The AFP node ID
    ///   - backupTime: Backup time (0 if not set)
    ///   - finderInfo: FinderInfo data (will be padded/truncated to 32 bytes)
    ///   - proDOSInfo: ProDOS file info (default 0)
    public init(fileID: UInt32, backupTime: UInt32 = 0, finderInfo: Data?, proDOSInfo: UInt16 = 0) {
        self.fileID = fileID
        self.backupTime = backupTime
        self.proDOSInfo = proDOSInfo

        // Normalize FinderInfo to exactly 32 bytes
        if let fi = finderInfo {
            if fi.count >= 32 {
                self.finderInfo = fi.prefix(32)
            } else {
                var padded = fi
                padded.append(Data(count: 32 - fi.count))
                self.finderInfo = padded
            }
        } else {
            self.finderInfo = Data(count: 32)
        }
    }

    /// Parse an AFP_AfpInfo stream from raw data
    /// - Parameter data: The raw 60-byte stream data
    /// - Returns: Parsed AFPInfoStream, or nil if data is invalid
    public init?(parsing data: Data) {
        guard data.count >= Self.size else { return nil }

        // Verify magic
        guard data[0] == 0x41, data[1] == 0x46, data[2] == 0x50, data[3] == 0x00 else {
            return nil
        }

        // Parse fields
        self.fileID = data.readUInt32BE(at: 8)
        self.backupTime = data.readUInt32BE(at: 12)
        self.finderInfo = data.subdata(in: 16..<48)
        self.proDOSInfo = data.readUInt16BE(at: 48)
    }

    // MARK: - Serialization

    /// Serialize to 60-byte Data
    public func serialize() -> Data {
        var data = Data(capacity: Self.size)

        // Magic "AFP\0" (4 bytes)
        data.append(contentsOf: Self.magic)

        // Version 0x00010000 (4 bytes)
        data.append(contentsOf: Self.version)

        // File ID (4 bytes, big-endian)
        data.appendUInt32BE(fileID)

        // Backup time (4 bytes, big-endian)
        data.appendUInt32BE(backupTime)

        // FinderInfo (32 bytes)
        data.append(finderInfo)

        // ProDOS file info (2 bytes, big-endian)
        data.appendUInt16BE(proDOSInfo)

        // Reserved (10 bytes)
        data.append(Data(count: 10))

        return data
    }
}

// MARK: - Data Extension Helpers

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
