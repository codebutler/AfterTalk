// AFPConstants.swift
// Shared
//
// Constants used across the AFP protocol implementation

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// AFP Protocol Constants
public enum AFPConstants {
    /// Default AFP over TCP port
    public static let defaultPort: UInt16 = 548

    /// Maximum AFP 2.x filename length (HFS limit)
    public static let maxFilenameLength: Int = 31

    /// Maximum AFP 2.x path length
    public static let maxPathLength: Int = 255

    /// AFP 2.x maximum file size (2GB - 1)
    public static let maxFileSize: Int64 = Int64(Int32.max)

    /// Root directory ID (always 2 in AFP)
    public static let rootDirectoryID: UInt32 = 2

    /// Parent of root directory ID
    public static let rootParentID: UInt32 = 1

    /// DSI header size
    public static let dsiHeaderSize: Int = 16

    /// DSI default attention quantum
    public static let dsiDefaultQuantum: UInt32 = 1024

    /// DSI tickle interval (seconds)
    public static let dsiTickleInterval: TimeInterval = 30

    /// AFP date epoch (January 1, 2000 00:00:00 UTC)
    public static let afpEpoch: TimeInterval = 946_684_800  // seconds since Unix epoch

    // MARK: - I/O Chunk Sizes

    /// Write chunk size for file transfers (4KB - good balance for compatibility)
    public static let writeChunkSize: Int = 4096

    /// MaxReplySize for FPEnumerate over TCP/DSI (16KB - safe for System 7.5+ DSI servers)
    public static let enumerateMaxReplySize: UInt16 = 16384

    /// MaxReplySize for FPEnumerate over AppleTalk/ASP (`aspQuantumSize` = 8 × 578 = 4624 bytes;
    /// *Inside AppleTalk, Second Edition*, Ch. 11 p. 11-11, App. C p. C-12, Ch. 13 pp. 13-73–13-74).
    public static let aspEnumerateMaxReplySize: UInt16 = 4624
}

/// AFP Volume Signatures (Inside AppleTalk Ch. 13, p. 13-11)
public enum AFPVolumeSignature: UInt16, Sendable {
    case flat = 1                 // Flat volume (no directory hierarchy)
    case fixedDirectoryID = 2     // Fixed Directory ID (HFS)
    case variableDirectoryID = 3  // Variable Directory ID
}

/// Classic Mac OS Finder Flags
public struct ClassicFinderFlags: OptionSet, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let isOnDesk = ClassicFinderFlags(rawValue: 0x0001)
    public static let color1 = ClassicFinderFlags(rawValue: 0x0002)
    public static let color2 = ClassicFinderFlags(rawValue: 0x0004)
    public static let color3 = ClassicFinderFlags(rawValue: 0x0008)
    public static let requireSwitchLaunch = ClassicFinderFlags(rawValue: 0x0020)
    public static let isShared = ClassicFinderFlags(rawValue: 0x0040)
    public static let hasNoINITs = ClassicFinderFlags(rawValue: 0x0080)
    public static let hasBeenInited = ClassicFinderFlags(rawValue: 0x0100)
    public static let hasCustomIcon = ClassicFinderFlags(rawValue: 0x0400)
    public static let isStationery = ClassicFinderFlags(rawValue: 0x0800)
    public static let nameLocked = ClassicFinderFlags(rawValue: 0x1000)
    public static let hasBundle = ClassicFinderFlags(rawValue: 0x2000)
    public static let isInvisible = ClassicFinderFlags(rawValue: 0x4000)
    public static let isAlias = ClassicFinderFlags(rawValue: 0x8000)
}

/// Well-known AFP user authentication methods (UAMs)
public enum UAMName: String, Sendable {
    case noUserAuth = "No User Authent"
    case cleartextPassword = "Cleartxt Passwrd"
    case randnumExchange = "Randnum Exchange"
    case twoWayRandnum = "2-Way Randnum exchange"

    // AFP 3.x UAMs (not supported in this implementation)
    // case dhcast128 = "DHCAST128"
    // case dhx2 = "DHX2"
}
