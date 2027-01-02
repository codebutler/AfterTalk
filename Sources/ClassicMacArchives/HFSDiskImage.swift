// HFSDiskImage.swift
// ClassicMacArchives
//
// Read-only Classic Mac HFS volume parser supporting:
//   - Raw HFS images (.dsk, .img, .hfv)
//   - Disk Copy 4.2 images (84-byte header + raw HFS payload)
//   - Apple Partition Map (APM) partitioned disk images (.img, .dsk, .smi)
// Traverses HFS Extents Overflow B-Tree and Catalog B-Tree to list directories
// and extract both data fork + resource fork + FinderInfo (Type/Creator/flags/dates)
// (WASI/Linux/macOS safe).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import ClassicMacFormats
import Utilities

/// Disk image container wrapper detected around an embedded Classic Mac HFS volume.
///
/// - `rawHFS`: Unwrapped HFS volume with Master Directory Block (`'BD'`) directly at byte offset `1024`.
/// - `diskCopy42`: Apple Disk Copy 4.2 container (84-byte header with magic `0x0100` at offset `82..83`
///   and 32-bit ROR-1 payload checksum at offset `72..75`).
/// - `applePartitionMap`: SCSI/disk/CD-ROM image starting with a Driver Descriptor Record (`'ER'`) or
///   Apple Partition Map (`'PM'`) entries locating an `"Apple_HFS"` partition (*Inside Macintosh: Devices*, Ch. 3).
/// - `ndif`: Apple Disk Copy 6.x New Disk Image Format (`'bcem'` resource chunk map + data fork;
///   verified against `Disk Copy 6.3.2` `DRVR 0 .HDI` and `Disk_Copy_6.3.2.pef`, `docs/reverse-engineering/08-archives-media.md` §3.2).
public enum HFSDiskImageContainer: String, Equatable, Sendable {
    /// Raw HFS volume image (`.dsk`, `.img`, `.hfv`, `.hda`).
    case rawHFS = "Raw HFS"
    /// Apple Disk Copy 4.2 floppy/volume image (`.img`, `.dsk`).
    case diskCopy42 = "Disk Copy 4.2"
    /// Apple Partition Map partitioned disk or hybrid CD-ROM image (`.img`, `.dsk`, `.smi`, `.iso`, `.toast`, `.hda`).
    case applePartitionMap = "Apple Partition Map"
    /// Apple Disk Copy 6.x NDIF image (`'bcem'` chunk map in resource fork + data fork, `.img`, `.smi`).
    case ndif = "Disk Copy 6 NDIF"
}

/// An HFS extent descriptor (`ExtDescriptor`, *Inside Macintosh: Files* Ch. 2, p. 2-76).
///
/// Each 4-byte descriptor specifies a contiguous run of `blockCount` allocation blocks beginning
/// at `startBlock` (relative to `drAlBlSt * 512` on the volume).
public struct HFSExtentDescriptor: Equatable, Sendable {
    /// Starting allocation block number (`xdrStABN`, UInt16 BE).
    public let startBlock: UInt16
    /// Number of contiguous allocation blocks in this extent (`xdrNumABlks`, UInt16 BE).
    public let blockCount: UInt16

    /// Initialize an HFS extent descriptor.
    public init(startBlock: UInt16, blockCount: UInt16) {
        self.startBlock = startBlock
        self.blockCount = blockCount
    }
}

/// A file or directory record parsed from the HFS Catalog B-Tree (*Inside Macintosh: Files* Ch. 2, pp. 2-71..2-75).
///
/// Preserves the HFS Catalog Node ID (`CNID`), parent directory ID, MacRoman name, fork logical
/// lengths, 1904-epoch creation/modification timestamps, full 32-byte `FinderInfo` (`FInfo`+`FXInfo`
/// or `DInfo`+`DXInfo`), and inline first-three extent descriptors for both data and resource forks.
public struct HFSCatalogItem: Equatable, Sendable {
    /// Catalog Node ID (`dirDirID` for folders, `filFlNum` for files; root folder is always `2`).
    public let nodeID: UInt32
    /// Parent directory CNID (`ckrParID`).
    public let parentID: UInt32
    /// MacRoman-decoded file or folder name (up to 31 bytes in Classic HFS).
    public let name: String
    /// `true` for a `cdrDirRec` (type 1) directory record; `false` for a `cdrFilRec` (type 2) file record.
    public let isDirectory: Bool
    /// File lock bit (`filFlags` bit 0, `0x01`).
    public let isLocked: Bool
    /// Immediate child count (`dirVal` valence) for directories; `0` for files.
    public let offspringCount: UInt16
    /// Logical byte length of the data fork (`filLgLen`).
    public let dataForkLength: Int64
    /// Logical byte length of the resource fork (`filRLgLen`).
    public let resourceForkLength: Int64
    /// Creation timestamp (`dirCrDat` / `filCrDat`, converted from 1904 Mac epoch).
    public let creationDate: Date?
    /// Last modification timestamp (`dirMdDat` / `filMdDat`, converted from 1904 Mac epoch).
    public let modificationDate: Date?
    /// Last backup timestamp (`dirBkDat` at `cdrDirRec + 18` / `filBkDat` at `cdrFilRec + 52`,
    /// converted from 1904 Mac epoch; `nil` when `0` = never backed up; *Inside Macintosh: Files* pp. 2-72..2-73).
    public let backupDate: Date?
    /// 32-byte Classic Mac FinderInfo (`DInfo`+`DXInfo` for folders; `FInfo`+`FXInfo` for files).
    public let finderInfo: FinderInfo
    /// First up-to-three inline data fork extents (`filExtRec`); additional extents reside in the Extents Overflow B-Tree.
    public let dataExtents: [HFSExtentDescriptor]
    /// First up-to-three inline resource fork extents (`filRExtRec`); additional extents reside in the Extents Overflow B-Tree.
    public let resourceExtents: [HFSExtentDescriptor]

    /// Initialize a parsed HFS catalog item.
    public init(
        nodeID: UInt32,
        parentID: UInt32,
        name: String,
        isDirectory: Bool,
        isLocked: Bool,
        offspringCount: UInt16,
        dataForkLength: Int64,
        resourceForkLength: Int64,
        creationDate: Date?,
        modificationDate: Date?,
        backupDate: Date? = nil,
        finderInfo: FinderInfo,
        dataExtents: [HFSExtentDescriptor],
        resourceExtents: [HFSExtentDescriptor]
    ) {
        self.nodeID = nodeID
        self.parentID = parentID
        self.name = name
        self.isDirectory = isDirectory
        self.isLocked = isLocked
        self.offspringCount = offspringCount
        self.dataForkLength = dataForkLength
        self.resourceForkLength = resourceForkLength
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.backupDate = backupDate
        self.finderInfo = finderInfo
        self.dataExtents = dataExtents
        self.resourceExtents = resourceExtents
    }

    /// Memberwise equality comparing raw 32-byte `FinderInfo` bytes along with all catalog fields.
    public static func == (lhs: HFSCatalogItem, rhs: HFSCatalogItem) -> Bool {
        lhs.nodeID == rhs.nodeID
            && lhs.parentID == rhs.parentID
            && lhs.name == rhs.name
            && lhs.isDirectory == rhs.isDirectory
            && lhs.isLocked == rhs.isLocked
            && lhs.offspringCount == rhs.offspringCount
            && lhs.dataForkLength == rhs.dataForkLength
            && lhs.resourceForkLength == rhs.resourceForkLength
            && lhs.creationDate == rhs.creationDate
            && lhs.modificationDate == rhs.modificationDate
            && lhs.backupDate == rhs.backupDate
            && lhs.finderInfo.data == rhs.finderInfo.data
            && lhs.dataExtents == rhs.dataExtents
            && lhs.resourceExtents == rhs.resourceExtents
    }
}

/// Read-only Classic Mac HFS (Hierarchical File System) volume parser.
///
/// Authoritative specifications:
/// - Apple Computer, *Inside Macintosh: Files* (1992), Chapter 2 (*File Manager — Data Organization
///   on Volumes*): Master Directory Block (pp. 2-58..2-62), B-Tree Organization & Node Descriptors
///   (pp. 2-65..2-70), Catalog File Records (pp. 2-70..2-75), Extents Overflow File (pp. 2-75..2-77).
/// - Apple Computer, *Disk Copy 4.2 Image Format Specification* (1991): 84-byte header, magic `0x0100`,
///   and 32-bit ROR-1 word checksum.
/// - Apple Computer, *Inside Macintosh: Devices* (1994), Chapter 3 (*SCSI Manager — Driver Descriptor
///   Record and Partition Map*, pp. 3-12..3-16).
///
/// ### Classic HFS Volume On-Disk Layout
/// ```
/// Sector 0..1   (0x0000..0x03FF)  Boot blocks (1024 bytes)
/// Sector 2      (0x0400..0x05FF)  Master Directory Block (MDB, signature 'BD' = 0x4244)
/// Sector 3..N   (drVBMSt)         Volume Allocation Bitmap
/// Sector drAlBlSt..               Allocation Blocks (each drAlBlkSiz bytes, multiple of 512)
///   ├─ Extents Overflow B-Tree    (CNID 3, extents in MDB drXTExtRec)
///   ├─ Catalog B-Tree             (CNID 4, extents in MDB drCTExtRec + overflow)
///   └─ File data & resource forks (inline 3 extents + Extents Overflow B-Tree chaining)
/// ```
public struct HFSVolume: Sendable {
    /// Fixed CNID of the HFS root directory (`fsRtDirID = 2`).
    public static let rootDirectoryID: UInt32 = 2
    /// Fixed CNID of the Extents Overflow B-Tree file (`fsExtFileID = 3`).
    public static let extentsFileID: UInt32 = 3
    /// Fixed CNID of the Catalog B-Tree file (`fsCatFileID = 4`).
    public static let catalogFileID: UInt32 = 4

    /// Classic HFS Master Directory Block signature `'BD'` (`0x4244`).
    private static let hfsSignature: UInt16 = 0x4244
    /// HFS+ volume header signature `'H+'` (`0x482B`, explicitly diagnosed as unsupported).
    private static let hfsPlusSignature: UInt16 = 0x482B
    /// HFSX case-sensitive volume signature `'HX'` (`0x4858`, explicitly diagnosed as unsupported).
    private static let hfsXSignature: UInt16 = 0x4858
    /// Original 1984 400K Macintosh File System (MFS) signature (`0xD2D7`).
    private static let mfsSignature: UInt16 = 0xD2D7
    /// Disk Copy 4.2 private format signature (`0x0100` at header offset `82..83`).
    private static let dc42PrivateMagic: UInt16 = 0x0100
    /// Apple Partition Map Driver Descriptor Record signature `'ER'` (`0x4552` at block 0).
    private static let apmDriverMagic: UInt16 = 0x4552
    /// Apple Partition Map entry signature `'PM'` (`0x504D` at blocks 1..N).
    private static let apmPartitionMagic: UInt16 = 0x504D
    /// macOS UDIF (`.dmg`) 512-byte trailer magic `'koly'` (`0x6B6F6C79`).
    private static let udifTrailerMagic: UInt32 = 0x6B6F_6C79

    /// Supported classic Mac disk image file extensions (lowercase, without leading dot).
    public static let supportedFileExtensions: Set<String> = [
        "dsk", "img", "iso", "toast", "hda", "smi", "hfv",
    ]

    /// Returns `true` when `filenameOrPath` ends with a recognized classic Mac disk image extension
    /// (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`, `.hfv`).
    public static func isDiskImageFilename(_ filenameOrPath: String) -> Bool {
        let lower = filenameOrPath.lowercased()
        guard let dot = lower.lastIndex(of: ".") else { return false }
        let ext = String(lower[lower.index(after: dot)...])
        return supportedFileExtensions.contains(ext)
    }

    /// Detected outer disk image wrapper (Raw HFS, Disk Copy 4.2, Apple Partition Map, or Disk Copy 6 NDIF).
    public let containerFormat: HFSDiskImageContainer
    /// Volume name from MDB `drVN` (MacRoman, up to 27 bytes).
    public let volumeName: String
    /// Volume creation date from MDB `drCrDate`.
    public let creationDate: Date?
    /// Volume last-modification date from MDB `drLsMod`.
    public let modificationDate: Date?
    /// Volume last-backup date from MDB `drVolBkUp` (offset `+64`; `nil` when `0` = never backed up;
    /// *Inside Macintosh: Files* Ch. 2 p. 2-61).
    public let backupDate: Date?
    /// CNID of the blessed System Folder from MDB `drFndrInfo[0]` (offset `+92`, `0` if none;
    /// *Inside Macintosh: Files* Ch. 2 p. 2-61).
    public let blessedDirectoryID: UInt32
    /// Raw 32-byte MDB Finder info (`drFndrInfo[0..7]` at offset `+92..+123`).
    public let volumeFinderInfo: Data
    /// Allocation block size in bytes (`drAlBlkSiz`, always a positive multiple of 512).
    public let allocationBlockSize: UInt32
    /// Total allocation blocks on the volume (`drNmAlBlks`).
    public let totalAllocationBlocks: UInt16
    /// Free allocation blocks reported by the MDB (`drFreeBks`).
    public let freeAllocationBlocks: UInt16
    /// Starting 512-byte sector index of allocation block 0 (`drAlBlSt`).
    public let firstAllocationBlockSector: UInt16
    /// Disk Copy 4.2 checksum verification result (`nil` for non-DC42 images or zero stored checksum).
    public let diskCopyChecksumValid: Bool?

    /// Total volume capacity in bytes (`totalAllocationBlocks * allocationBlockSize`).
    public var totalBytes: Int64 {
        Int64(totalAllocationBlocks) * Int64(allocationBlockSize)
    }

    /// Available free space in bytes (`freeAllocationBlocks * allocationBlockSize`).
    public var freeBytes: Int64 {
        Int64(freeAllocationBlocks) * Int64(allocationBlockSize)
    }

    private let volumeData: Data
    private let itemsByParent: [UInt32: [HFSCatalogItem]]
    private let itemsByID: [UInt32: HFSCatalogItem]

    /// Lookup key for the HFS Extents Overflow B-Tree (`ExtKeyRec`: forkType, fileID, startFABN).
    private struct OverflowKey: Hashable {
        let fileID: UInt32
        let forkType: UInt8 // 0x00 = data fork, 0xFF = resource fork
        let startFABN: UInt16
    }
    private let overflowExtents: [OverflowKey: [HFSExtentDescriptor]]

    // MARK: - Detection

    /// Quick detection check returning `true` if `data` unwraps to a supported Classic HFS volume.
    public static func isSupportedDiskImage(_ data: Data) -> Bool {
        return isSupportedDiskImage(dataFork: data, resourceFork: nil)
    }

    /// Quick detection check returning `true` if `(dataFork, resourceFork)` unwraps to a supported
    /// Classic HFS volume (Raw HFS, Disk Copy 4.2, Apple Partition Map, or Disk Copy 6.x NDIF `'bcem'`).
    ///
    /// Supplying `resourceFork` enables detection of Disk Copy 6.x NDIF `.img` / `.smi` images whose
    /// `'bcem'` chunk map resides in the Classic Mac resource fork (`docs/reverse-engineering/08-archives-media.md` §3.2).
    ///
    /// NDIF images are recognised from a well-formed `'bcem'` chunk map alone, without expanding the
    /// image (up to 256 MiB). Whether the expanded image holds a Classic HFS volume is therefore
    /// only known once ``parse(dataFork:resourceFork:)`` runs.
    public static func isSupportedDiskImage(dataFork: Data, resourceFork: Data?) -> Bool {
        (try? probe(dataFork: dataFork, resourceFork: resourceFork)) ?? false
    }

    /// Whether the data holds a disk image, as far as the check goes. Throws why it can't be read if it is one.
    private static func probe(dataFork: Data, resourceFork: Data?) throws -> Bool {
        if let resourceFork, !resourceFork.isEmpty, try parseNDIFChunkMap(resourceFork: resourceFork) != nil {
            return true
        }
        return try unwrapVolumeData(dataFork, resourceFork: resourceFork) != nil
    }

    /// Whether the data is a disk image, also one that ``parse(dataFork:resourceFork:)`` refuses because it is damaged
    /// or has another file system. The error of `parse` then tells the reason.
    public static func isDiskImage(dataFork: Data, resourceFork: Data?) -> Bool {
        do {
            return try probe(dataFork: dataFork, resourceFork: resourceFork)
        } catch {
            return true
        }
    }

    /// Number of bytes ``parse(dataFork:resourceFork:)`` will allocate to expand a Disk Copy 6.x NDIF
    /// image, read from its `'bcem'` header, or `nil` when `resourceFork` carries no NDIF chunk map.
    ///
    /// Lets ``ClassicMacUnpacker`` charge the expansion to its byte budget before it happens.
    /// - Throws: ``ClassicMacArchiveError`` when the chunk map is malformed or unsupported.
    static func ndifExpandedByteCount(resourceFork: Data?) throws -> Int? {
        guard let resourceFork, !resourceFork.isEmpty else { return nil }
        return try parseNDIFChunkMap(resourceFork: resourceFork).map { $0.totalBlocks * 512 }
    }

    // MARK: - Parsing

    /// Parse a Classic Mac HFS disk image (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`,
    /// Disk Copy 4.2, APM, or MacBinary-wrapped NDIF/HFS).
    ///
    /// Unwraps the outer container, validates the Master Directory Block (`'BD'` at offset `1024`),
    /// reads and indexes the Extents Overflow B-Tree (CNID 3), and traverses all leaf nodes of the
    /// Catalog B-Tree (CNID 4) to build the complete in-memory directory hierarchy.
    ///
    /// - Throws: ``ClassicMacArchiveError/unsupportedDiskImageFormat(_:)`` for HFS+/MFS/UDIF or
    ///   unrecognized containers, or ``ClassicMacArchiveError/truncatedData(_:)`` /
    ///   ``ClassicMacArchiveError/corruptedStructure(_:)`` on malformed B-Tree structures.
    public static func parse(_ data: Data) throws -> HFSVolume {
        try parse(dataFork: data, resourceFork: nil)
    }

    /// Parse a Classic Mac HFS disk image supplying both its data fork and optional resource fork.
    ///
    /// Supplying `resourceFork` enables transparent decoding of Apple Disk Copy 6.x NDIF images
    /// whose `'bcem'` chunk map lives in the resource fork (`DRVR 0 .HDI` / `Disk_Copy_6.3.2.pef`,
    /// `docs/reverse-engineering/08-archives-media.md` §3.2).
    public static func parse(dataFork: Data, resourceFork: Data?) throws -> HFSVolume {
        guard let (volumeSlice, container, dc42Valid) = try unwrapVolumeData(dataFork, resourceFork: resourceFork) else {
            throw ClassicMacArchiveError.unsupportedDiskImageFormat(
                "No Classic HFS volume found (checked Raw HFS, Disk Copy 4.2, and Apple Partition Map)"
            )
        }

        // Master Directory Block (MDB) begins at logical sector 2 (byte offset 1024).
        let mdbOffset = 1024
        guard volumeSlice.count >= mdbOffset + 162 else {
            throw ClassicMacArchiveError.truncatedData("HFS volume too small to contain Master Directory Block")
        }

        let sig = volumeSlice.readUInt16(at: mdbOffset)
        guard sig == hfsSignature else {
            if sig == hfsPlusSignature || sig == hfsXSignature {
                throw ClassicMacArchiveError.unsupportedDiskImageFormat("HFS+ / HFSX volumes are not supported; only Classic HFS ('BD') volumes are supported")
            }
            if sig == mfsSignature {
                throw ClassicMacArchiveError.unsupportedDiskImageFormat("MFS (Macintosh File System 400K) volumes are not supported")
            }
            throw ClassicMacArchiveError.unsupportedDiskImageFormat("Expected HFS MDB signature 'BD' (0x4244), found 0x\(String(sig, radix: 16, uppercase: true))")
        }
        // The files are in the volume inside, which can't be read.
        guard !isHFSPlusWrapper(volumeSlice) else {
            throw ClassicMacArchiveError.unsupportedDiskImageFormat("HFS+ / HFSX volumes are not supported; only Classic HFS ('BD') volumes are supported")
        }

        // MDB fields (Inside Macintosh: Files, pp. 2-59..2-62):
        // +2 drCrDate, +6 drLsMod, +18 drNmAlBlks, +20 drAlBlkSiz, +28 drAlBlSt, +34 drFreeBks,
        // +64 drVolBkUp (last backup date), +92..+123 drFndrInfo (32B; [0] = blessed System Folder CNID)
        let creationDate = ClassicMacDate.date(fromMacTimestamp: volumeSlice.readUInt32(at: mdbOffset + 2))
        let modificationDate = ClassicMacDate.date(fromMacTimestamp: volumeSlice.readUInt32(at: mdbOffset + 6))
        let totalAlBlks = volumeSlice.readUInt16(at: mdbOffset + 18)
        let alBlkSiz = volumeSlice.readUInt32(at: mdbOffset + 20)
        let alBlSt = volumeSlice.readUInt16(at: mdbOffset + 28)
        let freeAlBlks = volumeSlice.readUInt16(at: mdbOffset + 34)
        let backupDate = ClassicMacDate.date(fromMacTimestamp: volumeSlice.readUInt32(at: mdbOffset + 64))
        let volumeFinderInfo = volumeSlice.safeSubdata(offset: mdbOffset + 92, length: 32) ?? Data(count: 32)
        let blessedDirectoryID = volumeSlice.readUInt32(at: mdbOffset + 92)

        guard alBlkSiz >= 512 && (alBlkSiz % 512 == 0) else {
            throw ClassicMacArchiveError.corruptedStructure("Invalid HFS allocation block size \(alBlkSiz)")
        }

        // +36 drVN: 1-byte length (1..27) + MacRoman volume name
        let volNameLen = min(27, Int(volumeSlice.byte(at: mdbOffset + 36) ?? 0))
        let volNameData = volumeSlice.safeSubdata(offset: mdbOffset + 37, length: volNameLen) ?? Data()
        let decodedVolName = MacRomanCodec.decode(volNameData) ?? "Untitled"
        let volumeName = decodedVolName.isEmpty ? "Untitled" : decodedVolName

        // +130 drXTFlSize / +134 drXTExtRec (Extents Overflow B-Tree)
        // +146 drCTFlSize / +150 drCTExtRec (Catalog B-Tree)
        let xtFileSize = volumeSlice.readLength(at: mdbOffset + 130)
        let xtExtents = parseExtentRecord(volumeSlice, at: mdbOffset + 134)
        let ctFileSize = volumeSlice.readLength(at: mdbOffset + 146)
        let ctExtents = parseExtentRecord(volumeSlice, at: mdbOffset + 150)

        // 1. Parse Extents Overflow B-Tree (CNID 3) first so fragmented Catalog files (CNID 4) also chain cleanly.
        let xtData = try readForkData(
            from: volumeSlice,
            firstAllocSector: alBlSt,
            allocBlockSize: alBlkSiz,
            logicalLength: xtFileSize,
            initialExtents: xtExtents,
            fileID: extentsFileID,
            forkType: 0x00,
            overflowMap: [:]
        )
        let overflowMap = try parseExtentsOverflowBTree(xtData)

        // 2. Read & traverse Catalog B-Tree (CNID 4) leaf chain.
        let ctData = try readForkData(
            from: volumeSlice,
            firstAllocSector: alBlSt,
            allocBlockSize: alBlkSiz,
            logicalLength: ctFileSize,
            initialExtents: ctExtents,
            fileID: catalogFileID,
            forkType: 0x00,
            overflowMap: overflowMap
        )
        let catalogItems = try parseCatalogBTree(ctData)

        var byParent: [UInt32: [HFSCatalogItem]] = [:]
        var byID: [UInt32: HFSCatalogItem] = [:]
        for item in catalogItems {
            byParent[item.parentID, default: []].append(item)
            byID[item.nodeID] = item
        }

        return HFSVolume(
            containerFormat: container,
            volumeName: volumeName,
            creationDate: creationDate,
            modificationDate: modificationDate,
            backupDate: backupDate,
            blessedDirectoryID: blessedDirectoryID,
            volumeFinderInfo: volumeFinderInfo,
            allocationBlockSize: alBlkSiz,
            totalAllocationBlocks: totalAlBlks,
            freeAllocationBlocks: freeAlBlks,
            firstAllocationBlockSector: alBlSt,
            diskCopyChecksumValid: dc42Valid,
            volumeData: volumeSlice,
            itemsByParent: byParent,
            itemsByID: byID,
            overflowExtents: overflowMap
        )
    }

    #if !os(WASI)
    /// Parse a Classic Mac HFS disk image from a local file URL using memory-mapped I/O where safe.
    ///
    /// Automatically checks for an accompanying resource fork (macOS `..namedfork/rsrc` or
    /// RFC 1740 AppleDouble `._<filename>` sidecar) so Disk Copy 6.x NDIF `.img`/`.smi` files
    /// carrying a `'bcem'` chunk map decompress transparently alongside raw `.dsk`/`.iso`/`.toast`/`.hda`
    /// and Disk Copy 4.2 images.
    public static func parse(fileURL: URL) throws -> HFSVolume {
        let dataFork = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        let resourceFork = loadCompanionResourceFork(for: fileURL)
        return try parse(dataFork: dataFork, resourceFork: resourceFork)
    }

    /// Read a companion resource fork for `fileURL` from macOS `..namedfork/rsrc` or an
    /// AppleDouble `._<name>` sidecar if present and non-empty.
    private static func loadCompanionResourceFork(for fileURL: URL) -> Data? {
        #if os(macOS)
        let namedForkURL = URL(fileURLWithPath: fileURL.path + "/..namedfork/rsrc")
        if let rsrc = try? Data(contentsOf: namedForkURL), !rsrc.isEmpty {
            return rsrc
        }
        #endif
        let sidecarURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent("._" + fileURL.lastPathComponent)
        if let sidecarData = try? Data(contentsOf: sidecarURL),
           let parsed = AppleDouble.parse(sidecarData),
           let rsrc = parsed.resourceFork,
           !rsrc.isEmpty {
            return rsrc
        }
        return nil
    }
    #endif

    // MARK: - Querying & Extracting

    /// List all immediate child files and folders of `directoryID` (defaults to root `CNID 2`).
    public func contents(ofDirectoryID directoryID: UInt32 = HFSVolume.rootDirectoryID) -> [HFSCatalogItem] {
        return itemsByParent[directoryID] ?? []
    }

    /// Why ``item(at:)`` or ``directoryID(at:)`` found nothing.
    public enum LookupError: Error, LocalizedError, Equatable {
        case emptyPath
        case notFound(name: String)
        case notAFolder(name: String)

        public var errorDescription: String? {
            switch self {
            case .emptyPath: "Name an item inside the disk image."
            case .notFound(let name): "'\(name)' was not found in the disk image."
            case .notAFolder(let name): "'\(name)' in the disk image is a file, not a folder."
            }
        }
    }

    /// The item reached from the volume root by the exact `names`. HFS names ignore case
    /// (*Inside Macintosh: Files*, Ch. 2).
    public func item(at names: [String]) throws(LookupError) -> HFSCatalogItem {
        guard let last = names.last else { throw .emptyPath }
        let parent = try directoryID(at: names.dropLast())
        guard let item = child(named: last, of: parent) else { throw .notFound(name: last) }
        return item
    }

    /// The Catalog Node ID of the folder reached from the volume root by the exact `names`.
    public func directoryID(at names: some Sequence<String>) throws(LookupError) -> UInt32 {
        var directoryID = HFSVolume.rootDirectoryID
        for name in names {
            guard let folder = child(named: name, of: directoryID) else { throw .notFound(name: name) }
            guard folder.isDirectory else { throw .notAFolder(name: name) }
            directoryID = folder.nodeID
        }
        return directoryID
    }

    private func child(named name: String, of directoryID: UInt32) -> HFSCatalogItem? {
        // `caseInsensitiveCompare` is not available in the browser build.
        let name = name.lowercased()
        return contents(ofDirectoryID: directoryID).first { $0.name.lowercased() == name }
    }

    /// Look up a single catalog item by its Catalog Node ID (`CNID`).
    public func item(nodeID: UInt32) -> HFSCatalogItem? {
        return itemsByID[nodeID]
    }

    /// Return all parsed catalog items across the entire volume.
    public var allItems: [HFSCatalogItem] {
        return Array(itemsByID.values)
    }

    /// Read the complete data fork of an HFS file, chaining through the Extents Overflow B-Tree if fragmented.
    public func readDataFork(of item: HFSCatalogItem) throws -> Data {
        guard !item.isDirectory else { return Data() }
        return try Self.readForkData(
            from: volumeData,
            firstAllocSector: firstAllocationBlockSector,
            allocBlockSize: allocationBlockSize,
            logicalLength: Int(clamping: item.dataForkLength),
            initialExtents: item.dataExtents,
            fileID: item.nodeID,
            forkType: 0x00,
            overflowMap: overflowExtents
        )
    }

    /// Read a byte range `[offset, offset + length)` from an HFS file's data fork without
    /// materializing the entire fork in memory.
    ///
    /// Walks only the allocation extents overlapping `[offset, min(logicalLength, offset + length))`
    /// (chaining through the Extents Overflow B-Tree when needed), returning an empty `Data` when
    /// `offset >= item.dataForkLength` or `length <= 0`.
    public func readDataFork(of item: HFSCatalogItem, offset: Int64, length: Int) throws -> Data {
        guard !item.isDirectory else { return Data() }
        return try Self.readForkRange(
            from: volumeData,
            firstAllocSector: firstAllocationBlockSector,
            allocBlockSize: allocationBlockSize,
            logicalLength: Int(clamping: item.dataForkLength),
            initialExtents: item.dataExtents,
            fileID: item.nodeID,
            forkType: 0x00,
            overflowMap: overflowExtents,
            offset: offset,
            length: length
        )
    }

    /// Read the complete resource fork of an HFS file, chaining through the Extents Overflow B-Tree if fragmented.
    public func readResourceFork(of item: HFSCatalogItem) throws -> Data {
        guard !item.isDirectory else { return Data() }
        return try Self.readForkData(
            from: volumeData,
            firstAllocSector: firstAllocationBlockSector,
            allocBlockSize: allocationBlockSize,
            logicalLength: Int(clamping: item.resourceForkLength),
            initialExtents: item.resourceExtents,
            fileID: item.nodeID,
            forkType: 0xFF,
            overflowMap: overflowExtents
        )
    }

    /// Read a byte range `[offset, offset + length)` from an HFS file's resource fork without
    /// materializing the entire fork in memory.
    public func readResourceFork(of item: HFSCatalogItem, offset: Int64, length: Int) throws -> Data {
        guard !item.isDirectory else { return Data() }
        return try Self.readForkRange(
            from: volumeData,
            firstAllocSector: firstAllocationBlockSector,
            allocBlockSize: allocationBlockSize,
            logicalLength: Int(clamping: item.resourceForkLength),
            initialExtents: item.resourceExtents,
            fileID: item.nodeID,
            forkType: 0xFF,
            overflowMap: overflowExtents,
            offset: offset,
            length: length
        )
    }

    /// Extract a file from the HFS volume as a `ClassicMacFile` with both forks and FinderInfo intact.
    public func extractFile(_ item: HFSCatalogItem) throws -> ClassicMacFile {
        guard !item.isDirectory else {
            throw ClassicMacArchiveError.invalidFormat("Cannot extract directory '\(item.name)' as a file")
        }
        let dataFork = try readDataFork(of: item)
        let resourceFork = try readResourceFork(of: item)
        return ClassicMacFile(
            filename: item.name,
            fileType: item.finderInfo.fileType,
            creator: item.finderInfo.creator,
            finderFlags: item.finderInfo.finderFlags,
            location: item.finderInfo.location,
            folderID: item.finderInfo.reservedFolder,
            isProtected: item.isLocked,
            scriptCode: item.finderInfo.scriptCode,
            extendedFlags: item.finderInfo.extendedFlags,
            creationDate: item.creationDate,
            modificationDate: item.modificationDate,
            dataFork: dataFork,
            resourceFork: resourceFork
        )
    }

    /// What may be copied out of the volume in one go. See ``ExtractionAllowance``.
    public var extractionAllowance: ExtractionAllowance {
        ExtractionAllowance(volumeName: volumeName, remainingBytes: Int64(volumeData.count))
    }

    /// Ends an extraction that copies more than the disk image can hold.
    ///
    /// On a real volume every file has its own blocks, and every item its own catalog record, so all of them together
    /// fit in the image. A crafted one can give thousands of files the same blocks, or a folder itself as contents.
    public struct ExtractionAllowance: Sendable {
        fileprivate let volumeName: String
        fileprivate var remainingBytes: Int64

        /// Smallest catalog record: a folder's, without its key (`cdrDirRec`, *Inside Macintosh: Files*, p. 2-72).
        private static let recordBytes: Int64 = 70

        /// Count `item`, a file or a folder without its contents, before it is copied.
        public mutating func charge(_ item: HFSCatalogItem) throws {
            // The sizes come from 32-bit fields, so this can't overflow.
            remainingBytes -= item.dataForkLength + item.resourceForkLength + Self.recordBytes
            guard remainingBytes >= 0 else {
                throw ClassicMacArchiveError.corruptedStructure(
                    "The items on '\(volumeName)' are larger than the disk image itself"
                )
            }
        }
    }

    // MARK: - Container Unwrapping

    /// Most MacBinary wrappers removed around one disk image.
    ///
    /// A MacBinary file holds one complete file, so a real `.img.bin` has one wrapper; two also covers
    /// an image that was accidentally encoded twice in transfer. Without a cap, each 128-byte header in
    /// a crafted file costs a stack frame plus a copy of all remaining bytes.
    private static let maxMacBinaryWrappers = 2

    /// Unwrap Disk Copy 6 NDIF (`bcem`), Disk Copy 4.2, raw HFS, Apple Partition Map, or
    /// MacBinary containers to locate the HFS volume slice.
    ///
    /// - Parameter macBinaryDepth: MacBinary wrappers already removed (see ``maxMacBinaryWrappers``).
    /// - Returns: `nil` when nothing in the data looks like a disk image.
    /// - Throws: Why a disk image can't be read.
    private static func unwrapVolumeData(
        _ data: Data,
        resourceFork: Data? = nil,
        macBinaryDepth: Int = 0
    ) throws -> (Data, HFSDiskImageContainer, Bool?)? {
        // 0. Disk Copy 6.x NDIF ('bcem' chunk map in resource fork + data fork;
        //    verified against Disk Copy 6.3.2 DRVR 0 .HDI & Disk_Copy_6.3.2.pef, 08-archives-media.md §3.2).
        if let rsrc = resourceFork, !rsrc.isEmpty,
           let ndifPayload = try decodeNDIFIfPresent(dataFork: data, resourceFork: rsrc) {
            if ndifPayload.count >= 1536 && ndifPayload.readUInt16(at: 1024) == hfsSignature {
                return (ndifPayload, .ndif, nil)
            }
            if let apmSlice = try findAPMHFSPartition(in: ndifPayload) {
                return (apmSlice, .ndif, nil)
            }
            throw ClassicMacArchiveError.unsupportedDiskImageFormat(
                "NDIF image does not contain a Classic HFS ('BD') volume"
            )
        }

        // Diagnose modern UDIF (.dmg) images via their 512-byte 'koly' trailer.
        if data.count >= 512 && data.readUInt32(at: data.count - 512) == udifTrailerMagic {
            throw ClassicMacArchiveError.unsupportedDiskImageFormat(
                "Compressed UDIF (.dmg) images are not supported; use raw HFS (.dsk/.img/.iso/.toast/.hda), Disk Copy 4.2, NDIF, or uncompressed APM images"
            )
        }

        // 1. Disk Copy 4.2: 84-byte header (Apple Disk Copy 4.2 CODE 1, SHA-256 a22b8d1f...,
        //    FUN_00000566, FUN_000008ea, FUN_00001c5c):
        //    +0 nameLen (1..63), +64 dataSize, +68 tagSize, +72 dataChecksum, +76 tagChecksum, +82 magic 0x0100.
        if data.count >= 84 + 1536,
           let nameLen = data.byte(at: 0), nameLen >= 1, nameLen <= 63,
           data.readUInt16(at: 82) == dc42PrivateMagic {
            let dataSize = data.readLength(at: 64)
            let tagSize = data.readLength(at: 68)
            if dataSize >= 1536,
               let payload = data.safeSubdata(offset: 84, length: dataSize) {
                let storedChecksum = data.readUInt32(at: 72)
                var checksumValid: Bool?
                if storedChecksum != 0 {
                    let actualChecksum = ClassicMacCRC.diskCopy42Checksum(payload)
                    guard actualChecksum == storedChecksum else {
                        throw ClassicMacArchiveError.checksumMismatch(
                            context: "Disk Copy 4.2 data payload",
                            expected: storedChecksum,
                            actual: actualChecksum
                        )
                    }
                    checksumValid = true
                }

                // Disk Copy 4.2 tag checksum quirk (CODE 1 FUN_00000566 / FUN_000008ea):
                // tagChecksum (+76) is computed over (tagPtr + 12, tagSize - 12), skipping sector 0's 12-byte tag!
                let storedTagChecksum = data.readUInt32(at: 76)
                if tagSize > 12 && storedTagChecksum != 0 {
                    guard tagSize <= data.count - 84 - dataSize,
                          let tagPayload = data.safeSubdata(offset: 84 + dataSize + 12, length: tagSize - 12) else {
                        throw ClassicMacArchiveError.truncatedData(
                            "Disk Copy 4.2 tag payload truncated (expected \(tagSize) tag bytes)"
                        )
                    }
                    let actualTagChecksum = ClassicMacCRC.diskCopy42Checksum(tagPayload)
                    guard actualTagChecksum == storedTagChecksum else {
                        throw ClassicMacArchiveError.checksumMismatch(
                            context: "Disk Copy 4.2 tag payload",
                            expected: storedTagChecksum,
                            actual: actualTagChecksum
                        )
                    }
                    if checksumValid == nil {
                        checksumValid = true
                    }
                }

                if payload.readUInt16(at: 1024) == hfsSignature {
                    return (payload, .diskCopy42, checksumValid)
                }
                if let apmSlice = try findAPMHFSPartition(in: payload) {
                    return (apmSlice, .diskCopy42, checksumValid)
                }
                try refuseOtherFileSystems(payload)
            }
        }

        // 2. Raw HFS volume ('BD' MDB signature directly at byte offset 1024).
        if data.count >= 1536 && data.readUInt16(at: 1024) == hfsSignature {
            return (data, .rawHFS, nil)
        }

        // 3. Apple Partition Map (.img / .dsk / .smi partitioned disk image).
        if let apmSlice = try findAPMHFSPartition(in: data) {
            return (apmSlice, .applePartitionMap, nil)
        }

        // 4. Transparently unwrap MacBinary-encoded disk images (e.g., .img.bin / .smi.bin),
        //    preserving BOTH data fork and resource fork so MacBinary-wrapped NDIF ('bcem') images decode!
        if macBinaryDepth < maxMacBinaryWrappers,
           MacBinary.detectVersion(data) != nil,
           let decoded = try? MacBinary.decode(data),
           !decoded.dataFork.isEmpty {
            let macBinRsrc = decoded.resourceFork.isEmpty ? nil : decoded.resourceFork
            return try unwrapVolumeData(
                decoded.dataFork,
                resourceFork: macBinRsrc,
                macBinaryDepth: macBinaryDepth + 1
            )
        }

        // 5. Explicit diagnostics for HFS+/HFSX/MFS volumes at offset 1024.
        try refuseOtherFileSystems(data)
        return nil
    }

    /// Throws an error that names the file system if `volume` has one that can't be read.
    private static func refuseOtherFileSystems(_ volume: Data) throws {
        guard volume.count >= 1536 else { return }
        let sig = volume.readUInt16(at: 1024)
        if sig == hfsPlusSignature || sig == hfsXSignature {
            throw ClassicMacArchiveError.unsupportedDiskImageFormat(
                "HFS+ / HFSX volumes are not supported; only Classic HFS ('BD') volumes are supported"
            )
        }
        if sig == mfsSignature {
            throw ClassicMacArchiveError.unsupportedDiskImageFormat(
                "MFS (400K Macintosh File System) disk images are not supported"
            )
        }
    }

    /// Whether an HFS volume only surrounds an HFS Plus volume, as Mac OS 8.1 to 9.2 make them.
    ///
    /// Its Master Directory Block names the inner volume in `drEmbedSigWord` (`+124`, formerly `drVCSize`:
    /// Apple Technical Note TN1150, "HFS Wrapper"). The outer volume holds nothing but a text that says where the
    /// files have gone.
    private static func isHFSPlusWrapper(_ volume: Data) -> Bool {
        let inner = volume.readUInt16(at: 1024 + 124)
        return inner == hfsPlusSignature || inner == hfsXSignature
    }

    /// Scan an Apple Partition Map (*Inside Macintosh: Devices*, Ch. 3, pp. 3-12..3-16) for an `"Apple_HFS"` partition.
    private static func findAPMHFSPartition(in data: Data) throws -> Data? {
        guard data.count >= 1024 else { return nil }

        // Block 0: optional Driver Descriptor Record ('ER', sbBlkSize at offset +2, usually 512 or 2048).
        // Hybrid ISO-9660/HFS CD-ROMs (.iso / .toast) may leave block 0 zeroed with 'PM' at 512 or 2048.
        let blockSize: Int
        if data.readUInt16(at: 0) == apmDriverMagic {
            let declared = Int(data.readUInt16(at: 2))
            blockSize = (declared >= 512 && declared <= 4096 && declared % 512 == 0) ? declared : 512
        } else if data.readUInt16(at: 512) == apmPartitionMagic {
            blockSize = 512
        } else if data.count >= 4096 && data.readUInt16(at: 2048) == apmPartitionMagic {
            blockSize = 2048
        } else {
            return nil
        }

        guard data.count >= blockSize * 2,
              data.readUInt16(at: blockSize) == apmPartitionMagic else {
            return nil
        }

        // Partition map entry 1 offset +4: pmMapBlkCnt (total number of partition map entries).
        let mapCount = min(256, max(1, data.readLength(at: blockSize + 4)))
        var sawHFSPlus = false

        for i in 0..<mapCount {
            let entryOffset = blockSize * (i + 1)
            guard entryOffset + 80 <= data.count else { break }
            guard data.readUInt16(at: entryOffset) == apmPartitionMagic else { break }

            // +8 pmPyPartStart, +12 pmPartBlkCnt, +48..+79 pmPartType (NUL-terminated ASCII)
            let partStart = data.readLength(at: entryOffset + 8)
            let partCount = data.readLength(at: entryOffset + 12)
            guard let typeData = data.safeSubdata(offset: entryOffset + 48, length: 32) else { continue }
            let nulIdx = typeData.firstIndex(of: 0) ?? typeData.endIndex
            let partType = String(decoding: typeData[typeData.startIndex..<nulIdx], as: UTF8.self)

            // Reject block numbers past the image before multiplying, which could overflow a 32-bit `Int`.
            let imageBlocks = data.count / blockSize
            if partType == "Apple_HFS" || partType == "Apple_HFSX",
               partStart <= imageBlocks, partCount <= imageBlocks {
                let byteStart = partStart * blockSize
                let byteLen = partCount * blockSize
                if let slice = data.safeSubdata(offset: byteStart, length: byteLen), slice.count >= 1536 {
                    let sig = slice.readUInt16(at: 1024)
                    if sig == hfsSignature, !isHFSPlusWrapper(slice) {
                        return slice
                    } else if sig == hfsSignature || sig == hfsPlusSignature || sig == hfsXSignature {
                        sawHFSPlus = true
                    }
                }
            }
        }

        if sawHFSPlus {
            throw ClassicMacArchiveError.unsupportedDiskImageFormat(
                "Apple Partition Map contains an HFS+ partition; only Classic HFS ('BD') volumes are supported"
            )
        }
        return nil
    }

    // MARK: - Disk Copy 6.x NDIF ('bcem') Decoding

    /// One entry of an NDIF `'bcem'` chunk table (`docs/reverse-engineering/08-archives-media.md` §3.2).
    private struct NDIFChunk {
        /// First 512-byte output sector this chunk fills.
        let startBlock: Int
        /// Number of 512-byte output sectors this chunk fills.
        let blockCount: Int
        /// Encoding of the chunk (`0x00`, `0x02`, `0x81`, `0x83`, ...).
        let type: UInt8
        /// Offset of the stored bytes, relative to ``NDIFChunkMap/baseDataOffset``.
        let dataOffset: Int
        /// Number of stored bytes.
        let dataLength: Int
    }

    /// Validated NDIF `'bcem'` header and chunk table (`docs/reverse-engineering/08-archives-media.md` §3.2).
    private struct NDIFChunkMap {
        /// `'bcem'` format version (`2`, `10`, `11`, or `12`).
        let version: UInt16
        /// Size of the expanded image in 512-byte sectors.
        let totalBlocks: Int
        /// Base byte offset in the data fork added to every chunk's `dataOffset`.
        let baseDataOffset: Int
        /// Chunks in ascending, non-overlapping output order.
        let chunks: [NDIFChunk]
    }

    /// Read and validate the `'bcem'` chunk map of an Apple Disk Copy 6.x NDIF image without
    /// expanding any chunk; returns `nil` when `resourceFork` has no `'bcem'` resource.
    ///
    /// Verified directly against `Disk Copy 6.3.2` (`DRVR 0 .HDI` `FUN_00000782`/`FUN_00004d74`,
    /// `Disk_Copy_6.3.2.pef` `FUN_1005700c`, `hdi2_129.pef`, and `hdi2_131.pef` `FUN_100000f4`;
    /// documented in `docs/reverse-engineering/08-archives-media.md` §3.2):
    /// - `bcem` v2 (`0x0002`): 88-byte header, `numChunks` at `+0x54`, 8-byte chunk entries at `+0x58`.
    /// - `bcem` v10/v11/v12 (`0x000A..0x000C`): 128-byte header, `totalBlocks` at `+0x44`,
    ///   `dataForkOffset` at `+0x4C` (base byte offset added to every chunk's `dataOffset`),
    ///   `numChunks` at `+0x7C`, and 12-byte chunk entries at `+0x80`.
    /// - Supported chunk types: `0x00` (zero-fill), `0x02` (raw uncompressed), `0x81` (DART 16-bit
    ///   word RLE), `0x83` (Apple Data Compression / ADC, `version >= 11`), `0xFF` (end terminator).
    private static func parseNDIFChunkMap(resourceFork: Data) throws -> NDIFChunkMap? {
        guard let resources = ResourceFork.parse(resourceFork) else { return nil }
        let bcemType = ClassicMacFormats.FourCharCode("bcem")
        guard let bcemRes = resources.first(where: { $0.type == bcemType && $0.id == 128 })
            ?? resources.first(where: { $0.type == bcemType }) else {
            return nil
        }
        let bcem = bcemRes.data
        guard bcem.count >= 88 else {
            throw ClassicMacArchiveError.corruptedStructure("NDIF 'bcem' resource truncated (\(bcem.count) bytes)")
        }

        let version = bcem.readUInt16(at: 0)
        let totalBlocks: Int
        let baseDataOffset: Int
        var chunks: [NDIFChunk] = []

        switch version {
        case 0x0002:
            // v2: 88-byte header (+0x44 totalBlocks, +0x54 numChunks), 8-byte entries at +0x58
            totalBlocks = bcem.readLength(at: 0x44)
            baseDataOffset = 0
            let numChunks = bcem.readLength(at: 0x54)
            guard numChunks >= 2, numChunks <= (bcem.count - 0x58) / 8 else {
                throw ClassicMacArchiveError.corruptedStructure("NDIF 'bcem' v2 chunk table truncated")
            }
            for i in 0..<(numChunks - 1) {
                let off = 0x58 + i * 8
                let nextOff = off + 8
                let tag = bcem.readUInt32(at: off)
                let nextTag = bcem.readUInt32(at: nextOff)
                let chunkType = UInt8(tag & 0xFF)
                if chunkType == 0xFF { break }
                let startBlk = Int(tag >> 8)
                let endBlk = Int(nextTag >> 8)
                let curDataOff = bcem.readLength(at: off + 4)
                let nextDataOff = bcem.readLength(at: nextOff + 4)
                chunks.append(NDIFChunk(
                    startBlock: startBlk,
                    blockCount: max(0, endBlk - startBlk),
                    type: chunkType,
                    dataOffset: curDataOff,
                    dataLength: max(0, nextDataOff - curDataOff)
                ))
            }

        case 0x000A, 0x000B, 0x000C:
            // v10/v11/v12: 128-byte header (+0x44 totalBlocks, +0x4C dataForkOffset, +0x7C numChunks),
            // followed by 12-byte chunk entries at +0x80.
            guard bcem.count >= 0x80 else {
                throw ClassicMacArchiveError.corruptedStructure("NDIF 'bcem' v\(version) header truncated")
            }
            totalBlocks = bcem.readLength(at: 0x44)
            baseDataOffset = bcem.readLength(at: 0x4C)
            let segmentedFlag = bcem.readUInt32(at: 0x54)
            if segmentedFlag != 0 {
                throw ClassicMacArchiveError.unsupportedDiskImageFormat("Segmented Disk Copy 6 NDIF images are not supported")
            }
            let numChunks = bcem.readLength(at: 0x7C)
            guard numChunks >= 2, numChunks <= (bcem.count - 0x80) / 12 else {
                throw ClassicMacArchiveError.corruptedStructure("NDIF 'bcem' v\(version) chunk table truncated")
            }
            for i in 0..<(numChunks - 1) {
                let off = 0x80 + i * 12
                let nextOff = off + 12
                let tag = bcem.readUInt32(at: off)
                let nextTag = bcem.readUInt32(at: nextOff)
                let chunkType = UInt8(tag & 0xFF)
                if chunkType == 0xFF { break }
                let startBlk = Int(tag >> 8)
                let endBlk = Int(nextTag >> 8)
                let curDataOff = bcem.readLength(at: off + 4)
                let curDataLen = bcem.readLength(at: off + 8)
                chunks.append(NDIFChunk(
                    startBlock: startBlk,
                    blockCount: max(0, endBlk - startBlk),
                    type: chunkType,
                    dataOffset: curDataOff,
                    dataLength: curDataLen
                ))
            }

        default:
            throw ClassicMacArchiveError.unsupportedDiskImageFormat("Unsupported NDIF 'bcem' version \(version)")
        }

        // Guard against pathological allocations (256 MiB cap for in-memory NDIF decompression).
        guard totalBlocks > 0, totalBlocks <= 524_288 else {
            throw ClassicMacArchiveError.corruptedStructure("Invalid NDIF total block count \(totalBlocks)")
        }

        // Each chunk ends where the next one starts (§3.2), so start blocks never go backwards. Without
        // this check a crafted table can fill the same sectors thousands of times.
        var nextFreeBlock = 0
        for chunk in chunks where chunk.blockCount > 0 {
            guard chunk.startBlock >= nextFreeBlock else {
                throw ClassicMacArchiveError.corruptedStructure("NDIF chunks overlap at block \(chunk.startBlock)")
            }
            nextFreeBlock = chunk.startBlock + chunk.blockCount
            guard nextFreeBlock <= totalBlocks else {
                throw ClassicMacArchiveError.corruptedStructure("NDIF chunk block range exceeds totalBlocks")
            }
        }

        return NDIFChunkMap(
            version: version,
            totalBlocks: totalBlocks,
            baseDataOffset: baseDataOffset,
            chunks: chunks
        )
    }

    /// Expand an Apple Disk Copy 6.x NDIF image when `resourceFork` contains a `'bcem'` chunk map
    /// (see ``parseNDIFChunkMap(resourceFork:)`` for the layout and binary references).
    private static func decodeNDIFIfPresent(dataFork: Data, resourceFork: Data) throws -> Data? {
        guard let map = try parseNDIFChunkMap(resourceFork: resourceFork) else { return nil }
        let version = map.version
        let baseDataOffset = map.baseDataOffset

        // Compressed chunks normally occupy separate parts of the data fork, so together they read it
        // at most once. Four times leaves room for tools that let identical chunks share stored bytes,
        // and still stops thousands of chunks that each claim the whole fork.
        let compressedBytes = map.chunks.reduce(Int64(0)) { total, chunk in
            chunk.blockCount > 0 && (chunk.type & 0x80) != 0 ? total + Int64(chunk.dataLength) : total
        }
        guard compressedBytes <= Int64(dataFork.count) * 4 else {
            throw ClassicMacArchiveError.corruptedStructure(
                "NDIF chunks claim \(compressedBytes) compressed bytes from a \(dataFork.count)-byte data fork"
            )
        }

        var output = Data(count: map.totalBlocks * 512)

        for chunk in map.chunks {
            guard chunk.blockCount > 0 else { continue }
            let destStart = chunk.startBlock * 512
            let expectedBytes = chunk.blockCount * 512

            switch chunk.type {
            case 0x00:
                // Zero-fill: output buffer is already zero-initialized.
                continue

            case 0x02:
                // Uncompressed raw 512-byte sectors.
                let srcOffset = baseDataOffset.saturatingAdd(chunk.dataOffset)
                guard chunk.dataLength >= expectedBytes,
                      let rawSlice = dataFork.safeSubdata(offset: srcOffset, length: expectedBytes) else {
                    throw ClassicMacArchiveError.truncatedData("NDIF raw chunk truncated at offset \(srcOffset)")
                }
                output.replaceSubrange(destStart..<(destStart + expectedBytes), with: rawSlice)

            case 0x81:
                // DART 16-bit word RLE (hdi2_129.pef): signed 16-bit BE control word
                // (< 0: repeat next 16-bit word -count times; > 0: copy count literal 16-bit words).
                let srcOffset = baseDataOffset.saturatingAdd(chunk.dataOffset)
                guard let compressed = dataFork.safeSubdata(offset: srcOffset, length: chunk.dataLength) else {
                    throw ClassicMacArchiveError.truncatedData("NDIF DART RLE chunk truncated at offset \(srcOffset)")
                }
                let decoded = try decompressDARTRLE16(compressed, expectedLength: expectedBytes)
                output.replaceSubrange(destStart..<(destStart + decoded.count), with: decoded)

            case 0x83:
                // Apple Data Compression / ADC (hdi2_131.pef FUN_100000f4, requires bcem >= v11).
                guard version >= 0x000B else {
                    throw ClassicMacArchiveError.corruptedStructure("NDIF ADC chunk (0x83) requires bcem version >= 11")
                }
                let srcOffset = baseDataOffset.saturatingAdd(chunk.dataOffset)
                guard let compressed = dataFork.safeSubdata(offset: srcOffset, length: chunk.dataLength) else {
                    throw ClassicMacArchiveError.truncatedData("NDIF ADC chunk truncated at offset \(srcOffset)")
                }
                let decoded = try decompressADC(compressed, expectedLength: expectedBytes)
                output.replaceSubrange(destStart..<(destStart + decoded.count), with: decoded)

            case 0x80:
                throw ClassicMacArchiveError.unsupportedDiskImageFormat("NDIF KenCode (0x80) compressed chunks are not supported")

            case 0x82:
                throw ClassicMacArchiveError.unsupportedDiskImageFormat("NDIF DART LZHUF (0x82) compressed chunks are not supported")

            default:
                throw ClassicMacArchiveError.unsupportedDiskImageFormat("Unsupported NDIF chunk type 0x\(String(chunk.type, radix: 16, uppercase: true))")
            }
        }

        return output
    }

    /// Decompress an Apple Data Compression (ADC, NDIF chunk type `0x83`) stream.
    ///
    /// Verified against `Disk Copy 6.3.2` `hdi2_131.pef` (`FUN_100000f4`, `08-archives-media.md` §3.2):
    /// - `ctrl & 0x80 != 0`: copy `(ctrl & 0x7F) + 1` literal bytes (`1..128`).
    /// - `ctrl & 0x40 == 0`: 2-byte back-reference: `len = ((ctrl >> 2) & 0x0F) + 3` (`3..18`),
    ///   `offset = (((ctrl & 0x03) << 8) | nextByte) + 1` (`1..1024`).
    /// - `ctrl & 0x40 != 0`: 3-byte back-reference: `len = (ctrl & 0x3F) + 4` (`4..67`),
    ///   `offset = ((b1 << 8) | b2) + 1` (`1..65536`).
    static func decompressADC(_ input: Data, expectedLength: Int) throws -> Data {
        let bytes = [UInt8](input)
        var out: [UInt8] = []
        out.reserveCapacity(expectedLength)
        var pos = 0

        while pos < bytes.count && out.count < expectedLength {
            let ctrl = bytes[pos]
            pos += 1
            if (ctrl & 0x80) != 0 {
                let count = Int(ctrl & 0x7F) + 1
                guard pos + count <= bytes.count else {
                    throw ClassicMacArchiveError.truncatedData("ADC literal run exceeds chunk length")
                }
                let toCopy = min(count, expectedLength - out.count)
                out.append(contentsOf: bytes[pos..<(pos + toCopy)])
                pos += count
            } else if (ctrl & 0x40) == 0 {
                guard pos < bytes.count else {
                    throw ClassicMacArchiveError.truncatedData("ADC 2-byte match truncated")
                }
                let len = Int((ctrl >> 2) & 0x0F) + 3
                let offset = ((Int(ctrl & 0x03) << 8) | Int(bytes[pos])) + 1
                pos += 1
                guard offset <= out.count else {
                    throw ClassicMacArchiveError.corruptedStructure("ADC 2-byte match offset \(offset) exceeds output size \(out.count)")
                }
                for _ in 0..<min(len, expectedLength - out.count) {
                    out.append(out[out.count - offset])
                }
            } else {
                guard pos + 1 < bytes.count else {
                    throw ClassicMacArchiveError.truncatedData("ADC 3-byte match truncated")
                }
                let len = Int(ctrl & 0x3F) + 4
                let offset = ((Int(bytes[pos]) << 8) | Int(bytes[pos + 1])) + 1
                pos += 2
                guard offset <= out.count else {
                    throw ClassicMacArchiveError.corruptedStructure("ADC 3-byte match offset \(offset) exceeds output size \(out.count)")
                }
                for _ in 0..<min(len, expectedLength - out.count) {
                    out.append(out[out.count - offset])
                }
            }
        }
        // Also when the stream stops between two tokens: the rest of the sectors would read as zeros.
        guard out.count == expectedLength else {
            throw ClassicMacArchiveError.truncatedData("ADC stream ends after \(out.count) of \(expectedLength) bytes")
        }
        return Data(out)
    }

    /// Decompress a DART 16-bit word RLE (NDIF chunk type `0x81`, `hdi2_129.pef`) stream.
    static func decompressDARTRLE16(_ input: Data, expectedLength: Int) throws -> Data {
        let bytes = [UInt8](input)
        var out: [UInt8] = []
        out.reserveCapacity(expectedLength)
        var pos = 0

        while pos + 1 < bytes.count && out.count < expectedLength {
            let rawCtrl = (UInt16(bytes[pos]) << 8) | UInt16(bytes[pos + 1])
            let ctrl = Int16(bitPattern: rawCtrl)
            pos += 2
            if ctrl < 0 {
                let repeatCount = Int(-Int32(ctrl))
                guard pos + 1 < bytes.count else {
                    throw ClassicMacArchiveError.truncatedData("DART RLE repeat word truncated")
                }
                let hi = bytes[pos]
                let lo = bytes[pos + 1]
                pos += 2
                for _ in 0..<repeatCount where out.count + 2 <= expectedLength {
                    out.append(hi)
                    out.append(lo)
                }
            } else if ctrl > 0 {
                let byteCount = Int(ctrl) * 2
                guard pos + byteCount <= bytes.count else {
                    throw ClassicMacArchiveError.truncatedData("DART RLE literal run truncated")
                }
                let toCopy = min(byteCount, expectedLength - out.count)
                out.append(contentsOf: bytes[pos..<(pos + toCopy)])
                pos += byteCount
            }
        }
        guard out.count == expectedLength else {
            throw ClassicMacArchiveError.truncatedData("DART RLE stream ends after \(out.count) of \(expectedLength) bytes")
        }
        return Data(out)
    }

    // MARK: - Extent Reading

    /// Read `[offset, offset + length)` from an HFS fork by walking only overlapping extents.
    private static func readForkRange(
        from volumeData: Data,
        firstAllocSector: UInt16,
        allocBlockSize: UInt32,
        logicalLength: Int,
        initialExtents: [HFSExtentDescriptor],
        fileID: UInt32,
        forkType: UInt8,
        overflowMap: [OverflowKey: [HFSExtentDescriptor]],
        offset: Int64,
        length: Int
    ) throws -> Data {
        guard length > 0, offset >= 0, offset < Int64(logicalLength) else {
            return Data()
        }

        let startByte = Int(offset)
        let targetCount = min(length, logicalLength - startByte)
        let endByte = Int64(startByte + targetCount)
        // A volume can claim 65,535 blocks of up to 4 GiB, so positions are kept in 64 bits.
        let baseByteOffset = Int64(firstAllocSector) * 512
        let blkSize = Int64(allocBlockSize)

        var result = Data()
        result.reserveCapacity(min(targetCount, volumeData.count))

        var currentExtents = initialExtents
        var currentFABN: UInt32 = 0
        var forkCursor: Int64 = 0
        var iterations = 0

        while forkCursor < endByte && !currentExtents.isEmpty {
            iterations += 1
            guard iterations <= 10_000 else {
                throw ClassicMacArchiveError.corruptedStructure("Extent chain loop detected for HFS file ID \(fileID)")
            }

            var blocksConsumedThisRecord: UInt32 = 0
            for ext in currentExtents {
                guard ext.blockCount > 0 else { continue }
                let extBytes = Int64(ext.blockCount) * blkSize
                let extStartInFork = forkCursor
                let extEndInFork = forkCursor + extBytes

                if extEndInFork > offset && extStartInFork < endByte {
                    let overlapStart = max(offset, extStartInFork)
                    let overlapEnd = min(endByte, extEndInFork)
                    let sliceOffsetInExt = overlapStart - extStartInFork
                    let sliceLen = Int(overlapEnd - overlapStart)
                    let diskByteOffset = baseByteOffset + Int64(ext.startBlock) * blkSize + sliceOffsetInExt
                    guard let slice = volumeData.safeSubdata(offset: Int(clamping: diskByteOffset), length: sliceLen) else {
                        throw ClassicMacArchiveError.truncatedData(
                            "HFS extent (startBlock=\(ext.startBlock), count=\(ext.blockCount)) exceeds disk image bounds"
                        )
                    }
                    result.append(slice)
                }

                forkCursor = extEndInFork
                blocksConsumedThisRecord += UInt32(ext.blockCount)
                if forkCursor >= endByte {
                    break
                }
            }

            if forkCursor >= endByte {
                break
            }

            currentFABN += blocksConsumedThisRecord
            guard currentFABN <= UInt32(UInt16.max) else { break }
            let key = OverflowKey(fileID: fileID, forkType: forkType, startFABN: UInt16(currentFABN))
            if let next = overflowMap[key] {
                currentExtents = next
            } else {
                break
            }
        }

        if result.count < targetCount {
            throw ClassicMacArchiveError.truncatedData(
                "HFS fork range incomplete for CNID \(fileID) (read \(result.count) of \(targetCount) bytes at offset \(startByte))"
            )
        }
        return result
    }

    /// Parse a 12-byte HFS `ExtDataRec` containing 3 contiguous `(startBlock, blockCount)` extent descriptors.
    private static func parseExtentRecord(_ data: Data, at offset: Int) -> [HFSExtentDescriptor] {
        var extents: [HFSExtentDescriptor] = []
        extents.reserveCapacity(3)
        for i in 0..<3 {
            let start = data.readUInt16(at: offset + i * 4)
            let count = data.readUInt16(at: offset + i * 4 + 2)
            if count > 0 {
                extents.append(HFSExtentDescriptor(startBlock: start, blockCount: count))
            }
        }
        return extents
    }

    /// Reconstruct `logicalLength` bytes of an HFS fork by following inline extents and Extents Overflow records.
    ///
    /// Maps each allocation block `startBlock` to byte offset `firstAllocSector * 512 + startBlock * allocBlockSize`
    /// (*Inside Macintosh: Files* Ch. 2, p. 2-60) and looks up continuation records in `overflowMap`
    /// keyed by `(fileID, forkType, cumulativeFABN)` whenever a fork spans more than 3 extents.
    private static func readForkData(
        from volumeData: Data,
        firstAllocSector: UInt16,
        allocBlockSize: UInt32,
        logicalLength: Int,
        initialExtents: [HFSExtentDescriptor],
        fileID: UInt32,
        forkType: UInt8,
        overflowMap: [OverflowKey: [HFSExtentDescriptor]]
    ) throws -> Data {
        guard logicalLength > 0 else { return Data() }

        let baseByteOffset = Int(firstAllocSector) * 512
        let availableBytes = max(0, volumeData.count - baseByteOffset)
        guard logicalLength <= availableBytes else {
            throw ClassicMacArchiveError.truncatedData(
                "HFS fork length (\(logicalLength) bytes) exceeds available volume image size (\(availableBytes) bytes)"
            )
        }

        let blkSize = Int64(allocBlockSize)
        var result = Data()
        result.reserveCapacity(logicalLength)

        var currentExtents = initialExtents
        var currentFABN: UInt32 = 0
        var iterations = 0

        while result.count < logicalLength && !currentExtents.isEmpty {
            iterations += 1
            guard iterations <= 10_000 else {
                throw ClassicMacArchiveError.corruptedStructure("Extent chain loop detected for HFS file ID \(fileID)")
            }

            var blocksConsumedThisRecord: UInt32 = 0
            for ext in currentExtents {
                guard ext.blockCount > 0 else { continue }
                let byteStart = Int64(baseByteOffset) + Int64(ext.startBlock) * blkSize
                let extBytes = Int64(ext.blockCount) * blkSize
                let needed = logicalLength - result.count
                let toCopy = Int(min(Int64(needed), extBytes))
                guard let slice = volumeData.safeSubdata(offset: Int(clamping: byteStart), length: toCopy) else {
                    throw ClassicMacArchiveError.truncatedData(
                        "HFS extent (startBlock=\(ext.startBlock), count=\(ext.blockCount)) exceeds disk image bounds"
                    )
                }
                result.append(slice)
                blocksConsumedThisRecord += UInt32(ext.blockCount)
                if result.count >= logicalLength {
                    break
                }
            }

            if result.count >= logicalLength {
                break
            }

            // Advance File Allocation Block Number (FABN) and chain into Extents Overflow B-Tree.
            currentFABN += blocksConsumedThisRecord
            guard currentFABN <= UInt32(UInt16.max) else { break }
            let key = OverflowKey(fileID: fileID, forkType: forkType, startFABN: UInt16(currentFABN))
            if let next = overflowMap[key] {
                currentExtents = next
            } else {
                break
            }
        }

        if result.count < logicalLength {
            throw ClassicMacArchiveError.truncatedData(
                "HFS fork data incomplete for CNID \(fileID) (read \(result.count) of \(logicalLength) bytes)"
            )
        }
        return result
    }

    // MARK: - HFS B-Tree Traversal

    /// Iterate over every record in the linked leaf-node chain of an HFS B-Tree file.
    ///
    /// Per *Inside Macintosh: Files* Ch. 2 (pp. 2-65..2-70):
    /// - Node 0 is the Header Node (`bthFNode` at header record offset `+10` gives the first leaf node;
    ///   `bthNodeSize` at `+18` is 512 bytes in Classic HFS).
    /// - Each node begins with a 14-byte `NodeDescriptor` (`ndFLink` at `+0`, `ndType == 0xFF` for
    ///   leaf nodes at `+8`, `ndNRecs` at `+10`) and ends with a backwards table of `UInt16` record
    ///   start offsets (`nodeSize - 2*(i+1)`). The records follow one another, so each starts where the one before
    ///   ends or later. Any other record is skipped: a table that repeats offsets would list the same bytes
    ///   thousands of times.
    private static func iterateBTreeLeafRecords(
        _ btreeData: Data,
        body: (_ record: Data) throws -> Void
    ) throws {
        guard btreeData.count >= 512 else { return }

        // Header Node (node 0): 14-byte NodeDescriptor followed by BTHdrRec at offset 14.
        let firstLeafNode = btreeData.readLength(at: 14 + 10)
        let declaredNodeSize = Int(btreeData.readUInt16(at: 14 + 18))
        let nodeSize = (declaredNodeSize >= 512 && declaredNodeSize <= 8192) ? declaredNodeSize : 512

        if firstLeafNode == 0 {
            return // Empty B-Tree
        }

        let maxNodes = btreeData.count / nodeSize
        var visited: Set<Int> = []
        var nodeNum = firstLeafNode

        while nodeNum != 0 && nodeNum < maxNodes {
            guard visited.insert(nodeNum).inserted else {
                throw ClassicMacArchiveError.corruptedStructure("Cycle detected in HFS B-Tree leaf chain at node \(nodeNum)")
            }

            let nodeOffset = nodeNum * nodeSize
            let fLink = btreeData.readLength(at: nodeOffset)
            let nodeType = btreeData.byte(at: nodeOffset + 8) ?? 0
            let numRecords = Int(btreeData.readUInt16(at: nodeOffset + 10))

            if nodeType == 0xFF && numRecords > 0 { // Leaf node (ndLeafNode = 0xFF)
                var previousEnd = 14
                for recIdx in 0..<numRecords {
                    let recOffPos = nodeOffset + nodeSize - 2 * (recIdx + 1)
                    let nextOffPos = nodeOffset + nodeSize - 2 * (recIdx + 2)
                    guard nextOffPos >= nodeOffset + 14 else { break }

                    let recStart = Int(btreeData.readUInt16(at: recOffPos))
                    let recEnd = Int(btreeData.readUInt16(at: nextOffPos))
                    guard recStart >= previousEnd, recEnd > recStart, recEnd <= nodeSize else { continue }
                    previousEnd = recEnd

                    if let record = btreeData.safeSubdata(offset: nodeOffset + recStart, length: recEnd - recStart) {
                        try body(record)
                    }
                }
            }

            nodeNum = fLink
        }
    }

    /// Parse all leaf records from the HFS Extents Overflow B-Tree (CNID 3, *Inside Macintosh: Files* p. 2-76).
    ///
    /// Record layout: `xkrKeyLen` (`7`, 1B), `xkrFkType` (`0x00` data / `0xFF` resource, 1B),
    /// `xkrFNum` (4B CNID), `xkrFABN` (2B starting allocation block), followed by 12B `ExtDataRec`.
    private static func parseExtentsOverflowBTree(_ xtData: Data) throws -> [OverflowKey: [HFSExtentDescriptor]] {
        var map: [OverflowKey: [HFSExtentDescriptor]] = [:]
        try iterateBTreeLeafRecords(xtData) { record in
            guard record.count >= 20 else { return }
            let keyLen = Int(record[0])
            guard keyLen == 7 else { return }
            let forkType = record[1]
            let fileID = record.readUInt32(at: 2)
            let startFABN = record.readUInt16(at: 6)
            let extents = parseExtentRecord(record, at: 8)
            if !extents.isEmpty {
                map[OverflowKey(fileID: fileID, forkType: forkType, startFABN: startFABN)] = extents
            }
        }
        return map
    }

    /// Most files and folders read from one catalog. A volume has at most 65,535 allocation blocks
    /// (*Inside Macintosh: Files*, p. 2-60, `drNmAlBlks`) and every file that is not empty needs one, so real disks
    /// stay far below this.
    private static let maxCatalogItems = 250_000

    /// Parse all Directory (`cdrType == 1`) and File (`cdrType == 2`) records from the HFS Catalog B-Tree (CNID 4).
    ///
    /// Per *Inside Macintosh: Files* Ch. 2 (pp. 2-71..2-75):
    /// - Key (`CatKeyRec`): `ckrKeyLen` (1B), `ckrResrv1` (1B), `ckrParID` (4B), `ckrCName` (Pascal MacRoman string).
    /// - Catalog Data Record begins at `1 + ckrKeyLen` rounded up to an even 16-bit word boundary.
    /// - Directory and File Thread records (`cdrType == 3` / `4`) are skipped during enumeration.
    private static func parseCatalogBTree(_ ctData: Data) throws -> [HFSCatalogItem] {
        var items: [HFSCatalogItem] = []
        try iterateBTreeLeafRecords(ctData) { record in
            guard items.count < maxCatalogItems else {
                throw ClassicMacArchiveError.corruptedStructure("HFS catalog lists more than \(maxCatalogItems) items")
            }
            guard record.count >= 8 else { return }
            let keyLen = Int(record[0])
            guard keyLen >= 6 else { return }

            let parentID = record.readUInt32(at: 2)
            let nameLen = Int(record[6])
            guard 7 + nameLen <= 1 + keyLen,
                  let nameData = record.safeSubdata(offset: 7, length: nameLen) else { return }
            let name = MacRomanCodec.decode(nameData) ?? "Untitled"

            // Catalog data record is always 16-bit word-aligned after (1 + ckrKeyLen).
            var dataOff = 1 + keyLen
            if dataOff % 2 != 0 { dataOff += 1 }
            guard dataOff + 2 <= record.count else { return }

            let cdrType = record[dataOff]
            switch cdrType {
            case 1: // Directory Record (cdrDirRec, 70 bytes; Inside Macintosh: Files p. 2-72)
                guard dataOff + 54 <= record.count else { return }
                let valence = record.readUInt16(at: dataOff + 4)
                let dirID = record.readUInt32(at: dataOff + 6)
                let crDate = ClassicMacDate.date(fromMacTimestamp: record.readUInt32(at: dataOff + 10))
                let mdDate = ClassicMacDate.date(fromMacTimestamp: record.readUInt32(at: dataOff + 14))
                let bkDate = ClassicMacDate.date(fromMacTimestamp: record.readUInt32(at: dataOff + 18))
                // +22 dirUsrInfo (16B DInfo) + +38 dirFndrInfo (16B DXInfo) -> 32B FinderInfo
                let dInfo = record.safeSubdata(offset: dataOff + 22, length: 16) ?? Data(count: 16)
                let dxInfo = record.safeSubdata(offset: dataOff + 38, length: 16) ?? Data(count: 16)
                let finderInfo = FinderInfo(data: dInfo + dxInfo, isDirectory: true)

                items.append(HFSCatalogItem(
                    nodeID: dirID,
                    parentID: parentID,
                    name: name,
                    isDirectory: true,
                    isLocked: false,
                    offspringCount: valence,
                    dataForkLength: 0,
                    resourceForkLength: 0,
                    creationDate: crDate,
                    modificationDate: mdDate,
                    backupDate: bkDate,
                    finderInfo: finderInfo,
                    dataExtents: [],
                    resourceExtents: []
                ))

            case 2: // File Record (cdrFilRec, 102 bytes; Inside Macintosh: Files p. 2-73)
                guard dataOff + 98 <= record.count else { return }
                let filFlags = record[dataOff + 2]
                let isLocked = (filFlags & 0x01) != 0
                // +4 filUsrWds (16B FInfo) + +56 filFndrInfo (16B FXInfo) -> 32B FinderInfo
                let fInfo = record.safeSubdata(offset: dataOff + 4, length: 16) ?? Data(count: 16)
                let fileID = record.readUInt32(at: dataOff + 20)
                let dataLogicalLen = Int64(record.readUInt32(at: dataOff + 26))
                let rsrcLogicalLen = Int64(record.readUInt32(at: dataOff + 36))
                let crDate = ClassicMacDate.date(fromMacTimestamp: record.readUInt32(at: dataOff + 44))
                let mdDate = ClassicMacDate.date(fromMacTimestamp: record.readUInt32(at: dataOff + 48))
                let bkDate = ClassicMacDate.date(fromMacTimestamp: record.readUInt32(at: dataOff + 52))
                let fxInfo = record.safeSubdata(offset: dataOff + 56, length: 16) ?? Data(count: 16)
                let finderInfo = FinderInfo(data: fInfo + fxInfo, isDirectory: false)
                // +74 filExtRec (12B data extents) + +86 filRExtRec (12B resource extents)
                let dataExtents = parseExtentRecord(record, at: dataOff + 74)
                let rsrcExtents = parseExtentRecord(record, at: dataOff + 86)

                items.append(HFSCatalogItem(
                    nodeID: fileID,
                    parentID: parentID,
                    name: name,
                    isDirectory: false,
                    isLocked: isLocked,
                    offspringCount: 0,
                    dataForkLength: dataLogicalLen,
                    resourceForkLength: rsrcLogicalLen,
                    creationDate: crDate,
                    modificationDate: mdDate,
                    backupDate: bkDate,
                    finderInfo: finderInfo,
                    dataExtents: dataExtents,
                    resourceExtents: rsrcExtents
                ))

            default:
                // Type 3 (cdrThdRec, Directory Thread) and Type 4 (cdrFThdRec, File Thread)
                break
            }
        }
        return items
    }
}
