// DiskImageVolume.swift
// AFPServer
//
// Virtual read-only AFP volume backend serving Classic Mac HFS disk images
// (.dsk, .img, .iso, .toast, .hda, .smi, Disk Copy 4.2, and Disk Copy 6.x NDIF)
// directly via `ClassicMacArchives.HFSVolume`.
//
// Authoritative Specifications:
// - *Inside AppleTalk, Second Edition* (1990), Chapter 13 (*AppleTalk Filing Protocol*):
//   - Volumes, Volume Signature (`0x0002` Fixed Directory ID), Backup Date (`0x80000000`),
//     pp. 13-9–13-11
//   - Directory IDs (root = `2`, parent of root = `1`), pp. 13-15–13-16
//   - File/Directory Parameters, 32-byte FinderInfo, Attributes, ProDOS Info, and signed 32-bit
//     AFP timestamps (epoch 2000-01-01 00:00:00 UTC), pp. 13-16–13-22
//   - `FPEnumerate` (pp. 13-73–13-76), `FPGetFileDirParms` (pp. 13-83–13-88),
//     `FPGetVolParms` (pp. 13-102–13-103), `FPOpenFork` (pp. 13-117–13-120),
//     `FPOpenVol` (pp. 13-121–13-122), `FPRead` (pp. 13-123–13-125)
//   - Read-only volume error semantics (`kFPVolLocked` `-5031` on AFP 2.0+, downgraded by
//     `AFPSessionHandler` to `kFPAccessDenied` `-5000` on AFP 1.1), pp. 13-65–13-143 & Appendix C p. C-16
// - *AppleTalk Filing Protocol Version 2.1* (1992):
//   - Volume attributes (`kReadOnly` `0x0001`, `kSupportsCatSearch` `0x0008`), p. 8
//   - `FPCatSearch` catalog traversal & criteria matching, pp. 22–28
// - *Inside Macintosh: Files* (1992), Chapter 2 (*File Manager — Data Organization on Volumes*):
//   - Master Directory Block (`drCrDate`, `drLsMod`, `drVolBkUp`, `drAlBlkSiz`, `drNmAlBlks`,
//     `drFndrInfo[0]` blessed System Folder CNID), pp. 2-58–2-62
//   - Catalog B-Tree Directory (`cdrDirRec`) & File (`cdrFilRec`) records, pp. 2-70–2-75
//   - Extents Overflow B-Tree (`ExtKeyRec`, `ExtDataRec`), pp. 2-75–2-77
// - *AppleShare IP 6.2.0* (`s1[0x2904c]`): MacRoman `FastRelString` case/diacritic folding
//   (`docs/reverse-engineering/06-afp-appleshare.md` §5.4).
// - *Disk Copy 4.2* (`CODE 1`) & *Disk Copy 6.3.2* (`DRVR 0 .HDI` / `bcem` NDIF) container formats
//   (`docs/reverse-engineering/08-archives-media.md` §3.1–§3.2).

#if !os(WASI) // Local/disk-image volume backends: the WASI embed reactor supplies its own host-backed volume (keeps ClassicMacArchives out of AfterTalkEmbed.wasm)
public import Foundation
public import ClassicMacArchives
import AFPProtocol
public import Utilities

// MARK: - Thread-Safe Volume Name Box

/// Thread-safe live volume name storage for ``DiskImageVolume`` so
/// ``AFPServerCore/updateVolume`` can rename an advertised disk image volume without
/// tearing down open sessions while keeping `isReadOnly == true` immutable.
private final class DiskImageNameBox: @unchecked Sendable {
    private let lock = ServerLock()
    private var _name: String

    init(name: String) {
        self._name = name
    }

    var name: String {
        get { lock.withLock { _name } }
        set { lock.withLock { _name = newValue } }
    }
}

// MARK: - DiskImageVolume

/// Live read-only ``AFPServerVolume`` backed directly by a parsed Classic Mac ``HFSVolume``.
///
/// Serves `.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`, Disk Copy 4.2, and Disk Copy 6.x
/// NDIF disk images straight over AppleTalk (ASP) and TCP/IP (DSI) across AFP 1.1, 2.0, 2.1,
/// 2.2, and 3.x without unpacking to the host filesystem.
///
/// ### Preserved HFS Metadata & Protocol Guarantees
/// - **Catalog Node IDs (`CNID`s):** Returns every directory's exact `dirDirID` and file's
///   exact `filFlNum` from the HFS Catalog B-Tree (root is always `2`, parent of root is `1`;
///   *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-15–13-16).
/// - **Dual Forks:** Serves both data (`0x00`) and resource (`0xFF`) forks via range-scoped
///   extent reads (`HFSVolume.readDataFork(of:offset:length:)` / `readResourceFork(of:offset:length:)`)
///   so large CD-ROM `.iso`/`.toast` files stream cleanly without loading whole forks into RAM.
/// - **FinderInfo & Dates:** Preserves all 32 bytes of `FInfo`+`FXInfo` / `DInfo`+`DXInfo`,
///   HFS lock & invisible flags, creation/modification/backup timestamps (converted from the
///   1904 Mac epoch to AFP's signed 32-bit 2000-01-01 UTC epoch; `0x80000000` when backup date
///   is unset), and MDB `drFndrInfo[0]` (`blessedDirectoryID` exposed on ``VolumeInfo``).
/// - **Strict Read-Only Enforcement:** Always advertises `AFPVolumeAttributes.readOnly`
///   (`0x0001`), reports `freeBytes = 0`, and rejects every mutating call and write-mode
///   `FPOpenFork` with ``AFPVolumeError/volLocked`` (`kFPVolLocked` `-5031`, automatically
///   translated to `kFPAccessDenied` `-5000` on AFP 1.1 sessions by ``AFPSessionHandler``).
public actor DiskImageVolume: AFPServerVolume {
    /// Seconds between Unix epoch (1970-01-01 00:00:00 UTC) and AFP epoch (2000-01-01 00:00:00 UTC).
    ///
    /// Derived from *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-22 (signed 32-bit seconds relative to
    /// midnight January 1, 2000).
    private static let afpEpochUnixSeconds: TimeInterval = 946_684_800.0

    /// AFP "never backed up" sentinel (`0x80000000` = `Int32.min`; *Inside AppleTalk, 2nd Ed.*
    /// Ch. 13 pp. 13-10, 13-22).
    private static let neverBackedUpTimestamp: UInt32 = 0x8000_0000

    /// AFP file attribute bit 0: Invisible (`0x0001`; *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-20).
    private static let afpAttrInvisible: UInt16 = 0x0001
    /// AFP file attribute bits 5, 7, 8: `WriteInhibit | RenameInhibit | DeleteInhibit` (`0x01A0`),
    /// corresponding to Classic HFS locked file bit (`filFlags & 0x01`; *Inside AppleTalk* p. 13-21).
    private static let afpAttrLockedFile: UInt16 = 0x0020 | 0x0080 | 0x0100

    /// AFP `FPOpenFork` `AccessMode` bit 1 (`0x0002` = Write; *Inside AppleTalk* Ch. 13 p. 13-118).
    private static let afpAccessWriteBit: UInt16 = 0x0002

    private nonisolated let nameBox: DiskImageNameBox

    /// Parsed read-only Classic Mac HFS volume backing this AFP share.
    public nonisolated let hfsVolume: HFSVolume

    /// Optional host file URL when loaded from disk (for diagnostics and UI inspection).
    public nonisolated let imageURL: URL?

    /// Server-assigned AFP `VolumeID` (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-10).
    public nonisolated let volumeID: UInt16

    /// Current advertised AFP volume name (defaults to HFS MDB `drVN`).
    public nonisolated var name: String { nameBox.name }

    /// Classic disk image volumes are ALWAYS read-only (`kReadOnly` bit 0 `0x0001`).
    public nonisolated var isReadOnly: Bool { true }

    /// Identifies this backend as a virtual disk image share (`true`).
    public nonisolated var isDiskImage: Bool { true }

    /// Read-only disk images are never Time Machine targets.
    public nonisolated var isTimeMachineTarget: Bool { false }

    /// Read-only disk images do not use host-directory write quotas.
    public nonisolated var quotaMegabytes: UInt64? { nil }

    /// CNID of the blessed System Folder read from HFS MDB `drFndrInfo[0]` (`0` if unblessed;
    /// *Inside Macintosh: Files*, Ch. 2, p. 2-61).
    public nonisolated var blessedDirectoryID: UInt32 { hfsVolume.blessedDirectoryID }

    /// Outer container format detected for this disk image (Raw HFS, Disk Copy 4.2, APM, or NDIF).
    public nonisolated var containerFormat: HFSDiskImageContainer { hfsVolume.containerFormat }

    /// Initialize a read-only AFP volume from an already-parsed ``HFSVolume`` (WASI/Linux/macOS safe).
    ///
    /// - Parameters:
    ///   - name: Optional advertised volume name override; defaults to `hfsVolume.volumeName`
    ///     (MDB `drVN`) when `nil` or empty after trimming whitespace.
    ///   - volumeID: Server-assigned AFP `VolumeID`.
    ///   - hfsVolume: Parsed Classic HFS volume.
    ///   - imageURL: Optional source file URL for informational inspection.
    public init(
        name: String? = nil,
        volumeID: UInt16,
        hfsVolume: HFSVolume,
        imageURL: URL? = nil
    ) {
        let resolvedName = Self.resolveVolumeName(override: name, fallback: hfsVolume.volumeName)
        self.nameBox = DiskImageNameBox(name: resolvedName)
        self.volumeID = volumeID
        self.hfsVolume = hfsVolume
        self.imageURL = imageURL
    }

    /// Parse raw disk image bytes (and optional resource fork for Disk Copy 6.x NDIF `'bcem'`)
    /// into a live read-only AFP volume (WASI/Linux/macOS safe).
    ///
    /// - Parameters:
    ///   - name: Optional advertised volume name override (defaults to HFS MDB `drVN`).
    ///   - volumeID: Server-assigned AFP `VolumeID`.
    ///   - imageData: Raw bytes of `.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`, DC42, APM,
    ///     NDIF data fork, or MacBinary-wrapped image.
    ///   - resourceFork: Optional Classic Mac resource fork containing NDIF `'bcem'` chunks.
    public init(
        name: String? = nil,
        volumeID: UInt16,
        imageData: Data,
        resourceFork: Data? = nil
    ) throws {
        let parsed = try HFSVolume.parse(dataFork: imageData, resourceFork: resourceFork)
        self.init(name: name, volumeID: volumeID, hfsVolume: parsed, imageURL: nil)
    }

    /// Load and parse a Classic Mac disk image file from `imageURL` using memory-mapped I/O
    /// where safe (`Data(contentsOf:options:.mappedIfSafe)`), automatically reading any
    /// companion resource fork (`..namedfork/rsrc` or `._*` AppleDouble) for NDIF images.
    ///
    /// - Parameters:
    ///   - name: Optional advertised volume name override (defaults to HFS MDB `drVN`).
    ///   - volumeID: Server-assigned AFP `VolumeID`.
    ///   - imageURL: Local file URL of the `.dsk`, `.img`, `.iso`, `.toast`, `.hda`, or `.smi` image.
    public init(
        name: String? = nil,
        volumeID: UInt16,
        imageURL: URL
    ) throws {
        let parsed = try HFSVolume.parse(fileURL: imageURL)
        self.init(name: name, volumeID: volumeID, hfsVolume: parsed, imageURL: imageURL)
    }

    // MARK: - Live Metadata Hook

    /// Allow live volume renaming while keeping `isReadOnly == true` immutable.
    public nonisolated func updateVolumeMetadata(name: String?, isReadOnly: Bool?) {
        _ = isReadOnly
        if let name {
            let trimmed = Self.trimWhitespace(name)
            if !trimmed.isEmpty {
                nameBox.name = trimmed
            }
        }
    }

    /// Disk image volumes are immutable, so their catalog modification stamp is constant (`0`).
    public func catalogModificationStamp() async -> UInt64 {
        0
    }

    // MARK: - AFP Volume Info (`FPOpenVol` / `FPGetVolParms`)

    /// Build ``VolumeInfo`` directly from the HFS Master Directory Block (*Inside Macintosh: Files*
    /// Ch. 2 pp. 2-59–2-62; *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-102–13-103).
    ///
    /// Advertises `AFPVolumeAttributes.readOnly` (`0x0001`), reports `freeBytes = 0`, preserves
    /// MDB `drCrDate`, `drLsMod`, `drVolBkUp`, `drAlBlkSiz`, `drNmAlBlks * drAlBlkSiz`, and
    /// MDB `drFndrInfo[0]` (`blessedDirectoryID`).
    public func getVolumeInfo() async throws -> VolumeInfo {
        var info = VolumeInfo()
        info.attributes = AFPVolumeAttributes.readOnly
        info.creationDate = Self.afpTimestamp(from: hfsVolume.creationDate)
        info.modificationDate = Self.afpTimestamp(from: hfsVolume.modificationDate)
        info.backupDate = Self.afpBackupTimestamp(from: hfsVolume.backupDate)
        // Read-only optical/disk-image media always reports 0 free bytes (*Inside AppleTalk* p. 13-102).
        info.freeBytes = 0
        info.totalBytes = UInt64(max(0, hfsVolume.totalBytes))
        info.blockSize = hfsVolume.allocationBlockSize
        info.blessedDirectoryID = hfsVolume.blessedDirectoryID
        return info
    }

    // MARK: - Read-Only Catalog Operations (`FPEnumerate`, `FPGetFileDirParms`)

    /// Enumerate all immediate children of the directory designated by `(directoryID, path)`
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-73–13-76).
    ///
    /// Preserves exact HFS Catalog Node IDs, 32-byte FinderInfo, dates, fork sizes, and valence.
    public func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        let targetDirID = try resolveDirectoryID(directoryID: directoryID, path: path)
        // Filter out any catalog entry whose nodeID equals the root directory itself (parentID 1 -> dirID 2).
        let children = hfsVolume.contents(ofDirectoryID: targetDirID).filter { $0.nodeID != HFSVolume.rootDirectoryID }
        return children.map { buildServerFileInfo(for: $0) }
    }

    /// Return AFP catalog parameters for the file or directory designated by `(directoryID, path)`
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-83–13-88).
    public func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        if path.isEmpty {
            if directoryID == HFSVolume.rootDirectoryID {
                return buildRootDirectoryInfo()
            }
            guard let item = hfsVolume.item(nodeID: directoryID) else {
                throw AFPVolumeError.dirNotFound
            }
            return buildServerFileInfo(for: item)
        }

        // Lookup direct child of `directoryID` using authentic ASIP 6.2.0 MacRoman FastRelString
        // equality (case- and diacritic-insensitive, matching Classic HFS Catalog B-Tree semantics).
        if let child = findChild(in: directoryID, named: path) {
            return buildServerFileInfo(for: child)
        }

        // Classic Mac OS 7 clients occasionally pass the volume name with dirID == 2 to query root.
        if directoryID == HFSVolume.rootDirectoryID
            && (MacRomanFastRelString.equal(path, name) || MacRomanFastRelString.equal(path, hfsVolume.volumeName)) {
            return buildRootDirectoryInfo()
        }

        throw AFPVolumeError.objectNotFound
    }

    /// Open a file's data or resource fork read-only (`FPOpenFork` `0x1A`; *Inside AppleTalk,
    /// 2nd Ed.* Ch. 13 pp. 13-117–13-120).
    ///
    /// Rejects write-access opens (`AccessMode & 0x0002 != 0`) with ``AFPVolumeError/volLocked``
    /// (`kFPVolLocked` `-5031`, downgraded to `kFPAccessDenied` `-5000` on AFP 1.1 sessions) and
    /// rejects directories with `kFPObjectTypeErr` (`-5025`).
    public func openFork(
        directoryID: UInt32,
        path: String,
        resourceFork: Bool,
        accessMode: UInt16
    ) async throws -> any ForkHandle {
        // Reject write access before touching the catalog (*Inside AppleTalk* p. 13-119).
        if (accessMode & Self.afpAccessWriteBit) != 0 {
            throw AFPVolumeError.volLocked
        }

        let item = try resolveItem(directoryID: directoryID, path: path)
        guard !item.isDirectory else {
            throw AFPVolumeError(.objectTypeErr, "Cannot open fork of directory '\(item.name)'")
        }
        return DiskImageForkHandle(
            volume: hfsVolume,
            item: item,
            isResourceFork: resourceFork
        )
    }

    /// `FPFlush` (`0x0A`) on a read-only disk image is a spec-compliant no-op (*Inside AppleTalk*
    /// Ch. 13 p. 13-77).
    public func flush() async throws {}

    /// `FPSyncDir` (`0x4E`, AFP 3.2+) validates the directory exists and succeeds as a no-op.
    public func syncDirectory(directoryID: UInt32) async throws {
        if directoryID == HFSVolume.rootDirectoryID {
            return
        }
        guard let item = hfsVolume.item(nodeID: directoryID), item.isDirectory else {
            throw AFPVolumeError.dirNotFound
        }
    }

    // MARK: - Mutating Operations (Strictly Rejected with `kFPVolLocked` -5031)

    /// Rejected with `kFPVolLocked` (`-5031`; *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-69).
    public func createFile(directoryID: UInt32, name: String) async throws {
        throw AFPVolumeError.volLocked
    }

    /// Rejected with `kFPVolLocked` (`-5031`; *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-67).
    public func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        throw AFPVolumeError.volLocked
    }

    /// Rejected with `kFPVolLocked` (`-5031`; *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-71).
    public func delete(directoryID: UInt32, path: String) async throws {
        throw AFPVolumeError.volLocked
    }

    /// Rejected with `kFPVolLocked` (`-5031`; *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-130).
    public func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
        throw AFPVolumeError.volLocked
    }

    /// Rejected with `kFPVolLocked` (`-5031`; *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-112).
    public func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws {
        throw AFPVolumeError.volLocked
    }

    /// Rejected with `kFPVolLocked` (`-5031`; *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-132–13-138).
    public func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws {
        throw AFPVolumeError.volLocked
    }

    // MARK: - Internal Catalog Resolution & Conversion Helpers

    /// Resolve `(directoryID, path)` to the target directory's CNID, validating that it exists
    /// and is a directory (`kFPDirNotFound` / `kFPObjectNotFound` / `kFPObjectTypeErr`).
    private func resolveDirectoryID(directoryID: UInt32, path: String) throws -> UInt32 {
        if path.isEmpty {
            if directoryID == HFSVolume.rootDirectoryID {
                return HFSVolume.rootDirectoryID
            }
            guard let dir = hfsVolume.item(nodeID: directoryID) else {
                throw AFPVolumeError.dirNotFound
            }
            guard dir.isDirectory else {
                throw AFPVolumeError(.objectTypeErr, "CNID \(directoryID) is a file, not a directory")
            }
            return dir.nodeID
        }

        if let child = findChild(in: directoryID, named: path) {
            guard child.isDirectory else {
                throw AFPVolumeError(.objectTypeErr, "'\(child.name)' is a file, not a directory")
            }
            return child.nodeID
        }

        if directoryID == HFSVolume.rootDirectoryID
            && (MacRomanFastRelString.equal(path, name) || MacRomanFastRelString.equal(path, hfsVolume.volumeName)) {
            return HFSVolume.rootDirectoryID
        }

        throw AFPVolumeError.dirNotFound
    }

    /// Resolve `(directoryID, path)` to an ``HFSCatalogItem`` (file or directory).
    private func resolveItem(directoryID: UInt32, path: String) throws -> HFSCatalogItem {
        if path.isEmpty {
            guard let item = hfsVolume.item(nodeID: directoryID) else {
                throw AFPVolumeError.objectNotFound
            }
            return item
        }
        guard let child = findChild(in: directoryID, named: path) else {
            throw AFPVolumeError.objectNotFound
        }
        return child
    }

    /// Find a direct child of `directoryID` matching `name` via ASIP 6.2.0 `MacRomanFastRelString`.
    private func findChild(in directoryID: UInt32, named childName: String) -> HFSCatalogItem? {
        hfsVolume.contents(ofDirectoryID: directoryID).first {
            MacRomanFastRelString.equal($0.name, childName)
        }
    }

    /// Synthesize root directory (`CNID 2`, parent `1`) parameters, preferring the Catalog B-Tree's
    /// actual root `cdrDirRec` when present and falling back cleanly to MDB timestamps otherwise.
    private func buildRootDirectoryInfo() -> ServerFileInfo {
        let rootChildrenCount = UInt16(
            clamping: hfsVolume.contents(ofDirectoryID: HFSVolume.rootDirectoryID)
                .filter { $0.nodeID != HFSVolume.rootDirectoryID }
                .count
        )
        var info = ServerFileInfo()
        info.nodeID = HFSVolume.rootDirectoryID
        info.parentDirectoryID = 1  // Inside AppleTalk Ch. 13 p. 13-15: parent of root is always 1.
        info.isDirectory = true
        info.name = name
        info.offspringCount = rootChildrenCount
        info.proDOSInfo = AFPProDOSInfo.defaultDirectory.wireData

        if let rootRecord = hfsVolume.item(nodeID: HFSVolume.rootDirectoryID) {
            info.attributes = Self.afpAttributes(for: rootRecord)
            info.creationDate = Self.afpTimestamp(from: rootRecord.creationDate ?? hfsVolume.creationDate)
            info.modificationDate = Self.afpTimestamp(from: rootRecord.modificationDate ?? hfsVolume.modificationDate)
            info.backupDate = Self.afpBackupTimestamp(from: rootRecord.backupDate ?? hfsVolume.backupDate)
            info.finderInfo = rootRecord.finderInfo.data
        } else {
            info.attributes = 0
            info.creationDate = Self.afpTimestamp(from: hfsVolume.creationDate)
            info.modificationDate = Self.afpTimestamp(from: hfsVolume.modificationDate)
            info.backupDate = Self.afpBackupTimestamp(from: hfsVolume.backupDate)
            info.finderInfo = Data(count: 32)
        }
        return info
    }

    /// Convert an ``HFSCatalogItem`` to AFP ``ServerFileInfo``, preserving CNIDs, 32-byte
    /// FinderInfo, dates, fork sizes, HFS lock/invisible attributes, and ProDOS Info.
    private func buildServerFileInfo(for item: HFSCatalogItem) -> ServerFileInfo {
        var info = ServerFileInfo()
        info.nodeID = item.nodeID
        info.parentDirectoryID = item.parentID
        info.isDirectory = item.isDirectory
        info.name = item.name
        info.attributes = Self.afpAttributes(for: item)
        info.creationDate = Self.afpTimestamp(from: item.creationDate)
        info.modificationDate = Self.afpTimestamp(from: item.modificationDate)
        info.backupDate = Self.afpBackupTimestamp(from: item.backupDate)
        info.finderInfo = item.finderInfo.data

        if item.isDirectory {
            info.offspringCount = UInt16(clamping: hfsVolume.contents(ofDirectoryID: item.nodeID).count)
            info.proDOSInfo = AFPProDOSInfo.defaultDirectory.wireData
        } else {
            info.dataForkLength = item.dataForkLength
            info.resourceForkLength = item.resourceForkLength
            info.proDOSInfo = AFPProDOSInfo.derivedFromFinderInfo(item.finderInfo.data).wireData
        }
        return info
    }

    /// Map Classic HFS catalog flags (`filFlags` lock bit + `FinderFlags.isInvisible`) to AFP
    /// file/directory attributes (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-17, 13-20–13-21).
    private static func afpAttributes(for item: HFSCatalogItem) -> UInt16 {
        var attrs: UInt16 = 0
        if item.finderInfo.finderFlags.contains(.isInvisible) {
            attrs |= afpAttrInvisible
        }
        if !item.isDirectory && item.isLocked {
            // HFS locked file maps to WriteInhibit | RenameInhibit | DeleteInhibit (0x01A0).
            attrs |= afpAttrLockedFile
        }
        return attrs
    }

    /// Convert an optional `Date` to a signed 32-bit AFP timestamp (seconds since 2000-01-01
    /// 00:00:00 UTC; *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-22).
    static func afpTimestamp(from date: Date?) -> UInt32 {
        guard let date else { return 0 }
        let delta = (date.timeIntervalSince1970 - afpEpochUnixSeconds).rounded(.towardZero)
        // Clamp within (Int32.min + 1)...Int32.max so valid dates never collide with 0x80000000.
        if delta <= Double(Int32.min) {
            return UInt32(bitPattern: Int32.min + 1)
        }
        if delta >= Double(Int32.max) {
            return UInt32(bitPattern: Int32.max)
        }
        return UInt32(bitPattern: Int32(delta))
    }

    /// Convert an optional HFS backup `Date` to AFP Backup Date (`0x80000000` when `nil` / unset;
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-10, 13-22).
    static func afpBackupTimestamp(from date: Date?) -> UInt32 {
        guard let date else { return neverBackedUpTimestamp }
        return afpTimestamp(from: date)
    }

    private static func resolveVolumeName(override: String?, fallback: String) -> String {
        if let override {
            let trimmed = trimWhitespace(override)
            if !trimmed.isEmpty { return trimmed }
        }
        let trimmedFallback = trimWhitespace(fallback)
        return trimmedFallback.isEmpty ? "Untitled" : trimmedFallback
    }

    private static func trimWhitespace(_ value: String) -> String {
        let trimmedScalars = value.unicodeScalars
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
        return String(String.UnicodeScalarView(trimmedScalars))
    }
}

// MARK: - DiskImageForkHandle

/// Read-only ``ForkHandle`` reading byte ranges directly out of an ``HFSVolume``'s data or
/// resource fork without materializing the full fork in memory.
///
/// Rejects `write(offset:data:)` and `setLength(_:)` with ``AFPVolumeError/volLocked`` (`-5031`).
public actor DiskImageForkHandle: ForkHandle {
    private let volume: HFSVolume
    private let item: HFSCatalogItem
    private let isResourceFork: Bool
    private var isClosed = false

    /// Initialize a read-only fork handle bound to `item` inside `volume`.
    public init(volume: HFSVolume, item: HFSCatalogItem, isResourceFork: Bool) {
        self.volume = volume
        self.item = item
        self.isResourceFork = isResourceFork
    }

    /// Read up to `length` bytes starting at `offset` directly from the HFS extent chain
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-123–13-125).
    public func read(offset: Int64, length: Int32) async throws -> Data {
        guard !isClosed else { throw AFPVolumeError(.paramErr, "Fork handle is closed") }
        guard offset >= 0, length >= 0 else { throw AFPVolumeError(.paramErr, "Negative read offset or length") }
        if length == 0 { return Data() }
        do {
            if isResourceFork {
                return try volume.readResourceFork(of: item, offset: offset, length: Int(length))
            } else {
                return try volume.readDataFork(of: item, offset: offset, length: Int(length))
            }
        } catch {
            throw AFPVolumeError(.miscErr, "Failed to read HFS fork for '\(item.name)': \(error)")
        }
    }

    /// Rejected with `kFPVolLocked` (`-5031`) because disk image volumes are read-only.
    public func write(offset: Int64, data: Data) async throws -> Int64 {
        throw AFPVolumeError.volLocked
    }

    /// Return the exact logical fork length (`filLgLen` or `filRLgLen`) from the HFS catalog record.
    public func getLength() async throws -> Int64 {
        guard !isClosed else { throw AFPVolumeError(.paramErr, "Fork handle is closed") }
        return isResourceFork ? item.resourceForkLength : item.dataForkLength
    }

    /// Rejected with `kFPVolLocked` (`-5031`) because disk image volumes are read-only.
    public func setLength(_ length: Int64) async throws {
        throw AFPVolumeError.volLocked
    }

    /// Read-only fork flush (`FPFlushFork`) is a spec-compliant no-op (*Inside AppleTalk* p. 13-78).
    public func flush() async throws {}

    /// Read-only fork sync (`FPSyncFork`) is a spec-compliant no-op.
    public func sync() async throws {}

    /// Mark the handle closed (`FPCloseFork`).
    public func close() async throws {
        isClosed = true
    }
}

// MARK: - Shared Volume Factory (CLI, GUI, MCP Single Source of Truth)

/// Single-source-of-truth volume loader shared by `AfterTalkCLI`, `AfterTalkGUI`, and
/// `AfterTalkMCP` so folder vs. classic disk image detection, `--image` spec parsing, and
/// `AFPServerVolume` instantiation are never duplicated across frontends.
public enum AFPVolumeFactory {
    /// Returns `true` if `path` exists as a regular file (not a directory) and either has a
    /// supported classic disk image extension (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`,
    /// `.hfv`) or parses as a supported Classic HFS / DC42 / APM / NDIF image.
    public static func isDiskImageFile(at path: String) -> Bool {
        var isDir: ObjCBool = false
        guard unsafe FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        if HFSVolume.isDiskImageFilename(path) {
            return true
        }
        return (try? HFSVolume.parse(fileURL: URL(fileURLWithPath: path))) != nil
    }

    /// Parse a CLI `--image` spec of the form `<path>` or `<path>:<VolumeName>`.
    ///
    /// Checks whether the full expanded `spec` already exists on disk before splitting on `:`,
    /// so filenames containing colons (common on macOS/HFS) are never truncated unexpectedly.
    public static func parseImageSpec(_ spec: String) -> (path: String, explicitName: String?) {
        let expandedWhole = NSString(string: spec).expandingTildeInPath
        var isDir: ObjCBool = false
        if unsafe FileManager.default.fileExists(atPath: expandedWhole, isDirectory: &isDir), !isDir.boolValue {
            return (expandedWhole, nil)
        }
        if let lastColon = spec.lastIndex(of: ":"), lastColon > spec.startIndex {
            let rawPath = String(spec[..<lastColon])
            let rawName = String(spec[spec.index(after: lastColon)...])
            let expandedPrefix = NSString(string: rawPath).expandingTildeInPath
            if !rawName.isEmpty && (unsafe FileManager.default.fileExists(atPath: expandedPrefix, isDirectory: &isDir)), !isDir.boolValue {
                return (expandedPrefix, rawName)
            }
        }
        return (expandedWhole, nil)
    }

    /// Open and validate a classic Mac disk image at `path`, returning a live read-only
    /// ``DiskImageVolume`` (defaulting its advertised name to the HFS MDB volume name when
    /// `name` is `nil` or blank).
    public static func makeDiskImageVolume(
        at path: String,
        volumeID: UInt16,
        name: String? = nil
    ) throws -> DiskImageVolume {
        let expanded = NSString(string: path).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        var isDir: ObjCBool = false
        guard unsafe FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw AFPVolumeError(.objectNotFound, "Disk image file does not exist: \(path)")
        }
        return try DiskImageVolume(name: name, volumeID: volumeID, imageURL: url)
    }

    /// Instantiate the appropriate ``AFPServerVolume`` (``DiskImageVolume`` for `.diskImage`,
    /// ``RemoteAFPProxyVolume`` for `.remoteAFP`, or ``LocalFilesystemVolume`` for `.folder`)
    /// from a shared ``AFPSharedVolumeConfig``.
    public static func makeVolume(
        from config: AFPSharedVolumeConfig,
        volumeID: UInt16,
        forceReadOnly: Bool = false,
        remotePassword: String? = nil,
        remoteVolumePassword: String? = nil,
        macEncoding: MacScriptEncoding = .macRoman,
        unicodeNormalization: AFPUnicodeNormalization = .nfc
    ) throws -> any AFPServerVolume {
        if config.isRemoteAFP {
            var proxyCfg: RemoteAFPProxyConfig
            if let stored = config.remoteAFPConfig {
                proxyCfg = stored
            } else {
                proxyCfg = try RemoteAFPProxyConfig.parse(config.path)
            }
            if !config.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                proxyCfg.displayName = config.name
            }
            if let remotePassword {
                proxyCfg.password = remotePassword
            }
            if let remoteVolumePassword {
                proxyCfg.volumePassword = remoteVolumePassword
            }
            if forceReadOnly || config.isReadOnly {
                proxyCfg.isReadOnly = true
            }
            return RemoteAFPProxyVolume(
                config: proxyCfg,
                volumeID: volumeID,
                forceReadOnly: forceReadOnly || config.isReadOnly,
                legacyVolumeSizeCap: config.legacyVolumeSizeCap,
                macEncoding: macEncoding,
                unicodeNormalization: unicodeNormalization
            )
        }
        let expanded = NSString(string: config.path).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        if config.isDiskImage {
            return try DiskImageVolume(name: config.name, volumeID: volumeID, imageURL: url)
        }
        var isDir: ObjCBool = false
        guard unsafe FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw AFPVolumeError(.dirNotFound, "Folder does not exist: \(config.path)")
        }
        let effectiveRO = forceReadOnly || config.isReadOnly
        return LocalFilesystemVolume(
            name: config.name,
            volumeID: volumeID,
            rootPath: url,
            readOnly: effectiveRO,
            isTimeMachineTarget: config.isTimeMachineTarget && !effectiveRO,
            quotaMegabytes: config.quotaMegabytes,
            legacyVolumeSizeCap: config.legacyVolumeSizeCap,
            macEncoding: macEncoding,
            unicodeNormalization: unicodeNormalization,
            autoRestoreTypeCreator: config.autoRestoreTypeCreator
        )
    }

    /// Inspect a local disk image file to verify it parses cleanly and retrieve its HFS MDB
    /// volume name and container format (used by GUI pickers/drag-and-drop and MCP validation).
    public static func probeDiskImage(at path: String) throws -> (volumeName: String, containerFormat: HFSDiskImageContainer) {
        let expanded = NSString(string: path).expandingTildeInPath
        let parsed = try HFSVolume.parse(fileURL: URL(fileURLWithPath: expanded))
        return (parsed.volumeName, parsed.containerFormat)
    }
}
#endif
