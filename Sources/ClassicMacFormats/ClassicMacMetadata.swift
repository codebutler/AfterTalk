// ClassicMacMetadata.swift
// ClassicMacFormats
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
}
