// AFPInfoStream.swift
// Utilities
//
// AFP_AfpInfo stream structure (60-byte metadata) used by SMB for Mac metadata

import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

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

    /// Backup time in AFP date format (seconds since Jan 1, 2000 00:00:00 UTC)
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

        // Normalize FinderInfo to exactly 32 bytes (rebased so startIndex == 0)
        if let fi = finderInfo {
            if fi.count >= 32 {
                self.finderInfo = Data(fi.prefix(32))
            } else {
                var padded = Data(fi)
                padded.append(Data(count: 32 - fi.count))
                self.finderInfo = padded
            }
        } else {
            self.finderInfo = Data(count: 32)
        }
    }

    /// Parse an AFP_AfpInfo stream from raw data (slice-safe)
    /// - Parameter data: The raw 60-byte stream data
    /// - Returns: Parsed AFPInfoStream, or nil if data is invalid
    public init?(parsing data: Data) {
        guard data.count >= Self.size else { return nil }

        do {
            let parsed = try data.withParserSpan { input -> (UInt32, UInt32, Data, UInt16)? in
                // Verify magic "AFP\0"
                let magic = try Data(parsing: &input, byteCount: 4)
                guard magic == Data(Self.magic) else { return nil }

                // Verify version 0x00010000
                let version = try Data(parsing: &input, byteCount: 4)
                guard version == Data(Self.version) else { return nil }

                // Parse fields
                let fileID = try UInt32(parsingBigEndian: &input)
                let backupTime = try UInt32(parsingBigEndian: &input)
                let finderInfo = try Data(parsing: &input, byteCount: 32)
                let proDOSInfo = try UInt16(parsingBigEndian: &input)

                return (fileID, backupTime, finderInfo, proDOSInfo)
            }

            guard let (fileID, backupTime, finderInfo, proDOSInfo) = parsed else {
                return nil
            }

            self.fileID = fileID
            self.backupTime = backupTime
            self.finderInfo = finderInfo
            self.proDOSInfo = proDOSInfo
        } catch {
            return nil
        }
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
// Note: readUInt32(at:) and readUInt16(at:) are now in DataExtensions.swift
