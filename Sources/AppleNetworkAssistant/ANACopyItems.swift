// ANACopyItems.swift
// AppleNetworkAssistant
//
// Authentic Apple Network Assistant (ANA 3.6–4.0) & Apple Remote Desktop (ARD 1.0–1.2)
// Copy Items dual-fork file/folder push protocol (`0x28` / `0x0F` / `0x2A` / `0x02` / `0x2B` / `0x29`).
//
// Authoritative reverse-engineered binary findings (`docs/reverse-engineering/01-ana-ard.md`):
// - `ARD Agent` (ARD 1.2): `Handler_0x28 @ 0x0003821c`, `FUN_00027de8 @ 0x00027de8`,
//   `FUN_00027f90 @ 0x00027f90`, `FUN_00039cac @ 0x00039cac`, `FUN_00017174 @ 0x00017174`,
//   `Handler_0x0f @ 0x0002ca24`, `FUN_0002c0ac @ 0x0002c0ac`, `FUN_000157f0 @ 0x000157f0`,
//   `FUN_00015a54 @ 0x00015a54`, `FUN_000150e0 @ 0x000150e0`, `FUN_000155d8 @ 0x000155d8`,
//   `FUN_0002be58 @ 0x0002be58`, `FUN_0001a518 @ 0x0001a518`, `FUN_00036fac @ 0x00036fac`,
//   `FUN_00039250 @ 0x00039250`, `FUN_00038e30 @ 0x00038e30`, `FUN_0001e244 @ 0x0001e244`,
//   `FUN_00014658 @ 0x00014658`, `Handler_0x2a @ 0x0002e02c`, `FUN_00036660 @ 0x00036660`,
//   `FUN_000360d0 @ 0x000360d0`, `FUN_000363f8 @ 0x000363f8`, `FUN_00019afc @ 0x00019afc`.
// - Classic ANA 4.0 Client (`Network Assistant Startup`, `PROC_1002.bin`): Classic `0x28`
//   payload size is `0x23E` (574 B, fits DDP 582 B MTU) and Classic `0x0F sub=4` size is
//   `0x70` (112 B). `ARD Agent` auto-converts both Classic sizes (`param_4 < 0x44A` / `< 0x286`),
//   making Classic framing interoperable with both Classic Mac OS 8/9 and Mac OS X ARD 1.x.
// - Classic ANA 4.0 Admin (`Network_Assistant.pef`, `MENU 2900`, `DITL 5800`, `STR# 1190`):
//   13 authentic "Place items in:" destinations and Copy / Copy and Open workflow.

public import Foundation
import Utilities
import AppleTalkCore
#if !os(WASI)
import Dispatch
#endif
import Logging

// MARK: - Copy Items Constants & Fork Selectors

/// Binary-verified wire constants for the ANA/ARD `'TRAN'` Copy Items subsystem.
public enum ANACopyConstants {
    /// Classic ANA 4.0 `0x28` File Transfer Session Start payload length (`0x23E` = 574 bytes;
    /// `PROC_1002.bin @ line 2098`, auto-converted by `ARD Agent` `Handler_0x28` when `< 0x44A`).
    /// Fits within both AppleTalk DDP (`582` B max) and IPv4 UDP (`1450` B max).
    public static let classicStartPayloadSize: Int = 0x023E

    /// Extended ARD 1.2 OS X `0x28` File Transfer Session Start payload length (`0x44A` = 1098 bytes;
    /// `ARD Agent` `FUN_00027de8`, `Handler_0x28 @ 0x0003821c`).
    public static let extendedStartPayloadSize: Int = 0x044A

    /// Classic ANA 4.0 `0x0F sub=4` File/Folder Metadata payload length (`0x70` = 112 bytes;
    /// auto-converted by `ARD Agent` `Handler_0x0f @ 0x0002ca24` when `< 0x286`).
    public static let classicMetadataPayloadSize: Int = 0x0070

    /// Extended ARD 1.2 OS X `0x0F sub=4` File/Folder Metadata payload length (`0x286` = 646 bytes;
    /// `ARD Agent` `FUN_000157f0`, `FUN_00015a54`).
    public static let extendedMetadataPayloadSize: Int = 0x0286

    /// `0x0F sub=2` End-of-Transfer payload length (`0x1DE` = 478 bytes; `ARD Agent` `FUN_0001e244`).
    public static let finishTransferPayloadSize: Int = 0x01DE

    /// `0x0F sub=3` Abort/Cancel Transfer payload length (`0x14` = 20 bytes; `ARD Agent` `FUN_00014658`).
    public static let abortTransferPayloadSize: Int = 0x0014

    /// Default fork data chunk size over AppleTalk DDP (`0x200` = 512 bytes; `ARD Agent` `FUN_00027f90`).
    public static let ddpChunkSize: Int = 512

    /// Default fork data chunk size over IPv4 UDP (`0x578` = 1400 bytes; `ARD Agent` `Handler_0x0f`).
    public static let udpChunkSize: Int = 1400

    /// Default ARQ window size in packets (`24` packets = indices `0...23`; `ARD Agent` `FUN_00027b2c`).
    public static let defaultWindowSize: Int = 24

    /// Maximum ARQ window size supported by the 32-bit `0x02` missing-packet bitmask (`32` packets).
    public static let maxWindowSize: Int = 32

    /// Authentic `'TRAN'` `0x0F` fork selector values (`ARD Agent` `FUN_0001a518`, `FUN_0002be58`, `FUN_000150e0`).
    ///
    /// Note: Verified directly from `FUN_0001a518` (`_PBHOpenDFAsync` sets `forkType = 1`;
    /// `_PBHOpenRFAsync` sets `forkType = 2`) and `FUN_000150e0` (`FUN_000155d8(fspec, 1, dataLen)`
    /// then `FUN_000155d8(fspec, 2, rsrcLen)`).
    public static let dataForkType: UInt16 = 1
    public static let resourceForkType: UInt16 = 2

    /// Authentic `'TRAN'` `0x0F` subcommands (`ARD Agent` `Handler_0x0f`, `FUN_0002c248`).
    public static let subcommandFinish: UInt16 = 2
    public static let subcommandAbort: UInt16 = 3
    public static let subcommandMetadata: UInt16 = 4
    public static let subcommandDataBlock: UInt16 = 5
    public static let subcommandKeepaliveNOP: UInt16 = 6
    public static let subcommandCompressedDataBlock: UInt16 = 7
    public static let subcommandSpacePrecheck: UInt16 = 100

    /// Seconds between Classic Mac HFS epoch (1904-01-01 00:00:00 UTC) and Unix epoch (1970-01-01).
    public static let macEpochOffset: TimeInterval = 2_082_844_800
}

// MARK: - Authentic ANA 4.0 Destination Folder (`MENU 2900` / `0x28 +0x36`)

/// Authentic Apple Network Assistant 4.0 "Place items in:" destination selector
/// (`Network_Assistant.pef` `MENU 2900` & 4CC table at file offset `0x91B32`;
/// `ARD Agent` `FUN_00017174 @ 0x00017174`).
public enum ANACopyDestination: Sendable, Equatable, Hashable {
    /// Same relative location (`0x00000000`; resolves optional subfolder components from boot disk root).
    case sameRelative(subfolders: [String] = [])
    /// Apple Menu Items Folder (`'amnu'` = `0x616D6E75`).
    case appleMenuItems
    /// Control Panels Folder (`'ctrl'` = `0x6374726C`).
    case controlPanels
    /// Desktop Folder (`'desk'` = `0x6465736B`).
    case desktop
    /// Documents Folder (`'docs'` = `0x646F6373`).
    case documents
    /// Extensions Folder (`'extn'` = `0x6578746E`).
    case extensions
    /// Fonts Folder (`'font'` = `0x666F6E74`).
    case fonts
    /// Preferences Folder (`'pref'` = `0x70726566`).
    case preferences
    /// Shutdown Items Folder (`'shdf'` = `0x73686466`).
    case shutdownItems
    /// Startup Items Folder (`'strt'` = `0x73747274`).
    case startupItems
    /// System Folder (`'macs'` = `0x6D616373`).
    case systemFolder
    /// Top Folder of the Disk (`0x00000002` = `fsRtDirID`).
    case topOfDisk
    /// Custom Classic Mac HFS path (e.g. `"Macintosh HD:Applications"` or `":Applications:Games"`).
    /// Encoded with `folderType = 0` and packed Pascal volume + subfolder components at `0x28 +0x48`
    /// (`ARD Agent` `FUN_00017174` & `FUN_000230ec`).
    case customPath(String)

    /// 32-bit big-endian folder type written at `0x28 +0x36..+0x39` (`FUN_00017174`).
    public var wireFolderType: UInt32 {
        switch self {
        case .sameRelative, .customPath: return 0x0000_0000
        case .appleMenuItems: return 0x616D_6E75 // 'amnu'
        case .controlPanels:  return 0x6374_726C // 'ctrl'
        case .desktop:        return 0x6465_736B // 'desk'
        case .documents:      return 0x646F_6373 // 'docs'
        case .extensions:     return 0x6578_746E // 'extn'
        case .fonts:          return 0x666F_6E74 // 'font'
        case .preferences:    return 0x7072_6566 // 'pref'
        case .shutdownItems:  return 0x7368_6466 // 'shdf'
        case .startupItems:   return 0x7374_7274 // 'strt'
        case .systemFolder:   return 0x6D61_6373 // 'macs'
        case .topOfDisk:      return 0x0000_0002 // fsRtDirID
        }
    }

    /// Encode the packed Pascal relative path buffer written at `0x28 +0x48` (length at `+0x46`)
    /// per `ARD Agent` `FUN_000230ec` and `FUN_00017174`.
    ///
    /// Layout:
    /// - Byte 0: Pascal length of target volume name (`0x00` = boot volume).
    /// - Following bytes: sequence of Pascal `Str31` intermediate folder names to resolve/create.
    public func encodeRelativePathComponents() -> Data {
        switch self {
        case .sameRelative(let subfolders):
            guard !subfolders.isEmpty else { return Data([0x00]) }
            return Self.packPascalPath(volumeName: "", folders: subfolders)

        case .customPath(let rawPath):
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return Data([0x00]) }
            // Accept both Classic HFS colon paths ("Macintosh HD:Apps:Tools" or ":Apps:Tools")
            // and slash-delimited relative paths ("/Apps/Tools" or "Apps/Tools").
            let isColonPath = trimmed.contains(":")
            let sep: Character = isColonPath ? ":" : "/"
            let startsWithSep = trimmed.first == sep
            let parts = trimmed.split(separator: sep, omittingEmptySubsequences: true).map(String.init)
            guard !parts.isEmpty else { return Data([0x00]) }
            if startsWithSep {
                // Leading ':' or '/' indicates boot volume + subfolders.
                return Self.packPascalPath(volumeName: "", folders: parts)
            } else if isColonPath {
                // First component before ':' is volume name; remaining are subfolders.
                return Self.packPascalPath(volumeName: parts[0], folders: Array(parts.dropFirst()))
            } else {
                // Bare folder path without leading separator defaults to boot volume + folders.
                return Self.packPascalPath(volumeName: "", folders: parts)
            }

        case .appleMenuItems, .controlPanels, .desktop, .documents,
             .extensions, .fonts, .preferences, .shutdownItems,
             .startupItems, .systemFolder, .topOfDisk:
            // Single 0x00 byte = boot volume, no additional subfolders (`FUN_000230ec`).
            return Data([0x00])
        }
    }

    private static func packPascalPath(volumeName: String, folders: [String]) -> Data {
        var out = Data()
        let volBytes = MacRomanCodec.encodeWithReplacement(volumeName).prefix(27)
        out.append(UInt8(volBytes.count))
        out.append(contentsOf: volBytes)
        for folder in folders {
            let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let comp = MacRomanCodec.encodeWithReplacement(trimmed).prefix(31)
            // Enforce 450-byte (`0x1C2`) wire limit in `0x28 +0x48..+0x209`.
            guard out.count + 1 + comp.count <= 0x1C2 else { break }
            out.append(UInt8(comp.count))
            out.append(contentsOf: comp)
        }
        return out
    }

    /// Official Classic Mac OS 9 `MENU 2900` display label.
    public var displayName: String {
        switch self {
        case .sameRelative:    return "Same relative location"
        case .appleMenuItems:  return "Apple Menu Items Folder"
        case .controlPanels:   return "Control Panels Folder"
        case .desktop:         return "Desktop Folder"
        case .documents:       return "Documents Folder"
        case .extensions:      return "Extensions Folder"
        case .fonts:           return "Fonts Folder"
        case .preferences:     return "Preferences Folder"
        case .shutdownItems:   return "Shutdown Items Folder"
        case .startupItems:    return "Startup Items Folder"
        case .systemFolder:    return "System Folder"
        case .topOfDisk:       return "Top Folder of the Disk"
        case .customPath(let p): return p.isEmpty ? "Specify full path..." : p
        }
    }

    /// Parse a CLI / MCP string identifier (e.g., `"desktop"`, `"system"`, `"extensions"`,
    /// `"preferences"`, `"top"`, `"Macintosh HD:Apps"`) into an `ANACopyDestination`.
    public static func parse(_ raw: String) -> ANACopyDestination {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        switch key {
        case "", "desktop", "desk", "desktop-folder":
            return .desktop
        case "top", "root", "disk", "top-of-disk", "top-folder-of-the-disk":
            return .topOfDisk
        case "system", "macs", "system-folder":
            return .systemFolder
        case "extensions", "extn", "extensions-folder":
            return .extensions
        case "control-panels", "ctrl", "control-panels-folder":
            return .controlPanels
        case "preferences", "prefs", "pref", "preferences-folder":
            return .preferences
        case "apple-menu", "apple-menu-items", "amnu", "apple-menu-items-folder":
            return .appleMenuItems
        case "documents", "docs", "documents-folder":
            return .documents
        case "fonts", "font", "fonts-folder":
            return .fonts
        case "startup", "startup-items", "strt", "startup-items-folder":
            return .startupItems
        case "shutdown", "shutdown-items", "shdf", "shutdown-items-folder":
            return .shutdownItems
        case "same-relative", "same-relative-location", "relative":
            return .sameRelative()
        default:
            return .customPath(trimmed)
        }
    }
}

// MARK: - Conflict Policy & Copy Transfer Errors

/// Policy controlling behavior when the workstation reports an item with the same name
/// already exists at the destination (`0x02 sub=0x3E`, `status = 0x20`, `errorCode = -5`;
/// `ARD Agent` `FUN_00017174` & `FUN_000360d0`).
public enum ANACopyConflictPolicy: String, Sendable, Equatable, CaseIterable, Codable {
    /// Cancel the transfer (`0x0F sub=3`) and fail if the destination item already exists.
    case cancel
    /// Replace existing item (proceed past `-5`; receiver moves existing item to Trash in `FUN_00038e30`).
    case replace
    /// Invoke the caller's conflict callback (falls back to `.cancel` if no callback is supplied).
    case ask
}

/// Resolution returned by an interactive conflict handler when `conflictPolicy == .ask`.
public enum ANACopyConflictResolution: Sendable, Equatable {
    case replace
    case cancel
}

/// Authentic signed `Int16` Copy Items error codes returned in `0x02` (`errorCode` at `+22..+23`)
/// and `0x2B` (`errorCode` at `+2..+3`), verified against `ARD Agent` `FUN_00017a10`, `FUN_000360d0`,
/// `FUN_00039cac`, `FUN_00017174`, and `Network_Assistant.pef` `STR# 1190`.
public enum ANACopyErrorCode: Int16, Sendable, Equatable, CustomStringConvertible {
    /// No error (`0`).
    case ok = 0
    /// General / unable to replace item (`-1`).
    case unableToReplace = -1
    /// Communication error / timeout (`-2`).
    case communicationError = -2
    /// Transfer canceled (`-3`).
    case canceled = -3
    /// Insufficient memory on workstation (`-4`).
    case insufficientMemory = -4
    /// An item with that name already exists at the destination (`-5` = `0xFFFB`).
    case itemAlreadyExists = -5
    /// Insufficient free disk space on workstation (`-6`).
    case insufficientDiskSpace = -6
    /// Applications must be quit before updating System Folder (`-7`).
    case quitAppsRequired = -7
    /// Incompatible system software (`-8`).
    case incompatibleSystem = -8
    /// Not authorized (`naprivs & 0x80000004` missing, or `0x80000020` missing for Copy & Open) (`-9`).
    case notAuthorized = -9
    /// Not authorized to replace existing item (`naprivs & 0x80000008` missing) (`-10`).
    case notAuthorizedToReplace = -10
    /// Destination path collision (`-11`).
    case pathConflict = -11
    /// Destination volume is locked (`-12`).
    case volumeLocked = -12
    /// Source item no longer found (`-13`).
    case sourceNotFound = -13

    public var description: String {
        switch self {
        case .ok: return "OK"
        case .unableToReplace: return "Unable to replace item on workstation (-1)"
        case .communicationError: return "Communication error during file transfer (-2)"
        case .canceled: return "File transfer canceled (-3)"
        case .insufficientMemory: return "Not enough free memory on workstation (-4)"
        case .itemAlreadyExists: return "An item with that name already exists at the destination (-5)"
        case .insufficientDiskSpace: return "Not enough free disk space on workstation (-6)"
        case .quitAppsRequired: return "Quit open applications before updating System Folder (-7)"
        case .incompatibleSystem: return "Incompatible system software (-8)"
        case .notAuthorized: return "Not authorized to copy items (missing copy/open privilege) (-9)"
        case .notAuthorizedToReplace: return "Not authorized to replace existing item (missing delete privilege) (-10)"
        case .pathConflict: return "Destination path conflict (-11)"
        case .volumeLocked: return "Destination disk is locked (-12)"
        case .sourceNotFound: return "Source item not found (-13)"
        }
    }
}

// MARK: - Dual-Fork Item Model

/// Pure-Swift, WASI-safe representation of a Classic Mac file or folder to push via Copy Items.
///
/// Preserves both forks (Data Fork + Resource Fork), 16-byte `FInfo` (File Type, Creator, Finder
/// flags, icon position), 16-byte `FXInfo`, HFS timestamps, and locked attribute.
public struct ANACopyItem: Sendable, Equatable {
    /// Item display filename (MacRoman, clamped to 31 bytes on Classic HFS).
    public var name: String
    /// `true` for a directory/folder, `false` for a file.
    public var isDirectory: Bool
    /// Data fork payload bytes (empty for directories, and for files with a `localDataFork`).
    public var dataFork: Data
    /// A data fork that is read from disk only when it is sent, so a large folder isn't held in memory.
    public var localDataFork: LocalDataFork?
    /// Resource fork payload bytes (empty for directories or data-only files).
    public var resourceFork: Data
    /// 4-character Mac File Type (`FInfo.fdType`, e.g. `"APPL"`, `"TEXT"`).
    public var fileType: UInt32
    /// 4-character Mac Creator Code (`FInfo.fdCreator`, e.g. `"ttxt"`).
    public var creator: UInt32
    /// Classic Mac Finder flags (`FInfo.fdFlags`, e.g. `0x2000` = hasBundle).
    public var finderFlags: UInt16
    /// Extended Finder info (`FXInfo`, 16 bytes; zeroed when omitted).
    public var extendedFinderInfo: Data
    /// Creation date in Mac HFS epoch seconds (seconds since 1904-01-01 UTC).
    public var creationDateMac: UInt32
    /// Modification date in Mac HFS epoch seconds (seconds since 1904-01-01 UTC).
    public var modificationDateMac: UInt32
    /// Backup date in Mac HFS epoch seconds (`0` if never backed up).
    public var backupDateMac: UInt32
    /// Whether the file is locked (`ioFlAttrib` bit 0).
    public var isLocked: Bool
    /// Child items when `isDirectory == true`.
    public var children: [ANACopyItem]

    /// A file whose content is the data fork, with the size it had when the copy was prepared.
    /// The size is announced to the workstation before the content is sent.
    public struct LocalDataFork: Sendable, Equatable {
        public let path: String
        public let size: Int
    }

    /// Bytes in the data fork, whether it is in memory or on disk.
    public var dataForkSize: Int { localDataFork?.size ?? dataFork.count }

    /// Create a dual-fork Classic Mac file item.
    public init(
        name: String,
        dataFork: Data = Data(),
        resourceFork: Data = Data(),
        fileType: UInt32 = 0x3F3F_3F3F, // '????'
        creator: UInt32 = 0x3F3F_3F3F,  // '????'
        finderFlags: UInt16 = 0,
        extendedFinderInfo: Data = Data(repeating: 0, count: 16),
        creationDateMac: UInt32 = ANACopyItem.currentMacTimestamp(),
        modificationDateMac: UInt32 = ANACopyItem.currentMacTimestamp(),
        backupDateMac: UInt32 = 0,
        isLocked: Bool = false
    ) {
        self.name = name
        self.isDirectory = false
        self.dataFork = dataFork
        self.resourceFork = resourceFork
        self.fileType = fileType
        self.creator = creator
        self.finderFlags = finderFlags
        self.extendedFinderInfo = Self.normalized16(extendedFinderInfo)
        self.creationDateMac = creationDateMac
        self.modificationDateMac = modificationDateMac
        self.backupDateMac = backupDateMac
        self.isLocked = isLocked
        self.children = []
    }

    /// Create a Classic Mac folder item containing child files/folders.
    public init(
        directoryName: String,
        children: [ANACopyItem] = [],
        finderFlags: UInt16 = 0,
        extendedFinderInfo: Data = Data(repeating: 0, count: 16),
        creationDateMac: UInt32 = ANACopyItem.currentMacTimestamp(),
        modificationDateMac: UInt32 = ANACopyItem.currentMacTimestamp(),
        backupDateMac: UInt32 = 0,
        isLocked: Bool = false
    ) {
        self.name = directoryName
        self.isDirectory = true
        self.dataFork = Data()
        self.resourceFork = Data()
        self.fileType = 0
        self.creator = 0
        self.finderFlags = finderFlags
        self.extendedFinderInfo = Self.normalized16(extendedFinderInfo)
        self.creationDateMac = creationDateMac
        self.modificationDateMac = modificationDateMac
        self.backupDateMac = backupDateMac
        self.isLocked = isLocked
        self.children = children
    }

    /// Encode a 4-character ASCII/MacRoman type or creator string (e.g. `"APPL"`, `"ttxt"`)
    /// into its big-endian `UInt32` FourCC representation.
    public static func fourCC(_ string: String) -> UInt32 {
        let bytes = Array(MacRomanCodec.encodeWithReplacement(string).prefix(4))
        var padded: [UInt8] = [0x20, 0x20, 0x20, 0x20]
        for i in 0..<bytes.count { padded[i] = bytes[i] }
        return (UInt32(padded[0]) << 24)
            | (UInt32(padded[1]) << 16)
            | (UInt32(padded[2]) << 8)
            | UInt32(padded[3])
    }

    /// Convert a `Date` to HFS seconds: since 1904-01-01 00:00:00 in local time (*Inside Macintosh: Files*, Ch. 2).
    ///
    /// - Parameter timeZone: The Mac's time zone, normally the same as this computer's.
    public static func macTimestamp(from date: Date, timeZone: TimeZone = .current) -> UInt32 {
        let secs = timeZone.clockReading(at: date) + ANACopyConstants.macEpochOffset
        guard secs > 0 else { return 0 }
        return UInt32(min(secs, Double(UInt32.max)))
    }

    /// Current local time as Mac HFS epoch seconds.
    public static func currentMacTimestamp() -> UInt32 {
        macTimestamp(from: Date())
    }

    /// 16-byte Classic `FInfo` record (`fdType`, `fdCreator`, `fdFlags`, `fdLocation = 0`, `fdFldr = 0`).
    public var fInfoBytes: Data {
        var out = Data(repeating: 0, count: 16)
        ANAWireCodec.writeBE32(&out, at: 0, fileType)
        ANAWireCodec.writeBE32(&out, at: 4, creator)
        ANAWireCodec.writeBE16(&out, at: 8, finderFlags)
        return out
    }

    /// `ioFlAttrib` byte (`0x10` for directory, `0x01` for locked).
    public var hfsAttributes: UInt8 {
        var attr: UInt8 = isDirectory ? 0x10 : 0x00
        if isLocked { attr |= 0x01 }
        return attr
    }

    /// Recursive transfer accounting totals matching `ARD Agent` `FUN_0002a344`.
    public func transferStats(allocationBlockSize: UInt32 = 4096) -> ANACopyTransferStats {
        let blk = max(UInt64(512), UInt64(allocationBlockSize))
        if isDirectory {
            var stats = ANACopyTransferStats(
                logicalBytes: 0,
                physicalBytes: 0,
                itemCount: 1,
                forkCount: 0,
                allocationBlockSize: allocationBlockSize
            )
            for child in children {
                stats.merge(child.transferStats(allocationBlockSize: allocationBlockSize))
            }
            return stats
        } else {
            let dLen = UInt64(dataForkSize)
            let rLen = UInt64(resourceFork.count)
            let dPhys = dLen == 0 ? 0 : ((dLen + blk - 1) / blk) * blk
            let rPhys = rLen == 0 ? 0 : ((rLen + blk - 1) / blk) * blk
            let forks: UInt32 = (dLen > 0 ? 1 : 0) + (rLen > 0 ? 1 : 0)
            return ANACopyTransferStats(
                logicalBytes: dLen + rLen,
                physicalBytes: dPhys + rPhys,
                itemCount: 1,
                forkCount: forks,
                allocationBlockSize: allocationBlockSize
            )
        }
    }

    private static func normalized16(_ data: Data) -> Data {
        if data.count == 16 { return data }
        var out = Data(repeating: 0, count: 16)
        let n = min(16, data.count)
        for i in 0..<n {
            out[i] = data[data.startIndex + i]
        }
        return out
    }

    /// Load a local file or directory from disk into an `ANACopyItem`, automatically preserving
    /// native macOS resource forks (`..namedfork/rsrc`) & `com.apple.FinderInfo` xattrs, as well
    /// as AppleDouble (`._*`) sidecars on both macOS and Linux.
    ///
    /// - Parameter mayRead: Asked for each file and folder inside `path`, for the target of each link, and
    ///   for each sidecar. What it refuses is left out.
    public static func load(
        fromLocalPath path: String,
        overrideName: String? = nil,
        overrideType: UInt32? = nil,
        overrideCreator: UInt32? = nil,
        mayRead: (_ path: String) -> Bool = { _ in true }
    ) throws -> ANACopyItem {
        guard FileManager.default.fileExists(atPath: path) else {
            throw ANAClientError.transportError("Local path not found: \(path)")
        }
        let url = URL(fileURLWithPath: path)
        // The chosen item itself may be a link; copy what it points to under the link's name.
        return try load(
            from: url.resolvingSymlinksInPath(),
            name: overrideName?.isEmpty == false ? overrideName! : url.lastPathComponent,
            overrideType: overrideType,
            overrideCreator: overrideCreator,
            readsDataForkLater: false,
            mayRead: mayRead
        )
    }

    /// Loads one file or folder. Files inside a folder keep their data fork on disk until it is sent.
    private static func load(
        from url: URL,
        name itemName: String,
        overrideType: UInt32? = nil,
        overrideCreator: UInt32? = nil,
        readsDataForkLater: Bool,
        mayRead: (_ path: String) -> Bool
    ) throws -> ANACopyItem {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let isDir = attrs?[.type] as? FileAttributeType == .typeDirectory
        let creationDate = (attrs?[.creationDate] as? Date) ?? Date()
        let modDate = (attrs?[.modificationDate] as? Date) ?? Date()

        if isDir {
            let entries = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
            var kids: [ANACopyItem] = []
            for entry in entries {
                // Skip macOS Finder metadata files & AppleDouble sidecars (they attach to sibling files).
                if entry == ".DS_Store" || entry.hasPrefix("._") { continue }
                let child = url.appendingPathComponent(entry)
                // A link to a file is copied as that file. Links to folders could lead back here, and pipes and
                // devices have no end, so both are left out, like links that lead nowhere.
                let target = child.resolvingSymlinksInPath()
                let isLink = Self.fileType(child) == .typeSymbolicLink
                let targetType = Self.fileType(target)
                guard targetType == .typeRegular || (targetType == .typeDirectory && !isLink) else {
                    logger.info("Copy Items skips \(entry): not a file or folder")
                    continue
                }
                guard mayRead(target.path) else {
                    logger.notice("Copy Items skips \(entry): it may not be read")
                    continue
                }
                kids.append(try load(from: isLink ? target : child, name: entry, readsDataForkLater: true, mayRead: mayRead))
            }
            return ANACopyItem(
                directoryName: itemName,
                children: kids,
                creationDateMac: macTimestamp(from: creationDate),
                modificationDateMac: macTimestamp(from: modDate)
            )
        }

        // An AppleDouble file is unpacked below, so its content is needed now.
        var localDataFork: LocalDataFork?
        if readsDataForkLater, try !startsWithAppleDoubleMagic(url) {
            localDataFork = LocalDataFork(path: url.path, size: (attrs?[.size] as? NSNumber)?.intValue ?? 0)
        }
        let rawData = localDataFork == nil ? try Data(contentsOf: url) : Data()

        // Check for standalone AppleDouble sidecar file (`._*`) or sibling AppleDouble sidecar.
        var dataFork = rawData
        let sidecarURL = url.deletingLastPathComponent().appendingPathComponent("._" + url.lastPathComponent)
        let mayReadSidecar = mayRead(sidecarURL.path)
        #if os(macOS)
        // The file itself holds both.
        var resourceFork = MetadataPreserver.readResourceFork(at: url.path) ?? Data()
        var finderInfo = MetadataPreserver.getFinderInfo(at: url.path)
        #else
        // ``MetadataPreserver`` reads the sidecar.
        var resourceFork = mayReadSidecar ? MetadataPreserver.readResourceFork(at: url.path) ?? Data() : Data()
        var finderInfo = mayReadSidecar ? MetadataPreserver.getFinderInfo(at: url.path) : nil
        #endif

        if mayReadSidecar, resourceFork.isEmpty || finderInfo == nil {
            if let adRaw = try? Data(contentsOf: sidecarURL),
               let ad = AppleDouble.parse(adRaw) {
                if resourceFork.isEmpty, let rsrc = ad.resourceFork {
                    resourceFork = rsrc
                }
                if finderInfo == nil, let fiBytes = ad.finderInfo, fiBytes.count >= 32 {
                    finderInfo = FinderInfo(data: fiBytes)
                }
            }
        }

        // If the user explicitly pointed at an AppleDouble file itself, extract its resource fork & FinderInfo.
        if let ad = AppleDouble.parse(rawData) {
            dataFork = Data()
            resourceFork = ad.resourceFork ?? Data()
            if let fiBytes = ad.finderInfo, fiBytes.count >= 32 {
                finderInfo = FinderInfo(data: fiBytes)
            }
        }

        let defaultType: UInt32
        let defaultCreator: UInt32
        if let fi = finderInfo, fi.data.count >= 8 {
            let rawType = ANAWireCodec.readBE32(fi.data, at: 0)
            let rawCreator = ANAWireCodec.readBE32(fi.data, at: 4)
            defaultType = rawType != 0 ? rawType : fourCC("????")
            defaultCreator = rawCreator != 0 ? rawCreator : fourCC("????")
        } else {
            let ext = url.pathExtension.lowercased()
            if ext == "txt" || ext == "md" || ext == "text" || ext == "c" || ext == "h" || ext == "swift" {
                defaultType = fourCC("TEXT")
                defaultCreator = fourCC("ttxt")
            } else {
                defaultType = fourCC("????")
                defaultCreator = fourCC("????")
            }
        }

        let fFlags: UInt16
        let fxInfo: Data
        if let fi = finderInfo, fi.data.count >= 32 {
            fFlags = ANAWireCodec.readBE16(fi.data, at: 8)
            fxInfo = Data(fi.data[16..<32])
        } else {
            fFlags = 0
            fxInfo = Data(repeating: 0, count: 16)
        }

        var item = ANACopyItem(
            name: itemName,
            dataFork: dataFork,
            resourceFork: resourceFork,
            fileType: overrideType ?? defaultType,
            creator: overrideCreator ?? defaultCreator,
            finderFlags: fFlags,
            extendedFinderInfo: fxInfo,
            creationDateMac: macTimestamp(from: creationDate),
            modificationDateMac: macTimestamp(from: modDate)
        )
        item.localDataFork = localDataFork
        return item
    }

    private static let logger = Logger(label: "com.codebutler.aftertalk.ana.copyitems")

    /// What is at `url` itself, without following a link.
    private static func fileType(_ url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    /// Whether a file starts with the AppleDouble magic number `0x00051607` (RFC 1740, Appendix A).
    private static func startsWithAppleDoubleMagic(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: 4) == Data([0x00, 0x05, 0x16, 0x07])
    }

    /// The data fork to send, read from disk when it isn't in memory. A file that no longer has the size
    /// announced to the workstation is an error, because the workstation would wait for the missing bytes.
    func loadedDataFork() async throws -> Data {
        guard let localDataFork else { return dataFork }
        #if os(WASI)
        return try Self.read(localDataFork, name: name)
        #else
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try Self.read(localDataFork, name: name) })
            }
        }
        #endif
    }

    private static func read(_ fork: LocalDataFork, name: String) throws -> Data {
        let data = try Data(contentsOf: URL(fileURLWithPath: fork.path))
        guard data.count == fork.size else {
            throw ANAClientError.transportError("\(name) changed while it was being copied")
        }
        return data
    }
}

/// Transfer byte/item accounting embedded inside `0x28` Start (`+0x16..+0x35`; `FUN_0002a344`).
public struct ANACopyTransferStats: Sendable, Equatable {
    public var logicalBytes: UInt64
    public var physicalBytes: UInt64
    public var itemCount: UInt32
    public var forkCount: UInt32
    public var allocationBlockSize: UInt32

    public init(
        logicalBytes: UInt64,
        physicalBytes: UInt64,
        itemCount: UInt32,
        forkCount: UInt32,
        allocationBlockSize: UInt32 = 4096
    ) {
        self.logicalBytes = logicalBytes
        self.physicalBytes = physicalBytes
        self.itemCount = itemCount
        self.forkCount = forkCount
        self.allocationBlockSize = allocationBlockSize
    }

    public mutating func merge(_ other: ANACopyTransferStats) {
        logicalBytes &+= other.logicalBytes
        physicalBytes &+= other.physicalBytes
        itemCount &+= other.itemCount
        forkCount &+= other.forkCount
    }
}

// MARK: - Progress & Result Models

/// Live progress snapshot reported during `ANASession.copyItem` / `copyItems`.
public struct ANACopyProgressUpdate: Sendable, Equatable, Codable {
    public enum Phase: String, Sendable, Equatable, Codable {
        case connecting
        case transferring
        case finishing
        case completed
        case canceled
    }

    public let phase: Phase
    public let currentItemName: String
    public let bytesTransferred: UInt64
    public let totalBytes: UInt64
    public let itemsCompleted: Int
    public let totalItems: Int
    public let retransmittedPackets: Int

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return phase == .completed ? 1.0 : 0.0 }
        return min(1.0, Double(bytesTransferred) / Double(totalBytes))
    }

    public init(
        phase: Phase,
        currentItemName: String,
        bytesTransferred: UInt64,
        totalBytes: UInt64,
        itemsCompleted: Int,
        totalItems: Int,
        retransmittedPackets: Int
    ) {
        self.phase = phase
        self.currentItemName = currentItemName
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.itemsCompleted = itemsCompleted
        self.totalItems = totalItems
        self.retransmittedPackets = retransmittedPackets
    }
}

/// Summary returned upon successful completion of a Copy Items push.
public struct ANACopyResult: Sendable, Equatable, Codable {
    public let itemsCopied: Int
    public let totalDataForkBytes: UInt64
    public let totalResourceForkBytes: UInt64
    public let totalBytesTransferred: UInt64
    public let windowsSent: Int
    public let retransmittedPackets: Int
    public let destination: String
    public let openedAfterCopy: Bool
    public let replacedExisting: Bool

    public init(
        itemsCopied: Int,
        totalDataForkBytes: UInt64,
        totalResourceForkBytes: UInt64,
        totalBytesTransferred: UInt64,
        windowsSent: Int,
        retransmittedPackets: Int,
        destination: String,
        openedAfterCopy: Bool,
        replacedExisting: Bool
    ) {
        self.itemsCopied = itemsCopied
        self.totalDataForkBytes = totalDataForkBytes
        self.totalResourceForkBytes = totalResourceForkBytes
        self.totalBytesTransferred = totalBytesTransferred
        self.windowsSent = windowsSent
        self.retransmittedPackets = retransmittedPackets
        self.destination = destination
        self.openedAfterCopy = openedAfterCopy
        self.replacedExisting = replacedExisting
    }
}

// MARK: - Authentic Binary-Verified Wire Structs (`0x28`, `0x0F sub=4/5/2/3`, Checksum)

/// Authentic opcode `0x28` File Transfer Session Start payload (`574` B Classic / `1098` B Extended;
/// `PROC_1002.bin @ line 2098`, `ARD Agent` `FUN_00027de8`, `FUN_00027f90`, `Handler_0x28 @ 0x0003821c`).
public struct ANACopySessionStart: Sendable, Equatable {
    public let sessionID: UInt16
    public let clientIndex: UInt16
    public let windowMaxPacketIndex: UInt16
    public let targetCount: UInt16
    public let stats: ANACopyTransferStats
    public let destination: ANACopyDestination
    public let copyAndOpen: Bool
    public let replaceMode: Bool
    public let adminAddress: ANANetAddress
    public let topLevelItemName: String
    public let sourceArchitecture: UInt32
    public let transferMode: UInt16
    public let isPackageInstall: Bool

    public init(
        sessionID: UInt16,
        clientIndex: UInt16 = 0,
        windowMaxPacketIndex: UInt16 = UInt16(ANACopyConstants.defaultWindowSize - 1),
        targetCount: UInt16 = 1,
        stats: ANACopyTransferStats,
        destination: ANACopyDestination,
        copyAndOpen: Bool = false,
        replaceMode: Bool = false,
        adminAddress: ANANetAddress = .empty,
        topLevelItemName: String,
        sourceArchitecture: UInt32 = 2, // PowerPC Gestalt 'sysa'
        transferMode: UInt16 = 2,       // 2 = Copy Items, 3 = Copy System Folder
        isPackageInstall: Bool = false
    ) {
        self.sessionID = sessionID
        self.clientIndex = clientIndex
        self.windowMaxPacketIndex = windowMaxPacketIndex
        self.targetCount = max(1, targetCount)
        self.stats = stats
        self.destination = destination
        self.copyAndOpen = copyAndOpen
        self.replaceMode = replaceMode
        self.adminAddress = adminAddress
        self.topLevelItemName = topLevelItemName
        self.sourceArchitecture = sourceArchitecture
        self.transferMode = transferMode
        self.isPackageInstall = isPackageInstall
    }
}

/// Authentic opcode `0x0F sub=4` File or Folder Metadata packet (`112` B Classic / `646` B Extended;
/// `ARD Agent` `FUN_000157f0`, `FUN_00015a54`, `FUN_0002c0ac`, `FUN_0001a518`, `FUN_00036fac`).
public struct ANACopyMetadataPacket: Sendable, Equatable {
    public let sessionID: UInt16
    public let windowID: Int32
    public let packetIndex: UInt16
    public let maxPacketIndex: UInt16
    public let name: String
    public let isDirectory: Bool
    public let fInfo: Data
    public let resourceForkLength: UInt32
    public let dataForkLength: UInt32
    public let creationDateMac: UInt32
    public let modificationDateMac: UInt32
    public let backupDateMac: UInt32
    public let fxInfo: Data
    public let hfsAttributes: UInt8
    public let directoryDepth: UInt16

    public init(
        sessionID: UInt16,
        windowID: Int32,
        packetIndex: UInt16 = 0,
        maxPacketIndex: UInt16 = 0,
        item: ANACopyItem,
        macName: String,
        directoryDepth: UInt16
    ) {
        self.sessionID = sessionID
        self.windowID = windowID
        self.packetIndex = packetIndex
        self.maxPacketIndex = maxPacketIndex
        self.name = macName
        self.isDirectory = item.isDirectory
        self.fInfo = item.fInfoBytes
        self.resourceForkLength = UInt32(clamping: item.resourceFork.count)
        self.dataForkLength = UInt32(clamping: item.dataForkSize)
        self.creationDateMac = item.creationDateMac
        self.modificationDateMac = item.modificationDateMac
        self.backupDateMac = item.backupDateMac
        self.fxInfo = item.extendedFinderInfo
        self.hfsAttributes = item.hfsAttributes
        self.directoryDepth = directoryDepth
    }

    public init(
        sessionID: UInt16,
        windowID: Int32,
        packetIndex: UInt16,
        maxPacketIndex: UInt16,
        name: String,
        isDirectory: Bool,
        fInfo: Data,
        resourceForkLength: UInt32,
        dataForkLength: UInt32,
        creationDateMac: UInt32,
        modificationDateMac: UInt32,
        backupDateMac: UInt32,
        fxInfo: Data,
        hfsAttributes: UInt8,
        directoryDepth: UInt16
    ) {
        self.sessionID = sessionID
        self.windowID = windowID
        self.packetIndex = packetIndex
        self.maxPacketIndex = maxPacketIndex
        self.name = name
        self.isDirectory = isDirectory
        self.fInfo = fInfo
        self.resourceForkLength = resourceForkLength
        self.dataForkLength = dataForkLength
        self.creationDateMac = creationDateMac
        self.modificationDateMac = modificationDateMac
        self.backupDateMac = backupDateMac
        self.fxInfo = fxInfo
        self.hfsAttributes = hfsAttributes
        self.directoryDepth = directoryDepth
    }
}

/// Wire encoders & decoders for the authentic Copy Items `'TRAN'` packets.
public enum ANACopyWireCodec {

    /// Compute the authentic 16-bit rotating block checksum used in `0x0F` packets when
    /// checksum verification is enabled (`ARD Agent` `FUN_00019afc @ 0x00019afc`).
    ///
    /// Processes 4-byte big-endian words (rotating left by 1 bit after each add), then any
    /// trailing 1–3 bytes, and folds the 32-bit accumulator via `(sum + (Int32(sum) >> 16)) & 0xFFFF`.
    /// Note: The checksum field at `+4..+5` MUST be `0` while computing the checksum (`FUN_0002bd30`).
    public static func computeBlockChecksum(_ packet: Data) -> UInt16 {
        let count = packet.count
        let base = packet.startIndex
        var acc: UInt32 = 0
        var offset = 0

        // 4-byte big-endian word loop (`uVar4 = param_2 >> 2`).
        while offset + 4 <= count {
            let word = (UInt32(packet[base + offset]) << 24)
                | (UInt32(packet[base + offset + 1]) << 16)
                | (UInt32(packet[base + offset + 2]) << 8)
                | UInt32(packet[base + offset + 3])
            let sum = acc &+ word
            acc = (sum << 1) | (sum >> 31)
            offset += 4
        }

        // Remaining 0..3 bytes.
        while offset < count {
            let sum = acc &+ UInt32(packet[base + offset])
            acc = (sum << 1) | (sum >> 31)
            offset += 1
        }

        let signedAcc = Int32(bitPattern: acc)
        let folded = acc &+ UInt32(bitPattern: signedAcc >> 16)
        return UInt16(folded & 0xFFFF)
    }

    /// Encode opcode `0x28` File Transfer Session Start (`574` B Classic or `1098` B Extended;
    /// `PROC_1002.bin @ line 2098`, `ARD Agent` `FUN_00027de8`, `FUN_00027f90`).
    public static func encodeSessionStart(_ start: ANACopySessionStart, extended: Bool = false) -> Data {
        let totalSize = extended ? ANACopyConstants.extendedStartPayloadSize : ANACopyConstants.classicStartPayloadSize
        var out = Data(repeating: 0, count: totalSize)

        // +0x00..+0x15: Header & ARQ window config
        ANAWireCodec.writeBE16(&out, at: 0x00, 0x003C) // subcommand = 60 (init)
        ANAWireCodec.writeBE16(&out, at: 0x02, start.sessionID)
        ANAWireCodec.writeBE16(&out, at: 0x04, start.clientIndex)
        ANAWireCodec.writeBE32(&out, at: 0x0C, 0) // initial windowID = 0
        ANAWireCodec.writeBE16(&out, at: 0x10, start.windowMaxPacketIndex)
        ANAWireCodec.writeBE16(&out, at: 0x12, start.windowMaxPacketIndex)
        ANAWireCodec.writeBE16(&out, at: 0x14, max(1, start.targetCount))

        // +0x16..+0x35: 32-byte transfer size accounting (`FUN_0002a344`, `FUN_00039cac`)
        writeBEDouble(&out, at: 0x16, Double(start.stats.logicalBytes))
        writeBEDouble(&out, at: 0x1E, Double(start.stats.physicalBytes))
        ANAWireCodec.writeBE32(&out, at: 0x26, start.stats.itemCount)
        ANAWireCodec.writeBE32(&out, at: 0x2A, start.stats.forkCount)
        ANAWireCodec.writeBE32(&out, at: 0x2E, 0)
        ANAWireCodec.writeBE32(&out, at: 0x32, start.stats.allocationBlockSize)

        // +0x36..+0x45: Destination folder type, flags, and admin NetAddress
        ANAWireCodec.writeBE32(&out, at: 0x36, start.destination.wireFolderType)
        out[0x3A] = start.copyAndOpen ? 1 : 0
        out[0x3B] = start.replaceMode ? 1 : 0
        let adminWire = start.adminAddress.encode()
        out.replaceSubrange(0x3C..<0x46, with: adminWire)

        // +0x46..+0x209: Relative path Pascal component buffer (length at +0x46, max 450 B)
        let relPath = start.destination.encodeRelativePathComponents().prefix(0x1C2)
        ANAWireCodec.writeBE16(&out, at: 0x46, UInt16(relPath.count))
        for (i, byte) in relPath.enumerated() {
            out[0x48 + i] = byte
        }

        // +0x20A..+0x229: 32-byte Pascal Str31 top-level item name (`FUN_00027de8` `param_1 + 0x105`)
        ANAWireCodec.writePascalStr31(start.topLevelItemName, into: &out, at: 0x20A)

        // +0x22A..+0x23D: Source architecture ('sysa') and transfer mode
        ANAWireCodec.writeBE32(&out, at: 0x22A, start.sourceArchitecture)
        ANAWireCodec.writeBE16(&out, at: 0x23C, start.transferMode)

        if extended {
            // +0x23E..+0x247: Admin NetAddress duplicate
            out.replaceSubrange(0x23E..<0x248, with: adminWire)
            // +0x248: Package install flag (`0` = Copy Items, `1` = Install .pkg)
            out[0x248] = start.isPackageInstall ? 1 : 0
            // +0x24A..+0x449: HFSUniStr255 UTF-16BE filename (`UInt16` charCount + UTF-16BE code units)
            let utf16 = Array(start.topLevelItemName.utf16.prefix(255))
            ANAWireCodec.writeBE16(&out, at: 0x24A, UInt16(utf16.count))
            for (idx, unit) in utf16.enumerated() {
                ANAWireCodec.writeBE16(&out, at: 0x24C + idx * 2, unit)
            }
        }
        return out
    }

    /// Decode opcode `0x28` File Transfer Session Start (`>= 574` bytes; supports both Classic
    /// `0x23E` and Extended `0x44A` payloads).
    public static func decodeSessionStart(_ payload: Data) throws -> ANACopySessionStart {
        guard payload.count >= ANACopyConstants.classicStartPayloadSize else {
            throw ANAWireError.truncatedData(
                expected: ANACopyConstants.classicStartPayloadSize,
                available: payload.count
            )
        }
        let b = payload.startIndex
        let sessionID = ANAWireCodec.readBE16(payload, at: 0x02)
        let clientIndex = ANAWireCodec.readBE16(payload, at: 0x04)
        let maxPkt = ANAWireCodec.readBE16(payload, at: 0x10)
        let targetCount = max(1, ANAWireCodec.readBE16(payload, at: 0x14))
        let logicalBytes = try readByteCount(payload, at: 0x16)
        let physicalBytes = try readByteCount(payload, at: 0x1E)
        let itemCount = ANAWireCodec.readBE32(payload, at: 0x26)
        let forkCount = ANAWireCodec.readBE32(payload, at: 0x2A)
        let allocBlock = ANAWireCodec.readBE32(payload, at: 0x32)
        let folderType = ANAWireCodec.readBE32(payload, at: 0x36)
        let copyAndOpen = payload[b + 0x3A] != 0
        let replaceMode = payload[b + 0x3B] != 0
        let adminAddr = (try? ANANetAddress.decode(from: payload, at: 0x3C)) ?? .empty

        let relLen = min(0x1C2, Int(ANAWireCodec.readBE16(payload, at: 0x46)))
        let relData = Data(payload[(b + 0x48)..<(b + 0x48 + relLen)])
        let destination = decodeDestination(folderType: folderType, relativePathData: relData)

        var itemName = ANAWireCodec.readPascalStr31(payload, at: 0x20A)
        let sysArch = ANAWireCodec.readBE32(payload, at: 0x22A)
        let mode = ANAWireCodec.readBE16(payload, at: 0x23C)
        var isPkg = false

        if payload.count >= ANACopyConstants.extendedStartPayloadSize {
            isPkg = payload[b + 0x248] != 0
            let uCount = min(255, Int(ANAWireCodec.readBE16(payload, at: 0x24A)))
            if uCount > 0 {
                var units: [UInt16] = []
                units.reserveCapacity(uCount)
                for idx in 0..<uCount {
                    units.append(ANAWireCodec.readBE16(payload, at: 0x24C + idx * 2))
                }
                itemName = String(decoding: units, as: UTF16.self)
            }
        }

        return ANACopySessionStart(
            sessionID: sessionID,
            clientIndex: clientIndex,
            windowMaxPacketIndex: maxPkt,
            targetCount: targetCount,
            stats: ANACopyTransferStats(
                logicalBytes: logicalBytes,
                physicalBytes: physicalBytes,
                itemCount: itemCount,
                forkCount: forkCount,
                allocationBlockSize: allocBlock == 0 ? 4096 : allocBlock
            ),
            destination: destination,
            copyAndOpen: copyAndOpen,
            replaceMode: replaceMode,
            adminAddress: adminAddr,
            topLevelItemName: itemName,
            sourceArchitecture: sysArch,
            transferMode: mode,
            isPackageInstall: isPkg
        )
    }

    /// Encode opcode `0x0F sub=4` File or Folder Metadata packet (`112` B Classic or `646` B Extended;
    /// `ARD Agent` `FUN_000157f0`, `FUN_00015a54`, `FUN_0002c0ac`, `FUN_0001a518`).
    public static func encodeMetadataPacket(
        _ meta: ANACopyMetadataPacket,
        extended: Bool = false,
        includeChecksum: Bool = false
    ) -> Data {
        let totalSize = extended ? ANACopyConstants.extendedMetadataPayloadSize : ANACopyConstants.classicMetadataPayloadSize
        var out = Data(repeating: 0, count: totalSize)

        // +0x00..+0x13: Common 20-byte `'TRAN'` metadata header
        ANAWireCodec.writeBE16(&out, at: 0x00, ANACopyConstants.subcommandMetadata)
        ANAWireCodec.writeBE16(&out, at: 0x02, meta.sessionID)
        ANAWireCodec.writeBE16(&out, at: 0x04, 0) // checksum placeholder
        ANAWireCodec.writeBE16(&out, at: 0x06, 0) // flags
        ANAWireCodec.writeBE32(&out, at: 0x08, 0) // blockSequence
        ANAWireCodec.writeBE32(&out, at: 0x0C, UInt32(bitPattern: meta.windowID))
        ANAWireCodec.writeBE16(&out, at: 0x10, meta.packetIndex)
        ANAWireCodec.writeBE16(&out, at: 0x12, meta.maxPacketIndex)

        // +0x14..+0x33 (`param_2 + 0x504`): 32-byte Pascal Str31 item name
        ANAWireCodec.writePascalStr31(meta.name, into: &out, at: 0x14)

        // +0x34 (`param_2 + 0x524`): `isFile` (`0` = directory, `1` = file; `FUN_00015a54`/`FUN_000157f0`)
        out[0x34] = meta.isDirectory ? 0 : 1

        // +0x36..+0x45 (`param_2 + 0x526`): 16-byte Mac `FInfo`
        let fInfoLen = min(16, meta.fInfo.count)
        for i in 0..<fInfoLen {
            out[0x36 + i] = meta.fInfo[meta.fInfo.startIndex + i]
        }

        // +0x46..+0x49 (`param_2 + 0x536`): Resource Fork logical length (`ioFlRLgLen`)
        // +0x4A..+0x4D (`param_2 + 0x53A`): Data Fork logical length (`ioFlLgLen`)
        // Verified in `FUN_000157f0`, `FUN_0001a518`, and `FUN_0002be58`.
        ANAWireCodec.writeBE32(&out, at: 0x46, meta.isDirectory ? 0 : meta.resourceForkLength)
        ANAWireCodec.writeBE32(&out, at: 0x4A, meta.isDirectory ? 0 : meta.dataForkLength)

        // +0x4E..+0x59 (`param_2 + 0x53E`): HFS creation, modification, and backup timestamps
        ANAWireCodec.writeBE32(&out, at: 0x4E, meta.creationDateMac)
        ANAWireCodec.writeBE32(&out, at: 0x52, meta.modificationDateMac)
        ANAWireCodec.writeBE32(&out, at: 0x56, meta.backupDateMac)

        // +0x5A..+0x69 (`param_2 + 0x54A`): 16-byte Mac `FXInfo`
        let fxLen = min(16, meta.fxInfo.count)
        for i in 0..<fxLen {
            out[0x5A + i] = meta.fxInfo[meta.fxInfo.startIndex + i]
        }

        // +0x6A (`param_2 + 0x55A`): `ioFlAttrib` (bit 0 = locked, bit 4 = directory)
        out[0x6A] = meta.hfsAttributes

        // +0x6C..+0x6D (`param_2 + 0x500`): directory depth (`0` = top-level item)
        ANAWireCodec.writeBE16(&out, at: 0x6C, meta.directoryDepth)

        if extended {
            // +0x82..+0x281: `HFSUniStr255` UTF-16BE filename (`FUN_000157f0` `puVar1 + 0x41`)
            let utf16 = Array(meta.name.utf16.prefix(255))
            ANAWireCodec.writeBE16(&out, at: 0x82, UInt16(utf16.count))
            for (idx, unit) in utf16.enumerated() {
                ANAWireCodec.writeBE16(&out, at: 0x84 + idx * 2, unit)
            }
        }

        if includeChecksum {
            let sum = computeBlockChecksum(out)
            ANAWireCodec.writeBE16(&out, at: 0x04, sum)
        }
        return out
    }

    /// Decode opcode `0x0F sub=4` File or Folder Metadata packet (`>= 110` bytes).
    public static func decodeMetadataPacket(_ payload: Data) throws -> ANACopyMetadataPacket {
        guard payload.count >= 0x6E else {
            throw ANAWireError.truncatedData(expected: 0x6E, available: payload.count)
        }
        let b = payload.startIndex
        let sub = ANAWireCodec.readBE16(payload, at: 0x00)
        guard sub == ANACopyConstants.subcommandMetadata else {
            throw ANAWireError.invalidField("Expected 0x0F sub=4 metadata packet, got sub=\(sub)")
        }
        let sessionID = ANAWireCodec.readBE16(payload, at: 0x02)
        let windowID = Int32(bitPattern: ANAWireCodec.readBE32(payload, at: 0x0C))
        let packetIndex = ANAWireCodec.readBE16(payload, at: 0x10)
        let maxPacketIndex = ANAWireCodec.readBE16(payload, at: 0x12)

        var name = ANAWireCodec.readPascalStr31(payload, at: 0x14)
        let isDirectory = (payload[b + 0x34] == 0)
        let fInfo = Data(payload[(b + 0x36)..<(b + 0x46)])
        let rsrcLen = ANAWireCodec.readBE32(payload, at: 0x46)
        let dataLen = ANAWireCodec.readBE32(payload, at: 0x4A)
        let crDat = ANAWireCodec.readBE32(payload, at: 0x4E)
        let mdDat = ANAWireCodec.readBE32(payload, at: 0x52)
        let bkDat = ANAWireCodec.readBE32(payload, at: 0x56)
        let fxInfo = Data(payload[(b + 0x5A)..<(b + 0x6A)])
        let attrib = payload[b + 0x6A]
        let depth = ANAWireCodec.readBE16(payload, at: 0x6C)

        if payload.count >= ANACopyConstants.extendedMetadataPayloadSize {
            let uCount = min(255, Int(ANAWireCodec.readBE16(payload, at: 0x82)))
            if uCount > 0 {
                var units: [UInt16] = []
                units.reserveCapacity(uCount)
                for idx in 0..<uCount {
                    units.append(ANAWireCodec.readBE16(payload, at: 0x84 + idx * 2))
                }
                name = String(decoding: units, as: UTF16.self)
            }
        }

        return ANACopyMetadataPacket(
            sessionID: sessionID,
            windowID: windowID,
            packetIndex: packetIndex,
            maxPacketIndex: maxPacketIndex,
            name: name,
            isDirectory: isDirectory,
            fInfo: fInfo,
            resourceForkLength: rsrcLen,
            dataForkLength: dataLen,
            creationDateMac: crDat,
            modificationDateMac: mdDat,
            backupDateMac: bkDat,
            fxInfo: fxInfo,
            hfsAttributes: attrib,
            directoryDepth: depth
        )
    }

    /// Encode opcode `0x0F sub=5` uncompressed fork data block (`22`-byte header + fork bytes;
    /// `ARD Agent` `FUN_000350ac`, `FUN_0002be58`).
    public static func encodeForkDataBlock(
        sessionID: UInt16,
        windowID: Int32,
        packetIndex: UInt16,
        maxPacketIndex: UInt16,
        blockSequence: Int32,
        forkType: UInt16,
        isLastBlockOfFork: Bool,
        payload: Data,
        includeChecksum: Bool = false
    ) -> Data {
        let block = ANAFileTransferBlock(
            subcommand: ANACopyConstants.subcommandDataBlock,
            sessionID: sessionID,
            checksum: 0,
            flags: isLastBlockOfFork ? 0x00FF : 0x0087,
            blockSequence: blockSequence,
            windowID: windowID,
            packetIndex: packetIndex,
            maxPacketIndex: maxPacketIndex,
            forkType: forkType,
            payload: payload
        )
        var encoded = ANAWireCodec.encodeFileTransferBlock(block)
        if includeChecksum {
            let sum = computeBlockChecksum(encoded)
            ANAWireCodec.writeBE16(&encoded, at: 0x04, sum)
        }
        return encoded
    }

    /// Encode opcode `0x0F sub=2` End-of-Transfer commit packet (`478` B = `0x1DE`;
    /// `ARD Agent` `FUN_0001e244 @ 0x0001e244`, `FUN_00018c64`).
    public static func encodeFinishTransfer(
        sessionID: UInt16,
        windowID: Int32,
        packetIndex: UInt16 = 0,
        maxPacketIndex: UInt16 = 0,
        flagByte: UInt8 = 0
    ) -> Data {
        var out = Data(repeating: 0, count: ANACopyConstants.finishTransferPayloadSize)
        ANAWireCodec.writeBE16(&out, at: 0x00, ANACopyConstants.subcommandFinish)
        ANAWireCodec.writeBE16(&out, at: 0x02, sessionID)
        ANAWireCodec.writeBE32(&out, at: 0x0C, UInt32(bitPattern: windowID))
        ANAWireCodec.writeBE16(&out, at: 0x10, packetIndex)
        ANAWireCodec.writeBE16(&out, at: 0x12, maxPacketIndex)
        out[0x18] = flagByte
        return out
    }

    /// Encode opcode `0x0F sub=3` Abort/Cancel Transfer packet (`20` B = `0x14`;
    /// `ARD Agent` `FUN_00014658 @ 0x00014658`).
    public static func encodeAbortTransfer(sessionID: UInt16, windowID: Int32) -> Data {
        var out = Data(repeating: 0, count: ANACopyConstants.abortTransferPayloadSize)
        ANAWireCodec.writeBE16(&out, at: 0x00, ANACopyConstants.subcommandAbort)
        ANAWireCodec.writeBE16(&out, at: 0x02, sessionID)
        ANAWireCodec.writeBE32(&out, at: 0x0C, UInt32(bitPattern: windowID))
        ANAWireCodec.writeBE16(&out, at: 0x10, 0)
        ANAWireCodec.writeBE16(&out, at: 0x12, 0)
        return out
    }

    // MARK: - Internal Helpers

    private static func writeBEDouble(_ data: inout Data, at offset: Int, _ value: Double) {
        let bits = value.bitPattern
        ANAWireCodec.writeBE32(&data, at: offset, UInt32((bits >> 32) & 0xFFFF_FFFF))
        ANAWireCodec.writeBE32(&data, at: offset + 4, UInt32(bits & 0xFFFF_FFFF))
    }

    /// Reads a size that the protocol sends as a floating-point number. A negative one counts as 0.
    private static func readByteCount(_ data: Data, at offset: Int) throws -> UInt64 {
        let value = readBEDouble(data, at: offset)
        if value < 0 { return 0 }
        guard let count = UInt64(exactly: value.rounded(.towardZero)) else {
            throw ANAWireError.invalidField("Impossible file size \(value)")
        }
        return count
    }

    private static func readBEDouble(_ data: Data, at offset: Int) -> Double {
        let hi = UInt64(ANAWireCodec.readBE32(data, at: offset))
        let lo = UInt64(ANAWireCodec.readBE32(data, at: offset + 4))
        return Double(bitPattern: (hi << 32) | lo)
    }

    private static func decodeDestination(folderType: UInt32, relativePathData: Data) -> ANACopyDestination {
        switch folderType {
        case 0x616D_6E75: return .appleMenuItems
        case 0x6374_726C: return .controlPanels
        case 0x6465_736B: return .desktop
        case 0x646F_6373: return .documents
        case 0x6578_746E: return .extensions
        case 0x666F_6E74: return .fonts
        case 0x7072_6566: return .preferences
        case 0x7368_6466: return .shutdownItems
        case 0x7374_7274: return .startupItems
        case 0x6D61_6373: return .systemFolder
        case 0x0000_0002: return .topOfDisk
        default:
            // Unpack `[volLen, volBytes..., comp1Len, comp1Bytes..., ...]`.
            var comps: [String] = []
            var pos = relativePathData.startIndex
            var volName = ""
            if pos < relativePathData.endIndex {
                let vLen = Int(relativePathData[pos])
                pos += 1
                if vLen > 0, pos + vLen <= relativePathData.endIndex {
                    volName = MacRomanCodec.decode(Data(relativePathData[pos..<(pos + vLen)])) ?? ""
                    pos += vLen
                }
            }
            while pos < relativePathData.endIndex {
                let cLen = Int(relativePathData[pos])
                pos += 1
                guard cLen > 0, pos + cLen <= relativePathData.endIndex else { break }
                if let name = MacRomanCodec.decode(Data(relativePathData[pos..<(pos + cLen)])) {
                    comps.append(name)
                }
                pos += cLen
            }
            if volName.isEmpty {
                return comps.isEmpty ? .sameRelative() : .sameRelative(subfolders: comps)
            }
            let fullPath = ([volName] + comps).joined(separator: ":")
            return .customPath(fullPath)
        }
    }
}

// MARK: - ANASession Copy Items Push Implementation (`0x28` / `0x0F` / `0x2A` / `0x02` / `0x2B`)

extension ANASession {

    /// Push a single dual-fork Classic Mac file or folder to the remote workstation via the
    /// authentic ANA 4.0 / ARD 1.x Copy Items protocol (`0x28` → `0x02` → `0x0F` / `0x2A` → `0x02`),
    /// working even when AppleShare File Sharing is completely disabled.
    ///
    /// Protocol sequence (verified against `ARD Agent` & Classic `PROC_1002.bin`):
    /// 1. Send `0x28` Session Start (`574` B Classic format, valid on both DDP 582 B and UDP 1450 B)
    ///    and await `0x02 sub=0x3E` Init Status (re-probing via `0x2A` while `0x11` Wait).
    /// 2. If the receiver reports `-5` (`itemAlreadyExists`), apply `conflictPolicy` (or invoke
    ///    `conflictHandler`): `.replace` proceeds to Window 1 (receiver moves existing to Trash in
    ///    `FUN_00038e30`); `.cancel` sends `0x0F sub=3` abort and throws.
    /// 3. Walk the item tree in preorder: for each directory/file send `0x0F sub=4` metadata in its
    ///    own single-packet window (`packetIndex = 0, maxPacketIndex = 0`), then for files stream
    ///    Data Fork (`forkType = 1`) followed by Resource Fork (`forkType = 2`) in `0x0F sub=5`
    ///    windows (up to `24` packets per window), probing via `0x2A` and selectively retransmitting
    ///    only packets whose bit is set in `0x02 sub=0x3D` `missingBitmask`.
    /// 4. Send `0x0F sub=2` End-of-Transfer and await its `0x0000` RPC reply (`echoedOpcode = 0x0F`),
    ///    committing the item into `destination` and launching it if `copyAndOpen == true`.
    public func copyItem(
        _ item: ANACopyItem,
        to destination: ANACopyDestination = .desktop,
        conflictPolicy: ANACopyConflictPolicy = .cancel,
        copyAndOpen: Bool = false,
        windowSize: Int = ANACopyConstants.defaultWindowSize,
        includeChecksum: Bool = false,
        onProgress: (@Sendable (ANACopyProgressUpdate) -> Void)? = nil,
        conflictHandler: (@Sendable (String) async -> ANACopyConflictResolution)? = nil
    ) async throws -> ANACopyResult {
        // One transfer at a time, in the order asked for. The acknowledgements of a session arrive in
        // one queue with one waiter, so two transfers would take each other's.
        if isCopyingItem {
            await withCheckedContinuation { copyItemTurns.append($0) }
        }
        isCopyingItem = true
        defer {
            // Hands the turn on directly, with `isCopyingItem` still set, so nobody gets in between.
            if copyItemTurns.isEmpty {
                isCopyingItem = false
            } else {
                copyItemTurns.removeFirst().resume()
            }
        }
        try Task.checkCancellation()
        guard !isClosed else { throw ANAClientError.sessionClosed }
        let clampedWindow = max(1, min(ANACopyConstants.maxWindowSize, windowSize))
        let chunkSize = (transport.transportKind == .udpIPv4)
            ? ANACopyConstants.udpChunkSize
            : ANACopyConstants.ddpChunkSize
        let stats = item.transferStats()
        let sessionID = allocateFileTransferSessionID()

        fileTransferAckQueue.removeAll()
        defer {
            self.fileTransferAckWaiter?.resume(returning: nil)
            self.fileTransferAckWaiter = nil
            self.fileTransferAckQueue.removeAll()
        }

        onProgress?(ANACopyProgressUpdate(
            phase: .connecting,
            currentItemName: item.name,
            bytesTransferred: 0,
            totalBytes: stats.logicalBytes,
            itemsCompleted: 0,
            totalItems: Int(stats.itemCount),
            retransmittedPackets: 0
        ))

        // Step 1: Send `0x28` Session Start (574 B Classic format, valid on DDP & UDP).
        let startModel = ANACopySessionStart(
            sessionID: sessionID,
            clientIndex: 0,
            windowMaxPacketIndex: UInt16(clampedWindow - 1),
            targetCount: 1,
            stats: stats,
            destination: destination,
            copyAndOpen: copyAndOpen,
            replaceMode: false,
            adminAddress: transport.localNetAddress,
            topLevelItemName: MacFileName.name(for: item.name)
        )
        let startPayload = ANACopyWireCodec.encodeSessionStart(startModel, extended: false)
        try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStart, payload: startPayload))

        // Step 2: Await `0x02 sub=0x3E` Init Status (re-probing via `0x2A` carrying the 574 B init
        // block per `FUN_00036388` & `FUN_0003e910` until receiver exits `0x11` Wait).
        let initAck = try await awaitInitAck(
            sessionID: sessionID,
            startPayload: startPayload
        )

        var replacedExisting = false
        if initAck.status == .error {
            let copyErr = ANACopyErrorCode(rawValue: initAck.errorCode)
            if copyErr == .itemAlreadyExists {
                let resolution: ANACopyConflictResolution
                switch conflictPolicy {
                case .replace:
                    resolution = .replace
                case .cancel:
                    resolution = .cancel
                case .ask:
                    if let handler = conflictHandler {
                        resolution = await handler(item.name)
                    } else {
                        resolution = .cancel
                    }
                }
                if resolution == .cancel {
                    // Send `0x0F sub=3` abort so the workstation releases its temp directory (`FUN_00014658`).
                    let abortPayload = ANACopyWireCodec.encodeAbortTransfer(sessionID: sessionID, windowID: 1)
                    _ = try? await sendRPC(handlerID: ANAOpcodes.fileTransferData, payload: abortPayload)
                    onProgress?(ANACopyProgressUpdate(
                        phase: .canceled,
                        currentItemName: item.name,
                        bytesTransferred: 0,
                        totalBytes: stats.logicalBytes,
                        itemsCompleted: 0,
                        totalItems: Int(stats.itemCount),
                        retransmittedPackets: 0
                    ))
                    throw ANAClientError.remoteError(
                        ANAStatusCode(rawValue: initAck.errorCode),
                        ANACopyErrorCode.itemAlreadyExists.description
                    )
                }
                replacedExisting = true
            } else {
                let abortPayload = ANACopyWireCodec.encodeAbortTransfer(sessionID: sessionID, windowID: 1)
                _ = try? await sendRPC(handlerID: ANAOpcodes.fileTransferData, payload: abortPayload)
                let detail = copyErr?.description ?? "File transfer init rejected (code \(initAck.errorCode))"
                throw ANAClientError.remoteError(ANAStatusCode(rawValue: initAck.errorCode), detail)
            }
        }

        // Step 3: Stream items (metadata `0x0F sub=4`, then Data Fork `forkType=1`, then Resource Fork `forkType=2`).
        var windowID: Int32 = 1
        var totalBytesSent: UInt64 = 0
        var totalDataForkBytes: UInt64 = 0
        var totalResourceForkBytes: UInt64 = 0
        var itemsCompleted = 0
        var windowsSent = 0
        var retransmittedPackets = 0

        // Flatten item tree in preorder paired with each item's `directoryDepth` (`0` = top-level).
        var flattened: [(item: ANACopyItem, macName: String, depth: UInt16)] = []
        Self.flattenCopyTree([item], depth: 0, into: &flattened)

        do {
            for entry in flattened {
                let current = entry.item

                // 3a. Send `0x0F sub=4` metadata as its own single-packet window (`packetIndex = 0, maxPacketIndex = 0`,
                // matching `ARD Agent` `FUN_000157f0` / `FUN_00015a54`).
                let metaModel = ANACopyMetadataPacket(
                    sessionID: sessionID,
                    windowID: windowID,
                    packetIndex: 0,
                    maxPacketIndex: 0,
                    item: current,
                    macName: entry.macName,
                    directoryDepth: entry.depth
                )
                let metaPayload = ANACopyWireCodec.encodeMetadataPacket(
                    metaModel,
                    extended: false,
                    includeChecksum: includeChecksum
                )
                let metaRetransmits = try await sendWindowWithARQ(
                    sessionID: sessionID,
                    windowID: windowID,
                    packets: [metaPayload]
                )
                retransmittedPackets += metaRetransmits
                windowsSent += 1
                windowID += 1

                if !current.isDirectory {
                    // 3b. Stream Data Fork (`forkType = 1`) first, matching `FUN_000150e0` & `FUN_0001a518`.
                    if current.dataForkSize > 0 {
                        let forkStats = try await sendForkWithARQ(
                            forkData: try await current.loadedDataFork(),
                            forkType: ANACopyConstants.dataForkType,
                            itemName: current.name,
                            sessionID: sessionID,
                            windowID: &windowID,
                            chunkSize: chunkSize,
                            windowSize: clampedWindow,
                            includeChecksum: includeChecksum,
                            onWindowCompleted: { bytesInWindow, retx in
                                totalBytesSent &+= bytesInWindow
                                totalDataForkBytes &+= bytesInWindow
                                retransmittedPackets += retx
                                windowsSent += 1
                                onProgress?(ANACopyProgressUpdate(
                                    phase: .transferring,
                                    currentItemName: current.name,
                                    bytesTransferred: totalBytesSent,
                                    totalBytes: stats.logicalBytes,
                                    itemsCompleted: itemsCompleted,
                                    totalItems: Int(stats.itemCount),
                                    retransmittedPackets: retransmittedPackets
                                ))
                            }
                        )
                        _ = forkStats
                    }

                    // 3c. Stream Resource Fork (`forkType = 2`) second, matching `FUN_000150e0` & `FUN_0001a518`.
                    if !current.resourceFork.isEmpty {
                        let forkStats = try await sendForkWithARQ(
                            forkData: current.resourceFork,
                            forkType: ANACopyConstants.resourceForkType,
                            itemName: current.name,
                            sessionID: sessionID,
                            windowID: &windowID,
                            chunkSize: chunkSize,
                            windowSize: clampedWindow,
                            includeChecksum: includeChecksum,
                            onWindowCompleted: { bytesInWindow, retx in
                                totalBytesSent &+= bytesInWindow
                                totalResourceForkBytes &+= bytesInWindow
                                retransmittedPackets += retx
                                windowsSent += 1
                                onProgress?(ANACopyProgressUpdate(
                                    phase: .transferring,
                                    currentItemName: current.name,
                                    bytesTransferred: totalBytesSent,
                                    totalBytes: stats.logicalBytes,
                                    itemsCompleted: itemsCompleted,
                                    totalItems: Int(stats.itemCount),
                                    retransmittedPackets: retransmittedPackets
                                ))
                            }
                        )
                        _ = forkStats
                    }
                }

                itemsCompleted += 1
                onProgress?(ANACopyProgressUpdate(
                    phase: .transferring,
                    currentItemName: current.name,
                    bytesTransferred: totalBytesSent,
                    totalBytes: stats.logicalBytes,
                    itemsCompleted: itemsCompleted,
                    totalItems: Int(stats.itemCount),
                    retransmittedPackets: retransmittedPackets
                ))
            }

            // Step 4: Send `0x0F sub=2` End-of-Transfer commit and await `0x0000` RPC reply (`echoedOpcode = 0x0F`;
            // note `Handler_0x0f` returns a 1-byte RPC ACK body `*param_6 = 1`, NOT a 2-byte status code).
            onProgress?(ANACopyProgressUpdate(
                phase: .finishing,
                currentItemName: item.name,
                bytesTransferred: totalBytesSent,
                totalBytes: stats.logicalBytes,
                itemsCompleted: itemsCompleted,
                totalItems: Int(stats.itemCount),
                retransmittedPackets: retransmittedPackets
            ))

            let finishPayload = ANACopyWireCodec.encodeFinishTransfer(
                sessionID: sessionID,
                windowID: windowID,
                packetIndex: 0,
                maxPacketIndex: 0,
                flagByte: 0
            )
            // The reply body is always the byte 1 (`Handler_0x0f`, `*param_6 = 1`), whatever happened. A problem
            // while moving the items into place, such as a full disk, comes as a `0x02` error instead.
            _ = try await sendRPC(handlerID: ANAOpcodes.fileTransferData, payload: finishPayload)
            windowsSent += 1
            if let failure = fileTransferAckQueue.first(where: { $0.sessionID == sessionID && $0.status == .error }) {
                let detail = ANACopyErrorCode(rawValue: failure.errorCode)?.description
                    ?? "Workstation transfer error \(failure.errorCode)"
                throw ANAClientError.remoteError(ANAStatusCode(rawValue: failure.errorCode), detail)
            }

            onProgress?(ANACopyProgressUpdate(
                phase: .completed,
                currentItemName: item.name,
                bytesTransferred: totalBytesSent,
                totalBytes: stats.logicalBytes,
                itemsCompleted: itemsCompleted,
                totalItems: Int(stats.itemCount),
                retransmittedPackets: retransmittedPackets
            ))

            return ANACopyResult(
                itemsCopied: itemsCompleted,
                totalDataForkBytes: totalDataForkBytes,
                totalResourceForkBytes: totalResourceForkBytes,
                totalBytesTransferred: totalBytesSent,
                windowsSent: windowsSent,
                retransmittedPackets: retransmittedPackets,
                destination: destination.displayName,
                openedAfterCopy: copyAndOpen,
                replacedExisting: replacedExisting
            )
        } catch {
            // Best-effort abort `0x0F sub=3` if transfer failed mid-stream so remote agent cleans up.
            if !isClosed {
                let abortPayload = ANACopyWireCodec.encodeAbortTransfer(sessionID: sessionID, windowID: windowID)
                try? await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferData, payload: abortPayload))
            }
            throw error
        }
    }

    /// Push multiple items sequentially to the workstation using `copyItem`.
    public func copyItems(
        _ items: [ANACopyItem],
        to destination: ANACopyDestination = .desktop,
        conflictPolicy: ANACopyConflictPolicy = .cancel,
        copyAndOpen: Bool = false,
        windowSize: Int = ANACopyConstants.defaultWindowSize,
        includeChecksum: Bool = false,
        onProgress: (@Sendable (ANACopyProgressUpdate) -> Void)? = nil,
        conflictHandler: (@Sendable (String) async -> ANACopyConflictResolution)? = nil
    ) async throws -> ANACopyResult {
        guard !items.isEmpty else {
            throw ANAClientError.transportError("No items specified for Copy Items.")
        }
        var totalItems = 0
        var totalData: UInt64 = 0
        var totalRsrc: UInt64 = 0
        var totalBytes: UInt64 = 0
        var totalWindows = 0
        var totalRetx = 0
        var anyReplaced = false

        for item in items {
            let res = try await copyItem(
                item,
                to: destination,
                conflictPolicy: conflictPolicy,
                copyAndOpen: copyAndOpen,
                windowSize: windowSize,
                includeChecksum: includeChecksum,
                onProgress: onProgress,
                conflictHandler: conflictHandler
            )
            totalItems += res.itemsCopied
            totalData &+= res.totalDataForkBytes
            totalRsrc &+= res.totalResourceForkBytes
            totalBytes &+= res.totalBytesTransferred
            totalWindows += res.windowsSent
            totalRetx += res.retransmittedPackets
            anyReplaced = anyReplaced || res.replacedExisting
        }

        return ANACopyResult(
            itemsCopied: totalItems,
            totalDataForkBytes: totalData,
            totalResourceForkBytes: totalRsrc,
            totalBytesTransferred: totalBytes,
            windowsSent: totalWindows,
            retransmittedPackets: totalRetx,
            destination: destination.displayName,
            openedAfterCopy: copyAndOpen,
            replacedExisting: anyReplaced
        )
    }

    // MARK: - Internal ARQ State Machine Helpers

    private func allocateFileTransferSessionID() -> UInt16 {
        let id = nextFileTransferSessionID
        nextFileTransferSessionID = (id == 0xFFFF) ? 1 : (id &+ 1)
        return id == 0 ? 1 : id
    }

    /// Lists the items of one folder and everything inside them, with the name each one gets on the Mac.
    private static func flattenCopyTree(
        _ items: [ANACopyItem],
        depth: UInt16,
        into out: inout [(item: ANACopyItem, macName: String, depth: UInt16)]
    ) {
        for (item, macName) in zip(items, MacFileName.names(for: items.map(\.name))) {
            out.append((item, macName, depth))
            if item.isDirectory {
                flattenCopyTree(item.children, depth: depth &+ 1, into: &out)
            }
        }
    }

    /// The pauses after "wait" (`0x11`) answers of a Mac that is busy with its disk.
    ///
    /// Such a Mac is there and works on the copy, so its answers don't count as failed tries. A floppy, a disk
    /// that has to spin up or a network volume can take many seconds.
    private struct ReceiverPatience {
        let limit: Duration
        private var firstWait: ContinuousClock.Instant?
        private var nextPause = Duration.milliseconds(50)

        init(limit: Duration) { self.limit = limit }

        /// Sleeps before the next probe, longer each time up to half a second. Returns `false` once the limit
        /// has passed since the first "wait".
        mutating func pause() async throws -> Bool {
            let start = firstWait ?? .now
            firstWait = start
            guard ContinuousClock.now - start < limit else { return false }
            try await Task.sleep(for: nextPause)
            nextPause = min(nextPause * 2, .milliseconds(500))
            return true
        }
    }

    /// Wait for the receiver's `0x02 sub=0x3E` Init Status reply, re-probing with `0x2A` (carrying
    /// the `0x28` init payload per `ARD Agent` `FUN_00036388` & `FUN_0003e910`) if the receiver
    /// replies `0x11` (Wait) while checking disk space / creating its temp directory, or on packet loss.
    private func awaitInitAck(
        sessionID: UInt16,
        startPayload: Data
    ) async throws -> ANAFileTransferAck {
        let maxProbes = 20
        var attempt = 0
        var patience = ReceiverPatience(limit: copyWaitLimit)
        while attempt < maxProbes {
            let waitDuration: Duration = (attempt < 4) ? .milliseconds(250) : .milliseconds(500)
            if let ack = await nextMatchingAck(
                sessionID: sessionID,
                expectedSubcommand: 0x003E,
                expectedWindowID: 0,
                timeout: waitDuration
            ) {
                switch ack.status {
                case .ack, .error:
                    return ack
                case .wait, .throttle:
                    // Receiver is still running `FUN_00039cac` (disk space / temp dir prep).
                    guard try await patience.pause() else {
                        throw ANAClientError.timeout("the Mac to get ready for the copy (session \(sessionID))")
                    }
                case .nack, .resync:
                    try await Task.sleep(for: .milliseconds(100))
                    attempt += 1
                }
            } else {
                attempt += 1
            }
            // Send `0x2A` Init Probe carrying the same 574 B init block (`Handler_0x2a` `windowID == 0`).
            try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: startPayload))
        }
        throw ANAClientError.timeout("0x02 file transfer init status (session \(sessionID))")
    }

    /// Stream an entire fork (Data Fork `1` or Resource Fork `2`) in windows of up to `windowSize`
    /// `0x0F sub=5` packets with per-window `0x2A` probing and `0x02` selective NACK retransmission.
    private func sendForkWithARQ(
        forkData: Data,
        forkType: UInt16,
        itemName: String,
        sessionID: UInt16,
        windowID: inout Int32,
        chunkSize: Int,
        windowSize: Int,
        includeChecksum: Bool,
        onWindowCompleted: (UInt64, Int) -> Void
    ) async throws -> Int {
        let totalLen = forkData.count
        let totalBlocks = (totalLen + chunkSize - 1) / chunkSize
        var blockSeq: Int32 = 0
        var offset = 0
        var totalRetx = 0

        while offset < totalLen {
            let remainingBlocks = totalBlocks - Int(blockSeq)
            let countInWindow = min(windowSize, remainingBlocks)
            let maxIdx = UInt16(countInWindow - 1)

            var windowPackets: [Data] = []
            windowPackets.reserveCapacity(countInWindow)
            var bytesInWindow: UInt64 = 0

            for pktIdx in 0..<countInWindow {
                let end = min(totalLen, offset + chunkSize)
                let slice = Data(forkData[(forkData.startIndex + offset)..<(forkData.startIndex + end)])
                let isLastBlock = (end == totalLen)
                let pkt = ANACopyWireCodec.encodeForkDataBlock(
                    sessionID: sessionID,
                    windowID: windowID,
                    packetIndex: UInt16(pktIdx),
                    maxPacketIndex: maxIdx,
                    blockSequence: blockSeq,
                    forkType: forkType,
                    isLastBlockOfFork: isLastBlock,
                    payload: slice,
                    includeChecksum: includeChecksum
                )
                windowPackets.append(pkt)
                bytesInWindow &+= UInt64(slice.count)
                offset = end
                blockSeq += 1
            }

            let retx = try await sendWindowWithARQ(
                sessionID: sessionID,
                windowID: windowID,
                packets: windowPackets
            )
            totalRetx += retx
            windowID += 1
            onWindowCompleted(bytesInWindow, retx)
        }
        return totalRetx
    }

    /// Transmit one window of `0x0F` packets (`0...packets.count-1`), probe with `0x2A`, and
    /// selectively retransmit only packets marked in `0x02 sub=0x3D` `missingBitmask` until ACKed.
    private func sendWindowWithARQ(
        sessionID: UInt16,
        windowID: Int32,
        packets: [Data]
    ) async throws -> Int {
        guard !packets.isEmpty, packets.count <= ANACopyConstants.maxWindowSize else {
            throw ANAClientError.wireError(.invalidField("Invalid ARQ window size \(packets.count)"))
        }
        // A cancelled copy ends between two windows. The caller then tells the workstation to discard it.
        try Task.checkCancellation()
        let maxIdx = UInt16(packets.count - 1)
        let probePayload = ANAWireCodec.encodeFileTransferProbe(
            sessionID: sessionID,
            windowID: windowID,
            maxPacketIndex: maxIdx
        )

        // Transmit every packet in the window once.
        for pkt in packets {
            try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferData, payload: pkt))
        }
        // Send `0x2A` Window Probe (`FUN_00015cf0` / `FUN_00036660`) to guarantee a prompt `0x02` reply.
        try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: probePayload))

        var retransmitted = 0
        let maxRounds = 24
        var round = 0
        var patience = ReceiverPatience(limit: copyWaitLimit)
        while round < maxRounds {
            let waitDur: Duration = (round < 4) ? .milliseconds(250) : .milliseconds(450)
            if let ack = await nextMatchingAck(
                sessionID: sessionID,
                expectedSubcommand: 0x003D,
                expectedWindowID: windowID,
                timeout: waitDur
            ) {
                switch ack.status {
                case .ack:
                    return retransmitted
                case .wait, .throttle:
                    // Receiver is flushing 64 KB buffer to disk (`PBWriteAsync`).
                    guard try await patience.pause() else {
                        throw ANAClientError.timeout("the Mac to write window \(windowID) to its disk")
                    }
                    try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: probePayload))
                case .resync:
                    round += 1
                    try await Task.sleep(for: .milliseconds(50))
                    try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: probePayload))
                case .nack:
                    round += 1
                    // Selectively retransmit ONLY packet indices whose bit is set in `missingBitmask`
                    // (`1 << idx`; verified in `ARD Agent` `FUN_000363f8` & `FUN_00017d9c`).
                    let mask = ack.missingBitmask
                    var sentAny = false
                    for idx in 0..<packets.count {
                        if (mask & (UInt32(1) << UInt32(idx))) != 0 {
                            try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferData, payload: packets[idx]))
                            retransmitted += 1
                            sentAny = true
                        }
                    }
                    if !sentAny {
                        // Fallback if peer sent NACK with zero mask: retransmit entire window.
                        for pkt in packets {
                            try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferData, payload: pkt))
                            retransmitted += 1
                        }
                    }
                    try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: probePayload))
                case .error:
                    let copyErr = ANACopyErrorCode(rawValue: ack.errorCode)
                    let detail = copyErr?.description ?? "Workstation transfer error \(ack.errorCode)"
                    throw ANAClientError.remoteError(ANAStatusCode(rawValue: ack.errorCode), detail)
                }
            } else {
                // No `0x02` arrived within window timeout — re-probe via `0x2A` (`FUN_00036660`).
                round += 1
                try await transport.send(ANADatagram(handlerID: ANAOpcodes.fileTransferStatus, payload: probePayload))
            }
        }
        throw ANAClientError.timeout("0x02 file transfer ACK for window \(windowID)")
    }

    /// Receive the next `0x02` ACK/NACK matching `sessionID`, `expectedSubcommand`, and `expectedWindowID`
    /// (also accepting ACKs with `windowID > expectedWindowID` when receiver already advanced).
    private func nextMatchingAck(
        sessionID: UInt16,
        expectedSubcommand: UInt16,
        expectedWindowID: Int32,
        timeout: Duration
    ) async -> ANAFileTransferAck? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { return nil }
            guard let ack = await dequeueAck(timeout: remaining) else { return nil }
            guard ack.sessionID == sessionID else { continue }
            if ack.subcommand != expectedSubcommand && ack.status != .error {
                continue
            }
            if expectedWindowID == 0 {
                if ack.windowID == 0 { return ack }
            } else {
                if ack.windowID == expectedWindowID { return ack }
                if ack.status == .ack && ack.windowID > expectedWindowID { return ack }
            }
        }
        return nil
    }

    private func dequeueAck(timeout: Duration) async -> ANAFileTransferAck? {
        if !fileTransferAckQueue.isEmpty {
            return fileTransferAckQueue.removeFirst()
        }
        guard !isClosed else { return nil }

        let timerTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.cancelAckWaiterIfPending()
        }
        defer { timerTask.cancel() }

        return await withCheckedContinuation { cont in
            if !self.fileTransferAckQueue.isEmpty {
                cont.resume(returning: self.fileTransferAckQueue.removeFirst())
            } else if self.isClosed {
                cont.resume(returning: nil)
            } else {
                self.fileTransferAckWaiter = cont
            }
        }
    }

    private func cancelAckWaiterIfPending() {
        if let waiter = fileTransferAckWaiter {
            fileTransferAckWaiter = nil
            waiter.resume(returning: nil)
        }
    }

    private static let maxQueuedAcks = 256

    /// Dispatch an incoming opcode `0x02` File Transfer ACK/NACK datagram from `ANASession.dispatchIncoming`.
    internal func handleIncomingFileTransferAck(_ payload: Data) {
        guard let ack = try? ANAWireCodec.decodeFileTransferAck(payload) else { return }
        if let waiter = fileTransferAckWaiter {
            fileTransferAckWaiter = nil
            waiter.resume(returning: ack)
        } else if isCopyingItem {
            // Only the newest matter, and the workstation decides how many it sends.
            if fileTransferAckQueue.count >= Self.maxQueuedAcks { fileTransferAckQueue.removeFirst() }
            fileTransferAckQueue.append(ack)
        }
    }

    /// Dispatch an incoming opcode `0x2B` File Copy Progress / Conflict datagram from `ANASession.dispatchIncoming`.
    internal func handleIncomingFileCopyProgress(_ payload: Data) {
        guard let progress = try? ANAWireCodec.decodeFileCopyProgress(payload) else { return }
        fileCopyProgressContinuation?.yield(progress)
    }
}
