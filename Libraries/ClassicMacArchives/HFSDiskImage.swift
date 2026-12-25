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
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// Container wrapper detected around an HFS volume.
public enum HFSDiskImageContainer: String, Equatable, Sendable {
    case rawHFS = "Raw HFS"
    case diskCopy42 = "Disk Copy 4.2"
    case applePartitionMap = "Apple Partition Map"
}

/// An HFS extent descriptor (start allocation block + count of contiguous allocation blocks).
public struct HFSExtentDescriptor: Equatable, Sendable {
    public let startBlock: UInt16
    public let blockCount: UInt16

    public init(startBlock: UInt16, blockCount: UInt16) {
        self.startBlock = startBlock
        self.blockCount = blockCount
    }
}

/// A file or folder entry parsed from the HFS Catalog B-Tree.
public struct HFSCatalogItem: Equatable, Sendable {
    public let nodeID: UInt32
    public let parentID: UInt32
    public let name: String
    public let isDirectory: Bool
    public let isLocked: Bool
    public let offspringCount: UInt16
    public let dataForkLength: Int64
    public let resourceForkLength: Int64
    public let creationDate: Date?
    public let modificationDate: Date?
    public let finderInfo: FinderInfo
    public let dataExtents: [HFSExtentDescriptor]
    public let resourceExtents: [HFSExtentDescriptor]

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

/// Parsed read-only Classic Mac HFS volume.
public struct HFSVolume: Sendable {
    public static let rootDirectoryID: UInt32 = 2
    public static let extentsFileID: UInt32 = 3
    public static let catalogFileID: UInt32 = 4

    private static let hfsSignature: UInt16 = 0x4244        // "BD"
    private static let hfsPlusSignature: UInt16 = 0x482B    // "H+"
    private static let hfsXSignature: UInt16 = 0x4858       // "HX"
    private static let mfsSignature: UInt16 = 0xD2D7        // MFS
    private static let dc42PrivateMagic: UInt16 = 0x0100
    private static let apmDriverMagic: UInt16 = 0x4552      // "ER"
    private static let apmPartitionMagic: UInt16 = 0x504D   // "PM"
    private static let udifTrailerMagic: UInt32 = 0x6B6F_6C79 // "koly"

    public let containerFormat: HFSDiskImageContainer
    public let volumeName: String
    public let creationDate: Date?
    public let modificationDate: Date?
    public let allocationBlockSize: UInt32
    public let totalAllocationBlocks: UInt16
    public let freeAllocationBlocks: UInt16
    public let firstAllocationBlockSector: UInt16
    public let diskCopyChecksumValid: Bool?

    public var totalBytes: Int64 {
        Int64(totalAllocationBlocks) * Int64(allocationBlockSize)
    }

    public var freeBytes: Int64 {
        Int64(freeAllocationBlocks) * Int64(allocationBlockSize)
    }

    private let volumeData: Data
    private let itemsByParent: [UInt32: [HFSCatalogItem]]
    private let itemsByID: [UInt32: HFSCatalogItem]

    private struct OverflowKey: Hashable {
        let fileID: UInt32
        let forkType: UInt8 // 0x00 = data, 0xFF = resource
        let startFABN: UInt16
    }
    private let overflowExtents: [OverflowKey: [HFSExtentDescriptor]]

    // MARK: - Detection

    /// Quick detection check for raw HFS, Disk Copy 4.2, or APM-wrapped HFS disk images.
    public static func isSupportedDiskImage(_ data: Data) -> Bool {
        return (try? unwrapVolumeData(data)) != nil
    }

    // MARK: - Parsing

    /// Parse a Classic Mac HFS disk image (`.dsk`, `.img`, `.smi`).
    public static func parse(_ data: Data) throws -> HFSVolume {
        let (volumeSlice, container, dc42Valid) = try unwrapVolumeData(data)

        // Read Master Directory Block (MDB) at offset 1024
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

        let creationDate = ClassicMacDate.date(fromMacTimestamp: volumeSlice.readUInt32(at: mdbOffset + 2))
        let modificationDate = ClassicMacDate.date(fromMacTimestamp: volumeSlice.readUInt32(at: mdbOffset + 6))
        let totalAlBlks = volumeSlice.readUInt16(at: mdbOffset + 18)
        let alBlkSiz = volumeSlice.readUInt32(at: mdbOffset + 20)
        let alBlSt = volumeSlice.readUInt16(at: mdbOffset + 28)
        let freeAlBlks = volumeSlice.readUInt16(at: mdbOffset + 34)

        guard alBlkSiz >= 512 && (alBlkSiz % 512 == 0) else {
            throw ClassicMacArchiveError.corruptedStructure("Invalid HFS allocation block size \(alBlkSiz)")
        }

        let volNameLen = min(27, Int(volumeSlice.byte(at: mdbOffset + 36) ?? 0))
        let volNameData = volumeSlice.safeSubdata(offset: mdbOffset + 37, length: volNameLen) ?? Data()
        let decodedVolName = MacRomanCodec.decode(volNameData) ?? "Untitled"
        let volumeName = decodedVolName.isEmpty ? "Untitled" : decodedVolName

        let xtFileSize = Int(volumeSlice.readUInt32(at: mdbOffset + 130))
        let xtExtents = parseExtentRecord(volumeSlice, at: mdbOffset + 134)
        let ctFileSize = Int(volumeSlice.readUInt32(at: mdbOffset + 146))
        let ctExtents = parseExtentRecord(volumeSlice, at: mdbOffset + 150)

        // 1. Read & parse Extents Overflow B-Tree (CNID 3)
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

        // 2. Read & parse Catalog B-Tree (CNID 4)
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

    /// List all immediate children of `directoryID` (root directory is `HFSVolume.rootDirectoryID == 2`).
    public func contents(ofDirectoryID directoryID: UInt32 = HFSVolume.rootDirectoryID) -> [HFSCatalogItem] {
        return itemsByParent[directoryID] ?? []
    }

    /// Look up a single catalog item by its CNID.
    public func item(nodeID: UInt32) -> HFSCatalogItem? {
        return itemsByID[nodeID]
    }

    /// All catalog entries across the volume.
    public var allItems: [HFSCatalogItem] {
        return Array(itemsByID.values)
    }

    /// Read the complete data fork of an HFS file.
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

    /// Read the complete resource fork of an HFS file.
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

    private static func unwrapVolumeData(_ data: Data) throws -> (Data, HFSDiskImageContainer, Bool?) {
        // Check for UDIF (.dmg) 'koly' trailer first so we give a clear message if compressed
        if data.count >= 512 && data.readUInt32(at: data.count - 512) == udifTrailerMagic {
            throw ClassicMacArchiveError.unsupportedDiskImageFormat(
                "Compressed UDIF (.dmg) images are not supported; use raw HFS (.dsk/.img), Disk Copy 4.2, or uncompressed APM images"
            )
        }

        // 1. Disk Copy 4.2 (84-byte header, private magic 0x0100 at offset 82..83)
        if data.count >= 84 + 1536,
           let nameLen = data.byte(at: 0), nameLen >= 1, nameLen <= 63,
           data.readUInt16(at: 82) == dc42PrivateMagic {
            let dataSize = Int(data.readUInt32(at: 64))
            if dataSize >= 1536 && 84 + dataSize <= data.count,
               let payload = data.safeSubdata(offset: 84, length: dataSize) {
                let storedChecksum = data.readUInt32(at: 72)
                let checksumValid: Bool? = storedChecksum == 0
                    ? nil
                    : (ClassicMacCRC.diskCopy42Checksum(payload) == storedChecksum)

                if payload.readUInt16(at: 1024) == hfsSignature {
                    return (payload, .diskCopy42, checksumValid)
                }
                if let apmSlice = try findAPMHFSPartition(in: payload) {
                    return (apmSlice, .diskCopy42, checksumValid)
                }
            }
        }

        // 2. Raw HFS volume ('BD' at offset 1024)
        if data.count >= 1536 && data.readUInt16(at: 1024) == hfsSignature {
            return (data, .rawHFS, nil)
        }

        // 3. Apple Partition Map (APM) — raw or .img / .smi partitioned image
        if let apmSlice = try findAPMHFSPartition(in: data) {
            return (apmSlice, .applePartitionMap, nil)
        }

        // 4. MacBinary-wrapped disk image (e.g. .img.bin or .smi.bin)
        if MacBinary.detectVersion(data) != nil,
           let decoded = try? MacBinary.decode(data),
           !decoded.dataFork.isEmpty {
            return try unwrapVolumeData(decoded.dataFork)
        }

        // 5. Explicit diagnostics for HFS+/MFS at offset 1024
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

    private static func findAPMHFSPartition(in data: Data) throws -> Data? {
        guard data.count >= 1024 else { return nil }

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

        let mapCount = min(256, max(1, Int(data.readUInt32(at: blockSize + 4))))
        var sawHFSPlus = false

        for i in 0..<mapCount {
            let entryOffset = blockSize * (i + 1)
            guard entryOffset + 80 <= data.count else { break }
            guard data.readUInt16(at: entryOffset) == apmPartitionMagic else { break }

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

    private static func iterateBTreeLeafRecords(
        _ btreeData: Data,
        body: (_ record: Data) throws -> Void
    ) throws {
        guard btreeData.count >= 512 else { return }

        // Parse Header Node (node 0)
        // Node descriptor is 14 bytes; header record starts at offset 14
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

            if nodeType == 0xFF && numRecords > 0 { // Leaf node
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

            // Data record starts after key (1 + keyLen), word-aligned to even offset
            var dataOff = 1 + keyLen
            if dataOff % 2 != 0 { dataOff += 1 }
            guard dataOff + 2 <= record.count else { return }

            let cdrType = record[dataOff]
            switch cdrType {
            case 1: // Directory Record (70 bytes)
                guard dataOff + 54 <= record.count else { return }
                let valence = record.readUInt16(at: dataOff + 4)
                let dirID = record.readUInt32(at: dataOff + 6)
                let crDate = ClassicMacDate.date(fromMacTimestamp: record.readUInt32(at: dataOff + 10))
                let mdDate = ClassicMacDate.date(fromMacTimestamp: record.readUInt32(at: dataOff + 14))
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

            case 2: // File Record (102 bytes)
                guard dataOff + 98 <= record.count else { return }
                let filFlags = record[dataOff + 2]
                let isLocked = (filFlags & 0x01) != 0
                let fInfo = record.safeSubdata(offset: dataOff + 4, length: 16) ?? Data(count: 16)
                let fileID = record.readUInt32(at: dataOff + 20)
                let dataLogicalLen = Int64(record.readUInt32(at: dataOff + 26))
                let rsrcLogicalLen = Int64(record.readUInt32(at: dataOff + 36))
                let crDate = ClassicMacDate.date(fromMacTimestamp: record.readUInt32(at: dataOff + 44))
                let mdDate = ClassicMacDate.date(fromMacTimestamp: record.readUInt32(at: dataOff + 48))
                let fxInfo = record.safeSubdata(offset: dataOff + 56, length: 16) ?? Data(count: 16)
                let finderInfo = FinderInfo(data: fInfo + fxInfo, isDirectory: false)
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
                // Type 3 (Directory Thread) and Type 4 (File Thread)
                break
            }
        }
        return items
    }
}
