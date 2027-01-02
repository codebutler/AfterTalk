// TimbuktuPUPCache.swift
// TimbuktuProtocol
//
// The pictures that both ends of a Timbuktu session keep.

import Foundation
import Utilities

// MARK: - Synchronized `PUP_Cache` (Small & Big LRU Heap)

/// Keeps the pictures that the host sent before, in the same slots as the host does.
///
/// Follows Timbuktu's `PUP_SmallCache` and `PUP_BigCache` (`ScreenShare_Client_DropIn.pef @
/// 0x1002f180..0x10030668`, `pef_0_QDC.ppc.pef @ 0x100151c8..0x100165f0`).
///
/// The host encoder and client decoder maintain identical heaps; every cache-miss blob (`1...32767` B)
/// is inserted with exact block alignment, overhead, split threshold, coalescing, compaction,
/// and LRU eviction order so slot IDs remain 100% synchronized across long sessions.
public struct TimbuktuPUPCache: Sendable {
    private struct Block: Sendable {
        /// Offset of the block before this one, so that a freed block can be merged with it.
        var previous = 0
        var blockSize: Int
        /// `-1` = sentinel, `0` = free, `1..<maxSlots` = active slot ID.
        var slotID: Int
        var lruStamp: Int32
        var dataLen: Int
        var payload: [UInt8]
    }

    public let isBig: Bool
    public let totalBytes: Int
    public let maxSlots: Int
    private let overhead: Int
    private let splitMinExtra: Int

    /// Active slot IDs `1...(maxSlots - 1)` mapped to heap byte offset (`0` = unused).
    private var slotTable: [Int]
    /// Contiguous heap blocks indexed by byte offset.
    private var blocks: [Int: Block]
    /// Blocks in the heap, which `insert(_:)` may have to walk.
    var blockCount: Int { blocks.count }
    private var lruClock: Int32 = 0
    private var freePayloadBytes: Int
    private var freeBlockCount: Int = 1
    private var firstFreeOffset: Int

    /// True if cache-hit IDs are encoded as a single `UInt8` (`maxSlots <= 256`);
    /// false if encoded as `CompactU16` (`FUN_1002f218`).
    public var usesSingleByteID: Bool {
        maxSlots <= 256
    }

    public init(cacheBytes: Int, maxSlots: Int) {
        if cacheBytes > 0 && maxSlots > 0 {
            self.isBig = true
            self.totalBytes = cacheBytes
            self.maxSlots = maxSlots
            self.overhead = 24
            self.splitMinExtra = 28
        } else {
            self.isBig = false
            self.totalBytes = 0xC000 // 48 KiB
            self.maxSlots = 0x100    // 256 slots (IDs 1..255)
            self.overhead = 12
            self.splitMinExtra = 16
        }
        let usable = max(self.overhead, self.totalBytes - 3 * self.overhead)
        self.freePayloadBytes = usable
        self.firstFreeOffset = self.overhead
        self.slotTable = [Int](repeating: 0, count: self.maxSlots)
        self.blocks = [:]

        // Head sentinel at offset 0
        self.blocks[0] = Block(
            blockSize: self.overhead,
            slotID: -1,
            lruStamp: 0x7FFF_FFFF,
            dataLen: 0,
            payload: []
        )
        // Initial single free block spanning [overhead ..< totalBytes - overhead]
        let freeSize = self.totalBytes - 2 * self.overhead
        self.blocks[self.overhead] = Block(
            blockSize: freeSize,
            slotID: 0,
            lruStamp: 0x7FFF_FFFF,
            dataLen: freeSize - self.overhead,
            payload: []
        )
        // Tail sentinel at offset (totalBytes - overhead)
        self.blocks[self.totalBytes - self.overhead] = Block(
            previous: self.overhead,
            blockSize: self.overhead,
            slotID: -1,
            lruStamp: 0,
            dataLen: self.isBig ? 0x7FFF_FFFF : 0xFFFF,
            payload: []
        )
    }

    /// Retrieves cached bytes for `slotID` (`1..<maxSlots`) and refreshes its LRU timestamp
    /// (`FUN_1002f6d4` / `FUN_1002ffec`).
    public mutating func get(slotID: Int) -> [UInt8]? {
        guard slotID >= 1, slotID < maxSlots else { return nil }
        let off = slotTable[slotID - 1]
        guard off > 0, var blk = blocks[off], blk.slotID == slotID else { return nil }
        lruClock &+= 1
        blk.lruStamp = lruClock
        blocks[off] = blk
        return blk.payload
    }

    /// Inserts `data` into the cache using the exact slot-assignment, eviction, compaction,
    /// and block-splitting algorithm of `FUN_1002f4ec` (`PUP_SmallCache`) / `FUN_1002fde0` (`PUP_BigCache`).
    @discardableResult
    public mutating func insert(_ data: [UInt8]) -> Int {
        let len = data.count
        guard len > 0, len <= totalBytes - 3 * overhead else { return 0 }

        // 1. Lowest unused 1-based slot ID (`1 ..< maxSlots`)
        var id = 1
        while id < maxSlots && slotTable[id - 1] != 0 {
            id += 1
        }
        if id >= maxSlots {
            let victim = findLRUOffset()
            guard victim > 0, let vblk = blocks[victim] else { return 0 }
            id = vblk.slotID
            freeBlock(at: victim)
        }

        // 2. Ensure at least one free block exists
        if freeBlockCount == 0 {
            let victim = findLRUOffset()
            guard victim > 0 else { return 0 }
            freeBlock(at: victim)
        }

        // 3. Evict LRU blocks until enough compactable free space is available
        //    compactable = freePayloadBytes + (freeBlockCount - 1) * overhead
        if isBig {
            // Verified PUP_BigCache quirk (`0x1002fe7c..0x1002fedc`):
            // when compactable < len, evict until compactable >= totalBytes / 4 (25% of heap)!
            if compactableFreeBytes() < len {
                evictOldest(untilFree: max(len, totalBytes / 4))
            }
        } else {
            // PUP_SmallCache (`0x1002f58c..0x1002f5c0`): evict only until compactable >= len
            evictOldest(untilFree: len)
        }

        // 4. First-fit search starting from firstFreeOffset; compact if no single free block fits
        var off = firstFreeOffset > 0 ? firstFreeOffset : overhead
        while let blk = blocks[off] {
            if blk.slotID < 0 { break }
            if blk.slotID == 0 && blk.dataLen >= len { break }
            off += blk.blockSize
        }
        if blocks[off]?.slotID ?? -1 < 0 {
            off = compact()
        }

        guard var blk = blocks[off], blk.slotID == 0, blk.dataLen >= len else {
            return 0
        }

        // 5. Place and optionally split (`FUN_1002f730` / `FUN_10030044`)
        freePayloadBytes -= blk.dataLen
        freeBlockCount -= 1
        if firstFreeOffset == off {
            firstFreeOffset = 0
        }

        // Split ONLY when blk.dataLen > len + splitMinExtra (strictly greater!)
        if blk.dataLen > len + splitMinExtra {
            let allocSize = (len + overhead + 3) & ~3
            let remOff = off + allocSize
            let remSize = blk.blockSize - allocSize
            blocks[off + blk.blockSize]?.previous = remOff
            blocks[remOff] = Block(
                previous: off,
                blockSize: remSize,
                slotID: 0,
                lruStamp: 0x7FFF_FFFF,
                dataLen: remSize - overhead,
                payload: []
            )
            freePayloadBytes += remSize - overhead
            freeBlockCount += 1
            if firstFreeOffset == 0 || remOff < firstFreeOffset {
                firstFreeOffset = remOff
            }
            blk.blockSize = allocSize
        }

        blk.slotID = id
        lruClock &+= 1
        blk.lruStamp = lruClock
        blk.dataLen = len
        blk.payload = data
        blocks[off] = blk
        slotTable[id - 1] = off

        if firstFreeOffset == 0 && freeBlockCount > 0 {
            var scan = overhead
            while let sblk = blocks[scan] {
                if sblk.slotID == 0 {
                    firstFreeOffset = scan
                    break
                }
                if sblk.slotID < 0 { break }
                scan += sblk.blockSize
            }
        }
        return id
    }

    /// Frees the least recently used blocks until `byteCount` bytes are free after compaction.
    ///
    /// Sorts the blocks once. Searching the heap for every victim would take time with the square of the number
    /// of blocks, and a host can fill the heap with tens of thousands of small ones.
    private mutating func evictOldest(untilFree byteCount: Int) {
        guard compactableFreeBytes() < byteCount else { return }
        let oldestFirst = blocks.filter { $0.value.slotID > 0 }.sorted { $0.value.lruStamp < $1.value.lruStamp }
        for (offset, _) in oldestFirst {
            guard compactableFreeBytes() < byteCount else { return }
            freeBlock(at: offset)
        }
    }

    private func compactableFreeBytes() -> Int {
        freePayloadBytes + max(0, freeBlockCount - 1) * overhead
    }

    private func findLRUOffset() -> Int {
        var minLRU: Int32 = 0x7FFF_FFFF
        var best = 0
        var off = overhead
        while let blk = blocks[off] {
            if blk.lruStamp < minLRU {
                if blk.slotID < 0 {
                    return best
                }
                best = off
                minLRU = blk.lruStamp
            }
            off += blk.blockSize
        }
        return best
    }

    private mutating func freeBlock(at off: Int) {
        guard var blk = blocks[off], blk.slotID > 0 else { return }
        slotTable[blk.slotID - 1] = 0
        blk.slotID = 0
        blk.lruStamp = 0x7FFF_FFFF
        blk.dataLen = blk.blockSize - overhead
        blk.payload = []
        blocks[off] = blk

        freePayloadBytes += blk.dataLen
        freeBlockCount += 1
        if firstFreeOffset == 0 || off < firstFreeOffset {
            firstFreeOffset = off
        }

        coalesceWithNext(at: off)
        // Coalesce with the previous block if it is also free
        if blk.previous >= overhead {
            coalesceWithNext(at: blk.previous)
        }
    }

    private mutating func coalesceWithNext(at off: Int) {
        guard var blk = blocks[off], blk.slotID == 0 else { return }
        let nextOff = off + blk.blockSize
        guard let next = blocks[nextOff], next.slotID == 0 else { return }
        blocks.removeValue(forKey: nextOff)
        freePayloadBytes += overhead
        freeBlockCount -= 1
        blk.blockSize += next.blockSize
        blk.dataLen = blk.blockSize - overhead
        blocks[off] = blk
        blocks[off + blk.blockSize]?.previous = off
        if firstFreeOffset == nextOff {
            firstFreeOffset = off
        }
    }

    /// Slides all active blocks after `firstFreeOffset` down to pack free space into a single
    /// contiguous free block at the end (`FUN_1002fa20` / `FUN_1003033c`).
    private mutating func compact() -> Int {
        var activeBlocks: [Block] = []
        var off = overhead
        while let blk = blocks[off] {
            if blk.slotID < 0 { break }
            if blk.slotID > 0 {
                activeBlocks.append(blk)
            }
            off += blk.blockSize
        }

        let tailOff = totalBytes - overhead
        var tailSentinel = blocks[tailOff]!
        let headSentinel = blocks[0]!
        blocks.removeAll(keepingCapacity: true)
        blocks[0] = headSentinel

        var writeOff = overhead
        var previous = 0
        for var blk in activeBlocks {
            blk.previous = previous
            previous = writeOff
            blocks[writeOff] = blk
            slotTable[blk.slotID - 1] = writeOff
            writeOff += blk.blockSize
        }

        let freeSize = tailOff - writeOff
        blocks[writeOff] = Block(
            previous: previous,
            blockSize: freeSize,
            slotID: 0,
            lruStamp: 0x7FFF_FFFF,
            dataLen: freeSize - overhead,
            payload: []
        )
        tailSentinel.previous = writeOff
        blocks[tailOff] = tailSentinel
        freePayloadBytes = freeSize - overhead
        freeBlockCount = 1
        firstFreeOffset = writeOff
        return writeOff
    }
}
