// TimbuktuCoordCoder.swift
// TimbuktuProtocol
//
// How Timbuktu packs coordinates.

import Foundation
import Utilities

// MARK: - Delta Coordinate Codec (`CoordCoder`, `0x1002eb9c..0x1002f078`)

/// Decodes coordinates that are sent as differences or as the number of an earlier one.
///
/// The table holds 128 of them (`ScreenShare_Client_DropIn.pef` `FUN_1002eb9c`, `FUN_1002ebd0`,
/// `FUN_1002ed48`, `FUN_1002ee6c`, and `pef_0_QDC.ppc.pef`).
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
