// TimbuktuQDPEncoder.swift
// TestSupport
//
// Writes the Timbuktu QDP streams that the mock host and the decoder tests need.

public import Foundation
public import TimbuktuProtocol

/// Minimal authentic QDP stream encoder for emitting valid Timbuktu QDP preambles, CLUT updates,
/// screen resize (`0x39`), solid fills (`0x16`), and native RLE pixel rects (`0x15`) in unit tests
/// and mock hosts.
public enum TimbuktuQDPEncoder {

    /// Encodes the unframed QDP preamble (`0x07` or `0x3B <depth>`, followed by `0x78` version/cache)
    /// and an initial `0x77` command batch containing `0x39` (screen dimensions).
    public static func encodeStreamHeader(
        width: Int,
        height: Int,
        depth: Int,
        qdpVersion: UInt16 = TimbuktuConstants.maxScreenShareVersion
    ) -> Data {
        var out = [UInt8]()
        if depth == 1 {
            out.append(0x07)
        } else {
            out.append(0x3B)
            out.append(UInt8(depth))
        }
        out.append(0x78)
        out.append(UInt8((qdpVersion >> 8) & 0xFF))
        out.append(UInt8(qdpVersion & 0xFF))
        if qdpVersion >= 10 {
            // PUP_BigCache: 1 MiB (0x00100000), 4096 slots (0x1000)
            out.append(contentsOf: [0x00, 0x10, 0x00, 0x00, 0x10, 0x00])
        }

        // First framed 0x77 batch: 0x39 <DeltaPoint(v=height, h=width)>
        var batch: [UInt8] = [0x39]
        batch.append(contentsOf: encodeAbsoluteDeltaPoint(v: Int16(height), h: Int16(width)))
        out.append(contentsOf: wrapChunk(opcode: 0x77, payload: batch))
        return Data(out)
    }

    /// Wraps a QDP inner command payload in a 3-byte `[opcode:u8][len:u16 BE]` chunk frame (`0x77`).
    public static func wrapChunk(opcode: UInt8 = 0x77, payload: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(3 + payload.count)
        out.append(opcode)
        out.append(UInt8((payload.count >> 8) & 0xFF))
        out.append(UInt8(payload.count & 0xFF))
        out.append(contentsOf: payload)
        return out
    }

    /// Encodes a fresh `DeltaPoint(dv, dh)` from `(0, 0)` (bit 7 = 0, full 4 bytes present).
    public static func encodeAbsoluteDeltaPoint(v: Int16, h: Int16) -> [UInt8] {
        let negV = v < 0
        let negH = h < 0
        let magV = UInt16(abs(Int(v)))
        let magH = UInt16(abs(Int(h)))
        var f: UInt8 = 0x0F // all 4 bytes present
        if negV { f |= 0x40 }
        if negH { f |= 0x20 }
        return [
            f,
            UInt8((magV >> 8) & 0xFF), UInt8(magV & 0xFF),
            UInt8((magH >> 8) & 0xFF), UInt8(magH & 0xFF),
        ]
    }

    /// Encodes a `DeltaRect` delta `(dt, dl, dh, dw)` with all 8 magnitude bytes explicit.
    public static func encodeDeltaRect(dt: Int16, dl: Int16, dh: Int16, dw: Int16) -> [UInt8] {
        var f0: UInt8 = 0
        if dt < 0 { f0 |= 0x20 }
        if dl < 0 { f0 |= 0x40 }
        if dh < 0 { f0 |= 0x08 }
        if dw < 0 { f0 |= 0x10 }
        let mt = UInt16(abs(Int(dt)))
        let ml = UInt16(abs(Int(dl)))
        let mh = UInt16(abs(Int(dh)))
        let mw = UInt16(abs(Int(dw)))
        return [
            f0, 0xFF,
            UInt8((mt >> 8) & 0xFF), UInt8(mt & 0xFF),
            UInt8((ml >> 8) & 0xFF), UInt8(ml & 0xFF),
            UInt8((mh >> 8) & 0xFF), UInt8(mh & 0xFF),
            UInt8((mw >> 8) & 0xFF), UInt8(mw & 0xFF),
        ]
    }
}
