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
public import Utilities

/// Disk image container wrapper detected around an embedded Classic Mac HFS volume.
///
/// - `rawHFS`: Unwrapped HFS volume with Master Directory Block (`'BD'`) directly at byte offset `1024`.
/// - `diskCopy42`: Apple Disk Copy 4.2 container (84-byte header with magic `0x0100` at offset `82..83`
///   and 32-bit ROR-1 payload checksum at offset `72..75`).
/// - `applePartitionMap`: SCSI/disk image starting with a Driver Descriptor Record (`'ER'`) and
///   Apple Partition Map (`'PM'`) entries locating an `"Apple_HFS"` partition (*Inside Macintosh: Devices*, Ch. 3).
public enum HFSDiskImageContainer: String, Equatable, Sendable {
    /// Raw HFS volume image (`.dsk`, `.img`, `.hfv`).
    case rawHFS = "Raw HFS"
    /// Apple Disk Copy 4.2 floppy/volume image (`.img`, `.dsk`).
    case diskCopy42 = "Disk Copy 4.2"
    /// Apple Partition Map partitioned disk image (`.img`, `.dsk`, `.smi`).
    case applePartitionMap = "Apple Partition Map"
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
    /// 32-byte Classic Mac FinderInfo (`DInfo`+`DXInfo` for folders; `FInfo`+`FXInfo` for files).
    public let finderInfo: FinderInfo
    /// First up-to-three inline data fork extents (`filExtRec`); additional extents reside in the Extents Overflow B-Tree.
    public let dataExtents: [HFSExtentDescriptor]
    /// First up-to-three inline resource fork extents (`filRExtRec`); additional extents reside in the Extents Overflow B-Tree.
    public let resourceExtents: [HFSExtentDescriptor]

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

    /// Detected outer disk image wrapper (Raw HFS, Disk Copy 4.2, or Apple Partition Map).
    public let containerFormat: HFSDiskImageContainer
    /// Volume name from MDB `drVN` (MacRoman, up to 27 bytes).
    public let volumeName: String
    /// Volume creation date from MDB `drCrDate`.
    public let creationDate: Date?
    /// Volume last-modification date from MDB `drLsMod`.
    public let modificationDate: Date?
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
        return (try? unwrapVolumeData(data)) != nil
    }

    // MARK: - Parsing

    /// Parse a Classic Mac HFS disk image (`.dsk`, `.img`, `.smi`, Disk Copy 4.2, APM, or MacBinary-wrapped).
    ///
    /// Unwraps the outer container, validates the Master Directory Block (`'BD'` at offset `1024`),
    /// reads and indexes the Extents Overflow B-Tree (CNID 3), and traverses all leaf nodes of the
    /// Catalog B-Tree (CNID 4) to build the complete in-memory directory hierarchy.
    ///
    /// - Throws: ``ClassicMacArchiveError/unsupportedDiskImageFormat(_:)`` for HFS+/MFS/UDIF or
    ///   unrecognized containers, or ``ClassicMacArchiveError/truncatedData(_:)`` /
    ///   ``ClassicMacArchiveError/corruptedStructure(_:)`` on malformed B-Tree structures.
    public static func parse(_ data: Data) throws -> HFSVolume {
        let (volumeSlice, container, dc42Valid) = try unwrapVolumeData(data)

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

        // MDB fields (Inside Macintosh: Files, pp. 2-59..2-62):
        // +2 drCrDate, +6 drLsMod, +18 drNmAlBlks, +20 drAlBlkSiz, +28 drAlBlSt, +34 drFreeBks
        let creationDate = ClassicMacDate.date(fromMacTimestamp: volumeSlice.readUInt32(at: mdbOffset + 2))
        let modificationDate = ClassicMacDate.date(fromMacTimestamp: volumeSlice.readUInt32(at: mdbOffset + 6))
        let totalAlBlks = volumeSlice.readUInt16(at: mdbOffset + 18)
        let alBlkSiz = volumeSlice.readUInt32(at: mdbOffset + 20)
        let alBlSt = volumeSlice.readUInt16(at: mdbOffset + 28)
        let freeAlBlks = volumeSlice.readUInt16(at: mdbOffset + 34)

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
        let xtFileSize = Int(volumeSlice.readUInt32(at: mdbOffset + 130))
        let xtExtents = parseExtentRecord(volumeSlice, at: mdbOffset + 134)
        let ctFileSize = Int(volumeSlice.readUInt32(at: mdbOffset + 146))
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

    // MARK: - Querying & Extracting

    /// List all immediate child files and folders of `directoryID` (defaults to root `CNID 2`).
    public func contents(ofDirectoryID directoryID: UInt32 = HFSVolume.rootDirectoryID) -> [HFSCatalogItem] {
        return itemsByParent[directoryID] ?? []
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
            logicalLength: Int(item.dataForkLength),
            initialExtents: item.dataExtents,
            fileID: item.nodeID,
            forkType: 0x00,
            overflowMap: overflowExtents
        )
    }

    /// Read the complete resource fork of an HFS file, chaining through the Extents Overflow B-Tree if fragmented.
    public func readResourceFork(of item: HFSCatalogItem) throws -> Data {
        guard !item.isDirectory else { return Data() }
        return try Self.readForkData(
            from: volumeData,
            firstAllocSector: firstAllocationBlockSector,
            allocBlockSize: allocationBlockSize,
            logicalLength: Int(item.resourceForkLength),
            initialExtents: item.resourceExtents,
            fileID: item.nodeID,
            forkType: 0xFF,
            overflowMap: overflowExtents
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

    // MARK: - Container Unwrapping

    /// Unwrap Disk Copy 4.2, raw HFS, Apple Partition Map, or MacBinary containers to locate the HFS volume slice.
    private static func unwrapVolumeData(_ data: Data) throws -> (Data, HFSDiskImageContainer, Bool?) {
        // Diagnose modern UDIF (.dmg) images via their 512-byte 'koly' trailer.
        if data.count >= 512 && data.readUInt32(at: data.count - 512) == udifTrailerMagic {
            throw ClassicMacArchiveError.unsupportedDiskImageFormat(
                "Compressed UDIF (.dmg) images are not supported; use raw HFS (.dsk/.img), Disk Copy 4.2, or uncompressed APM images"
            )
        }

        // 1. Disk Copy 4.2: 84-byte header (Apple Disk Copy 4.2 CODE 1, SHA-256 a22b8d1f...,
        //    FUN_00000566, FUN_000008ea, FUN_00001c5c):
        //    +0 nameLen (1..63), +64 dataSize, +68 tagSize, +72 dataChecksum, +76 tagChecksum, +82 magic 0x0100.
        if data.count >= 84 + 1536,
           let nameLen = data.byte(at: 0), nameLen >= 1, nameLen <= 63,
           data.readUInt16(at: 82) == dc42PrivateMagic {
            let dataSize = Int(data.readUInt32(at: 64))
            let tagSize = Int(data.readUInt32(at: 68))
            if dataSize >= 1536 && 84 + dataSize <= data.count,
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
                    guard 84 + dataSize + tagSize <= data.count,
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

        // 4. Transparently unwrap MacBinary-encoded disk images (e.g., .img.bin / .smi.bin).
        if MacBinary.detectVersion(data) != nil,
           let decoded = try? MacBinary.decode(data),
           !decoded.dataFork.isEmpty {
            return try unwrapVolumeData(decoded.dataFork)
        }

        // 5. Explicit diagnostics for HFS+/HFSX/MFS volumes at offset 1024.
        if data.count >= 1536 {
            let sig = data.readUInt16(at: 1024)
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

        throw ClassicMacArchiveError.unsupportedDiskImageFormat(
            "No Classic HFS volume found (checked Raw HFS, Disk Copy 4.2, and Apple Partition Map)"
        )
    }

    /// Scan an Apple Partition Map (*Inside Macintosh: Devices*, Ch. 3, pp. 3-12..3-16) for an `"Apple_HFS"` partition.
    private static func findAPMHFSPartition(in data: Data) throws -> Data? {
        guard data.count >= 1024 else { return nil }

        // Block 0: optional Driver Descriptor Record ('ER', sbBlkSize at offset +2, usually 512).
        let blockSize: Int
        if data.readUInt16(at: 0) == apmDriverMagic {
            let declared = Int(data.readUInt16(at: 2))
            blockSize = (declared >= 512 && declared <= 4096 && declared % 512 == 0) ? declared : 512
        } else if data.readUInt16(at: 512) == apmPartitionMagic {
            blockSize = 512
        } else {
            return nil
        }

        guard data.count >= blockSize * 2,
              data.readUInt16(at: blockSize) == apmPartitionMagic else {
            return nil
        }

        // Partition map entry 1 offset +4: pmMapBlkCnt (total number of partition map entries).
        let mapCount = min(256, max(1, Int(data.readUInt32(at: blockSize + 4))))
        var sawHFSPlus = false

        for i in 0..<mapCount {
            let entryOffset = blockSize * (i + 1)
            guard entryOffset + 80 <= data.count else { break }
            guard data.readUInt16(at: entryOffset) == apmPartitionMagic else { break }

            // +8 pmPyPartStart, +12 pmPartBlkCnt, +48..+79 pmPartType (NUL-terminated ASCII)
            let partStart = Int(data.readUInt32(at: entryOffset + 8))
            let partCount = Int(data.readUInt32(at: entryOffset + 12))
            guard let typeData = data.safeSubdata(offset: entryOffset + 48, length: 32) else { continue }
            let nulIdx = typeData.firstIndex(of: 0) ?? typeData.endIndex
            let partType = String(decoding: typeData[typeData.startIndex..<nulIdx], as: UTF8.self)

            if partType == "Apple_HFS" || partType == "Apple_HFSX" {
                let byteStart = partStart * blockSize
                let byteLen = partCount * blockSize
                if let slice = data.safeSubdata(offset: byteStart, length: byteLen), slice.count >= 1536 {
                    let sig = slice.readUInt16(at: 1024)
                    if sig == hfsSignature {
                        return slice
                    } else if sig == hfsPlusSignature || sig == hfsXSignature {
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

    // MARK: - Extent Reading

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

        let blkSize = Int(allocBlockSize)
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
                let byteStart = baseByteOffset + Int(ext.startBlock) * blkSize
                let extBytes = Int(ext.blockCount) * blkSize
                let needed = logicalLength - result.count
                let toCopy = min(needed, extBytes)
                guard let slice = volumeData.safeSubdata(offset: byteStart, length: toCopy) else {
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
    ///   start offsets (`nodeSize - 2*(i+1)`).
    private static func iterateBTreeLeafRecords(
        _ btreeData: Data,
        body: (_ record: Data) throws -> Void
    ) throws {
        guard btreeData.count >= 512 else { return }

        // Header Node (node 0): 14-byte NodeDescriptor followed by BTHdrRec at offset 14.
        let firstLeafNode = Int(btreeData.readUInt32(at: 14 + 10))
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
            let fLink = Int(btreeData.readUInt32(at: nodeOffset))
            let nodeType = btreeData.byte(at: nodeOffset + 8) ?? 0
            let numRecords = Int(btreeData.readUInt16(at: nodeOffset + 10))

            if nodeType == 0xFF && numRecords > 0 { // Leaf node (ndLeafNode = 0xFF)
                for recIdx in 0..<numRecords {
                    let recOffPos = nodeOffset + nodeSize - 2 * (recIdx + 1)
                    let nextOffPos = nodeOffset + nodeSize - 2 * (recIdx + 2)
                    guard nextOffPos >= nodeOffset + 14 else { break }

                    let recStart = Int(btreeData.readUInt16(at: recOffPos))
                    let recEnd = Int(btreeData.readUInt16(at: nextOffPos))
                    guard recStart >= 14, recEnd > recStart, recEnd <= nodeSize else { continue }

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

    /// Parse all Directory (`cdrType == 1`) and File (`cdrType == 2`) records from the HFS Catalog B-Tree (CNID 4).
    ///
    /// Per *Inside Macintosh: Files* Ch. 2 (pp. 2-71..2-75):
    /// - Key (`CatKeyRec`): `ckrKeyLen` (1B), `ckrResrv1` (1B), `ckrParID` (4B), `ckrCName` (Pascal MacRoman string).
    /// - Catalog Data Record begins at `1 + ckrKeyLen` rounded up to an even 16-bit word boundary.
    /// - Directory and File Thread records (`cdrType == 3` / `4`) are skipped during enumeration.
    private static func parseCatalogBTree(_ ctData: Data) throws -> [HFSCatalogItem] {
        var items: [HFSCatalogItem] = []
        try iterateBTreeLeafRecords(ctData) { record in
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
