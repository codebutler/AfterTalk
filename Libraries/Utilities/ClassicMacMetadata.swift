// ClassicMacMetadata.swift
// Utilities
//
// Well-known Classic Mac attribute and stream names for metadata handling

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Well-known extended attribute names and stream names for Classic Mac metadata
public enum ClassicMacMetadata {
    // MARK: - Extended Attribute Names

    /// Finder Info (32 bytes): type code, creator code, flags, location
    /// Used for com.apple.FinderInfo extended attribute
    public static let finderInfo = "com.apple.FinderInfo"

    /// Resource fork extended attribute name
    public static let resourceFork = "com.apple.ResourceFork"

    // MARK: - Alternate Data Stream Names (SMB/NTFS)

    /// Resource fork alternate data stream name (AFP style)
    /// Accessed as "filename:AFP_Resource:$DATA"
    public static let resourceForkStream = "AFP_Resource"

    /// Alternative resource fork stream name (Apple style)
    /// Accessed as "filename:com.apple.ResourceFork:$DATA"
    public static let resourceForkStreamAlt = "com.apple.ResourceFork"

    /// AFP_AfpInfo stream name - 60-byte metadata stream containing FinderInfo
    /// Accessed as "filename:AFP_AfpInfo:$DATA"
    public static let afpInfoStream = "AFP_AfpInfo"

    // MARK: - Size Constants

    /// Size of the AFP_AfpInfo stream (60 bytes)
    public static let afpInfoStreamSize: Int = 60

    /// Size of FinderInfo (32 bytes)
    public static let finderInfoSize: Int = 32
}
