// TimbuktuQDPDecoder.swift
// TimbuktuProtocol
//
// Pure-Swift, WASI-compatible decoder (and loopback encoder) for Farallon / Netopia Timbuktu Pro's
// QuickDraw Compression / Playback (`QDC` / `QDP`) framebuffer stream.
//
// Verified byte-for-byte against BOTH sides:
// - Host encoder: `pef_0_QDC.ppc.pef` (`SHA-256: bed3e39e03192e18e3dda59bee4d6ff4a44db48dde242a5fffaa10a40a31f9c8`)
// - Client decoder: `ScreenShare_Client_DropIn.pef` (`SHA-256: a12fa3571a93850f34192762a3f47e3402050acb48ee2f3654fb9a47325830d2`)
// - Spec: `docs/reverse-engineering/11-timbuktu.md` §5.2.
//
// Includes:
// - Unframed preamble (`0x07` B&W, `0x3B <depth>` color, `0x78` version + `PUP_Cache` geometry)
// - High-bit stream control messages (`0x80`, `0x81`, `0x82`, `0x83`, `0xFE`)
// - Framed chunk layer (`0x71..0x77` with 3-byte `[op][len:u16 BE]` header)
// - `CoordCoder` (`CompactU16`, `DeltaCoord`, `DeltaPoint`, `DeltaRect` with 128-entry hash tables)
// - Exact lockstep `PUP_SmallCache` (48 KiB / 256 slots) & `PUP_BigCache` (1 MiB / 4096 slots,
//   including the verified 25%-eviction quirk at `0x1002fe7c..0x1002fedc`)
// - 64-entry scanline repeat ring buffer, 8/16/24-bit RLE, and `0x33` 8/16/24-bit differential codec
//   (including the verified 3-wire-byte RGB format for 32-bit mode and `qdpVer >= 11` leading `0x00`)
// - All 128 `0x77` inner opcodes, 7-slot GrafPort state, 7-deep SaveBits stack, CLUT (`0x3A`),
//   RGBA8888 rendering, and pure-Swift PNG encoding (ISO/IEC 15948).

public import Foundation
import Utilities

// MARK: - Control Messages Multiplexed on the ScreenShare Stream

/// Non-QDP session control message (`0x80..0xFE`) received on the Host → Client ScreenShare stream
/// (`ScreenShare_Client_DropIn.pef` `FUN_1001c428 @ 0x1001c428`,
/// `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10003920..0x10004eb4`).
public enum TimbuktuStreamControlMessage: Sendable, Equatable {
    /// `0x80` (11 B): Host mode grant (Control vs Observe) and cursor position.
    case modeChanged(isControl: Bool, cursorX: Int, cursorY: Int)
    /// `0x81` (`10 + nameLen` B): Host `'FOND'` font table entry (`isSentinel == true` when `sizeMask == 0`).
    case hostFont(fontID: Int16, sizeMask0: UInt16, sizeMask1: UInt16, sizeMask2: UInt16, name: String, isSentinel: Bool)
    /// `0x82` (5 B): Host capability bitmask (`0x01000000` compact keys, `0x04000000` clipboard, `0x08000000` drag).
    case hostCapabilities(UInt32)
    /// `0x83` (5 B): In-band host cursor position update (`ver >= 9`).
    case cursorMoved(x: Int, y: Int)
    /// `0xFE` (1 B): Graceful host disconnect (sent to non-Mac clients).
    case hostDisconnect
}

// MARK: - Synchronized `PUP_Cache` (Small & Big LRU Heap)

/// Exact lockstep implementation of Timbuktu's `PUP_SmallCache` and `PUP_BigCache` LRU slot heaps
/// (`ScreenShare_Client_DropIn.pef @ 0x1002f180..0x10030668`, `pef_0_QDC.ppc.pef @ 0x100151c8..0x100165f0`).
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

// MARK: - Delta Coordinate Codec (`CoordCoder`, `0x1002eb9c..0x1002f078`)

/// Stateful delta & 128-entry hash-table coordinate decoder matching `ScreenShare_Client_DropIn.pef`
/// (`FUN_1002eb9c`, `FUN_1002ebd0`, `FUN_1002ed48`, `FUN_1002ee6c`) and `pef_0_QDC.ppc.pef`.
public struct TimbuktuCoordCoder: Sendable {
    public struct Point: Sendable, Equatable {
        public var v: Int16 // y
        public var h: Int16 // x
        public init(v: Int16 = 0, h: Int16 = 0) { self.v = v; self.h = h }
    }

    public struct Rect: Sendable, Equatable {
        public var top: Int16
        public var left: Int16
        public var bottom: Int16
        public var right: Int16
        public var width: Int { max(0, Int(right) - Int(left)) }
        public var height: Int { max(0, Int(bottom) - Int(top)) }
        public init(top: Int16 = 0, left: Int16 = 0, bottom: Int16 = 0, right: Int16 = 0) {
            self.top = top; self.left = left; self.bottom = bottom; self.right = right
        }
    }

    private var prevX: Int16 = 0
    private var tableX = [Int16](repeating: 0, count: 128)
    private var prevY: Int16 = 0
    private var tableY = [Int16](repeating: 0, count: 128)

    private var prevPtV: Int16 = 0
    private var prevPtH: Int16 = 0
    private var tablePt = [(dv: Int16, dh: Int16)](repeating: (0, 0), count: 128)

    private var prevRectTop: Int16 = 0
    private var prevRectLeft: Int16 = 0
    private var prevRectH: Int16 = 0
    private var prevRectW: Int16 = 0
    private var tableRect = [(dt: Int16, dl: Int16, dh: Int16, dw: Int16)](repeating: (0, 0, 0, 0), count: 128)

    public init() {}

    public mutating func reset() {
        self = TimbuktuCoordCoder()
    }

    /// Reads `CompactU16` (`FUN_1002eb9c`): `0x00..0xFE` as 1 byte, `0xFF + u16 BE` as 3 bytes.
    public static func readCompactU16(_ buf: [UInt8], cursor: inout Int) throws -> UInt16 {
        guard cursor < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated CompactU16") }
        let first = buf[cursor]
        cursor += 1
        if first != 0xFF {
            return UInt16(first)
        }
        guard cursor + 2 <= buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated CompactU16 (3B)") }
        let val = (UInt16(buf[cursor]) << 8) | UInt16(buf[cursor + 1])
        cursor += 2
        return val
    }

    /// Reads `DeltaX` (`FUN_1002ecd8` → `FUN_1002ebd0`).
    public mutating func readDeltaX(_ buf: [UInt8], cursor: inout Int) throws -> Int16 {
        let d = try Self.readDelta16(buf, cursor: &cursor, table: &tableX)
        prevX = prevX &+ d
        return prevX
    }

    /// Reads `DeltaY` (`FUN_1002ed10` → `FUN_1002ebd0`).
    public mutating func readDeltaY(_ buf: [UInt8], cursor: inout Int) throws -> Int16 {
        let d = try Self.readDelta16(buf, cursor: &cursor, table: &tableY)
        prevY = prevY &+ d
        return prevY
    }

    private static func readDelta16(_ buf: [UInt8], cursor: inout Int, table: inout [Int16]) throws -> Int16 {
        guard cursor < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated DeltaCoord") }
        let f = buf[cursor]
        cursor += 1
        if (f & 0x80) != 0 {
            return table[Int(f & 0x7F)]
        }
        var hi: UInt16 = 0
        var lo: UInt16 = 0
        if (f & 0x01) != 0 {
            guard cursor < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated DeltaCoord hi") }
            hi = UInt16(buf[cursor]); cursor += 1
        }
        if (f & 0x02) != 0 {
            guard cursor < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated DeltaCoord lo") }
            lo = UInt16(buf[cursor]); cursor += 1
        }
        var mag = (hi << 8) | lo
        if (f & 0x04) != 0 { mag |= 0x0100 }
        if (f & 0x08) != 0 { mag |= 0x0200 }
        if (f & 0x10) != 0 { mag |= 0x0400 }
        if (f & 0x20) != 0 { mag |= 0x0800 }
        let signedMag = Int16(bitPattern: mag)
        let d: Int16 = (f & 0x40) != 0 ? (0 &- signedMag) : signedMag
        table[Int(UInt16(bitPattern: d) & 0x7F)] = d
        return d
    }

    /// Reads `DeltaPoint` (`FUN_1002ed48`) in QuickDraw `(v, h)` order.
    public mutating func readDeltaPoint(_ buf: [UInt8], cursor: inout Int) throws -> Point {
        guard cursor < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated DeltaPoint") }
        let f = buf[cursor]
        cursor += 1
        let dv: Int16
        let dh: Int16
        if (f & 0x80) != 0 {
            let e = tablePt[Int(f & 0x7F)]
            dv = e.dv; dh = e.dh
        } else {
            var b = [UInt8](repeating: 0, count: 4)
            for i in 0..<4 {
                if (f & UInt8(1 << i)) != 0 {
                    guard cursor < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated DeltaPoint bytes") }
                    b[i] = buf[cursor]; cursor += 1
                }
            }
            let magV = (UInt16(b[0]) << 8) | UInt16(b[1])
            var magH = (UInt16(b[2]) << 8) | UInt16(b[3])
            if (f & 0x10) != 0 { magH |= 0x0100 }
            let sv = Int16(bitPattern: magV)
            let sh = Int16(bitPattern: magH)
            dv = (f & 0x40) != 0 ? (0 &- sv) : sv
            dh = (f & 0x20) != 0 ? (0 &- sh) : sh
            let idx = (Int(UInt16(bitPattern: dh) & 0x0F) << 3) | Int(UInt16(bitPattern: dv) & 0x07)
            tablePt[idx] = (dv, dh)
        }
        prevPtV = prevPtV &+ dv
        prevPtH = prevPtH &+ dh
        return Point(v: prevPtV, h: prevPtH)
    }

    /// Reads `DeltaRect` (`FUN_1002ee6c`): updates `(top, left, height, width)` and returns `(top, left, bottom, right)`.
    public mutating func readDeltaRect(_ buf: [UInt8], cursor: inout Int) throws -> Rect {
        guard cursor < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated DeltaRect") }
        let f0 = buf[cursor]
        cursor += 1
        let dt: Int16
        let dl: Int16
        let dh: Int16
        let dw: Int16
        if (f0 & 0x80) != 0 {
            let e = tableRect[Int(f0 & 0x7F)]
            dt = e.dt; dl = e.dl; dh = e.dh; dw = e.dw
        } else {
            guard cursor < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated DeltaRect f1") }
            let f1 = buf[cursor]
            cursor += 1
            var b = [UInt8](repeating: 0, count: 8)
            for i in 0..<8 {
                if (f1 & UInt8(1 << i)) != 0 {
                    guard cursor < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated DeltaRect bytes") }
                    b[i] = buf[cursor]; cursor += 1
                }
            }
            var magT = (UInt16(b[0]) << 8) | UInt16(b[1])
            var magL = (UInt16(b[2]) << 8) | UInt16(b[3])
            let magH = (UInt16(b[4]) << 8) | UInt16(b[5])
            var magW = (UInt16(b[6]) << 8) | UInt16(b[7])
            if (f0 & 0x02) != 0 { magT |= 0x0100 }
            if (f0 & 0x04) != 0 { magL |= 0x0100 }
            if (f0 & 0x01) != 0 { magW |= 0x0100 }
            let st = Int16(bitPattern: magT)
            let sl = Int16(bitPattern: magL)
            let sh = Int16(bitPattern: magH)
            let sw = Int16(bitPattern: magW)
            dt = (f0 & 0x20) != 0 ? (0 &- st) : st
            dl = (f0 & 0x40) != 0 ? (0 &- sl) : sl
            dh = (f0 & 0x08) != 0 ? (0 &- sh) : sh
            dw = (f0 & 0x10) != 0 ? (0 &- sw) : sw
            let idx = (Int(UInt16(bitPattern: dl) & 3) << 5)
                | (Int(UInt16(bitPattern: dt) & 3) << 3)
                | (Int(UInt16(bitPattern: dw) & 3) << 1)
                | Int(UInt16(bitPattern: dh) & 1)
            tableRect[idx] = (dt, dl, dh, dw)
        }
        prevRectTop = prevRectTop &+ dt
        prevRectLeft = prevRectLeft &+ dl
        prevRectH = prevRectH &+ dh
        prevRectW = prevRectW &+ dw
        return Rect(
            top: prevRectTop,
            left: prevRectLeft,
            bottom: prevRectTop &+ prevRectH,
            right: prevRectLeft &+ prevRectW
        )
    }
}

// MARK: - Complete QDP Stream Decoder & RGBA8888 Compositor

/// Stateful streaming decoder for Timbuktu Pro's `QDC` / `QDP` QuickDraw Compression stream
/// and multiplexed `0x80..0xFE` session control messages.
///
/// Feed arbitrary chunks of bytes received from ADSP or TCP into ``feed(_:)``; the decoder
/// handles partial frames across packet boundaries, maintains the native-depth backing store
/// (`1`, `2`, `4`, `8`, `16`, or `32` bpp) + 256-entry CLUT + 7-slot GrafPort cache + 7-deep
/// SaveBits stack + synchronized `PUP_Cache`, and produces crisp RGBA8888 frames and PNGs.
public final class TimbuktuQDPDecoder {
    private enum StreamState {
        case unframedInit
        case framedChunks
    }

    private struct PortState {
        var origin = TimbuktuCoordCoder.Point(v: 0, h: 0)
        /// The clipping region (`clipRgn`), `nil` when nothing is clipped.
        var clip: PortClip? = nil
        /// The part of the window that no other window covers (`visRgn`).
        var visible: PortClip? = nil
        var fgColor: UInt32 = 0x0000_0000 // black
        var bgColor: UInt32 = 0x00FF_FFFF // white
        var hiliteColor: UInt32 = 0x0000_0001
        var hiliteOneShot = false
        var penMode: UInt8 = 8 // patCopy
        var penSize = TimbuktuCoordCoder.Point(v: 1, h: 1)
        var penLoc = TimbuktuCoordCoder.Point(v: 0, h: 0)
        var patAlign = TimbuktuCoordCoder.Point(v: 0, h: 0)
        var fillPat: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0]       // white
        var penPat: [UInt8]  = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF] // black
        var backPat: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0]       // white
        var fillPixPat: PixPatData? = nil
        var penPixPat: PixPatData? = nil
        var backPixPat: PixPatData? = nil
    }

    /// A region that limits drawing in a port, in the port's local coordinates.
    private struct PortClip {
        var bounds: TimbuktuCoordCoder.Rect
        /// `nil` when the region is the rectangle `bounds`.
        var region: TimbuktuRegion? = nil
        /// How far the region has moved since it was sent. `bounds` has moved already.
        var moved = (h: 0, v: 0)
    }

    /// The pixels of the screen that the active port may draw to.
    private struct DrawingArea {
        var minX: Int, minY: Int, maxX: Int, maxY: Int
        /// Regions that limit the area further, and where their coordinate 0, 0 is on the screen.
        var regions: [(region: TimbuktuRegion, h: Int, v: Int)] = []
    }

    private struct PixPatData {
        let width: Int
        let height: Int
        let pixels: [UInt32]
    }

    private struct RegionData {
        let bbox: TimbuktuCoordCoder.Rect
        /// Sorted scanline transition rows `(y, sortedXTransitions)` for non-rectangular regions;
        /// empty when the region is simply `bbox`.
        let rows: [(y: Int, xs: [Int])]
        /// Rows and X transitions, the size a region is limited by.
        var transitionCount: Int { rows.reduce(0) { $0 + 1 + $1.xs.count } }
    }

    private struct SavedBits {
        let rect: TimbuktuCoordCoder.Rect
        let pixels: [UInt32]
    }

    private struct StagedBitmap {
        let bpp: Int
        let bytesPerRow: Int
        let totalRows: Int
        var rowsLoaded: Int
        var data: [UInt8]
    }

    /// Standard QuickDraw 8×8 patterns (`0=dkGray, 1=ltGray, 2=gray, 3=black, 4=white`).
    private static let stdPatterns: [[UInt8]] = [
        [0x77, 0xDD, 0x77, 0xDD, 0x77, 0xDD, 0x77, 0xDD], // 0: dkGray
        [0x88, 0x22, 0x88, 0x22, 0x88, 0x22, 0x88, 0x22], // 1: ltGray
        [0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55], // 2: gray
        [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], // 3: black
        [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], // 4: white
    ]

    // Framebuffer state
    public private(set) var width: Int
    public private(set) var height: Int
    public private(set) var pixelDepth: Int
    public private(set) var qdpVersion: UInt16 = 0
    public private(set) var sequenceNumber: UInt64 = 0
    public private(set) var cursorX: Int = 0
    public private(set) var cursorY: Int = 0
    public private(set) var cursor: TimbuktuCursor?

    /// Native pixel backing store (`width * height` entries):
    /// - `bpp <= 8`: CLUT index `0..255` (1bpp: `0` = white, `1` = black)
    /// - `bpp == 16`: RGB555 `0RRRRRGGGGGBBBBB`
    /// - `bpp == 32`: `0x00RRGGBB`
    ///
    /// Pixels that the host hasn't drawn yet also have the bit `undrawnFlag`. Drawing replaces it with the color.
    private var nativePixels: [UInt32]
    /// Marks a pixel that is white only because nothing was drawn there. Above the bits of every pixel depth.
    private static let undrawnFlag: UInt32 = 0x8000_0000
    /// Whether the host has drawn anything. The size and the colors of the screen come before the first picture.
    private var hasDrawn = false
    /// 256-entry CLUT storing `(r, g, b)` 8-bit channels for `bpp <= 8`.
    private var clut: [(r: UInt8, g: UInt8, b: UInt8)]

    // Stream & QDP parser state
    private var buffer = [UInt8]()
    private var readOffset = 0
    private var state: StreamState = .unframedInit
    private var coords = TimbuktuCoordCoder()
    private var pupCache = TimbuktuPUPCache(cacheBytes: 0, maxSlots: 0)
    private var ports: [PortState] = (0..<7).map { _ in PortState() }
    private var activePortIndex = 0
    private var saveStack: [SavedBits] = []
    private var stagedBitmap: StagedBitmap?
    private var stagedRegion: RegionData?
    /// Points of a polygon too large for one chunk (`0x75`/`0x76`), in local coordinates. The drawing opcode
    /// that follows names it with the size `0xFFFF`, as for ``stagedRegion``.
    private var stagedPolygon: [TimbuktuCoordCoder.Point] = []
    /// Pixels and bytes drawn, decoded or copied since `feed(_:)` was called, compared with `workLimit`.
    private var workDone = 0
    /// Screens' worth of work the current `feed(_:)` call may do.
    private var workScreens = TimbuktuQDPDecoder.maxScreensPerRead

    /// Creates a decoder with a cleared framebuffer.
    ///
    /// The initial size comes from the host's session setup reply, so it is untrusted: it is clamped
    /// to the same limits that opcode `0x39` (Set Screen Dimensions) enforces.
    public init(initialWidth: Int = 640, initialHeight: Int = 480, initialDepth: Int = 8) {
        let clampedWidth = min(max(1, initialWidth), Self.maxScreenDimension)
        self.width = clampedWidth
        self.height = min(max(1, initialHeight), Self.maxScreenDimension, Self.maxScreenPixels / clampedWidth)
        self.pixelDepth = Self.sanitizeDepth(initialDepth)
        self.nativePixels = [UInt32](repeating: Self.undrawnFlag, count: self.width * self.height)
        self.clut = Self.defaultMacCLUT(forDepth: self.pixelDepth)
    }

    /// Feeds raw bytes from the Timbuktu ScreenShare stream into the decoder.
    ///
    /// Returns any multiplexed control messages (`0x80..0xFE`) encountered and whether at least
    /// one visual update was applied to the framebuffer.
    @discardableResult
    public func feed(_ chunk: Data) throws -> (controls: [TimbuktuStreamControlMessage], updated: Bool) {
        guard !chunk.isEmpty else { return ([], false) }
        buffer.append(contentsOf: chunk)
        workDone = 0
        workScreens = Self.maxScreensPerRead * (1 + chunk.count / Self.readSizeForWorkLimit)

        var controls: [TimbuktuStreamControlMessage] = []
        var updated = false

        parseLoop: while readOffset < buffer.count {
            let lead = buffer[readOffset]

            // High-bit bytes (0x80..0xFF) are multiplexed session control messages
            // (`ScreenShare_Client_DropIn.pef` `FUN_1001c854` -> `FUN_1001c428`).
            if lead >= 0x80 {
                guard let msg = try parseControlMessage() else {
                    break parseLoop // need more bytes
                }
                controls.append(msg)
                continue
            }

            switch state {
            case .unframedInit:
                // State 0 (`FUN_1002ae20`): 0x07 (1B), 0x3B <depth> (2B), or 0x78 <ver> [cache]
                if lead == 0x07 {
                    readOffset += 1
                    try switchDepth(1)
                    updated = true
                } else if lead == 0x3B {
                    guard availableBytes >= 2 else { break parseLoop }
                    let depth = Int(buffer[readOffset + 1])
                    readOffset += 2
                    try switchDepth(depth)
                    updated = true
                } else if lead == 0x78 {
                    guard availableBytes >= 3 else { break parseLoop }
                    let ver = (UInt16(buffer[readOffset + 1]) << 8) | UInt16(buffer[readOffset + 2])
                    if ver >= 10 {
                        guard availableBytes >= 9 else { break parseLoop }
                        let cacheBytes = (Int(buffer[readOffset + 3]) << 24)
                            | (Int(buffer[readOffset + 4]) << 16)
                            | (Int(buffer[readOffset + 5]) << 8)
                            | Int(buffer[readOffset + 6])
                        let maxSlots = (Int(buffer[readOffset + 7]) << 8) | Int(buffer[readOffset + 8])
                        // Both sides must evict the same slots, so a smaller cache than the host's would
                        // corrupt the picture. Refuse one that is too large instead.
                        guard cacheBytes <= Self.maxCacheBytes else {
                            throw TimbuktuError.qdpDecodeFailed("Oversized 0x78 cache (\(cacheBytes) bytes)")
                        }
                        readOffset += 9
                        qdpVersion = ver
                        coords.reset()
                        pupCache = TimbuktuPUPCache(cacheBytes: cacheBytes, maxSlots: maxSlots)
                    } else {
                        readOffset += 3
                        qdpVersion = ver
                        coords.reset()
                        pupCache = TimbuktuPUPCache(cacheBytes: 0, maxSlots: 0)
                    }
                    resetPorts()
                    state = .framedChunks
                } else {
                    throw TimbuktuError.qdpDecodeFailed(
                        "Unexpected unframed QDP byte 0x\(lead.hex(2))"
                    )
                }

            case .framedChunks:
                // State 2 (`FUN_1002df2c`): 0x07/0x3B drop back to unframedInit; 0x71..0x77 framed.
                if lead == 0x07 || lead == 0x3B {
                    state = .unframedInit
                    continue
                }
                if lead == 0x78 {
                    state = .unframedInit
                    continue
                }
                guard lead >= 0x71 && lead <= 0x77 else {
                    throw TimbuktuError.qdpDecodeFailed(
                        "Unexpected framed QDP chunk opcode 0x\(lead.hex(2))"
                    )
                }
                guard availableBytes >= 3 else { break parseLoop }
                let payloadLen = (Int(buffer[readOffset + 1]) << 8) | Int(buffer[readOffset + 2])
                guard availableBytes >= 3 + payloadLen else { break parseLoop }
                let payload = Array(buffer[(readOffset + 3)..<(readOffset + 3 + payloadLen)])
                readOffset += 3 + payloadLen

                if try handleFramedChunk(opcode: lead, payload: payload) {
                    updated = true
                }
            }
        }

        // Compact consumed prefix to avoid unbounded growth
        if readOffset > 0 {
            if readOffset >= buffer.count {
                buffer.removeAll(keepingCapacity: true)
                readOffset = 0
            } else if readOffset > 4096 {
                buffer.removeFirst(readOffset)
                readOffset = 0
            }
        }

        if updated {
            sequenceNumber &+= 1
        }
        return (controls, updated)
    }

    /// Counts `amount` pixels (or bytes) of work and throws once the current `feed(_:)` call has done too much.
    ///
    /// QDP can ask for a lot of drawing in very few bytes: a cached full-screen rectangle (`0x46`) is 2 bytes,
    /// a cached bitmap 3. Without a limit, one 64 KB chunk keeps the decoder busy for minutes.
    /// The limit is relative to the screen size, so it doesn't depend on what a real host draws at once.
    private func charge(_ amount: Int) throws {
        try charge(amount, screenPixels: width * height)
    }

    /// Counts work against the limit for a screen with this many pixels, which may be one that is about to be set up.
    private func charge(_ amount: Int, screenPixels: Int) throws {
        workDone += max(0, amount)
        guard workDone <= workScreens * max(screenPixels, Self.minScreenPixelsForWorkLimit) else {
            throw TimbuktuError.qdpDecodeFailed("Too much drawing for the amount of data")
        }
    }

    /// Renders the current native framebuffer to an RGBA8888 ``TimbuktuFrame`` snapshot.
    public func snapshot() -> TimbuktuFrame {
        let count = width * height
        var dst = [UInt8](repeating: 0, count: count * 4)
        switch pixelDepth {
        case 1:
            // Classic Mac 1bpp: 0 = white, 1 = black
            for i in 0..<count {
                let c: UInt8 = (nativePixels[i] & 1) == 0 ? 0xFF : 0x00
                let o = i * 4
                dst[o] = c; dst[o + 1] = c; dst[o + 2] = c; dst[o + 3] = 0xFF
            }
        case 2, 4, 8:
            for i in 0..<count {
                let entry = clut[Int(nativePixels[i] & 0xFF)]
                let o = i * 4
                dst[o] = entry.r; dst[o + 1] = entry.g; dst[o + 2] = entry.b; dst[o + 3] = 0xFF
            }
        case 16:
            // RGB555: 0RRRRRGGGGGBBBBB; 5->8 expansion (c5 << 3) | (c5 >> 2)
            for i in 0..<count {
                let px = nativePixels[i]
                let r5 = UInt8((px >> 10) & 0x1F)
                let g5 = UInt8((px >> 5) & 0x1F)
                let b5 = UInt8(px & 0x1F)
                let o = i * 4
                dst[o]     = (r5 << 3) | (r5 >> 2)
                dst[o + 1] = (g5 << 3) | (g5 >> 2)
                dst[o + 2] = (b5 << 3) | (b5 >> 2)
                dst[o + 3] = 0xFF
            }
        default:
            // 32bpp: 0x00RRGGBB
            for i in 0..<count {
                let px = nativePixels[i]
                let o = i * 4
                dst[o]     = UInt8((px >> 16) & 0xFF)
                dst[o + 1] = UInt8((px >> 8) & 0xFF)
                dst[o + 2] = UInt8(px & 0xFF)
                dst[o + 3] = 0xFF
            }
        }
        let rgba = Data(dst)
        return TimbuktuFrame(
            width: width,
            height: height,
            pixelDepth: pixelDepth,
            rgba: rgba,
            sequenceNumber: sequenceNumber,
            cursorX: cursorX,
            cursorY: cursorY,
            cursor: cursor,
            hasPicture: hasDrawn,
            isFullyDrawn: hasDrawn && !nativePixels.contains { $0 & Self.undrawnFlag != 0 }
        )
    }

    // MARK: - Multiplexed Control Messages (`0x80..0xFE`)

    private var availableBytes: Int { buffer.count - readOffset }

    private func parseControlMessage() throws -> TimbuktuStreamControlMessage? {
        let op = buffer[readOffset]
        switch op {
        case 0x80:
            // 11 bytes: [0x80][clientId:4][isControl:u8][pad:u8][v:i16 BE][h:i16 BE]
            guard availableBytes >= 11 else { return nil }
            let isControl = buffer[readOffset + 5] != 0
            let v = Int(Int16(bitPattern: (UInt16(buffer[readOffset + 7]) << 8) | UInt16(buffer[readOffset + 8])))
            let h = Int(Int16(bitPattern: (UInt16(buffer[readOffset + 9]) << 8) | UInt16(buffer[readOffset + 10])))
            readOffset += 11
            cursorX = h
            cursorY = v
            return .modeChanged(isControl: isControl, cursorX: h, cursorY: v)

        case 0x81:
            // 10 + nameLen bytes: [0x81][fontID:i16][mask0:u16][mask1:u16][mask2:u16][nameLen:u8][name]
            guard availableBytes >= 10 else { return nil }
            let nameLen = Int(buffer[readOffset + 9])
            guard availableBytes >= 10 + nameLen else { return nil }
            let fontID = Int16(bitPattern: (UInt16(buffer[readOffset + 1]) << 8) | UInt16(buffer[readOffset + 2]))
            let m0 = (UInt16(buffer[readOffset + 3]) << 8) | UInt16(buffer[readOffset + 4])
            let m1 = (UInt16(buffer[readOffset + 5]) << 8) | UInt16(buffer[readOffset + 6])
            let m2 = (UInt16(buffer[readOffset + 7]) << 8) | UInt16(buffer[readOffset + 8])
            let nameBytes = Data(buffer[(readOffset + 10)..<(readOffset + 10 + nameLen)])
            let name = MacRomanCodec.decode(nameBytes) ?? ""
            readOffset += 10 + nameLen
            let isSentinel = (m0 == 0 && m1 == 0 && m2 == 0)
            return .hostFont(fontID: fontID, sizeMask0: m0, sizeMask1: m1, sizeMask2: m2, name: name, isSentinel: isSentinel)

        case 0x82:
            // 5 bytes: [0x82][caps:u32 BE]
            guard availableBytes >= 5 else { return nil }
            let caps = (UInt32(buffer[readOffset + 1]) << 24)
                | (UInt32(buffer[readOffset + 2]) << 16)
                | (UInt32(buffer[readOffset + 3]) << 8)
                | UInt32(buffer[readOffset + 4])
            readOffset += 5
            return .hostCapabilities(caps)

        case 0x83:
            // 5 bytes: [0x83][v:i16 BE][h:i16 BE]
            guard availableBytes >= 5 else { return nil }
            let v = Int(Int16(bitPattern: (UInt16(buffer[readOffset + 1]) << 8) | UInt16(buffer[readOffset + 2])))
            let h = Int(Int16(bitPattern: (UInt16(buffer[readOffset + 3]) << 8) | UInt16(buffer[readOffset + 4])))
            readOffset += 5
            cursorX = h
            cursorY = v
            return .cursorMoved(x: h, y: v)

        case 0xFE:
            readOffset += 1
            return .hostDisconnect

        default:
            throw TimbuktuError.qdpDecodeFailed(
                "Unknown high-bit Timbuktu stream opcode 0x\(op.hex(2))"
            )
        }
    }

    // MARK: - Framed Chunks (`0x71..0x77`)

    private func handleFramedChunk(opcode: UInt8, payload: [UInt8]) throws -> Bool {
        var c = 0
        switch opcode {
        case 0x71:
            // Start staged bitmap: [rowsInChunk:i16][bpp:u8][pad:u8][bytesPerRow:i16][totalRows:i16][PUP bitmap]
            guard payload.count >= 8 else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x71 chunk") }
            let rowsInChunk = Int(readI16(payload, at: 0))
            let bpp = Int(payload[2])
            let bytesPerRow = Int(readI16(payload, at: 4))
            let totalRows = Int(readI16(payload, at: 6))
            guard rowsInChunk >= 0, bytesPerRow >= 0, totalRows >= 0,
                  Self.isValidBitsPerPixel(bpp) else {
                throw TimbuktuError.qdpDecodeFailed("Invalid 0x71 staged bitmap parameters (rows=\(rowsInChunk), bpp=\(bpp), bpr=\(bytesPerRow), totalRows=\(totalRows))")
            }
            let (totalBytes, mulOverflow) = bytesPerRow.multipliedReportingOverflow(by: totalRows)
            guard !mulOverflow, totalBytes <= Self.maxStagedBitmapBytes else {
                throw TimbuktuError.qdpDecodeFailed("Oversized 0x71 staged bitmap (\(bytesPerRow)x\(totalRows))")
            }
            try charge(totalBytes)
            c = 8
            var bmp = StagedBitmap(
                bpp: bpp,
                bytesPerRow: bytesPerRow,
                totalRows: totalRows,
                rowsLoaded: 0,
                data: [UInt8](repeating: 0, count: totalBytes)
            )
            let decoded = try decodeCachedNativeBitmap(payload, cursor: &c, bytesPerRow: bytesPerRow, height: rowsInChunk, bpp: bpp)
            let copyCount = min(decoded.count, bmp.data.count)
            for i in 0..<copyCount { bmp.data[i] = decoded[i] }
            bmp.rowsLoaded = rowsInChunk
            stagedBitmap = bmp
            return false

        case 0x72:
            // Continue staged bitmap: [rowsInChunk:i16][PUP bitmap]
            guard payload.count >= 2, var bmp = stagedBitmap else {
                throw TimbuktuError.qdpDecodeFailed("Invalid 0x72 continuation chunk")
            }
            let rowsInChunk = Int(readI16(payload, at: 0))
            stagedBitmap = nil // `bmp` is the only owner now, so changing it doesn't copy the pixels
            guard rowsInChunk >= 0 else {
                throw TimbuktuError.qdpDecodeFailed("Negative 0x72 rowsInChunk \(rowsInChunk)")
            }
            c = 2
            let decoded = try decodeCachedNativeBitmap(payload, cursor: &c, bytesPerRow: bmp.bytesPerRow, height: rowsInChunk, bpp: bmp.bpp)
            let (dstStart, startOverflow) = bmp.rowsLoaded.multipliedReportingOverflow(by: bmp.bytesPerRow)
            guard !startOverflow, dstStart >= 0, dstStart <= bmp.data.count else {
                throw TimbuktuError.qdpDecodeFailed("Out-of-bounds 0x72 staged bitmap offset")
            }
            let copyCount = min(decoded.count, bmp.data.count - dstStart)
            for i in 0..<copyCount { bmp.data[dstStart + i] = decoded[i] }
            let (newRowsLoaded, addOverflow) = bmp.rowsLoaded.addingReportingOverflow(rowsInChunk)
            bmp.rowsLoaded = addOverflow ? bmp.totalRows : newRowsLoaded
            stagedBitmap = bmp
            return false

        case 0x73:
            // Start staged region: [CompactU16 rgnSize][DeltaRect bbox][DeltaY/DeltaX...]
            let rgnSz = try TimbuktuCoordCoder.readCompactU16(payload, cursor: &c)
            let bbox = try coords.readDeltaRect(payload, cursor: &c)
            let rows = (rgnSz > 10) ? try decodeDeltaRegionScanlines(payload, cursor: &c) : []
            stagedRegion = RegionData(bbox: bbox, rows: rows)
            return false

        case 0x74:
            // Continue staged region
            let moreRows = try decodeDeltaRegionScanlines(payload, cursor: &c)
            if let existing = stagedRegion {
                let transitions = existing.transitionCount + moreRows.reduce(0) { $0 + 1 + $1.xs.count }
                guard transitions <= Self.maxRegionTransitions else {
                    throw TimbuktuError.qdpDecodeFailed("Oversized 0x74 staged region")
                }
                try charge(transitions)
                stagedRegion = RegionData(bbox: existing.bbox, rows: existing.rows + moreRows)
            }
            return false

        case 0x75:
            // Start staged polygon
            _ = try TimbuktuCoordCoder.readCompactU16(payload, cursor: &c)
            _ = try coords.readDeltaRect(payload, cursor: &c)
            stagedPolygon = []
            try readStagedPoints(payload, cursor: &c)
            return false

        case 0x76:
            // Continue staged polygon
            try readStagedPoints(payload, cursor: &c)
            return false

        case 0x77:
            return try executeCommandBatch(payload)

        default:
            return false
        }
    }

    // MARK: - `0x77` Command Batch Execution (`FUN_1002c240`, Jump Table `0x1005972c`)

    private func executeCommandBatch(_ payload: [UInt8]) throws -> Bool {
        var c = 0
        var drew = false
        var changedScreen = false
        defer { if drew { hasDrawn = true } }

        while c < payload.count {
            let op = payload[c]
            c += 1

            switch op {
            case 0x01:
                // SysBeep(CompactU16 duration)
                _ = try TimbuktuCoordCoder.readCompactU16(payload, cursor: &c)

            case 0x02:
                // 1-bit Cursor (PUP_Cache: 0x00 + data[32] + mask[32] + hotH + hotV = 67 B)
                let blob = try readPUPBlob(payload, cursor: &c) { buf, pos in
                    guard pos + 67 <= buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x02 cursor") }
                    pos += 67
                }
                if blob.count >= 67 {
                    cursor = TimbuktuCursor(
                        imageData: Data(blob[1..<33]),
                        maskData: Data(blob[33..<65]),
                        hotX: Int(blob[65]),
                        hotY: Int(blob[66]),
                        isHidden: false
                    )
                }

            case 0x03:
                // Reset cursor to arrow & show
                if let cur = cursor {
                    cursor = TimbuktuCursor(imageData: cur.imageData, maskData: cur.maskData, hotX: cur.hotX, hotY: cur.hotY, isHidden: false)
                }

            case 0x04:
                // Hide cursor
                if let cur = cursor {
                    cursor = TimbuktuCursor(imageData: cur.imageData, maskData: cur.maskData, hotX: cur.hotX, hotY: cur.hotY, isHidden: true)
                }

            case 0x05, 0x15, 0x16, 0x33:
                try handlePixelBlockOpcode(op, payload, cursor: &c)
                drew = true

            case 0x06:
                // Color Cursor (two PUP_Cache blobs: header + 16×16 bitmap).
                // Read `crsrBpp` from the returned blob so `PUP_Cache` hits preserve the cached
                // cursor's bit depth instead of reverting to 1bpp and desynchronizing the QDP stream.
                let hdrBlob = try readPUPBlob(payload, cursor: &c) { buf, pos in
                    guard pos + 36 <= buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x06 color cursor hdr") }
                    let missBpp = Int(buf[pos + 35])
                    pos += 36
                    if missBpp <= 8 {
                        _ = try self.readLocalPalette(buf, cursor: &pos)
                    }
                }
                let rawCrsrBpp = hdrBlob.count >= 36 ? Int(hdrBlob[35]) : 1
                let crsrBpp = Self.isValidBitsPerPixel(rawCrsrBpp) ? rawCrsrBpp : 1
                let bpr = (16 * crsrBpp + 7) >> 3
                _ = try decodeCachedNativeBitmap(payload, cursor: &c, bytesPerRow: bpr, height: 16, bpp: crsrBpp)

            case 0x08:
                ports[activePortIndex].clip = try portClip(readRegion(payload, cursor: &c))

            case 0x09:
                ports[activePortIndex].visible = try portClip(readRegion(payload, cursor: &c))

            case 0x0A:
                let oldOrigin = ports[activePortIndex].origin
                let newOrigin = try coords.readDeltaPoint(payload, cursor: &c)
                if newOrigin != oldOrigin, var visible = ports[activePortIndex].visible {
                    let dv = newOrigin.v &- oldOrigin.v
                    let dh = newOrigin.h &- oldOrigin.h
                    visible.bounds = TimbuktuCoordCoder.Rect(
                        top: visible.bounds.top &+ dv,
                        left: visible.bounds.left &+ dh,
                        bottom: visible.bounds.bottom &+ dv,
                        right: visible.bounds.right &+ dh
                    )
                    visible.moved.v += Int(dv)
                    visible.moved.h += Int(dh)
                    ports[activePortIndex].visible = visible
                }
                ports[activePortIndex].origin = newOrigin

            case 0x0C:
                ports[activePortIndex].fgColor = whitePixelValue()
            case 0x0D:
                ports[activePortIndex].fgColor = blackPixelValue()
            case 0x0E:
                ports[activePortIndex].bgColor = whitePixelValue()
            case 0x0F:
                ports[activePortIndex].bgColor = blackPixelValue()

            case 0x10:
                ports[activePortIndex].penSize = try coords.readDeltaPoint(payload, cursor: &c)

            case 0x11:
                guard c < payload.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x11 penMode") }
                ports[activePortIndex].penMode = payload[c]; c += 1

            case 0x12:
                ports[activePortIndex].patAlign = try coords.readDeltaPoint(payload, cursor: &c)

            case 0x13, 0x14:
                guard c < payload.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x13/0x14 flag") }
                c += 1

            case 0x17:
                ports[activePortIndex].fgColor = try readScreenColor(payload, cursor: &c)
            case 0x18:
                ports[activePortIndex].bgColor = try readScreenColor(payload, cursor: &c)

            case 0x19:
                ports[activePortIndex].fillPat = try read8BytePattern(payload, cursor: &c)
                ports[activePortIndex].fillPixPat = nil
            case 0x1A...0x1E:
                ports[activePortIndex].fillPat = Self.stdPatterns[Int(op - 0x1A)]
                ports[activePortIndex].fillPixPat = nil
            case 0x1F:
                ports[activePortIndex].penPat = try read8BytePattern(payload, cursor: &c)
                ports[activePortIndex].penPixPat = nil
            case 0x20...0x24:
                ports[activePortIndex].penPat = Self.stdPatterns[Int(op - 0x20)]
                ports[activePortIndex].penPixPat = nil
            case 0x25:
                ports[activePortIndex].backPat = try read8BytePattern(payload, cursor: &c)
                ports[activePortIndex].backPixPat = nil
            case 0x26...0x2A:
                ports[activePortIndex].backPat = Self.stdPatterns[Int(op - 0x26)]
                ports[activePortIndex].backPixPat = nil

            case 0x2B, 0x2E, 0x31, 0x32:
                // 0x2B txFont, 0x2E txSize, 0x31 chExtra, 0x32 pnLocHFrac (CompactU16; FUN_1002c9d4/ca58/caa4/cad0)
                _ = try TimbuktuCoordCoder.readCompactU16(payload, cursor: &c)
            case 0x2C, 0x2D:
                guard c < payload.count else { throw TimbuktuError.qdpDecodeFailed("Truncated txFace/txMode") }
                c += 1
            case 0x2F:
                guard c + 4 <= payload.count else { throw TimbuktuError.qdpDecodeFailed("Truncated spExtra") }
                c += 4

            case 0x30:
                // MoveTo(DeltaPoint) (`FUN_1002d7d0`)
                ports[activePortIndex].penLoc = try coords.readDeltaPoint(payload, cursor: &c)

            case 0x34:
                // MoveTo(DeltaPoint) + DrawChar(1 B) (`FUN_1002d904`)
                ports[activePortIndex].penLoc = try coords.readDeltaPoint(payload, cursor: &c)
                guard c < payload.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x34 char") }
                c += 1

            case 0x35:
                // MoveTo(DeltaPoint) + DrawText(PUP_Cache) (`FUN_1002d95c`)
                ports[activePortIndex].penLoc = try coords.readDeltaPoint(payload, cursor: &c)
                _ = try readCachedText(payload, cursor: &c)

            case 0x36:
                // MoveTo(p0) + LineTo(p1) (`FUN_1002d864`)
                let p0 = try coords.readDeltaPoint(payload, cursor: &c)
                let p1 = try coords.readDeltaPoint(payload, cursor: &c)
                try drawLine(from: p0, to: p1)
                ports[activePortIndex].penLoc = p1
                drew = true

            case 0x37:
                ports[activePortIndex].hiliteColor = try readScreenColor(payload, cursor: &c)

            case 0x38:
                ports[activePortIndex].hiliteOneShot = true

            case 0x39:
                // Set Screen Dimensions: DeltaPoint(v = height, h = width)
                let dims = try coords.readDeltaPoint(payload, cursor: &c)
                let newW = max(1, Int(dims.h))
                let newH = max(1, Int(dims.v))
                guard newW <= Self.maxScreenDimension, newH <= Self.maxScreenDimension,
                      newW * newH <= Self.maxScreenPixels else {
                    throw TimbuktuError.qdpDecodeFailed("Invalid 0x39 screen dimensions \(newW)x\(newH)")
                }
                if newW != width || newH != height {
                    // The pixels always fit the size: nothing may throw between these three changes.
                    try charge(newW * newH, screenPixels: newW * newH)
                    width = newW
                    height = newH
                    nativePixels = [UInt32](repeating: whitePixelValue() | Self.undrawnFlag, count: width * height)
                }
                changedScreen = true

            case 0x3A:
                // CLUT update: repeated (idx:i16 BE, R:u16 BE, G:u16 BE, B:u16 BE) until negative byte (2B sentinel)
                while c < payload.count {
                    let b0 = Int8(bitPattern: payload[c])
                    if b0 < 0 {
                        c = min(payload.count, c + 2)
                        break
                    }
                    guard c + 8 <= payload.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x3A CLUT entry") }
                    let idx = Int(readI16(payload, at: c))
                    let r16 = (UInt16(payload[c + 2]) << 8) | UInt16(payload[c + 3])
                    let g16 = (UInt16(payload[c + 4]) << 8) | UInt16(payload[c + 5])
                    let b16 = (UInt16(payload[c + 6]) << 8) | UInt16(payload[c + 7])
                    c += 8
                    if idx >= 0 && idx < 256 {
                        clut[idx] = (UInt8(r16 >> 8), UInt8(g16 >> 8), UInt8(b16 >> 8))
                    }
                }
                changedScreen = true

            case 0x3E:
                try handleCopyBits(payload, cursor: &c)
                drew = true

            case 0x40:
                let p1 = try coords.readDeltaPoint(payload, cursor: &c)
                try drawLine(from: ports[activePortIndex].penLoc, to: p1)
                ports[activePortIndex].penLoc = p1
                drew = true

            case 0x41:
                // Screen-to-screen CopyBits: [mode:u8][DeltaRect src][DeltaRect dst]
                guard c < payload.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x41 mode") }
                _ = payload[c]; c += 1
                let srcRect = try coords.readDeltaRect(payload, cursor: &c)
                let dstRect = try coords.readDeltaRect(payload, cursor: &c)
                try blitScreenRect(from: srcRect, to: dstRect)
                drew = true

            case 0x42:
                // ScrollRect: [DeltaRect r][CompactU16 dh][CompactU16 dv]
                let r = try coords.readDeltaRect(payload, cursor: &c)
                let dh = Int16(bitPattern: try TimbuktuCoordCoder.readCompactU16(payload, cursor: &c))
                let dv = Int16(bitPattern: try TimbuktuCoordCoder.readCompactU16(payload, cursor: &c))
                try scrollRect(r, dh: Int(dh), dv: Int(dv))
                drew = true

            case 0x43:
                guard c < payload.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x43 char") }
                c += 1

            case 0x44:
                _ = try readCachedText(payload, cursor: &c)

            case 0x45...0x49:
                let r = try coords.readDeltaRect(payload, cursor: &c)
                try applyShapeVerb(Int(op - 0x45), rect: r)
                drew = true

            case 0x4A...0x4E:
                if let rgn = try readRegion(payload, cursor: &c) {
                    try applyRegionVerb(Int(op - 0x4A), region: rgn)
                    drew = true
                }

            case 0x4F...0x53:
                let ovalWidth = Int16(bitPattern: try TimbuktuCoordCoder.readCompactU16(payload, cursor: &c))
                let ovalHeight = Int16(bitPattern: try TimbuktuCoordCoder.readCompactU16(payload, cursor: &c))
                let r = try coords.readDeltaRect(payload, cursor: &c)
                try drawShape(
                    .roundRect(ovalWidth: Int(ovalWidth), ovalHeight: Int(ovalHeight)), verb: Int(op - 0x4F), rect: r
                )
                drew = true

            case 0x54...0x58:
                let r = try coords.readDeltaRect(payload, cursor: &c)
                try drawShape(.oval, verb: Int(op - 0x54), rect: r)
                drew = true

            case 0x59...0x5D:
                let startAngle = Int16(bitPattern: try TimbuktuCoordCoder.readCompactU16(payload, cursor: &c))
                let arcAngle = Int16(bitPattern: try TimbuktuCoordCoder.readCompactU16(payload, cursor: &c))
                let r = try coords.readDeltaRect(payload, cursor: &c)
                try drawShape(
                    .arc(startAngle: Int(startAngle), arcAngle: Int(arcAngle)), verb: Int(op - 0x59), rect: r
                )
                drew = true

            case 0x5E...0x62:
                let points = try readPoly(payload, cursor: &c)
                if op == 0x5E {
                    for (from, to) in zip(points, points.dropFirst()) { try drawLine(from: from, to: to) }
                } else if points.count >= 3 {
                    let global = points.map(localToGlobal).map { (x: Int($0.h), y: Int($0.v)) }
                    try drawShape(QuickDrawShape(polygon: global), verb: Int(op - 0x5E))
                }
                drew = drew || points.count >= 2

            case 0x63:
                ports[activePortIndex].clip = PortClip(bounds: try coords.readDeltaRect(payload, cursor: &c))

            case 0x64:
                ports[activePortIndex].visible = PortClip(bounds: try coords.readDeltaRect(payload, cursor: &c))

            case 0x65:
                // SaveBits Push (max depth 7)
                let r = try coords.readDeltaRect(payload, cursor: &c)
                let saved = try captureRect(r)
                if saveStack.count >= 7 { saveStack.removeFirst() }
                saveStack.append(saved)

            case 0x66:
                // SaveBits Restore & Pop
                if let top = saveStack.popLast() {
                    try restoreRect(top.rect, pixels: top.pixels)
                    drew = true
                }

            case 0x67:
                // SaveBits Discard & Pop
                _ = saveStack.popLast()

            case 0x68:
                ports[activePortIndex].fillPixPat = try decodePixPat(payload, cursor: &c)
            case 0x69:
                ports[activePortIndex].penPixPat = try decodePixPat(payload, cursor: &c)
            case 0x6A:
                ports[activePortIndex].backPixPat = try decodePixPat(payload, cursor: &c)

            case 0x70:
                try handleCopyMask(payload, cursor: &c)
                drew = true

            case 0x79...0x7F:
                activePortIndex = Int(op - 0x79)

            default:
                throw TimbuktuError.qdpDecodeFailed(
                    "Unsupported QDP 0x77 inner opcode 0x\(op.hex(2)) at offset \(c - 1)"
                )
            }
        }
        return drew || changedScreen
    }

    // MARK: - Direct Framebuffer Pixel-Block Opcodes (`0x05`, `0x15`, `0x16`, `0x33`)

    private func handlePixelBlockOpcode(_ op: UInt8, _ payload: [UInt8], cursor c: inout Int) throws {
        let r = try coords.readDeltaRect(payload, cursor: &c)
        let w = r.width
        let h = r.height

        switch op {
        case 0x15:
            // Native-depth compressed pixel block
            let bpr = bytesPerRow(width: w, bpp: pixelDepth)
            let raw = try decodeCachedNativeBitmap(payload, cursor: &c, bytesPerRow: bpr, height: h, bpp: pixelDepth)
            try blitNativeBytes(raw, bytesPerRow: bpr, bpp: pixelDepth, to: r)

        case 0x05:
            // 2-color 1bpp bitmap (`FUN_1002b74c @ 0x1002b8fc`): NO inline palette header at any
            // depth (verified live on System 7.5.5 32-bit QDP stream chunks 2..58: `05 80 09` is
            // 3 bytes total!). Bit 0 = current GrafPort bgColor, bit 1 = fgColor (QuickDraw rule).
            let pal: [UInt32]
            if pixelDepth == 1 {
                pal = [0, 1]
            } else {
                let port = ports[activePortIndex]
                pal = [port.bgColor, port.fgColor]
            }
            let packedBPR = (w + 7) >> 3
            let raw = try decodeCachedIndexedBitmap(payload, cursor: &c, packedBPR: packedBPR, height: h)
            try blitIndexedBytes(raw, packedBPR: packedBPR, indexBits: 1, palette: pal, to: r)

        case 0x16:
            // Paletted rect OR solid fill (countMinus1 == 0)
            guard c < payload.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x16 count") }
            let numColors = Int(payload[c]) + 1
            c += 1
            var pal = [UInt32]()
            pal.reserveCapacity(numColors)
            for _ in 0..<numColors {
                pal.append(try readScreenColor(payload, cursor: &c))
            }
            if numColors == 1 {
                try fillRect(r, with: pal[0])
            } else {
                let idxBits: Int
                if numColors <= 2 { idxBits = 1 }
                else if numColors <= 4 { idxBits = 2 }
                else if numColors <= 16 { idxBits = 4 }
                else { idxBits = 8 }
                let packedBPR = (w * idxBits + 7) >> 3
                let raw = try decodeCachedIndexedBitmap(payload, cursor: &c, packedBPR: packedBPR, height: h)
                try blitIndexedBytes(raw, packedBPR: packedBPR, indexBits: idxBits, palette: pal, to: r)
            }

        case 0x33:
            // Differential scanline update against existing framebuffer contents!
            let bpr = bytesPerRow(width: w, bpp: pixelDepth)
            if qdpVersion >= 11 {
                // Verified quirk (`ScreenShare_Client_DropIn.pef` `FUN_10025544`):
                // `0x33` uses `PUP_Cache` with an explicit leading `0x00` cache-miss byte
                // BEFORE row 0's scanline ring tag!
                let blob = try readPUPBlob(payload, cursor: &c) { buf, pos in
                    guard pos < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x33 v11 miss") }
                    pos += 1 // skip explicit leading 0x00 miss prefix
                    try self.applyDiffBitmap(buf, cursor: &pos, rect: r, bytesPerRow: bpr, mutateFramebuffer: false)
                }
                var inner = 1 // skip leading 0x00
                try applyDiffBitmap(blob, cursor: &inner, rect: r, bytesPerRow: bpr, mutateFramebuffer: true)
            } else {
                try applyDiffBitmap(payload, cursor: &c, rect: r, bytesPerRow: bpr, mutateFramebuffer: true)
            }

        default:
            break
        }
    }

    // MARK: - CopyBits (`0x3E`) & CopyMask (`0x70`)

    private func handleCopyBits(_ payload: [UInt8], cursor c: inout Int) throws {
        let localDstRect = try coords.readDeltaRect(payload, cursor: &c)
        let dstRect = localToGlobal(localDstRect)
        guard c + 2 <= payload.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x3E flags") }
        let flags = (UInt16(payload[c]) << 8) | UInt16(payload[c + 1])
        c += 2
        let srcBpp = Int((flags >> 1) & 0x3F)
        let leftBitOff = Int((flags >> 7) & 0x07)
        let srcMode = Int((flags >> 10) & 0x3F)
        let effBpp = srcBpp == 0 ? 1 : srcBpp
        guard Self.isValidBitsPerPixel(effBpp) else {
            throw TimbuktuError.qdpDecodeFailed("Invalid 0x3E CopyBits bpp \(effBpp)")
        }

        var localPal: [UInt32]? = nil
        if srcBpp >= 1 && srcBpp <= 8 {
            localPal = try readLocalPalette(payload, cursor: &c)
        }

        let bpr: Int
        let rawBytes: [UInt8]
        if let staged = stagedBitmap {
            bpr = staged.bytesPerRow
            rawBytes = staged.data
            stagedBitmap = nil
        } else {
            bpr = bytesPerRow(width: dstRect.width + leftBitOff, bpp: effBpp)
            rawBytes = try decodeCachedNativeBitmap(payload, cursor: &c, bytesPerRow: bpr, height: dstRect.height, bpp: effBpp)
        }

        let area = drawingArea()
        if srcBpp == 0 {
            // 1-bit using active port ForeColor (1) / BackColor (0)
            let p = ports[activePortIndex]
            try blitIndexedBytes(
                rawBytes,
                packedBPR: bpr,
                indexBits: 1,
                palette: [p.bgColor, p.fgColor],
                to: dstRect,
                leftBitOffset: leftBitOff,
                area: area,
                mode: .oneBit(srcMode)
            )
        } else if let pal = localPal {
            try blitIndexedBytes(rawBytes, packedBPR: bpr, indexBits: effBpp, palette: pal, to: dstRect, leftBitOffset: leftBitOff, area: area, mode: .color(srcMode))
        } else {
            try blitNativeBytes(rawBytes, bytesPerRow: bpr, bpp: effBpp, to: dstRect, area: area, mode: .color(srcMode))
        }
    }

    private func handleCopyMask(_ payload: [UInt8], cursor c: inout Int) throws {
        let localDstRect = try coords.readDeltaRect(payload, cursor: &c)
        let dstRect = localToGlobal(localDstRect)
        guard c + 2 <= payload.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x70 flags") }
        let flags = (UInt16(payload[c]) << 8) | UInt16(payload[c + 1])
        c += 2
        let srcBpp = Int((flags >> 4) & 0x3F)
        let maskOff = Int((flags >> 10) & 0x07)
        let srcOff = Int((flags >> 13) & 0x07)
        let effBpp = srcBpp == 0 ? 1 : srcBpp
        guard Self.isValidBitsPerPixel(effBpp) else {
            throw TimbuktuError.qdpDecodeFailed("Invalid 0x70 CopyMask bpp \(effBpp)")
        }

        var localPal: [UInt32]? = nil
        if srcBpp >= 1 && srcBpp <= 8 {
            localPal = try readLocalPalette(payload, cursor: &c)
        }

        let srcBPR: Int
        let srcBytes: [UInt8]
        if let staged = stagedBitmap {
            srcBPR = staged.bytesPerRow
            srcBytes = staged.data
            stagedBitmap = nil
        } else {
            srcBPR = bytesPerRow(width: dstRect.width + srcOff, bpp: effBpp)
            srcBytes = try decodeCachedNativeBitmap(payload, cursor: &c, bytesPerRow: srcBPR, height: dstRect.height, bpp: effBpp)
        }

        let maskBPR = (dstRect.width + maskOff + 7) >> 3
        let maskBytes = try decodeCachedNativeBitmap(payload, cursor: &c, bytesPerRow: maskBPR, height: dstRect.height, bpp: 1)

        // Blit pixels where mask bit == 1, respecting global port clip
        let area = drawingArea()
        let pal: [UInt32]? = srcBpp == 0 ? [ports[activePortIndex].bgColor, ports[activePortIndex].fgColor] : localPal
        let w = dstRect.width
        let h = dstRect.height
        try charge(w * h)
        for row in 0..<h {
            let py = Int(dstRect.top) + row
            for px in try spans(onRow: py, from: Int(dstRect.left), to: Int(dstRect.left) + w, in: area).joined() {
                let col = px - Int(dstRect.left)
                let mBitIdx = col + maskOff
                let mByteIdx = row * maskBPR + (mBitIdx >> 3)
                guard mByteIdx >= 0 && mByteIdx < maskBytes.count else { continue }
                let mByte = maskBytes[mByteIdx]
                guard ((mByte >> (7 - (mBitIdx & 7))) & 1) != 0 else { continue }

                if let pal {
                    let idx = extractPackedIndex(srcBytes, rowOffset: row * srcBPR, pixelIndex: col + srcOff, bitsPerPixel: effBpp)
                    nativePixels[py * width + px] = idx < pal.count ? pal[idx] : 0
                } else {
                    nativePixels[py * width + px] = extractNativePixel(srcBytes, rowOffset: row * srcBPR, col: col, bpp: effBpp)
                }
            }
        }
    }

    // MARK: - `PUP_Cache` + Scanline Ring + RLE / Diff Low-Level Decoders

    /// Reads a `PUP_Cache`-wrapped blob: on miss (`*p == 0x00`), invokes `scanMiss` to measure
    /// the inline blob and inserts `buf[start..<end]` if `1 <= len <= 32767`; on hit, returns cached bytes.
    private func readPUPBlob(
        _ buf: [UInt8],
        cursor c: inout Int,
        scanMiss: ([UInt8], inout Int) throws -> Void
    ) throws -> [UInt8] {
        guard c < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated PUP_Cache blob") }
        if buf[c] == 0x00 {
            let start = c
            try scanMiss(buf, &c)
            let raw = Array(buf[start..<c])
            // FUN_1002531c: only insert if signed Int16(raw.count) > 0 (i.e. 1...32767 bytes)
            let len16 = Int16(truncatingIfNeeded: raw.count)
            if len16 > 0 {
                try charge(pupCache.blockCount) // inserting walks the heap
                pupCache.insert(raw)
            }
            return raw
        } else {
            let slotID: Int
            if pupCache.usesSingleByteID {
                slotID = Int(buf[c]); c += 1
            } else {
                slotID = Int(try TimbuktuCoordCoder.readCompactU16(buf, cursor: &c))
            }
            guard let cached = pupCache.get(slotID: slotID) else {
                throw TimbuktuError.qdpDecodeFailed("PUP_Cache miss for slotID \(slotID)")
            }
            return cached
        }
    }

    /// Decodes a `PUP_Cache`-wrapped native-depth bitmap (`FUN_10025508` -> `FUN_1002541c`).
    private func decodeCachedNativeBitmap(
        _ buf: [UInt8],
        cursor c: inout Int,
        bytesPerRow: Int,
        height: Int,
        bpp: Int
    ) throws -> [UInt8] {
        guard bytesPerRow > 0 && height > 0 else { return [] }
        // The rectangle is a few wire bytes but may span 65535x65535, so bound the allocation.
        let (byteCount, overflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !overflow, byteCount <= Self.maxStagedBitmapBytes else {
            throw TimbuktuError.qdpDecodeFailed("Oversized bitmap: \(bytesPerRow) bytes per row, \(height) rows")
        }
        try charge(byteCount)
        var decoded = [UInt8](repeating: 0, count: byteCount)
        var wasMiss = false
        let blob = try readPUPBlob(buf, cursor: &c) { src, pos in
            wasMiss = true
            try Self.decodeNativeBitmapUnwrapped(src, cursor: &pos, dst: &decoded, bytesPerRow: bytesPerRow, height: height, bpp: bpp)
        }
        if !wasMiss {
            // Cache hit: decode the cached blob now.
            var inner = 0
            try Self.decodeNativeBitmapUnwrapped(blob, cursor: &inner, dst: &decoded, bytesPerRow: bytesPerRow, height: height, bpp: bpp)
        }
        return decoded
    }

    /// Decodes a `PUP_Cache`-wrapped packed-index bitmap (`0x05` / `0x16`, `FUN_10025aec`).
    private func decodeCachedIndexedBitmap(
        _ buf: [UInt8],
        cursor c: inout Int,
        packedBPR: Int,
        height: Int
    ) throws -> [UInt8] {
        try decodeCachedNativeBitmap(buf, cursor: &c, bytesPerRow: packedBPR, height: height, bpp: 8)
    }

    private static func decodeNativeBitmapUnwrapped(
        _ src: [UInt8],
        cursor c: inout Int,
        dst: inout [UInt8],
        bytesPerRow: Int,
        height: Int,
        bpp: Int
    ) throws {
        if bytesPerRow == 1 {
            // FUN_10024668: leading 0x00 prefix + `height` raw bytes (NO ring buffer, NO RLE)
            guard c + 1 + height <= src.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 1B-wide bitmap") }
            c += 1 // skip 0x00
            for row in 0..<height {
                dst[row] = src[c]; c += 1
            }
            return
        }

        // 64-entry scanline repeat ring buffer (`FUN_10025234`)
        var ring = [Int](repeating: 0, count: 64)
        var ringIdx = 0
        for row in 0..<height {
            guard c < src.count else { throw TimbuktuError.qdpDecodeFailed("Truncated scanline ring tag") }
            let tag = src[c]; c += 1
            let dstRow = row * bytesPerRow
            if tag == 0 {
                ringIdx = (ringIdx + 1) & 0x3F
                ring[ringIdx] = c
                try decodeOneScanline(src, cursor: &c, dst: &dst, dstOffset: dstRow, bytesPerRow: bytesPerRow, bpp: bpp)
            } else {
                var savedPos = ring[(ringIdx - (Int(tag) - 1)) & 0x3F]
                try decodeOneScanline(src, cursor: &savedPos, dst: &dst, dstOffset: dstRow, bytesPerRow: bytesPerRow, bpp: bpp)
            }
        }
    }

    private static func decodeOneScanline(
        _ src: [UInt8],
        cursor c: inout Int,
        dst: inout [UInt8],
        dstOffset: Int,
        bytesPerRow: Int,
        bpp: Int
    ) throws {
        if bytesPerRow == 2 {
            // FUN_100246bc: 2 raw bytes, no RLE
            guard c + 2 <= src.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 2B row") }
            dst[dstOffset] = src[c]
            dst[dstOffset + 1] = src[c + 1]
            c += 2
            return
        }
        if bpp == 32 && bytesPerRow == 4 {
            // FUN_100246d8: 1-pixel-wide 32bpp -> 3 raw wire RGB bytes -> [0x00, R, G, B]
            guard c + 3 <= src.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 1px 32bpp row") }
            dst[dstOffset] = 0
            dst[dstOffset + 1] = src[c]
            dst[dstOffset + 2] = src[c + 1]
            dst[dstOffset + 3] = src[c + 2]
            c += 3
            return
        }

        // Intra-scanline RLE (`FUN_10024844` 8-bit, `FUN_100248d0` 16-bit, `FUN_10024964` 32-bit)
        var rem = bytesPerRow
        var out = dstOffset
        while rem > 0 {
            guard c < src.count else { throw TimbuktuError.qdpDecodeFailed("Truncated RLE ctrl byte") }
            let ctrl = Int8(bitPattern: src[c]); c += 1
            if ctrl < 0 {
                let count = -Int(ctrl)
                switch bpp {
                case 16:
                    guard c + count * 2 <= src.count, rem >= count * 2 else { throw TimbuktuError.qdpDecodeFailed("RLE16 literal overflow") }
                    for _ in 0..<count {
                        dst[out] = src[c]; dst[out + 1] = src[c + 1]
                        c += 2; out += 2
                    }
                    rem -= count * 2
                case 32:
                    // Verified `FUN_10024964`: 3 wire bytes (R, G, B) -> 4 dst bytes (0, R, G, B)
                    guard c + count * 3 <= src.count, rem >= count * 4 else { throw TimbuktuError.qdpDecodeFailed("RLE32 literal overflow") }
                    for _ in 0..<count {
                        dst[out] = 0; dst[out + 1] = src[c]; dst[out + 2] = src[c + 1]; dst[out + 3] = src[c + 2]
                        c += 3; out += 4
                    }
                    rem -= count * 4
                default:
                    guard c + count <= src.count, rem >= count else { throw TimbuktuError.qdpDecodeFailed("RLE8 literal overflow") }
                    for _ in 0..<count {
                        dst[out] = src[c]; c += 1; out += 1
                    }
                    rem -= count
                }
            } else {
                let count = (ctrl == 0) ? 128 : Int(ctrl)
                switch bpp {
                case 16:
                    guard c + 2 <= src.count, rem >= count * 2 else { throw TimbuktuError.qdpDecodeFailed("RLE16 repeat overflow") }
                    let b0 = src[c], b1 = src[c + 1]; c += 2
                    for _ in 0..<count {
                        dst[out] = b0; dst[out + 1] = b1; out += 2
                    }
                    rem -= count * 2
                case 32:
                    // Verified `addi r3, r3, 3` at `0x100249a8`!
                    guard c + 3 <= src.count, rem >= count * 4 else { throw TimbuktuError.qdpDecodeFailed("RLE32 repeat overflow") }
                    let r = src[c], g = src[c + 1], b = src[c + 2]; c += 3
                    for _ in 0..<count {
                        dst[out] = 0; dst[out + 1] = r; dst[out + 2] = g; dst[out + 3] = b; out += 4
                    }
                    rem -= count * 4
                default:
                    guard c < src.count, rem >= count else { throw TimbuktuError.qdpDecodeFailed("RLE8 repeat overflow") }
                    let v = src[c]; c += 1
                    for _ in 0..<count {
                        dst[out] = v; out += 1
                    }
                    rem -= count
                }
            }
        }
    }

    /// Applies (or scans) a `0x33` differential scanline bitmap (`FUN_10024a18` / `4ab4` / `4b58`).
    private func applyDiffBitmap(
        _ src: [UInt8],
        cursor c: inout Int,
        rect: TimbuktuCoordCoder.Rect,
        bytesPerRow: Int,
        mutateFramebuffer: Bool
    ) throws {
        let h = rect.height
        guard bytesPerRow > 0 && h > 0 else { return }
        try charge(bytesPerRow * h)

        var ring = [Int](repeating: 0, count: 64)
        var ringIdx = 0
        for row in 0..<h {
            guard c < src.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x33 ring tag") }
            let tag = src[c]; c += 1
            let py = Int(rect.top) + row
            if tag == 0 {
                ringIdx = (ringIdx + 1) & 0x3F
                ring[ringIdx] = c
                try applyDiffLine(src, cursor: &c, py: py, leftX: Int(rect.left), bytesPerRow: bytesPerRow, mutate: mutateFramebuffer)
            } else {
                var saved = ring[(ringIdx - (Int(tag) - 1)) & 0x3F]
                try applyDiffLine(src, cursor: &saved, py: py, leftX: Int(rect.left), bytesPerRow: bytesPerRow, mutate: mutateFramebuffer)
            }
        }
    }

    private func applyDiffLine(
        _ src: [UInt8],
        cursor c: inout Int,
        py: Int,
        leftX: Int,
        bytesPerRow: Int,
        mutate: Bool
    ) throws {
        var rem = bytesPerRow
        var bytePos = 0
        let validRow = mutate && py >= 0 && py < height

        while rem > 0 {
            guard c < src.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 0x33 diff ctrl") }
            let ctrl = Int8(bitPattern: src[c]); c += 1
            if ctrl >= 0 {
                // Skip unchanged units
                let count = (ctrl == 0) ? 128 : Int(ctrl)
                let step = count * diffDstBytesPerUnit()
                bytePos += step
                rem -= step
            } else {
                let m = -Int(ctrl)
                let isLiteral = m <= 64
                let count = isLiteral ? m : (m - 64)
                switch pixelDepth {
                case 16:
                    if isLiteral {
                        guard c + count * 2 <= src.count else { throw TimbuktuError.qdpDecodeFailed("Diff16 lit overflow") }
                        for _ in 0..<count {
                            let val = (UInt32(src[c]) << 8) | UInt32(src[c + 1]); c += 2
                            let px = leftX + (bytePos >> 1)
                            if validRow && px >= 0 && px < width { nativePixels[py * width + px] = val }
                            bytePos += 2
                        }
                    } else {
                        guard c + 2 <= src.count else { throw TimbuktuError.qdpDecodeFailed("Diff16 rep overflow") }
                        let val = (UInt32(src[c]) << 8) | UInt32(src[c + 1]); c += 2
                        for _ in 0..<count {
                            let px = leftX + (bytePos >> 1)
                            if validRow && px >= 0 && px < width { nativePixels[py * width + px] = val }
                            bytePos += 2
                        }
                    }
                    rem -= count * 2

                case 32:
                    // Verified `addi r3, r3, 3` at `0x10024bb4`!
                    if isLiteral {
                        guard c + count * 3 <= src.count else { throw TimbuktuError.qdpDecodeFailed("Diff32 lit overflow") }
                        for _ in 0..<count {
                            let val = (UInt32(src[c]) << 16) | (UInt32(src[c + 1]) << 8) | UInt32(src[c + 2]); c += 3
                            let px = leftX + (bytePos >> 2)
                            if validRow && px >= 0 && px < width { nativePixels[py * width + px] = val }
                            bytePos += 4
                        }
                    } else {
                        guard c + 3 <= src.count else { throw TimbuktuError.qdpDecodeFailed("Diff32 rep overflow") }
                        let val = (UInt32(src[c]) << 16) | (UInt32(src[c + 1]) << 8) | UInt32(src[c + 2]); c += 3
                        for _ in 0..<count {
                            let px = leftX + (bytePos >> 2)
                            if validRow && px >= 0 && px < width { nativePixels[py * width + px] = val }
                            bytePos += 4
                        }
                    }
                    rem -= count * 4

                default:
                    // 1, 2, 4, 8 bpp: unit = 1 packed byte
                    if isLiteral {
                        guard c + count <= src.count else { throw TimbuktuError.qdpDecodeFailed("Diff8 lit overflow") }
                        for _ in 0..<count {
                            let byteVal = src[c]; c += 1
                            if validRow { writePackedByte(byteVal, atByteOffset: bytePos, py: py, leftX: leftX) }
                            bytePos += 1
                        }
                    } else {
                        guard c < src.count else { throw TimbuktuError.qdpDecodeFailed("Diff8 rep overflow") }
                        let byteVal = src[c]; c += 1
                        for _ in 0..<count {
                            if validRow { writePackedByte(byteVal, atByteOffset: bytePos, py: py, leftX: leftX) }
                            bytePos += 1
                        }
                    }
                    rem -= count
                }
            }
        }
    }

    private func diffDstBytesPerUnit() -> Int {
        switch pixelDepth {
        case 16: return 2
        case 32: return 4
        default: return 1
        }
    }

    private func writePackedByte(_ byteVal: UInt8, atByteOffset bytePos: Int, py: Int, leftX: Int) {
        let pxPerByte = 8 / pixelDepth
        let mask = UInt8((1 << pixelDepth) - 1)
        let baseX = leftX + bytePos * pxPerByte
        for sub in 0..<pxPerByte {
            let px = baseX + sub
            guard px >= 0 && px < width else { continue }
            let shift = 8 - (sub + 1) * pixelDepth
            nativePixels[py * width + px] = UInt32((byteVal >> shift) & mask)
        }
    }

    // MARK: - Auxiliary QDP Readers (Color, Palette, Pattern, Region, Poly, Text, PixPat)

    private func readScreenColor(_ buf: [UInt8], cursor c: inout Int) throws -> UInt32 {
        switch pixelDepth {
        case 16:
            guard c + 2 <= buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 16-bit color") }
            let v = (UInt32(buf[c]) << 8) | UInt32(buf[c + 1]); c += 2
            return v
        case 32:
            guard c + 3 <= buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 24-bit color") }
            let v = (UInt32(buf[c]) << 16) | (UInt32(buf[c + 1]) << 8) | UInt32(buf[c + 2]); c += 3
            return v
        default:
            guard c < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 8-bit color") }
            let v = UInt32(buf[c]); c += 1
            return v
        }
    }

    private func readLocalPalette(_ buf: [UInt8], cursor c: inout Int) throws -> [UInt32] {
        guard c < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated LocalPalette count") }
        let count = Int(buf[c]) + 1
        c += 1
        var out = [UInt32]()
        out.reserveCapacity(count)
        for _ in 0..<count {
            out.append(try readScreenColor(buf, cursor: &c))
        }
        return out
    }

    private func read8BytePattern(_ buf: [UInt8], cursor c: inout Int) throws -> [UInt8] {
        let blob = try readPUPBlob(buf, cursor: &c) { b, pos in
            guard pos + 9 <= b.count else { throw TimbuktuError.qdpDecodeFailed("Truncated 8B pattern") }
            pos += 9
        }
        return blob.count >= 9 ? Array(blob[1..<9]) : Self.stdPatterns[3]
    }

    private func readRegion(_ buf: [UInt8], cursor c: inout Int) throws -> RegionData? {
        let rgnSize = try TimbuktuCoordCoder.readCompactU16(buf, cursor: &c)
        if rgnSize == 0 { return nil }
        if rgnSize == 0xFFFF { return stagedRegion }
        let bbox = try coords.readDeltaRect(buf, cursor: &c)
        var rows: [(y: Int, xs: [Int])] = []
        if rgnSize > 10 {
            rows = try decodeDeltaRegionScanlines(buf, cursor: &c)
        }
        return RegionData(bbox: bbox, rows: rows)
    }

    private func decodeDeltaRegionScanlines(_ buf: [UInt8], cursor c: inout Int) throws -> [(y: Int, xs: [Int])] {
        var rows: [(y: Int, xs: [Int])] = []
        while c < buf.count {
            let y = try coords.readDeltaY(buf, cursor: &c)
            if y == 0x7FFF { break }
            var xs: [Int] = []
            while c < buf.count {
                let x = try coords.readDeltaX(buf, cursor: &c)
                if x == 0x7FFF { break }
                xs.append(Int(x))
            }
            rows.append((y: Int(y), xs: xs))
        }
        return rows
    }

    /// Reads the points of a polygon, in local coordinates.
    private func readPoly(_ buf: [UInt8], cursor c: inout Int) throws -> [TimbuktuCoordCoder.Point] {
        let polySize = try TimbuktuCoordCoder.readCompactU16(buf, cursor: &c)
        if polySize == 0xFFFF { return stagedPolygon }
        if polySize < 10 { return [] }
        _ = try coords.readDeltaRect(buf, cursor: &c) // polyBBox
        return try (0..<((Int(polySize) - 10) / 4)).map { _ in try coords.readDeltaPoint(buf, cursor: &c) }
    }

    /// Reads the points in the rest of a `0x75` or `0x76` chunk and adds them to ``stagedPolygon``.
    private func readStagedPoints(_ buf: [UInt8], cursor c: inout Int) throws {
        while c < buf.count {
            guard stagedPolygon.count < Self.maxPolygonPoints else {
                throw TimbuktuError.qdpDecodeFailed("Oversized 0x76 staged polygon")
            }
            stagedPolygon.append(try coords.readDeltaPoint(buf, cursor: &c))
        }
    }

    private func readCachedText(_ buf: [UInt8], cursor c: inout Int) throws -> [UInt8] {
        guard c < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated cached text") }
        if buf[c] == 0x00 {
            c += 1
            let textLen = Int(try TimbuktuCoordCoder.readCompactU16(buf, cursor: &c))
            guard c + textLen <= buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated text bytes") }
            let text = Array(buf[c..<(c + textLen)])
            c += textLen
            if !text.isEmpty {
                try charge(pupCache.blockCount) // inserting walks the heap
                pupCache.insert(text)
            }
            return text
        } else {
            let slotID: Int
            if pupCache.usesSingleByteID {
                slotID = Int(buf[c]); c += 1
            } else {
                slotID = Int(try TimbuktuCoordCoder.readCompactU16(buf, cursor: &c))
            }
            return pupCache.get(slotID: slotID) ?? []
        }
    }

    private func decodePixPat(_ buf: [UInt8], cursor c: inout Int) throws -> PixPatData? {
        let w = Int(try TimbuktuCoordCoder.readCompactU16(buf, cursor: &c))
        let h = Int(try TimbuktuCoordCoder.readCompactU16(buf, cursor: &c))
        guard c < buf.count else { throw TimbuktuError.qdpDecodeFailed("Truncated PixPat bpp") }
        let patBpp = max(1, Int(buf[c])); c += 1
        guard Self.isValidBitsPerPixel(patBpp) else {
            throw TimbuktuError.qdpDecodeFailed("Invalid PixPat bpp \(patBpp)")
        }
        var localPal: [UInt32]? = nil
        if patBpp <= 8 {
            localPal = try readLocalPalette(buf, cursor: &c)
        }
        let bpr: Int
        let rawBytes: [UInt8]
        if let staged = stagedBitmap {
            bpr = staged.bytesPerRow
            rawBytes = staged.data
            stagedBitmap = nil
        } else {
            bpr = bytesPerRow(width: w, bpp: patBpp)
            rawBytes = try decodeCachedNativeBitmap(buf, cursor: &c, bytesPerRow: bpr, height: h, bpp: patBpp)
        }
        guard w > 0 && h > 0 else { return nil }
        let (pixelCount, mulOverflow) = w.multipliedReportingOverflow(by: h)
        guard !mulOverflow, pixelCount <= Self.maxPixPatPixels else {
            throw TimbuktuError.qdpDecodeFailed("Oversized PixPat \(w)x\(h)")
        }
        try charge(pixelCount)
        var pixels = [UInt32](repeating: 0, count: pixelCount)
        for row in 0..<h {
            let rowOff = row * bpr
            for col in 0..<w {
                if let pal = localPal {
                    let idx = extractPackedIndex(rawBytes, rowOffset: rowOff, pixelIndex: col, bitsPerPixel: patBpp)
                    pixels[row * w + col] = idx < pal.count ? pal[idx] : 0
                } else {
                    pixels[row * w + col] = extractNativePixel(rawBytes, rowOffset: rowOff, col: col, bpp: patBpp)
                }
            }
        }
        return PixPatData(width: w, height: h, pixels: pixels)
    }

    // MARK: - Framebuffer Blit & Drawing Helpers

    private func switchDepth(_ depth: Int) throws {
        try charge(width * height)
        pixelDepth = Self.sanitizeDepth(depth)
        clut = Self.defaultMacCLUT(forDepth: pixelDepth)
        nativePixels = [UInt32](repeating: whitePixelValue() | Self.undrawnFlag, count: width * height)
        resetPorts()
    }

    private func resetPorts() {
        ports = (0..<7).map { _ in
            var p = PortState()
            p.fgColor = blackPixelValue()
            p.bgColor = whitePixelValue()
            return p
        }
        activePortIndex = 0
        saveStack.removeAll()
        stagedBitmap = nil
        stagedRegion = nil
        stagedPolygon = []
    }

    /// Converts a local GrafPort rectangle to global screen coordinates by subtracting `port.origin`
    /// (`ScreenShare_Client_DropIn.pef` `FUN_10028358 @ 0x10028358`: `portPixMap->bounds.topLeft = port.origin`).
    private func localToGlobal(_ rect: TimbuktuCoordCoder.Rect) -> TimbuktuCoordCoder.Rect {
        let o = ports[activePortIndex].origin
        return TimbuktuCoordCoder.Rect(
            top: rect.top &- o.v,
            left: rect.left &- o.h,
            bottom: rect.bottom &- o.v,
            right: rect.right &- o.h
        )
    }

    private func localToGlobal(_ pt: TimbuktuCoordCoder.Point) -> TimbuktuCoordCoder.Point {
        let o = ports[activePortIndex].origin
        return TimbuktuCoordCoder.Point(v: pt.v &- o.v, h: pt.h &- o.h)
    }

    private func portClip(_ region: RegionData?) throws -> PortClip? {
        guard let region else { return nil }
        return PortClip(bounds: region.bbox, region: region.rows.isEmpty ? nil : try runs(of: region))
    }

    private func runs(of region: RegionData) throws -> TimbuktuRegion {
        try TimbuktuRegion(rows: region.rows, bottom: Int(region.bbox.bottom), charge: charge)
    }

    /// Where the active port may draw: on the screen, inside its clipping region and where no window covers it.
    private func drawingArea() -> DrawingArea {
        var area = DrawingArea(minX: 0, minY: 0, maxX: width, maxY: height)
        let port = ports[activePortIndex]
        for clip in [port.clip, port.visible].compactMap({ $0 }) {
            let bounds = localToGlobal(clip.bounds)
            area.minX = max(area.minX, Int(bounds.left))
            area.minY = max(area.minY, Int(bounds.top))
            area.maxX = min(area.maxX, Int(bounds.right))
            area.maxY = min(area.maxY, Int(bounds.bottom))
            if let region = clip.region {
                area.regions.append((region, clip.moved.h - Int(port.origin.h), clip.moved.v - Int(port.origin.v)))
            }
        }
        return area
    }

    /// The pixels from `x0` up to `x1` on row `y` of the screen that lie in `area`, from left to right.
    private func spans(onRow y: Int, from x0: Int, to x1: Int, in area: DrawingArea) throws -> [Range<Int>] {
        let left = max(x0, area.minX), right = min(x1, area.maxX)
        guard y >= area.minY, y < area.maxY, left < right else { return [] }
        var spans = [left..<right]
        for (region, h, v) in area.regions {
            let inside = region.spans(onRow: y - v).map { ($0.lowerBound + h)..<($0.upperBound + h) }
            try charge(inside.count)
            spans = TimbuktuRegion.intersection(spans, inside)
        }
        return spans
    }

    private func whitePixelValue() -> UInt32 {
        switch pixelDepth {
        case 16: return 0x7FFF
        case 32: return 0x00FF_FFFF
        default: return 0
        }
    }

    private func blackPixelValue() -> UInt32 {
        switch pixelDepth {
        case 1: return 1
        case 2: return 3
        case 4: return 15
        case 8: return 255
        case 16, 32: return 0
        default: return 0
        }
    }

    private func bytesPerRow(width: Int, bpp: Int) -> Int {
        switch bpp {
        case 16: return width * 2
        case 32: return width * 4
        default: return (width * bpp + 7) >> 3
        }
    }

    private func fillRect(_ rect: TimbuktuCoordCoder.Rect, with pixel: UInt32) throws {
        let x0 = max(0, Int(rect.left))
        let y0 = max(0, Int(rect.top))
        let x1 = min(width, Int(rect.right))
        let y1 = min(height, Int(rect.bottom))
        guard x0 < x1 && y0 < y1 else { return }
        try charge((x1 - x0) * (y1 - y0))
        for y in y0..<y1 {
            let rowStart = y * width
            for x in x0..<x1 {
                nativePixels[rowStart + x] = pixel
            }
        }
    }

    private func blitNativeBytes(
        _ bytes: [UInt8],
        bytesPerRow bpr: Int,
        bpp: Int,
        to rect: TimbuktuCoordCoder.Rect,
        area: DrawingArea? = nil,
        mode: CopyMode = .color(0)
    ) throws {
        let area = area ?? DrawingArea(minX: 0, minY: 0, maxX: width, maxY: height)
        let w = rect.width
        let h = rect.height
        try charge(w * h)
        for row in 0..<h {
            let py = Int(rect.top) + row
            let rowOff = row * bpr
            let fbRow = py * width
            for px in try spans(onRow: py, from: Int(rect.left), to: Int(rect.left) + w, in: area).joined() {
                let col = px - Int(rect.left)
                let color = extractNativePixel(bytes, rowOffset: rowOff, col: col, bpp: bpp)
                nativePixels[fbRow + px] = pixel(color, bit: 0, over: nativePixels[fbRow + px], mode: mode)
            }
        }
    }

    /// The transfer mode of `CopyBits`, as QuickDraw numbers it: 0...3 `srcCopy`, `srcOr`, `srcXor` and `srcBic`, 4...7
    /// the same with the source inverted, 36 `transparent` (*Inside Macintosh: Imaging With QuickDraw*, Ch. 3, "Boolean
    /// Transfer Modes With 1-Bit Pixels", and Ch. 4, "Boolean Transfer Modes With Color Pixels" and "Arithmetic").
    private enum CopyMode {
        /// A bitmap, whose bits are drawn in the port's two colors.
        case oneBit(Int)
        /// Pixels with colors of their own.
        case color(Int)
    }

    /// The pixel that results from drawing one source pixel over `destination`.
    ///
    /// - Parameters:
    ///   - color: The source pixel's color on this screen.
    ///   - bit: The source pixel of a bitmap, where 1 is black.
    private func pixel(_ color: UInt32, bit: Int, over destination: UInt32, mode: CopyMode) -> UInt32 {
        switch mode {
        case .oneBit(0), .color(0):
            return color
        case .oneBit(36):
            return bit == 0 ? destination : color
        case .color(36):
            return color == ports[activePortIndex].bgColor ? destination : color
        case .oneBit(let mode) where (1...7).contains(mode):
            let port = ports[activePortIndex]
            let isBlack = (bit != 0) != (mode & 4 != 0)
            switch mode & 3 {
            case 0: return isBlack ? port.fgColor : port.bgColor
            case 1: return isBlack ? port.fgColor : destination
            case 2: return isBlack ? destination ^ pixelMask : destination
            default: return isBlack ? port.bgColor : destination
            }
        case .color(let mode) where (1...7).contains(mode):
            // The modes work on values in which black has all bits set. In direct colors that is white, so QuickDraw
            // inverts those before and after.
            let inversion = pixelDepth >= 16 ? pixelMask : 0
            let old = (destination ^ inversion) & pixelMask
            let new = (color ^ inversion ^ (mode & 4 != 0 ? pixelMask : 0)) & pixelMask
            let result = switch mode & 3 {
            case 0: new
            case 1: old | new
            case 2: old ^ new
            default: old & ~new
            }
            return (result ^ inversion) | (mode & 3 == 0 ? 0 : destination & Self.undrawnFlag)
        default:
            // The arithmetic modes, which depend on the screen's color table, are drawn as a copy.
            return color
        }
    }

    /// The bits of a pixel that hold its color.
    private var pixelMask: UInt32 {
        pixelDepth == 16 ? 0x7FFF : (pixelDepth == 32 ? 0x00FF_FFFF : UInt32((1 << pixelDepth) - 1))
    }

    private func blitIndexedBytes(
        _ bytes: [UInt8],
        packedBPR: Int,
        indexBits: Int,
        palette: [UInt32],
        to rect: TimbuktuCoordCoder.Rect,
        leftBitOffset: Int = 0,
        area: DrawingArea? = nil,
        mode: CopyMode = .color(0)
    ) throws {
        let area = area ?? DrawingArea(minX: 0, minY: 0, maxX: width, maxY: height)
        let w = rect.width
        let h = rect.height
        try charge(w * h)
        for row in 0..<h {
            let py = Int(rect.top) + row
            let rowOff = row * packedBPR
            let fbRow = py * width
            for px in try spans(onRow: py, from: Int(rect.left), to: Int(rect.left) + w, in: area).joined() {
                let col = px - Int(rect.left)
                let idx = extractPackedIndex(bytes, rowOffset: rowOff, pixelIndex: col + leftBitOffset, bitsPerPixel: indexBits)
                let color = idx < palette.count ? palette[idx] : 0
                nativePixels[fbRow + px] = pixel(color, bit: idx, over: nativePixels[fbRow + px], mode: mode)
            }
        }
    }

    /// Valid QuickDraw pixel depths (`1, 2, 4, 8, 16, 32` bpp).
    private static func isValidBitsPerPixel(_ bpp: Int) -> Bool {
        bpp == 1 || bpp == 2 || bpp == 4 || bpp == 8 || bpp == 16 || bpp == 32
    }

    private static let maxScreenDimension = 8192
    private static let maxScreenPixels = 16_777_216 // 4096x4096 (64 MiB nativePixels)
    /// How often one read may redraw the whole screen (see `charge(_:)`).
    private static let maxScreensPerRead = 64
    /// Reads larger than this may do proportionally more work. `TimbuktuScreenSession` reads up to this many bytes.
    private static let readSizeForWorkLimit = 16_384
    /// Screens smaller than 640x480 get the work limit of a 640x480 screen.
    private static let minScreenPixelsForWorkLimit = 640 * 480
    /// Largest `PUP_BigCache` accepted from opcode `0x78`.
    private static let maxCacheBytes = 16_777_216
    /// Transitions in one staged region (`0x73`/`0x74`). A QuickDraw region is at most 64 KB of 16-bit words
    /// (*Inside Macintosh: Imaging with QuickDraw*, Ch. 2, `rgnSize`), so no real region has more.
    private static let maxRegionTransitions = 32_768
    /// Points in one staged polygon. `polySize` is a 16-bit byte count that includes 10 bytes of header
    /// (*Inside Macintosh: Imaging with QuickDraw*, Ch. 3, `Polygon`), and a point has 4 bytes.
    private static let maxPolygonPoints = (0xFFFF - 10) / 4
    private static let maxPixPatPixels = 4_194_304  // 2048x2048 (16 MiB)
    private static let maxStagedBitmapBytes = 67_108_864 // 64 MiB

    private func extractPackedIndex(_ bytes: [UInt8], rowOffset: Int, pixelIndex: Int, bitsPerPixel: Int) -> Int {
        guard rowOffset >= 0, pixelIndex >= 0 else { return 0 }
        if bitsPerPixel == 8 {
            let off = rowOffset + pixelIndex
            return off >= 0 && off < bytes.count ? Int(bytes[off]) : 0
        }
        guard bitsPerPixel == 1 || bitsPerPixel == 2 || bitsPerPixel == 4 else { return 0 }
        let bitPos = pixelIndex * bitsPerPixel
        let off = rowOffset + (bitPos >> 3)
        guard off >= 0 && off < bytes.count else { return 0 }
        let shift = 8 - bitsPerPixel - (bitPos & 7)
        guard shift >= 0 && shift < 8 else { return 0 }
        let mask = UInt8((1 << bitsPerPixel) - 1)
        return Int((bytes[off] >> shift) & mask)
    }

    private func extractNativePixel(_ bytes: [UInt8], rowOffset: Int, col: Int, bpp: Int) -> UInt32 {
        guard rowOffset >= 0, col >= 0 else { return 0 }
        switch bpp {
        case 16:
            let o = rowOffset + col * 2
            guard o >= 0 && o + 1 < bytes.count else { return 0 }
            return (UInt32(bytes[o]) << 8) | UInt32(bytes[o + 1])
        case 32:
            let o = rowOffset + col * 4
            guard o >= 0 && o + 3 < bytes.count else { return 0 }
            return (UInt32(bytes[o + 1]) << 16) | (UInt32(bytes[o + 2]) << 8) | UInt32(bytes[o + 3])
        default:
            return UInt32(extractPackedIndex(bytes, rowOffset: rowOffset, pixelIndex: col, bitsPerPixel: bpp))
        }
    }

    /// - Parameter limit: Pixels outside this local rectangle keep their value.
    private func blitScreenRect(
        from localSrc: TimbuktuCoordCoder.Rect, to localDst: TimbuktuCoordCoder.Rect, within limit: TimbuktuCoordCoder.Rect? = nil
    ) throws {
        let src = localToGlobal(localSrc)
        let dst = localToGlobal(localDst)
        let w = min(src.width, dst.width)
        let h = min(src.height, dst.height)
        // Clip to the visible destination before allocating: the wire rectangle may span 65535x65535.
        var area = drawingArea()
        if let limit = limit.map(localToGlobal) {
            area.minX = max(area.minX, Int(limit.left))
            area.minY = max(area.minY, Int(limit.top))
            area.maxX = min(area.maxX, Int(limit.right))
            area.maxY = min(area.maxY, Int(limit.bottom))
        }
        let rowStart = max(0, area.minY - Int(dst.top)), rowEnd = min(h, area.maxY - Int(dst.top))
        let colStart = max(0, area.minX - Int(dst.left)), colEnd = min(w, area.maxX - Int(dst.left))
        guard rowStart < rowEnd && colStart < colEnd else { return }
        let clippedW = colEnd - colStart
        try charge(clippedW * (rowEnd - rowStart))
        // Copy through a buffer because the source and destination may overlap (0x42 ScrollRect).
        var temp = [UInt32](repeating: 0, count: clippedW * (rowEnd - rowStart))
        for row in rowStart..<rowEnd {
            let sy = Int(src.top) + row
            guard sy >= 0 && sy < height else { continue }
            for col in colStart..<colEnd {
                let sx = Int(src.left) + col
                if sx >= 0 && sx < width {
                    temp[(row - rowStart) * clippedW + (col - colStart)] = nativePixels[sy * width + sx]
                }
            }
        }
        for row in rowStart..<rowEnd {
            let dy = Int(dst.top) + row
            for x in try spans(onRow: dy, from: Int(dst.left) + colStart, to: Int(dst.left) + colEnd, in: area).joined() {
                nativePixels[dy * width + x] = temp[(row - rowStart) * clippedW + (x - Int(dst.left) - colStart)]
            }
        }
    }

    /// Moves the pixels of `r` and fills the area they leave with the background pattern.
    ///
    /// Nothing outside `r` changes: pixels that would move out of it are lost (*Inside Macintosh: Imaging With
    /// QuickDraw*, Ch. 2, `ScrollRect`).
    private func scrollRect(_ r: TimbuktuCoordCoder.Rect, dh: Int, dv: Int) throws {
        let dst = TimbuktuCoordCoder.Rect(
            top: Int16(clamping: Int(r.top) + dv),
            left: Int16(clamping: Int(r.left) + dh),
            bottom: Int16(clamping: Int(r.bottom) + dv),
            right: Int16(clamping: Int(r.right) + dh)
        )
        try blitScreenRect(from: r, to: dst, within: r)
        let top = Int(r.top), left = Int(r.left), bottom = Int(r.bottom), right = Int(r.right)
        func erase(top: Int, left: Int, bottom: Int, right: Int) throws {
            try applyShapeVerb(2, rect: TimbuktuCoordCoder.Rect(
                top: Int16(clamping: top), left: Int16(clamping: left),
                bottom: Int16(clamping: bottom), right: Int16(clamping: right)
            ))
        }
        // The strip above or below the moved pixels, and the one beside them
        if dv > 0 { try erase(top: top, left: left, bottom: min(bottom, top + dv), right: right) }
        if dv < 0 { try erase(top: max(top, bottom + dv), left: left, bottom: bottom, right: right) }
        if dh > 0 { try erase(top: top, left: left, bottom: bottom, right: min(right, left + dh)) }
        if dh < 0 { try erase(top: top, left: max(left, right + dh), bottom: bottom, right: right) }
    }

    /// Saves the on-screen part of `requested` (`0x65` SaveBits Push).
    ///
    /// The rectangle is clipped to the framebuffer first, because off-screen pixels are never restored
    /// and the wire rectangle may span 65535x65535.
    private func captureRect(_ requested: TimbuktuCoordCoder.Rect) throws -> SavedBits {
        // Screen dimensions are at most `maxScreenDimension`, so they always fit in `Int16`.
        let r = TimbuktuCoordCoder.Rect(
            top: max(0, requested.top),
            left: max(0, requested.left),
            bottom: min(Int16(height), requested.bottom),
            right: min(Int16(width), requested.right)
        )
        let w = r.width
        guard w > 0 && r.height > 0 else { return SavedBits(rect: r, pixels: []) }
        try charge(w * r.height)
        var out: [UInt32] = []
        out.reserveCapacity(w * r.height)
        for py in Int(r.top)..<Int(r.bottom) {
            let start = py * width + Int(r.left)
            out.append(contentsOf: nativePixels[start..<(start + w)])
        }
        return SavedBits(rect: r, pixels: out)
    }

    private func restoreRect(_ r: TimbuktuCoordCoder.Rect, pixels: [UInt32]) throws {
        let w = r.width
        let h = r.height
        guard w > 0 && h > 0, pixels.count >= w * h else { return }
        try charge(w * h)
        for row in 0..<h {
            let py = Int(r.top) + row
            guard py >= 0 && py < height else { continue }
            for col in 0..<w {
                let px = Int(r.left) + col
                if px >= 0 && px < width {
                    nativePixels[py * width + px] = pixels[row * w + col]
                }
            }
        }
    }

    private func applyShapeVerb(_ verb: Int, rect localRect: TimbuktuCoordCoder.Rect) throws {
        let rect = localToGlobal(localRect)
        let area = drawingArea()
        let left = Int(rect.left), top = Int(rect.top), right = Int(rect.right), bottom = Int(rect.bottom)
        func paint(top: Int, left: Int, bottom: Int, right: Int) throws {
            let x0 = max(area.minX, left), y0 = max(area.minY, top)
            let x1 = min(area.maxX, right), y1 = min(area.maxY, bottom)
            guard x0 < x1 && y0 < y1 else { return }
            try paintSpan(x0: x0, x1: x1, y0: y0, y1: y1, verb: verb, in: area)
        }
        let pen = penSize()
        if verb == 0, bottom - top > 2 * pen.height, right - left > 2 * pen.width {
            // The sides don't touch each other, so that an XOR pen changes every pixel once.
            try paint(top: top, left: left, bottom: top + pen.height, right: right)
            try paint(top: bottom - pen.height, left: left, bottom: bottom, right: right)
            try paint(top: top + pen.height, left: left, bottom: bottom - pen.height, right: left + pen.width)
            try paint(top: top + pen.height, left: right - pen.width, bottom: bottom - pen.height, right: right)
        } else {
            try paint(top: top, left: left, bottom: bottom, right: right)
        }
        if verb == 3 { ports[activePortIndex].hiliteOneShot = false }
    }

    private func drawShape(_ kind: QuickDrawShape.Kind, verb: Int, rect localRect: TimbuktuCoordCoder.Rect) throws {
        let rect = localToGlobal(localRect)
        try drawShape(
            QuickDrawShape(
                kind, left: Int(rect.left), top: Int(rect.top), right: Int(rect.right), bottom: Int(rect.bottom)
            ),
            verb: verb
        )
    }

    /// Applies a verb (Frame, Paint, Erase, Invert, Fill) to a shape in global coordinates.
    private func drawShape(_ shape: QuickDrawShape, verb: Int) throws {
        let area = drawingArea()
        let y0 = max(area.minY, shape.top), y1 = min(area.maxY, shape.bottom)
        let x0 = max(area.minX, shape.left), x1 = min(area.maxX, shape.right)
        defer { if verb == 3 { ports[activePortIndex].hiliteOneShot = false } }
        guard x0 < x1 && y0 < y1 else { return }
        // Working out the runs costs up to a pixel's work per pixel, and every edge of a polygon is tested on every row.
        try charge((y1 - y0) * (x1 - x0))
        if case .polygon(let points) = shape.kind { try charge((y1 - y0) * points.count) }
        let pen = penSize()
        for y in y0..<y1 {
            let spans = if verb == 0 {
                shape.frameSpans(onRow: y, within: x0..<x1, penWidth: pen.width, penHeight: pen.height)
            } else {
                shape.spans(onRow: y, within: x0..<x1)
            }
            for span in spans {
                try paintSpan(x0: span.lowerBound, x1: span.upperBound, y0: y, y1: y + 1, verb: verb, in: area)
            }
        }
    }

    /// Applies a verb (Frame, Paint, Erase, Invert, Fill) to a region, which may have any shape.
    private func applyRegionVerb(_ verb: Int, region data: RegionData) throws {
        if data.rows.isEmpty {
            try applyShapeVerb(verb, rect: data.bbox)
            return
        }
        let region = try runs(of: data)
        let origin = ports[activePortIndex].origin
        let area = drawingArea()
        let pen = penSize()
        let y0 = max(area.minY, region.rows.lowerBound - Int(origin.v))
        let y1 = min(area.maxY, region.rows.upperBound - Int(origin.v))
        for y in y0..<max(y0, y1) {
            let localY = y + Int(origin.v)
            let spans = if verb == 0 {
                try region.frameSpans(onRow: localY, penWidth: pen.width, penHeight: pen.height, charge: charge)
            } else {
                region.spans(onRow: localY)
            }
            try charge(spans.count)
            for span in spans {
                let x0 = max(area.minX, span.lowerBound - Int(origin.h))
                let x1 = min(area.maxX, span.upperBound - Int(origin.h))
                guard x0 < x1 else { continue }
                try paintSpan(x0: x0, x1: x1, y0: y, y1: y + 1, verb: verb, in: area)
            }
        }
        if verb == 3 { ports[activePortIndex].hiliteOneShot = false }
    }

    private func penSize() -> (width: Int, height: Int) {
        let size = ports[activePortIndex].penSize
        return (max(1, Int(size.h)), max(1, Int(size.v)))
    }

    /// Changes the part of a rectangle that lies in `area` as a verb asks: Frame (0) and Paint (1) use the pen's
    /// pattern and mode, Erase (2) the background pattern, Fill (4) the fill pattern, and Invert (3) swaps the colors.
    ///
    /// The pen's mode counts for the pen only. Erase and Fill always replace what was there (*Inside Macintosh:
    /// Imaging With QuickDraw*, Ch. 3, `EraseRect`, `FillRect`).
    private func paintSpan(x0: Int, x1: Int, y0: Int, y1: Int, verb: Int, in area: DrawingArea) throws {
        let port = ports[activePortIndex]
        let patCopy: UInt8 = 8
        let (pattern, pixPat, mode): ([UInt8], PixPatData?, UInt8)
        switch verb {
        case 2: (pattern, pixPat, mode) = (port.backPat, port.backPixPat, patCopy)
        case 3: (pattern, pixPat, mode) = (Self.stdPatterns[3], nil, 10) // patXor with black
        case 4: (pattern, pixPat, mode) = (port.fillPat, port.fillPixPat, patCopy)
        default: (pattern, pixPat, mode) = (port.penPat, port.penPixPat, port.penMode)
        }
        try charge((x1 - x0) * (y1 - y0))
        // The pattern modes are 8 (`patCopy`) to 15 and do the same as the source modes 0 to 7.
        let operation = Int(mode < 16 ? mode & 7 : mode)
        // `PnPixPat` and `PnPat` start at a point that the program can move, so that a pattern continues in a scrolled area.
        let alignH = Int(port.patAlign.h)
        let alignV = Int(port.patAlign.v)
        if let pp = pixPat, pp.width > 0, pp.height > 0 {
            let pw = pp.width
            let ph = pp.height
            for y in y0..<y1 {
                let py = ((y + alignV) % ph + ph) % ph
                let pRow = py * pw
                let fbRow = y * width
                for x in try spans(onRow: y, from: x0, to: x1, in: area).joined() {
                    let px = ((x + alignH) % pw + pw) % pw
                    nativePixels[fbRow + x] = pixel(
                        pp.pixels[pRow + px], bit: 0, over: nativePixels[fbRow + x], mode: .color(operation)
                    )
                }
            }
            return
        }
        // With the highlight bit cleared (`0x38`), Invert swaps the background and the highlight color and leaves all
        // other pixels alone (*Inside Macintosh: Imaging With QuickDraw*, Ch. 4, "Highlighting"). If both are the
        // same color, it inverts as usual, so that the selection can be seen.
        if verb == 3, port.hiliteOneShot, port.hiliteColor != port.bgColor {
            for y in y0..<y1 {
                let fbRow = y * width
                for x in try spans(onRow: y, from: x0, to: x1, in: area).joined() {
                    let flag = nativePixels[fbRow + x] & Self.undrawnFlag
                    switch nativePixels[fbRow + x] & ~Self.undrawnFlag {
                    case port.bgColor: nativePixels[fbRow + x] = port.hiliteColor | flag
                    case port.hiliteColor: nativePixels[fbRow + x] = port.bgColor | flag
                    default: break
                    }
                }
            }
            return
        }
        for y in y0..<y1 {
            let patByte = pattern[(y + alignV) & 7]
            let fbRow = y * width
            for x in try spans(onRow: y, from: x0, to: x1, in: area).joined() {
                let bit = Int(patByte >> (7 - ((x + alignH) & 7))) & 1
                nativePixels[fbRow + x] = pixel(
                    bit != 0 ? port.fgColor : port.bgColor, bit: bit, over: nativePixels[fbRow + x], mode: .oneBit(operation)
                )
            }
        }
    }

    /// Draws a line with the pen: its rectangle, which hangs below and to the right of each point, moves along the
    /// line (*Inside Macintosh: Imaging With QuickDraw*, Ch. 3, `LineTo`).
    private func drawLine(from localP0: TimbuktuCoordCoder.Point, to localP1: TimbuktuCoordCoder.Point) throws {
        let p0 = localToGlobal(localP0), p1 = localToGlobal(localP1)
        // From top to bottom, so that the points' rows count up.
        let (start, end) = p0.v <= p1.v ? (p0, p1) : (p1, p0)
        var x = Int(start.h), y = Int(start.v)
        let x1 = Int(end.h), y1 = Int(end.v)
        let dx = abs(x1 - x), sx = x < x1 ? 1 : -1
        let dy = y - y1
        try charge(max(dx, -dy))
        /// The first and last X of the line on each of its rows
        var rows = [(first: Int, last: Int)]()
        rows.reserveCapacity(1 - dy)
        let firstRow = y
        var err = dx + dy
        while true {
            if rows.count == y - firstRow { rows.append((x, x)) } else { rows[y - firstRow].last = x }
            if x == x1 && y == y1 { break }
            let e2 = 2 * err
            if e2 >= dy { err += dy; x += sx }
            if e2 <= dx { err += dx; y += 1 }
        }

        // The pen covers row `y` while it is on one of the rows `y - height + 1 ... y`. The line runs in one
        // direction, so the outermost of their points are on the first and the last of them. Each row is painted
        // in one go, because an XOR pen must change every pixel once.
        let area = drawingArea()
        let pen = penSize()
        for y in max(area.minY, firstRow)..<max(area.minY, firstRow, min(area.maxY, y1 + pen.height)) {
            let upper = rows[max(0, y - firstRow - pen.height + 1)]
            let lower = rows[min(rows.count - 1, y - firstRow)]
            let left = max(area.minX, min(upper.first, upper.last, lower.first, lower.last))
            let right = min(area.maxX, max(upper.first, upper.last, lower.first, lower.last) + pen.width)
            guard left < right else { continue }
            try paintSpan(x0: left, x1: right, y0: y, y1: y + 1, verb: 0, in: area)
        }
    }

    private func readI16(_ buf: [UInt8], at off: Int) -> Int16 {
        Int16(bitPattern: (UInt16(buf[off]) << 8) | UInt16(buf[off + 1]))
    }

    private static func sanitizeDepth(_ d: Int) -> Int {
        switch d {
        case 1, 2, 4, 8, 16, 32: return d
        case 24: return 32
        default: return 8
        }
    }

    /// Standard Classic Mac OS default CLUT (1/2/4-bit grayscale ramp; 8-bit Apple 6×6×6 color cube + grayscale).
    private static func defaultMacCLUT(forDepth depth: Int) -> [(r: UInt8, g: UInt8, b: UInt8)] {
        var table = [(r: UInt8, g: UInt8, b: UInt8)](repeating: (0, 0, 0), count: 256)
        switch depth {
        case 1:
            table[0] = (0xFF, 0xFF, 0xFF)
            table[1] = (0x00, 0x00, 0x00)
        case 2:
            let vals: [UInt8] = [0xFF, 0xAA, 0x55, 0x00]
            for i in 0..<4 { table[i] = (vals[i], vals[i], vals[i]) }
        case 4:
            for i in 0..<16 {
                let v = UInt8(255 - i * 17)
                table[i] = (v, v, v)
            }
        default:
            // Standard Mac OS 8-bit system CLUT (`clut 8`): 6×6×6 cube indices 0..215, 0=white, 255=black
            var idx = 0
            for r in stride(from: 5, through: 0, by: -1) {
                for g in stride(from: 5, through: 0, by: -1) {
                    for b in stride(from: 5, through: 0, by: -1) {
                        table[idx] = (UInt8(r * 51), UInt8(g * 51), UInt8(b * 51))
                        idx += 1
                    }
                }
            }
            for i in 216..<256 {
                let v = UInt8(255 - ((i - 216) * 255 / 39))
                table[i] = (v, v, v)
            }
            table[0] = (0xFF, 0xFF, 0xFF)
            table[255] = (0x00, 0x00, 0x00)
        }
        return table
    }
}

// MARK: - Pure-Swift RGBA8888 -> PNG Encoder (WASI-Safe, ISO/IEC 15948)

extension TimbuktuFrame {
    /// Encodes this RGBA8888 framebuffer as a valid 8-bit RGBA PNG (ISO/IEC 15948 / RFC 2083)
    /// using pure-Swift RFC 1950/1951 stored zlib blocks so screenshot export works identically
    /// on macOS, Linux, and WASI without CoreGraphics/AppKit dependencies.
    public func toPNG() -> Data {
        var out = Data()
        // 8-byte PNG signature
        out.append(contentsOf: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        // IHDR: width, height, bitDepth=8, colorType=6 (RGBA), comp=0, filter=0, interlace=0
        var ihdr = [UInt8](repeating: 0, count: 13)
        TimbuktuWire.writeU32BE(UInt32(width), into: &ihdr, at: 0)
        TimbuktuWire.writeU32BE(UInt32(height), into: &ihdr, at: 4)
        ihdr[8] = 8
        ihdr[9] = 6
        appendPNGChunk(type: "IHDR", payload: Data(ihdr), to: &out)

        // Raw scanlines: 1 filter byte (0x00 = None) + width * 4 RGBA bytes per row
        let rowStride = width * 4
        var raw = Data(capacity: height * (1 + rowStride))
        for y in 0..<height {
            raw.append(0x00)
            let start = rgba.startIndex + y * rowStride
            let end = min(rgba.endIndex, start + rowStride)
            if start < end {
                raw.append(rgba[start..<end])
            }
        }

        // RFC 1950 zlib stream with RFC 1951 stored deflate blocks (max 65535 B/block)
        var zlib = Data()
        zlib.append(contentsOf: [0x78, 0x01]) // CMF=8/32K, FLG=01 (valid FCHECK)
        var pos = 0
        while pos < raw.count {
            let chunkLen = min(65535, raw.count - pos)
            let isFinal = (pos + chunkLen) >= raw.count
            zlib.append(isFinal ? 0x01 : 0x00)
            let len16 = UInt16(chunkLen)
            let nlen16 = ~len16
            zlib.append(UInt8(len16 & 0xFF))
            zlib.append(UInt8((len16 >> 8) & 0xFF))
            zlib.append(UInt8(nlen16 & 0xFF))
            zlib.append(UInt8((nlen16 >> 8) & 0xFF))
            zlib.append(raw[pos..<(pos + chunkLen)])
            pos += chunkLen
        }
        let adler = adler32(raw)
        var adlerBytes = [UInt8](repeating: 0, count: 4)
        TimbuktuWire.writeU32BE(adler, into: &adlerBytes, at: 0)
        zlib.append(contentsOf: adlerBytes)

        appendPNGChunk(type: "IDAT", payload: zlib, to: &out)
        appendPNGChunk(type: "IEND", payload: Data(), to: &out)
        return out
    }

    private func appendPNGChunk(type: String, payload: Data, to out: inout Data) {
        let typeBytes = Array(type.utf8)
        var lenBytes = [UInt8](repeating: 0, count: 4)
        TimbuktuWire.writeU32BE(UInt32(payload.count), into: &lenBytes, at: 0)
        out.append(contentsOf: lenBytes)
        out.append(contentsOf: typeBytes)
        out.append(payload)
        var crcBytes = [UInt8](repeating: 0, count: 4)
        TimbuktuWire.writeU32BE(CRC32.pngChunk(type: typeBytes, data: payload), into: &crcBytes, at: 0)
        out.append(contentsOf: crcBytes)
    }
}
