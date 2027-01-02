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
import ClassicMacFormats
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

/// Where on the Mac copied items go, as in Network Assistant's menu "Place items in:".
///
/// From `Network_Assistant.pef` `MENU 2900` and the table at file offset `0x91B32`, and `ARD Agent`
/// `FUN_00017174 @ 0x00017174`.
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

/// What to do when the Mac already has an item with the same name.
///
/// The Mac reports that with `0x02 sub=0x3E`, `status = 0x20`, `errorCode = -5` (`ARD Agent` `FUN_00017174`
/// and `FUN_000360d0`).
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

/// The errors that a Mac reports while items are copied to it.
///
/// They are signed 16-bit numbers in `0x02` (at `+22..+23`) and `0x2B` (at `+2..+3`). From `ARD Agent`
/// `FUN_00017a10`, `FUN_000360d0`, `FUN_00039cac`, `FUN_00017174` and `Network_Assistant.pef` `STR# 1190`.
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
            let entries = try Self.names(inFolder: url.path).sorted()
            var kids: [ANACopyItem] = []
            for entry in entries {
                if entry == ".DS_Store" { continue }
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
                // An AppleDouble file belongs to the file beside it. Other files and folders can have such a name too.
                // One that can't be read is taken for an AppleDouble file, so that it doesn't stop the others.
                if entry.hasPrefix("._"), targetType == .typeRegular,
                   (try? startsWithAppleDoubleMagic(target)) ?? true { continue }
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

    /// The names of everything in a folder. On a Mac, `contentsOfDirectory` leaves out names that start with `._`.
    private static func names(inFolder path: String) throws -> [String] {
        #if os(macOS)
        guard let folder = unsafe opendir(path) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { unsafe closedir(folder) }
        var names: [String] = []
        while true {
            // `readdir` gives nothing at the end and after an error. Only an error sets `errno`.
            errno = 0
            guard let entry = unsafe readdir(folder) else {
                guard errno == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return names
            }
            // Read in place: an entry is shorter than its type says, so a copy could read past the end.
            let name = unsafe withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                unsafe String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name != ".", name != ".." { names.append(name) }
        }
        #else
        return try FileManager.default.contentsOfDirectory(atPath: path)
        #endif
    }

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
