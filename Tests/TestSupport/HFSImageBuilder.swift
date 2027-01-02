// HFSImageBuilder.swift
// TestSupport

import ClassicMacArchives
public import Foundation
public import ClassicMacFormats
import Utilities

/// Builds a raw HFS volume, such as a classic Mac floppy or CD partition, from a list of items.
///
/// The layout follows "Data Organization on Volumes" in Inside Macintosh: Files. The disk has
/// 512-byte allocation blocks, and each B-tree node takes one block:
///
///     sector 2                      master directory block
///     sector 4, allocation block 0  extents overflow file: header and one leaf node
///     allocation block 2            catalog file: header and leaf nodes
///     then                          file forks
///
/// Catalog records keep the order in which the items were added.
public struct HFSImageBuilder {
    private enum Item {
        case folder(id: UInt32, parent: UInt32, name: String, info: FinderInfo)
        case file(File)
    }

    private struct File {
        var id: UInt32
        var parent: UInt32
        var name: String
        var info: FinderInfo
        var isLocked: Bool
        var backupDate: Date?
        var dataFork: Data
        var resourceFork: Data
        var isFragmented: Bool
    }

    private struct Extent {
        var start: Int
        var count: Int
    }

    /// The directory ID of the root folder on every HFS volume.
    public static let rootID: UInt32 = 2
    private static let blockSize = 512
    private static let firstAllocationSector = 4

    private let volumeName: String
    private let totalBlocks: Int
    private var items: [Item] = []
    /// The first ID for user files; lower ones are reserved.
    private var nextID: UInt32 = 16

    public var createdDate = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01
    public var modifiedDate = Date(timeIntervalSince1970: 946_684_800)
    public var backupDate: Date?
    /// The folder the Mac starts up from, if any.
    public var systemFolderID: UInt32 = 0

    public init(volumeName: String, totalBlocks: Int = 64) {
        self.volumeName = volumeName
        self.totalBlocks = totalBlocks
    }

    // MARK: - Contents

    /// Adds a folder and returns its directory ID.
    @discardableResult
    public mutating func addFolder(
        _ name: String,
        in parent: UInt32 = rootID,
        location: (h: Int16, v: Int16) = (0, 0),
        label: Int = 0
    ) -> UInt32 {
        var info = FinderInfo(isDirectory: true)
        info.location = (v: location.v, h: location.h)
        info.finderFlags.setLabelColor(label)
        items.append(.folder(id: nextID, parent: parent, name: name, info: info))
        defer { nextID += 1 }
        return nextID
    }

    /// Adds a file and returns its file ID.
    ///
    /// A fragmented file leaves a gap after each block of its data fork. With more than three
    /// blocks, the rest of its extents go to the extents overflow file.
    @discardableResult
    public mutating func addFile(
        _ name: String,
        in parent: UInt32 = rootID,
        type: String,
        creator: String,
        flags: FinderFlags = [],
        isLocked: Bool = false,
        backupDate: Date? = nil,
        dataFork: Data = Data(),
        resourceFork: Data = Data(),
        isFragmented: Bool = false
    ) -> UInt32 {
        var info = FinderInfo(isDirectory: false)
        info.fileType = ClassicMacFormats.FourCharCode(type)
        info.creator = ClassicMacFormats.FourCharCode(creator)
        info.finderFlags = flags
        items.append(.file(File(
            id: nextID, parent: parent, name: name, info: info, isLocked: isLocked,
            backupDate: backupDate, dataFork: dataFork, resourceFork: resourceFork,
            isFragmented: isFragmented
        )))
        defer { nextID += 1 }
        return nextID
    }

    // MARK: - Image

    public func build() -> Data {
        var image = Data(count: (Self.firstAllocationSector + totalBlocks) * Self.blockSize)
        func write(_ data: Data, toBlock block: Int) {
            precondition(block * Self.blockSize + data.count <= totalBlocks * Self.blockSize, "The volume is full")
            let start = (Self.firstAllocationSector + block) * Self.blockSize
            image.replaceSubrange(start..<(start + data.count), with: data)
        }

        // The number of catalog leaves depends only on record sizes, so lay the records out once
        // with no extents to learn where the forks can start.
        let catalogStart = 2
        let leafCount = leaves(of: catalogRecords(extents: [:])).count
        var nextBlock = catalogStart + 1 + leafCount
        var usedBlocks = nextBlock

        /// Stores a fork and returns where.
        func store(_ fork: Data, fragmented: Bool) -> [Extent] {
            let count = (fork.count + Self.blockSize - 1) / Self.blockSize
            usedBlocks += count
            guard fragmented else {
                write(fork, toBlock: nextBlock)
                defer { nextBlock += count }
                return count == 0 ? [] : [Extent(start: nextBlock, count: count)]
            }
            return (0..<count).map { index in
                let start = fork.startIndex + index * Self.blockSize
                write(Data(fork[start..<min(start + Self.blockSize, fork.endIndex)]), toBlock: nextBlock)
                defer { nextBlock += 2 }
                return Extent(start: nextBlock, count: 1)
            }
        }

        var extents: [UInt32: (data: [Extent], resource: [Extent])] = [:]
        var overflow: [Data] = []
        for case .file(let file) in items {
            let data = store(file.dataFork, fragmented: file.isFragmented)
            extents[file.id] = (data, store(file.resourceFork, fragmented: false))
            // One overflow record holds three extents.
            for index in stride(from: 3, to: data.count, by: 3) {
                overflow.append(overflowRecord(fileID: file.id, firstFileBlock: index, extents: Array(data[index...])))
            }
        }

        let catalog = catalogRecords(extents: extents)
        let catalogLeaves = leaves(of: catalog)
        write(headerNode(leafCount: 1, recordCount: overflow.count), toBlock: 0)
        write(leafNode(overflow, index: 1, of: 1), toBlock: 1)
        write(headerNode(leafCount: leafCount, recordCount: catalog.count), toBlock: catalogStart)
        for (index, records) in catalogLeaves.enumerated() {
            write(leafNode(records, index: index + 1, of: leafCount), toBlock: catalogStart + 1 + index)
        }

        let directory = masterDirectoryBlock(
            freeBlocks: totalBlocks - usedBlocks, catalogStart: catalogStart, catalogBlocks: 1 + leafCount
        )
        image.replaceSubrange(1024..<(1024 + directory.count), with: directory)
        return image
    }

    /// The master directory block.
    private func masterDirectoryBlock(freeBlocks: Int, catalogStart: Int, catalogBlocks: Int) -> Data {
        var block = Data(count: Self.blockSize)
        block.put16(0x4244, at: 0) // drSigWord, "BD"
        block.put32(ClassicMacDate.macTimestamp(from: createdDate), at: 2)
        block.put32(ClassicMacDate.macTimestamp(from: modifiedDate), at: 6)
        let rootFiles = items.filter { if case .file(let file) = $0 { file.parent == Self.rootID } else { false } }
        block.put16(UInt16(rootFiles.count), at: 12) // drNmFls
        block.put16(UInt16(totalBlocks), at: 18) // drNmAlBlks
        block.put32(UInt32(Self.blockSize), at: 20) // drAlBlkSiz
        block.put16(UInt16(Self.firstAllocationSector), at: 28) // drAlBlSt
        block.put32(nextID, at: 30) // drNxtCNID
        block.put16(UInt16(freeBlocks), at: 34) // drFreeBks
        let name = MacRomanCodec.encodeWithReplacement(volumeName).prefix(27)
        block[36] = UInt8(name.count)
        block.replaceSubrange(37..<(37 + name.count), with: name)
        block.put32(ClassicMacDate.macTimestamp(from: backupDate), at: 64) // drVolBkUp
        block.put32(systemFolderID, at: 92) // drFndrInfo[0]
        // Extents overflow file: size and first extent.
        block.put32(UInt32(2 * Self.blockSize), at: 130)
        block.put16(0, at: 134)
        block.put16(2, at: 136)
        // Catalog file.
        block.put32(UInt32(catalogBlocks * Self.blockSize), at: 146)
        block.put16(UInt16(catalogStart), at: 150)
        block.put16(UInt16(catalogBlocks), at: 152)
        return block
    }

    // MARK: - Catalog records

    private func catalogRecords(extents: [UInt32: (data: [Extent], resource: [Extent])]) -> [Data] {
        [folderRecord(id: Self.rootID, parent: 1, name: volumeName, info: FinderInfo(isDirectory: true))]
            + items.map { item in
                switch item {
                case .folder(let id, let parent, let name, let info):
                    folderRecord(id: id, parent: parent, name: name, info: info)
                case .file(let file):
                    fileRecord(file, extents: extents[file.id] ?? ([], []))
                }
            }
    }

    private func catalogKey(parent: UInt32, name: String) -> Data {
        let name = MacRomanCodec.encodeWithReplacement(name).prefix(31)
        var key = Data([UInt8(6 + name.count), 0])
        key.appendUInt32BE(parent)
        key.append(UInt8(name.count))
        key.append(contentsOf: name)
        if !key.count.isMultiple(of: 2) { key.append(0) } // The record data starts on a word boundary.
        return key
    }

    private func folderRecord(id: UInt32, parent: UInt32, name: String, info: FinderInfo) -> Data {
        let childCount = items.filter { item in
            switch item {
            case .folder(_, let itemParent, _, _): itemParent == id
            case .file(let file): file.parent == id
            }
        }.count
        var body = Data(count: 70)
        body[0] = 1 // cdrDirRec
        body.put16(UInt16(childCount), at: 4) // dirVal
        body.put32(id, at: 6)
        body.put32(ClassicMacDate.macTimestamp(from: createdDate), at: 10)
        body.put32(ClassicMacDate.macTimestamp(from: modifiedDate), at: 14)
        body.put32(ClassicMacDate.macTimestamp(from: backupDate), at: 18)
        body.replaceSubrange(22..<54, with: info.data) // DInfo and DXInfo
        return catalogKey(parent: parent, name: name) + body
    }

    private func fileRecord(_ file: File, extents: (data: [Extent], resource: [Extent])) -> Data {
        func physicalLength(_ fork: Data) -> UInt32 {
            UInt32((fork.count + Self.blockSize - 1) / Self.blockSize * Self.blockSize)
        }
        var body = Data(count: 102)
        body[0] = 2 // cdrFilRec
        body[2] = file.isLocked ? 0x01 : 0
        body.replaceSubrange(4..<20, with: file.info.data.prefix(16)) // FInfo
        body.put32(file.id, at: 20)
        body.put32(UInt32(file.dataFork.count), at: 26)
        body.put32(physicalLength(file.dataFork), at: 30)
        body.put32(UInt32(file.resourceFork.count), at: 36)
        body.put32(physicalLength(file.resourceFork), at: 40)
        body.put32(ClassicMacDate.macTimestamp(from: createdDate), at: 44)
        body.put32(ClassicMacDate.macTimestamp(from: modifiedDate), at: 48)
        body.put32(ClassicMacDate.macTimestamp(from: file.backupDate), at: 52)
        body.replaceSubrange(56..<72, with: file.info.data.suffix(16)) // FXInfo
        body.putExtents(extents.data.prefix(3).map { ($0.start, $0.count) }, at: 74)
        body.putExtents(extents.resource.prefix(3).map { ($0.start, $0.count) }, at: 86)
        return catalogKey(parent: file.parent, name: file.name) + body
    }

    /// An extents overflow record for a data fork.
    private func overflowRecord(fileID: UInt32, firstFileBlock: Int, extents: [Extent]) -> Data {
        var record = Data([7, 0x00]) // Key length, data fork.
        record.appendUInt32BE(fileID)
        record.appendUInt16BE(UInt16(firstFileBlock))
        var body = Data(count: 12)
        body.putExtents(extents.prefix(3).map { ($0.start, $0.count) }, at: 0)
        return record + body
    }

    // MARK: - B-tree nodes

    /// Splits records into leaves. A node has a 14-byte descriptor, and at its end one 2-byte
    /// offset for each record and one for the free space.
    private func leaves(of records: [Data]) -> [[Data]] {
        var leaves: [[Data]] = [[]]
        var free = Self.blockSize - 14 - 2
        for record in records {
            if record.count + 2 > free {
                leaves.append([])
                free = Self.blockSize - 14 - 2
            }
            leaves[leaves.count - 1].append(record)
            free -= record.count + 2
        }
        return leaves
    }

    private func headerNode(leafCount: Int, recordCount: Int) -> Data {
        var node = Data(count: Self.blockSize)
        node[8] = 0x01 // ndType: header
        node.put16(3, at: 10) // ndNRecs: header, reserved, map
        node.put16(1, at: 14) // bthDepth
        node.put32(1, at: 16) // bthRoot
        node.put32(UInt32(recordCount), at: 20) // bthNRecs
        node.put32(1, at: 24) // bthFNode
        node.put32(UInt32(leafCount), at: 28) // bthLNode
        node.put16(UInt16(Self.blockSize), at: 32) // bthNodeSize
        node.put16(37, at: 34) // bthKeyLen
        node.put32(UInt32(leafCount + 1), at: 36) // bthNNodes
        for (index, offset) in [14, 120, 248, 504].enumerated() {
            node.put16(UInt16(offset), at: Self.blockSize - 2 * (index + 1))
        }
        return node
    }

    private func leafNode(_ records: [Data], index: Int, of count: Int) -> Data {
        var node = Data(count: Self.blockSize)
        node.put32(index < count ? UInt32(index + 1) : 0, at: 0) // ndFLink
        node.put32(UInt32(index - 1), at: 4) // ndBLink
        node[8] = 0xFF // ndType: leaf
        node[9] = 1 // ndNHeight
        node.put16(UInt16(records.count), at: 10)
        var offset = 14
        for (index, record) in records.enumerated() {
            node.put16(UInt16(offset), at: Self.blockSize - 2 * (index + 1))
            node.replaceSubrange(offset..<(offset + record.count), with: record)
            offset += record.count
        }
        node.put16(UInt16(offset), at: Self.blockSize - 2 * (records.count + 1))
        return node
    }
}

/// Wraps a raw volume in a Disk Copy 4.2 file: an 84-byte header with the size and checksum of the
/// data, then the data.
public func wrapInDiskCopy42(_ volume: Data, name: String) -> Data {
    var header = Data(count: 84)
    let name = MacRomanCodec.encodeWithReplacement(name).prefix(63)
    header[0] = UInt8(name.count)
    header.replaceSubrange(1..<(1 + name.count), with: name)
    header.put32(UInt32(volume.count), at: 64)
    header.put32(ClassicMacCRC.diskCopy42Checksum(volume), at: 72)
    header[80] = 0x03 // 1440K disk
    header[81] = 0x22 // Macintosh format
    header.put16(0x0100, at: 82) // Marks the file as Disk Copy 4.2.
    return header + volume
}

extension Data {
    fileprivate mutating func put16(_ value: UInt16, at offset: Int) {
        replaceSubrange(offset..<(offset + 2), with: value.bigEndianBytes)
    }

    fileprivate mutating func put32(_ value: UInt32, at offset: Int) {
        replaceSubrange(offset..<(offset + 4), with: value.bigEndianBytes)
    }

    /// Up to three extents, each a first block and a block count.
    fileprivate mutating func putExtents(_ extents: [(Int, Int)], at offset: Int) {
        for (index, extent) in extents.enumerated() {
            put16(UInt16(extent.0), at: offset + 4 * index)
            put16(UInt16(extent.1), at: offset + 4 * index + 2)
        }
    }
}
