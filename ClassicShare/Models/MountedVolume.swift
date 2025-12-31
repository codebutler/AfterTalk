// MountedVolume.swift
// ClassicShare
//
// Model representing a currently mounted AFP volume

import Foundation

/// Represents a mounted AFP volume
struct MountedVolume: Identifiable {
    let id = UUID()

    /// Volume name as reported by the server
    let name: String

    /// Server this volume is from
    let serverHost: String
    let serverPort: UInt16

    /// Mount point on local filesystem (if applicable)
    let mountPoint: URL?

    /// Volume attributes
    let isReadOnly: Bool
    let hasPassword: Bool

    /// Size information (in bytes)
    let totalBytes: UInt64
    let freeBytes: UInt64

    /// When this volume was mounted
    let mountedAt: Date

    /// Formatted size strings
    var totalSizeFormatted: String {
        ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)
    }

    var freeSizeFormatted: String {
        ByteCountFormatter.string(fromByteCount: Int64(freeBytes), countStyle: .file)
    }

    var usedPercentage: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(totalBytes - freeBytes) / Double(totalBytes)
    }
}
