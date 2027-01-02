// MacPaintDecoder.swift
// ClassicMacFormats
//
// Pure-Swift, cross-platform (macOS / Linux / WASI), strict-memory-safe decoder and
// encoder for Classic Macintosh MacPaint ('PNTG') 1-bit bitmap documents.
//
// Authoritative specifications:
// - Apple Technical Note TN1023 (formerly TN #86): "MacPaint Document Format"
//   - 512-byte header: 4-byte version + 38 x 8-byte QuickDraw Patterns + 204 reserved bytes
//   - 720 scanlines x 72 bytes (576 x 720 pixels, 1-bit monochrome, MSB-first, 1 = black)
// - Apple Technical Note TN #171: "_PackBits Data Format"
// - Inside Macintosh: Imaging with QuickDraw (Apple Computer, 1994):
//   - Chapter 3 "QuickDraw Drawing": BitMap representation, Pattern (8x8), PackBits/UnpackBits
// - Dennis Brothers, MacBinary II Standard (1987) / Leonard Rosenthol, MacBinary III (1996):
//   - Optional 128-byte MacBinary header wrapper (offset +65..+68 = 'PNTG', data fork at +128)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Decoded Classic Macintosh MacPaint (`'PNTG'`) document containing its 512-byte header
/// metadata, custom QuickDraw patterns, raw 1-bit monochrome bitmap, and straight-alpha
/// RGBA8888 pixel buffer.
///
/// Reference: *Apple Technical Note TN1023 (TN #86), "MacPaint Document Format"*;
/// *Inside Macintosh: Imaging with QuickDraw*, Chapter 3 ("QuickDraw Drawing").
public struct DecodedMacPaint: Sendable, Equatable {
    /// Fixed MacPaint image width in pixels (`576`, i.e. 8 inches at 72 dpi).
    public let width: Int
    /// Fixed MacPaint image height in pixels (`720`, i.e. 10 inches at 72 dpi).
    public let height: Int
    /// Header version word stored at bytes `+0..+3` (`0` = default patterns, `2` = custom 38 patterns).
    public let version: UInt32
    /// `true` if a 128-byte MacBinary I/II/III wrapper preceded the 512-byte MacPaint header.
    public let hadMacBinaryHeader: Bool
    /// `true` when `version != 0` and custom 8×8 QuickDraw patterns were present in bytes `+4..+307`.
    public let hasCustomPatterns: Bool
    /// Up to 38 custom 8×8 QuickDraw `Pattern` records (8 bytes each) from header bytes `+4..+307`.
    public let patterns: [[UInt8]]
    /// Uncompressed 1-bit monochrome bitmap (`720 * 72 = 51,840` bytes; MSB-first, `1` = black, `0` = white).
    public let bitmap: [UInt8]
    /// Straight-alpha RGBA8888 pixel buffer (`576 * 720 * 4 = 1,658,880` bytes).
    public let rgba: [UInt8]
    /// Number of complete 72-byte scanlines decoded before end-of-stream (up to `720`).
    public let decodedScanlines: Int

    /// Creates a decoded MacPaint document container.
    public init(
        width: Int = MacPaintDecoder.imageWidth,
        height: Int = MacPaintDecoder.imageHeight,
        version: UInt32,
        hadMacBinaryHeader: Bool,
        hasCustomPatterns: Bool,
        patterns: [[UInt8]],
        bitmap: [UInt8],
        rgba: [UInt8],
        decodedScanlines: Int
    ) {
        self.width = width
        self.height = height
        self.version = version
        self.hadMacBinaryHeader = hadMacBinaryHeader
        self.hasCustomPatterns = hasCustomPatterns
        self.patterns = patterns
        self.bitmap = bitmap
        self.rgba = rgba
        self.decodedScanlines = decodedScanlines
    }

    /// Encodes this 576×720 MacPaint bitmap into a standard PNG image (`ISO/IEC 15948`)
    /// using the shared pure-Swift ``MacIconParser/encodePNG(rgba:width:height:)`` helper.
    ///
    /// Works identically across macOS, Linux, and WASI with zero CoreGraphics or C dependencies.
    public func toPNG() -> Data? {
        MacIconParser.encodePNG(rgba: Data(rgba), width: width, height: height)
    }
}

/// Pure-Swift, WASI-safe, strict-memory-safe decoder and encoder for Classic Macintosh
/// MacPaint (`'PNTG'`) 1-bit monochrome documents.
///
/// Binary layout (*Apple Technical Note TN1023 / TN #86, "MacPaint Document Format"*):
/// - Optional 128-byte MacBinary header (detected when byte `0 == 0`, filename length `1...63`,
///   type `'PNTG'` at `+65..+68`, or valid MacBinary II/III header signature/CRC).
/// - **512-byte MacPaint header**:
///   - `+0..+3` (`UInt32BE`): Version number (`0` = ignore patterns and use MacPaint defaults;
///     `2` = 38 custom 8-byte patterns follow; third-party encoders occasionally emit `1` or `3`).
///   - `+4..+307` (`38 × 8 = 304` bytes): 38 QuickDraw `Pattern` records (`8×8` 1-bit tiles).
///   - `+308..+511` (`204` bytes): Reserved (zero-filled by MacPaint).
/// - **PackBits-compressed bitmap data** starting at offset `+512`:
///   - 720 scanlines × 72 bytes per scanline (`576 × 720` pixels, `51,840` uncompressed bytes).
///   - Encoded with QuickDraw `_PackBits` (*Technical Note TN #171*):
///     - Control byte `0x00...0x7F` (`n`): copy `n + 1` literal bytes.
///     - Control byte `0x81...0xFF` (`n`): repeat the following single byte `257 - n` times.
///     - Control byte `0x80`: no-op (ignored per TN #171).
public enum MacPaintDecoder {
    /// Fixed horizontal resolution in pixels (`576`, *TN1023*).
    public static let imageWidth: Int = 576
    /// Fixed vertical resolution in pixels (`720`, *TN1023*).
    public static let imageHeight: Int = 720
    /// Uncompressed bytes per 1-bit scanline (`576 / 8 = 72`, *TN1023*).
    public static let bytesPerScanline: Int = 72
    /// Fixed MacPaint header size in bytes (`512`, *TN1023*).
    public static let headerLength: Int = 512
    /// Number of 8×8 QuickDraw patterns stored in the header (`38`, *TN1023*).
    public static let patternCount: Int = 38
    /// Size of a single QuickDraw `Pattern` record in bytes (`8`, *Inside Macintosh: Imaging with QuickDraw* Ch. 3).
    public static let patternByteLength: Int = 8
    /// Total uncompressed 1-bit bitmap byte count (`720 * 72 = 51,840`).
    public static let uncompressedBitmapLength: Int = imageHeight * bytesPerScanline
    /// Standard MacBinary header size in bytes (`128`).
    private static let macBinaryHeaderLength: Int = 128

    /// Maximum version number accepted when heuristically sniffing untyped files.
    private static let maxKnownVersion: UInt32 = 3

    /// Probes whether `data` appears to be a valid MacPaint (`'PNTG'`) document, either raw
    /// or wrapped inside a 128-byte MacBinary header.
    ///
    /// Because raw MacPaint documents have no ASCII magic signature, heuristic sniffing checks:
    /// 1. If a MacBinary wrapper carries HFS file type `'PNTG'`, validates header + PackBits stream.
    /// 2. Otherwise requires `version <= 3`, all 204 reserved header bytes (`+308..+511`) equal to `0`,
    ///    and a PackBits stream that decompresses cleanly to `51,840` bytes with bounded trailing padding.
    public static func looksLikeMacPaint(_ data: Data) -> Bool {
        let unwrapped = unwrapMacBinaryIfPresent(data)
        let payload = unwrapped.payload
        guard payload.count >= headerLength + 2 else { return false }

        let version = payload.readUInt32(at: 0)
        guard version <= maxKnownVersion else { return false }

        // If the file was not explicitly tagged 'PNTG' via MacBinary, enforce the strict TN1023
        // invariant that reserved header bytes +308..+511 are zero-filled.
        if !unwrapped.taggedPNTG {
            for offset in 308..<headerLength {
                if payload.byte(at: offset) != 0 {
                    return false
                }
            }
            // When version == 0, standard MacPaint fills pattern bytes +4..+307 with zeros too
            // (some writers leave patterns there, so we only require reserved bytes to be zero).
        }

        // Verify the PackBits stream produces the exact 51,840-byte plane without malformed runs
        // or excessive unconsumed garbage (allow up to 512 bytes of sector/MacBinary tail padding).
        let bytes = [UInt8](payload)
        let result = unpackBits(bytes, startOffset: headerLength, expectedBytes: uncompressedBitmapLength)
        guard result.unpacked.count == uncompressedBitmapLength else { return false }
        let trailing = bytes.count - (headerLength + result.bytesConsumed)
        return trailing >= 0 && trailing <= 512
    }

    /// Decodes a Classic Macintosh MacPaint (`'PNTG'`) document (raw or MacBinary-wrapped)
    /// into a ``DecodedMacPaint`` containing both the 1-bit bitmap and RGBA8888 pixel buffer.
    ///
    /// - Parameters:
    ///   - data: Raw MacPaint data fork bytes or a 128-byte MacBinary-wrapped `'PNTG'` file.
    ///   - allowNonZeroReserved: When `true` (default), tolerates third-party MacPaint writers
    ///     that stored private metadata inside reserved header bytes `+308..+511`.
    /// - Returns: A decoded ``DecodedMacPaint``, or `nil` if the input is too small or corrupt.
    public static func decode(_ data: Data, allowNonZeroReserved: Bool = true) -> DecodedMacPaint? {
        let unwrapped = unwrapMacBinaryIfPresent(data)
        let payload = unwrapped.payload
        guard payload.count > headerLength else { return nil }

        // Read 4-byte big-endian version word (TN1023: 0 = default patterns, 2 = custom patterns).
        let version = payload.readUInt32(at: 0)
        guard version <= 0x0000_FFFF else { return nil }

        if !allowNonZeroReserved {
            for offset in 308..<headerLength {
                if payload.byte(at: offset) != 0 {
                    return nil
                }
            }
        }

        // Extract 38 x 8-byte QuickDraw Pattern records when version != 0 (TN1023, bytes +4..+307).
        let hasCustomPatterns = version != 0
        var patterns: [[UInt8]] = []
        if hasCustomPatterns {
            patterns.reserveCapacity(patternCount)
            for i in 0..<patternCount {
                let start = 4 + i * patternByteLength
                var pat = [UInt8](repeating: 0, count: patternByteLength)
                for row in 0..<patternByteLength {
                    pat[row] = payload.byte(at: start + row) ?? 0
                }
                patterns.append(pat)
            }
        }

        // Decompress 720 scanlines x 72 bytes via QuickDraw _PackBits (TN #171).
        let bytes = [UInt8](payload)
        let unpackResult = unpackBits(
            bytes,
            startOffset: headerLength,
            expectedBytes: uncompressedBitmapLength
        )
        // Require at least one full scanline so totally empty/garbage inputs fail cleanly.
        let decodedScanlines = unpackResult.unpacked.count / bytesPerScanline
        guard decodedScanlines > 0 else { return nil }

        // Pad any truncated trailing rows with 0x00 (white) to the canonical 51,840-byte plane.
        var bitmap = unpackResult.unpacked
        if bitmap.count < uncompressedBitmapLength {
            bitmap.append(contentsOf: repeatElement(UInt8(0), count: uncompressedBitmapLength - bitmap.count))
        }

        // Expand 1-bit MSB-first QuickDraw BitMap (1 = black, 0 = white) into straight-alpha RGBA8888.
        let rgba = expandOneBitToRGBA(bitmap: bitmap, width: imageWidth, height: imageHeight)

        return DecodedMacPaint(
            width: imageWidth,
            height: imageHeight,
            version: version,
            hadMacBinaryHeader: unwrapped.wasMacBinary,
            hasCustomPatterns: hasCustomPatterns,
            patterns: patterns,
            bitmap: bitmap,
            rgba: rgba,
            decodedScanlines: decodedScanlines
        )
    }

    /// Decompresses a QuickDraw `_PackBits` byte stream (*Apple Technical Note TN #171*,
    /// *Inside Macintosh: Imaging with QuickDraw*, Chapter 3) up to `expectedBytes`.
    ///
    /// - Parameters:
    ///   - bytes: Source byte buffer.
    ///   - startOffset: Byte index where the PackBits stream begins.
    ///   - expectedBytes: Maximum uncompressed byte count to emit (`51,840` for MacPaint).
    /// - Returns: Decompressed bytes, total input bytes consumed, and whether EOF terminated decoding.
    public static func unpackBits(
        _ bytes: [UInt8],
        startOffset: Int,
        expectedBytes: Int
    ) -> (unpacked: [UInt8], bytesConsumed: Int, reachedEndOfStream: Bool) {
        guard startOffset >= 0, startOffset <= bytes.count, expectedBytes > 0 else {
            return ([], 0, true)
        }
        var out = [UInt8]()
        out.reserveCapacity(expectedBytes)
        var pos = startOffset

        while out.count < expectedBytes && pos < bytes.count {
            let control = bytes[pos]
            pos += 1

            if control == 0x80 {
                // TN #171: 0x80 (-128) is explicitly defined as a no-op and skipped.
                continue
            } else if control < 0x80 {
                // Literal run: copy (control + 1) raw bytes (1...128).
                let literalCount = Int(control) + 1
                let available = bytes.count - pos
                let toCopy = min(literalCount, available, expectedBytes - out.count)
                if toCopy > 0 {
                    out.append(contentsOf: bytes[pos..<(pos + toCopy)])
                }
                pos += min(literalCount, available)
                if available < literalCount {
                    return (out, pos - startOffset, true)
                }
            } else {
                // Repeat run: 0x81...0xFF -> repeat next single byte (257 - control) times (2...128).
                guard pos < bytes.count else {
                    return (out, pos - startOffset, true)
                }
                let value = bytes[pos]
                pos += 1
                let repeatCount = 257 - Int(control)
                let toWrite = min(repeatCount, expectedBytes - out.count)
                if toWrite > 0 {
                    out.append(contentsOf: repeatElement(value, count: toWrite))
                }
            }
        }

        return (out, pos - startOffset, pos >= bytes.count)
    }

    /// Compresses a single scanline using QuickDraw `_PackBits` RLE (*Technical Note TN #171*).
    ///
    /// Emits repeat runs for 3+ identical consecutive bytes (or 2+ at run boundaries when
    /// beneficial) and literal runs of up to 128 bytes otherwise.
    public static func packBitsScanline(_ scanline: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(scanline.count + 4)
        var i = 0
        let count = scanline.count

        while i < count {
            // Check for a repeat run of 3 or more identical bytes (max 128).
            var runLen = 1
            while i + runLen < count && runLen < 128 && scanline[i + runLen] == scanline[i] {
                runLen += 1
            }
            if runLen >= 3 {
                // Encode repeat run: header byte = 257 - runLen (0x81...0xFE), followed by value.
                out.append(UInt8(257 - runLen))
                out.append(scanline[i])
                i += runLen
            } else {
                // Gather literal bytes until a run of >= 3 identical bytes or 128 literals.
                let litStart = i
                var litLen = 0
                while i < count && litLen < 128 {
                    if i + 2 < count && scanline[i] == scanline[i + 1] && scanline[i] == scanline[i + 2] {
                        break
                    }
                    i += 1
                    litLen += 1
                }
                if litLen > 0 {
                    out.append(UInt8(litLen - 1))
                    out.append(contentsOf: scanline[litStart..<(litStart + litLen)])
                }
            }
        }
        return out
    }

    /// Encodes a 576×720 1-bit monochrome bitmap (51,840 bytes, MSB-first, `1` = black)
    /// into a complete spec-compliant MacPaint (`'PNTG'`) file with its 512-byte header
    /// and 720 PackBits-compressed scanlines (*Apple Technical Note TN1023*).
    ///
    /// - Parameters:
    ///   - bitmap: Uncompressed 1-bit bitmap (`51,840` bytes; shorter inputs are zero-padded white).
    ///   - patterns: Optional array of up to 38 custom 8-byte QuickDraw patterns.
    ///   - version: Optional explicit header version word (defaults to `2` if `patterns` provided, else `0`).
    /// - Returns: Complete MacPaint document bytes ready to save or decode.
    public static func encode(
        bitmap: [UInt8],
        patterns: [[UInt8]]? = nil,
        version: UInt32? = nil
    ) -> Data {
        let resolvedVersion = version ?? ((patterns?.isEmpty == false) ? 2 : 0)
        var header = [UInt8](repeating: 0, count: headerLength)
        header[0] = UInt8((resolvedVersion >> 24) & 0xFF)
        header[1] = UInt8((resolvedVersion >> 16) & 0xFF)
        header[2] = UInt8((resolvedVersion >> 8) & 0xFF)
        header[3] = UInt8(resolvedVersion & 0xFF)

        if let patterns {
            for (idx, pat) in patterns.prefix(patternCount).enumerated() {
                let base = 4 + idx * patternByteLength
                for row in 0..<min(patternByteLength, pat.count) {
                    header[base + row] = pat[row]
                }
            }
        }

        var out = Data(header)
        var rowBuf = [UInt8](repeating: 0, count: bytesPerScanline)
        for y in 0..<imageHeight {
            let rowStart = y * bytesPerScanline
            for x in 0..<bytesPerScanline {
                let idx = rowStart + x
                rowBuf[x] = idx < bitmap.count ? bitmap[idx] : 0
            }
            out.append(contentsOf: packBitsScanline(rowBuf))
        }
        return out
    }

    /// Expands a 1-bit MSB-first QuickDraw `BitMap` (`1` = black `#000000FF`, `0` = white `#FFFFFFFF`)
    /// into a contiguous straight-alpha RGBA8888 buffer (`width * height * 4` bytes).
    public static func expandOneBitToRGBA(bitmap: [UInt8], width: Int, height: Int) -> [UInt8] {
        guard width > 0, height > 0 else { return [] }
        let rowBytes = (width + 7) / 8
        var rgba = [UInt8](repeating: 0xFF, count: width * height * 4)

        for y in 0..<height {
            let srcRow = y * rowBytes
            let dstRow = y * width * 4
            for x in 0..<width {
                let byteIdx = srcRow + (x >> 3)
                guard byteIdx < bitmap.count else { continue }
                let mask: UInt8 = 0x80 >> (x & 7)
                if (bitmap[byteIdx] & mask) != 0 {
                    let dst = dstRow + x * 4
                    rgba[dst] = 0x00
                    rgba[dst + 1] = 0x00
                    rgba[dst + 2] = 0x00
                    rgba[dst + 3] = 0xFF
                }
            }
        }
        return rgba
    }

    // MARK: - Optional MacBinary Wrapper Detection

    /// Detects and strips a 128-byte MacBinary I/II/III header wrapping a MacPaint file
    /// (*MacBinary II/III Standards*; offset `+65..+68` = `'PNTG'`, `+83..+86` = data fork length).
    private static func unwrapMacBinaryIfPresent(
        _ data: Data
    ) -> (payload: Data, wasMacBinary: Bool, taggedPNTG: Bool) {
        guard data.count >= macBinaryHeaderLength + headerLength else {
            return (data, false, false)
        }
        // MacBinary header invariants: byte 0 == 0, filename length 1...63, byte 74 == 0, byte 82 == 0.
        guard data.byte(at: 0) == 0,
              let nameLen = data.byte(at: 1), nameLen >= 1, nameLen <= 63,
              data.byte(at: 74) == 0,
              data.byte(at: 82) == 0 else {
            return (data, false, false)
        }

        let dataForkLen = data.readLength(at: 83)
        guard dataForkLen >= headerLength + 2,
              dataForkLen <= data.count - macBinaryHeaderLength else {
            return (data, false, false)
        }

        // Check for HFS type 'PNTG' at bytes +65..+68 (0x50 0x4E 0x54 0x47).
        let isPNTG = data.byte(at: 65) == 0x50
            && data.byte(at: 66) == 0x4E
            && data.byte(at: 67) == 0x54
            && data.byte(at: 68) == 0x47

        // Also accept valid MacBinary III ('mBIN' at +102..+105) or MacBinary II CRC-16-CCITT at +124..+125.
        let isMB3 = data.byte(at: 102) == 0x6D
            && data.byte(at: 103) == 0x42
            && data.byte(at: 104) == 0x49
            && data.byte(at: 105) == 0x4E

        let isValidMB2CRC: Bool = {
            let storedCRC = data.readUInt16(at: 124)
            guard storedCRC != 0 else { return false }
            return crc16CCITT(data, length: 124) == storedCRC
        }()

        guard isPNTG || isMB3 || isValidMB2CRC else {
            return (data, false, false)
        }

        guard let inner = data.safeSubdata(offset: macBinaryHeaderLength, length: dataForkLen) else {
            return (data, false, false)
        }
        return (inner, true, isPNTG)
    }

    /// Computes XMODEM / MacBinary II CRC-16-CCITT (polynomial `0x1021`, initial `0x0000`)
    /// over the first `length` bytes of `data`.
    private static func crc16CCITT(_ data: Data, length: Int) -> UInt16 {
        var crc: UInt16 = 0
        for i in 0..<length {
            let b = data.byte(at: i) ?? 0
            crc ^= UInt16(b) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }
}
