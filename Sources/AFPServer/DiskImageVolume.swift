// DiskImageVolume.swift
// AFPServer
//
// Shares a Classic Mac disk image (.dsk, .img, .iso, .toast, .hda, .smi, Disk Copy 4.2 and 6.x) as a read-only volume.
//
// Specifications:
// - *Inside AppleTalk, 2nd Ed.*, Ch. 13: volumes (pp. 13-9 to 13-11), directory IDs (pp. 13-15 to 13-16), file and
//   directory parameters (pp. 13-16 to 13-22), errors of read-only volumes (p. C-16).
// - *AFP Version 2.1*: volume attributes (p. 8), FPCatSearch (pp. 22-28).
// - *Inside Macintosh: Files*, Ch. 2: Master Directory Block (pp. 2-58 to 2-62), catalog (pp. 2-70 to 2-75),
//   extents overflow file (pp. 2-75 to 2-77).
// - Folding of case and accents: `docs/reverse-engineering/06-afp-appleshare.md` section 5.4. Disk Copy formats:
//   `docs/reverse-engineering/08-archives-media.md` sections 3.1 and 3.2.

#if !os(WASI) // Local/disk-image volume backends: the WASI embed reactor supplies its own host-backed volume (keeps ClassicMacArchives out of AfterTalkEmbed.wasm)
public import Foundation
public import ClassicMacArchives
import AFPProtocol
import Utilities

// MARK: - Thread-Safe Volume Name Box

/// Thread-safe live volume name storage for ``DiskImageVolume`` so
/// ``AFPServerCore/updateVolume`` can rename an advertised disk image volume without
/// tearing down open sessions while keeping `isReadOnly == true` immutable.
private final class DiskImageNameBox: @unchecked Sendable {
    private let lock = PlatformLock()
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

/// Shares the contents of a Classic Mac disk image, read from its ``HFSVolume`` without unpacking it first.
///
/// - **IDs:** each folder and file has the ID from the image's catalog (`dirDirID`, `filFlNum`). The root is always `2`,
///   its parent `1` (*Inside AppleTalk, 2nd Ed.*, pp. 13-15 to 13-16).
/// - **Forks:** only the part that a client asks for is read, so a CD image is never in memory as a whole.
/// - **FinderInfo and dates:** all 32 bytes and all dates are passed on. AFP counts from 2000, HFS from 1904;
///   `0x80000000` means that there was no backup. `drFndrInfo[0]` names the System Folder (``VolumeInfo``).
/// - **Read-only:** the volume has ``AFPVolumeAttributes/readOnly`` set and no free space. Every change fails with
///   `kFPVolLocked` (`-5031`), which ``AFPSessionHandler`` turns into `kFPAccessDenied` (`-5000`) for AFP 1.1.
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
            let trimmed = name.trimmingWhitespace()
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
            let trimmed = override.trimmingWhitespace()
            if !trimmed.isEmpty { return trimmed }
        }
        let trimmedFallback = fallback.trimmingWhitespace()
        return trimmedFallback.isEmpty ? "Untitled" : trimmedFallback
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
#endif
