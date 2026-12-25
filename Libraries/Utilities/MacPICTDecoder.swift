// MacPICTDecoder.swift
// Utilities
//
// Pure-Swift, cross-platform (macOS / Linux / WASI) decoder for Classic Macintosh
// QuickDraw PICT v1 and PICT v2 / Extended v2 files (with optional 512-byte header)
// and PICT resources (SimpleText, Scrapbook, resource forks).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Decoded QuickDraw PICT image with RGBA8888 pixel buffer and metadata.
public struct DecodedPICT: Sendable, Equatable {
    /// PICT version (1 or 2).
    public let version: Int
    /// Whether the PICT contained an Extended v2 header (0x0C00 with 0xFFFE).
    public let isExtendedV2: Bool
    /// Whether a 512-byte standalone PICT file header was stripped before decoding.
    public let hadFileHeader: Bool
    /// Image width in pixels.
    public let width: Int
    /// Image height in pixels.
    public let height: Int
    /// Decoded RGBA8888 pixel data (`width * height * 4` bytes).
    public let rgba: [UInt8]
    /// Embedded JPEG or PNG payload extracted from a CompressedQuickTime (0x8200) opcode, if any.
    public let embeddedImageData: Data?
    /// Format label for any embedded QuickTime payload ("JPEG", "PNG", or QuickTime FourCC).
    public let embeddedImageFormat: String?
    /// Text strings rendered via QuickDraw text opcodes (LongText / DHText / DVText / DHDVText).
    public let extractedText: [String]
    /// Total number of opcodes processed before OpEndPic.
    public let opcodeCount: Int

    public init(
        version: Int,
        isExtendedV2: Bool,
        hadFileHeader: Bool,
        width: Int,
        height: Int,
        rgba: [UInt8],
        embeddedImageData: Data? = nil,
        embeddedImageFormat: String? = nil,
        extractedText: [String] = [],
        opcodeCount: Int = 0
    ) {
        self.version = version
        self.isExtendedV2 = isExtendedV2
        self.hadFileHeader = hadFileHeader
        self.width = width
        self.height = height
        self.rgba = rgba
        self.embeddedImageData = embeddedImageData
        self.embeddedImageFormat = embeddedImageFormat
        self.extractedText = extractedText
        self.opcodeCount = opcodeCount
    }
}

/// Pure-Swift QuickDraw PICT v1 & v2 decoder.
public enum MacPICTDecoder {
    /// Maximum picture dimension (in pixels) permitted to guard against corrupt inputs.
    public static let maxDimension: Int = 4096
    /// Maximum total pixel count permitted (16 megapixels).
    public static let maxPixels: Int = 4096 * 4096

    private struct QDRect {
        var top: Int
        var left: Int
        var bottom: Int
        var right: Int
        var width: Int { right - left }
        var height: Int { bottom - top }
    }

    private struct RGB {
        var r: UInt8
        var g: UInt8
        var b: UInt8
    }

    /// Quick check for whether `data` starts with a valid PICT resource or 512-byte PICT file header.
    public static func looksLikePICT(_ data: Data) -> Bool {
        if probeHeader(in: data, at: 0) != nil { return true }
        if data.count > 512 + 12, probeHeader(in: data, at: 512) != nil { return true }
        return false
    }

    /// Decode a PICT resource or standalone PICT file into an RGBA8888 bitmap.
    ///
    /// - Parameters:
    ///   - data: Raw PICT bytes (either a PICT resource or a file with a 512-byte header).
    ///   - hasFileHeader: Set `true` to force skipping 512 bytes, `false` for raw PICT resource,
    ///     or `nil` (default) to auto-detect.
    public static func decode(_ data: Data, hasFileHeader: Bool? = nil) -> DecodedPICT? {
        let pictStart: Int
        let hadHeader: Bool
        let header: ProbedHeader

        if let explicit = hasFileHeader {
            let start = explicit ? 512 : 0
            guard let probed = probeHeader(in: data, at: start) else { return nil }
            pictStart = start
            hadHeader = explicit
            header = probed
        } else if let probed = probeHeader(in: data, at: 0) {
            pictStart = 0
            hadHeader = false
            header = probed
        } else if data.count > 512 + 12, let probed = probeHeader(in: data, at: 512) {
            pictStart = 512
            hadHeader = true
            header = probed
        } else {
            return nil
        }

        let width = header.frame.width
        let height = header.frame.height
        guard width > 0, height > 0,
              width <= maxDimension, height <= maxDimension,
              width * height <= maxPixels else {
            return nil
        }

        var canvas = CanvasBuffer(width: width, height: height, originX: header.frame.left, originY: header.frame.top)
        var reader = ByteReader(data: data, pictStart: pictStart, cursor: header.opcodesStart)
        let isV2 = header.version == 2

        var fgColor = RGB(r: 0, g: 0, b: 0)
        var bgColor = RGB(r: 255, g: 255, b: 255)
        var penPos = (x: header.frame.left, y: header.frame.top)
        var penSize = (w: 1, h: 1)
        var penPattern: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        var fillPattern: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        var lastRect = QDRect(top: 0, left: 0, bottom: 0, right: 0)
        var textPos = (x: header.frame.left, y: header.frame.top)
        var textSize = 12
        var isExtendedV2 = false
        var embeddedImageData: Data?
        var embeddedImageFormat: String?
        var extractedText: [String] = []
        var opcodeCount = 0

        let maxOpcodes = 200_000
        while reader.remaining > 0 && opcodeCount < maxOpcodes {
            if isV2 {
                reader.alignToWord()
                guard reader.remaining >= 2 else { break }
            }
            let opcode: UInt16 = isV2 ? reader.readUInt16() : UInt16(reader.readUInt8())
            opcodeCount += 1

            if opcode == 0x00FF {
                break
            }

            switch opcode {
            case 0x0000: // NOP
                break

            case 0x0001: // Clip region
                guard let rgnSize = reader.readUInt16Checked(), rgnSize >= 2 else { break }
                let bodyLen = Int(rgnSize) - 2
                if bodyLen >= 8, let r = reader.readRectChecked() {
                    canvas.clipRect = r
                    reader.skip(bodyLen - 8)
                } else {
                    reader.skip(bodyLen)
                }

            case 0x0002: // BkPat
                reader.skip(8)

            case 0x0003: // TxFont
                reader.skip(2)

            case 0x0004: // TxFace
                reader.skip(1)

            case 0x0005: // TxMode
                reader.skip(2)

            case 0x0006: // SpExtra
                reader.skip(4)

            case 0x0007: // PnSize (v, h)
                let v = max(1, Int(reader.readInt16()))
                let h = max(1, Int(reader.readInt16()))
                penSize = (w: h, h: v)

            case 0x0008: // PnMode
                reader.skip(2)

            case 0x0009: // PnPat
                if let pat = reader.readBytes(8) { penPattern = pat }

            case 0x000A: // FillPat
                if let pat = reader.readBytes(8) { fillPattern = pat }

            case 0x000B: // OvSize
                reader.skip(4)

            case 0x000C: // Origin (dh, dv)
                let dh = Int(reader.readInt16())
                let dv = Int(reader.readInt16())
                canvas.originX += dh
                canvas.originY += dv

            case 0x000D: // TxSize
                textSize = max(6, min(72, Int(reader.readUInt16())))

            case 0x000E: // FgColor (classic QuickDraw color constant)
                fgColor = classicQDColor(reader.readUInt32())

            case 0x000F: // BkColor
                bgColor = classicQDColor(reader.readUInt32())

            case 0x0010: // TxRatio
                reader.skip(8)

            case 0x0011: // VersionOp (ignore duplicate inside stream)
                if !isV2 { reader.skip(1) }

            case 0x0012, 0x0013, 0x0014: // BkPixPat, PnPixPat, FillPixPat
                skipPixPat(&reader)

            case 0x0015, 0x0016: // PnLocHFrac, ChExtra
                reader.skip(2)

            case 0x001A: // RGBFgCol
                let r = UInt8(reader.readUInt16() >> 8)
                let g = UInt8(reader.readUInt16() >> 8)
                let b = UInt8(reader.readUInt16() >> 8)
                fgColor = RGB(r: r, g: g, b: b)

            case 0x001B: // RGBBkCol
                let r = UInt8(reader.readUInt16() >> 8)
                let g = UInt8(reader.readUInt16() >> 8)
                let b = UInt8(reader.readUInt16() >> 8)
                bgColor = RGB(r: r, g: g, b: b)

            case 0x001C, 0x001E: // HiliteMode, DefHilite
                break

            case 0x001D, 0x001F: // HiliteColor, OpColor
                reader.skip(6)

            case 0x0020: // Line (pnLoc, newPt)
                let y0 = Int(reader.readInt16())
                let x0 = Int(reader.readInt16())
                let y1 = Int(reader.readInt16())
                let x1 = Int(reader.readInt16())
                canvas.drawLine(x0: x0, y0: y0, x1: x1, y1: y1, penW: penSize.w, penH: penSize.h, color: fgColor)
                penPos = (x: x1, y: y1)

            case 0x0021: // LineFrom (newPt)
                let y1 = Int(reader.readInt16())
                let x1 = Int(reader.readInt16())
                canvas.drawLine(x0: penPos.x, y0: penPos.y, x1: x1, y1: y1, penW: penSize.w, penH: penSize.h, color: fgColor)
                penPos = (x: x1, y: y1)

            case 0x0022: // ShortLine (pnLoc, dh, dv)
                let y0 = Int(reader.readInt16())
                let x0 = Int(reader.readInt16())
                let dh = Int(Int8(bitPattern: reader.readUInt8()))
                let dv = Int(Int8(bitPattern: reader.readUInt8()))
                let x1 = x0 + dh
                let y1 = y0 + dv
                canvas.drawLine(x0: x0, y0: y0, x1: x1, y1: y1, penW: penSize.w, penH: penSize.h, color: fgColor)
                penPos = (x: x1, y: y1)

            case 0x0023: // ShortLineFrom (dh, dv)
                let dh = Int(Int8(bitPattern: reader.readUInt8()))
                let dv = Int(Int8(bitPattern: reader.readUInt8()))
                let x1 = penPos.x + dh
                let y1 = penPos.y + dv
                canvas.drawLine(x0: penPos.x, y0: penPos.y, x1: x1, y1: y1, penW: penSize.w, penH: penSize.h, color: fgColor)
                penPos = (x: x1, y: y1)

            case 0x0028: // LongText (txLoc: v, h, count, bytes)
                let y = Int(reader.readInt16())
                let x = Int(reader.readInt16())
                let count = Int(reader.readUInt8())
                textPos = (x: x, y: y)
                if let textBytes = reader.readBytes(count) {
                    let str = MacRomanCodec.decode(textBytes) ?? ""
                    if !str.isEmpty {
                        extractedText.append(str)
                        canvas.drawText(str, x: x, baselineY: y, size: textSize, color: fgColor)
                    }
                }

            case 0x0029: // DHText (dh, count, bytes)
                let dh = Int(reader.readUInt8())
                let count = Int(reader.readUInt8())
                textPos.x += dh
                if let textBytes = reader.readBytes(count) {
                    let str = MacRomanCodec.decode(textBytes) ?? ""
                    if !str.isEmpty {
                        extractedText.append(str)
                        canvas.drawText(str, x: textPos.x, baselineY: textPos.y, size: textSize, color: fgColor)
                    }
                }

            case 0x002A: // DVText (dv, count, bytes)
                let dv = Int(reader.readUInt8())
                let count = Int(reader.readUInt8())
                textPos.y += dv
                if let textBytes = reader.readBytes(count) {
                    let str = MacRomanCodec.decode(textBytes) ?? ""
                    if !str.isEmpty {
                        extractedText.append(str)
                        canvas.drawText(str, x: textPos.x, baselineY: textPos.y, size: textSize, color: fgColor)
                    }
                }

            case 0x002B: // DHDVText (dh, dv, count, bytes)
                let dh = Int(reader.readUInt8())
                let dv = Int(reader.readUInt8())
                let count = Int(reader.readUInt8())
                textPos.x += dh
                textPos.y += dv
                if let textBytes = reader.readBytes(count) {
                    let str = MacRomanCodec.decode(textBytes) ?? ""
                    if !str.isEmpty {
                        extractedText.append(str)
                        canvas.drawText(str, x: textPos.x, baselineY: textPos.y, size: textSize, color: fgColor)
                    }
                }

            case 0x002C, 0x002D, 0x002E: // fontName, lineJustify, glyphState
                if opcode == 0x002D {
                    reader.skip(10)
                } else if let len = reader.readUInt16Checked() {
                    reader.skip(Int(len))
                }

            case 0x0030: // FrameRect
                if let r = reader.readRectChecked() {
                    lastRect = r
                    canvas.frameRect(r, penW: penSize.w, penH: penSize.h, color: fgColor)
                }
            case 0x0031: // PaintRect
                if let r = reader.readRectChecked() {
                    lastRect = r
                    canvas.fillRect(r, pattern: penPattern, fg: fgColor, bg: bgColor)
                }
            case 0x0032: // EraseRect
                if let r = reader.readRectChecked() {
                    lastRect = r
                    canvas.fillRectSolid(r, color: bgColor)
                }
            case 0x0033: // InvertRect
                if let r = reader.readRectChecked() {
                    lastRect = r
                    canvas.invertRect(r)
                }
            case 0x0034: // FillRect
                if let r = reader.readRectChecked() {
                    lastRect = r
                    canvas.fillRect(r, pattern: fillPattern, fg: fgColor, bg: bgColor)
                }

            case 0x0038: // FrameSameRect
                canvas.frameRect(lastRect, penW: penSize.w, penH: penSize.h, color: fgColor)
            case 0x0039: // PaintSameRect
                canvas.fillRect(lastRect, pattern: penPattern, fg: fgColor, bg: bgColor)
            case 0x003A: // EraseSameRect
                canvas.fillRectSolid(lastRect, color: bgColor)
            case 0x003B: // InvertSameRect
                canvas.invertRect(lastRect)
            case 0x003C: // FillSameRect
                canvas.fillRect(lastRect, pattern: fillPattern, fg: fgColor, bg: bgColor)

            case 0x0040...0x0044: // RRect (Frame/Paint/Erase/Invert/Fill)
                if let r = reader.readRectChecked() {
                    lastRect = r
                    applyRectOp(opcode - 0x0040, rect: r, canvas: &canvas, penSize: penSize, penPattern: penPattern, fillPattern: fillPattern, fg: fgColor, bg: bgColor)
                }
            case 0x0048...0x004C: // SameRRect
                applyRectOp(opcode - 0x0048, rect: lastRect, canvas: &canvas, penSize: penSize, penPattern: penPattern, fillPattern: fillPattern, fg: fgColor, bg: bgColor)

            case 0x0050...0x0054: // Oval
                if let r = reader.readRectChecked() {
                    lastRect = r
                    applyOvalOp(opcode - 0x0050, rect: r, canvas: &canvas, penSize: penSize, fg: fgColor, bg: bgColor)
                }
            case 0x0058...0x005C: // SameOval
                applyOvalOp(opcode - 0x0058, rect: lastRect, canvas: &canvas, penSize: penSize, fg: fgColor, bg: bgColor)

            case 0x0060...0x0064: // Arc (rect + startAngle + arcAngle)
                reader.skip(12)
            case 0x0068...0x006C: // SameArc
                reader.skip(4)

            case 0x0070...0x0074: // Poly
                if let polySize = reader.readUInt16Checked(), polySize >= 10 {
                    let bodyLen = Int(polySize) - 2
                    let startCur = reader.cursor
                    if let _ = reader.readRectChecked() {
                        let numPts = (bodyLen - 8) / 4
                        var pts: [(x: Int, y: Int)] = []
                        pts.reserveCapacity(max(0, numPts))
                        for _ in 0..<numPts {
                            let y = Int(reader.readInt16())
                            let x = Int(reader.readInt16())
                            pts.append((x: x, y: y))
                        }
                        if opcode == 0x0070 && pts.count >= 2 {
                            for i in 0..<(pts.count - 1) {
                                canvas.drawLine(x0: pts[i].x, y0: pts[i].y, x1: pts[i + 1].x, y1: pts[i + 1].y, penW: penSize.w, penH: penSize.h, color: fgColor)
                            }
                        } else if (opcode == 0x0071 || opcode == 0x0074) && pts.count >= 3 {
                            canvas.fillPolygon(pts, color: fgColor)
                        }
                    }
                    reader.cursor = min(data.count, startCur + bodyLen)
                }
            case 0x0078...0x007C: // SamePoly
                break

            case 0x0080...0x0084: // Rgn
                if let rgnSize = reader.readUInt16Checked(), rgnSize >= 2 {
                    reader.skip(Int(rgnSize) - 2)
                }
            case 0x0088...0x008C: // SameRgn
                break

            case 0x0090, 0x0091: // BitsRect, BitsRgn (unpacked)
                decodeIndexedBits(
                    reader: &reader,
                    packed: false,
                    hasRegion: opcode == 0x0091,
                    fg: fgColor,
                    bg: bgColor,
                    canvas: &canvas
                )

            case 0x0098, 0x0099: // PackBitsRect, PackBitsRgn
                decodeIndexedBits(
                    reader: &reader,
                    packed: true,
                    hasRegion: opcode == 0x0099,
                    fg: fgColor,
                    bg: bgColor,
                    canvas: &canvas
                )

            case 0x009A, 0x009B: // DirectBitsRect, DirectBitsRgn
                decodeDirectBits(
                    reader: &reader,
                    hasRegion: opcode == 0x009B,
                    canvas: &canvas
                )

            case 0x00A0: // ShortComment
                reader.skip(2)

            case 0x00A1: // LongComment (kind: 2, size: 2, data: size)
                reader.skip(2)
                if let commentSize = reader.readUInt16Checked() {
                    reader.skip(Int(commentSize))
                }

            case 0x0C00: // HeaderOp (24 bytes)
                if reader.remaining >= 24 {
                    let headerVer = reader.readUInt16()
                    if headerVer == 0xFFFE {
                        isExtendedV2 = true
                    }
                    reader.skip(22)
                } else {
                    reader.skip(reader.remaining)
                }

            case 0x8200, 0x8201: // CompressedQuickTime / UncompressedQuickTime
                guard let payloadLen = reader.readUInt32Checked() else { break }
                let len = Int(min(payloadLen, UInt32(reader.remaining)))
                let start = reader.cursor
                if opcode == 0x8200, let sub = data.safeSubdata(offset: start, length: len) {
                    if let extracted = extractEmbeddedQuickTimeImage(from: sub) {
                        embeddedImageData = extracted.data
                        embeddedImageFormat = extracted.format
                    } else if embeddedImageFormat == nil {
                        embeddedImageFormat = "QuickTime"
                    }
                }
                reader.skip(len)

            default:
                // Standard QuickDraw PICT v2 opcode size rules (Inside Macintosh: Imaging with QuickDraw)
                if !skipUnknownOpcode(opcode, isV2: isV2, reader: &reader) {
                    break
                }
            }
        }

        return DecodedPICT(
            version: header.version,
            isExtendedV2: isExtendedV2,
            hadFileHeader: hadHeader,
            width: width,
            height: height,
            rgba: canvas.rgba,
            embeddedImageData: embeddedImageData,
            embeddedImageFormat: embeddedImageFormat,
            extractedText: extractedText,
            opcodeCount: opcodeCount
        )
    }

    // MARK: - Header Probing

    private struct ProbedHeader {
        let version: Int
        let frame: QDRect
        let opcodesStart: Int
    }

    private static func probeHeader(in data: Data, at start: Int) -> ProbedHeader? {
        guard start >= 0, start + 12 <= data.count else { return nil }
        let top = Int(Int16(bitPattern: data.readUInt16(at: start + 2)))
        let left = Int(Int16(bitPattern: data.readUInt16(at: start + 4)))
        let bottom = Int(Int16(bitPattern: data.readUInt16(at: start + 6)))
        let right = Int(Int16(bitPattern: data.readUInt16(at: start + 8)))
        let frame = QDRect(top: top, left: left, bottom: bottom, right: right)
        guard frame.width > 0, frame.height > 0,
              frame.width <= maxDimension, frame.height <= maxDimension else {
            return nil
        }

        // PICT v1: 0x11 0x01 at offset +10
        if data.byte(at: start + 10) == 0x11, data.byte(at: start + 11) == 0x01 {
            return ProbedHeader(version: 1, frame: frame, opcodesStart: start + 12)
        }
        // PICT v2: 0x00 0x11 0x02 0xFF at offset +10
        if start + 14 <= data.count,
           data.byte(at: start + 10) == 0x00,
           data.byte(at: start + 11) == 0x11,
           data.byte(at: start + 12) == 0x02,
           data.byte(at: start + 13) == 0xFF {
            return ProbedHeader(version: 2, frame: frame, opcodesStart: start + 14)
        }
        return nil
    }

    // MARK: - Raster Decoders (BitsRect / PackBitsRect / DirectBitsRect)

    private static func decodeIndexedBits(
        reader: inout ByteReader,
        packed: Bool,
        hasRegion: Bool,
        fg: RGB,
        bg: RGB,
        canvas: inout CanvasBuffer
    ) {
        guard let rawRowBytes = reader.readUInt16Checked() else { return }
        let isPixMap = (rawRowBytes & 0x8000) != 0
        let rowBytes = Int(rawRowBytes & 0x3FFF)
        guard rowBytes > 0, rowBytes <= 65_536 else { return }
        guard let bounds = reader.readRectChecked() else { return }
        let srcH = bounds.height
        let srcW = bounds.width
        guard srcW > 0, srcH > 0, srcW <= maxDimension, srcH <= maxDimension else { return }

        var pixelSize = 1
        var palette: [RGB] = []

        if isPixMap {
            // Remaining 36 bytes of PixMap after rowBytes (2) + bounds (8)
            guard reader.remaining >= 36 else { return }
            _ = reader.readUInt16() // pmVersion
            _ = reader.readUInt16() // packType
            _ = reader.readUInt32() // packSize
            _ = reader.readUInt32() // hRes
            _ = reader.readUInt32() // vRes
            _ = reader.readUInt16() // pixelType
            pixelSize = max(1, Int(reader.readUInt16()))
            _ = reader.readUInt16() // cmpCount
            _ = reader.readUInt16() // cmpSize
            _ = reader.readUInt32() // planeBytes
            _ = reader.readUInt32() // pmTable
            _ = reader.readUInt32() // pmReserved

            // ColorTable immediately follows PixMap
            guard let parsedPalette = readColorTable(&reader) else { return }
            palette = parsedPalette
        }

        guard let srcRect = reader.readRectChecked(),
              let dstRect = reader.readRectChecked(),
              let mode = reader.readUInt16Checked() else {
            return
        }

        if hasRegion {
            if let rgnSize = reader.readUInt16Checked(), rgnSize >= 2 {
                reader.skip(Int(rgnSize) - 2)
            }
        }

        // Read scanlines (unpacked if !packed or rowBytes < 8)
        let usePackBits = packed && rowBytes >= 8
        var pixels = [UInt8](repeating: 0, count: srcH * rowBytes)

        for y in 0..<srcH {
            if usePackBits {
                let packedLen: Int
                if rowBytes > 250 {
                    guard let len16 = reader.readUInt16Checked() else { return }
                    packedLen = Int(len16)
                } else {
                    guard let len8 = reader.readUInt8Checked() else { return }
                    packedLen = Int(len8)
                }
                guard let packedRow = reader.readBytes(packedLen) else { return }
                let unpacked = unpackBitsBytes(packedRow, expectedCount: rowBytes)
                let dstBase = y * rowBytes
                for i in 0..<min(unpacked.count, rowBytes) {
                    pixels[dstBase + i] = unpacked[i]
                }
            } else {
                guard let rawRow = reader.readBytes(rowBytes) else { return }
                let dstBase = y * rowBytes
                for i in 0..<rowBytes {
                    pixels[dstBase + i] = rawRow[i]
                }
            }
        }

        // Blit srcRect -> dstRect
        let copySrcW = max(1, srcRect.width)
        let copySrcH = max(1, srcRect.height)
        let copyDstW = dstRect.width
        let copyDstH = dstRect.height
        guard copyDstW > 0, copyDstH > 0 else { return }

        let transparentWhite = (mode & 0x07) == 1 || (mode & 0x3F) == 36 // srcOr / transparent

        for dy in 0..<copyDstH {
            let sy = (srcRect.top - bounds.top) + (dy * copySrcH) / copyDstH
            guard sy >= 0, sy < srcH else { continue }
            let rowBase = sy * rowBytes

            for dx in 0..<copyDstW {
                let sx = (srcRect.left - bounds.left) + (dx * copySrcW) / copyDstW
                guard sx >= 0, sx < srcW else { continue }

                let color: RGB
                let isBg: Bool
                if !isPixMap {
                    let byte = pixels[rowBase + (sx >> 3)]
                    let bit = (byte >> (7 - (sx & 7))) & 1
                    isBg = (bit == 0)
                    color = bit == 1 ? fg : bg
                } else {
                    let idx: Int
                    switch pixelSize {
                    case 1:
                        let byte = pixels[rowBase + (sx >> 3)]
                        idx = Int((byte >> (7 - (sx & 7))) & 1)
                    case 2:
                        let byte = pixels[rowBase + (sx >> 2)]
                        idx = Int((byte >> (6 - (sx & 3) * 2)) & 0x03)
                    case 4:
                        let byte = pixels[rowBase + (sx >> 1)]
                        idx = Int((sx & 1) == 0 ? (byte >> 4) : (byte & 0x0F))
                    default:
                        idx = sx < rowBytes ? Int(pixels[rowBase + sx]) : 0
                    }
                    color = idx < palette.count ? palette[idx] : RGB(r: 0, g: 0, b: 0)
                    isBg = (color.r == bg.r && color.g == bg.g && color.b == bg.b)
                }

                if transparentWhite && isBg { continue }
                canvas.setPixel(qdX: dstRect.left + dx, qdY: dstRect.top + dy, color: color)
            }
        }
    }

    private static func decodeDirectBits(
        reader: inout ByteReader,
        hasRegion: Bool,
        canvas: inout CanvasBuffer
    ) {
        // DirectBitsRect / DirectBitsRgn starts with 4-byte baseAddr (usually 0x000000FF)
        guard reader.remaining >= 50 else { return }
        _ = reader.readUInt32() // baseAddr
        let rawRowBytes = reader.readUInt16()
        let rowBytes = Int(rawRowBytes & 0x3FFF)
        guard let bounds = reader.readRectChecked() else { return }
        let srcW = bounds.width
        let srcH = bounds.height
        guard srcW > 0, srcH > 0, srcW <= maxDimension, srcH <= maxDimension else { return }

        _ = reader.readUInt16() // pmVersion
        let packType = Int(reader.readUInt16())
        _ = reader.readUInt32() // packSize
        _ = reader.readUInt32() // hRes
        _ = reader.readUInt32() // vRes
        _ = reader.readUInt16() // pixelType
        let pixelSize = Int(reader.readUInt16())
        let cmpCount = max(1, Int(reader.readUInt16()))
        _ = reader.readUInt16() // cmpSize
        _ = reader.readUInt32() // planeBytes
        _ = reader.readUInt32() // pmTable
        _ = reader.readUInt32() // pmReserved

        guard let srcRect = reader.readRectChecked(),
              let dstRect = reader.readRectChecked(),
              let _ = reader.readUInt16Checked() else {
            return
        }

        if hasRegion {
            if let rgnSize = reader.readUInt16Checked(), rgnSize >= 2 {
                reader.skip(Int(rgnSize) - 2)
            }
        }

        var rowRGBA = [UInt8](repeating: 255, count: srcW * srcH * 4)

        for y in 0..<srcH {
            let outRowBase = y * srcW * 4
            if packType == 0 || packType == 1 || rowBytes < 8 {
                let expectedBytes = max(rowBytes, srcW * max(1, pixelSize / 8))
                guard let raw = reader.readBytes(expectedBytes) else { return }
                if pixelSize == 16 {
                    for x in 0..<srcW where x * 2 + 1 < raw.count {
                        let w = UInt16(raw[x * 2]) << 8 | UInt16(raw[x * 2 + 1])
                        let (r, g, b) = rgb555To888(w)
                        rowRGBA[outRowBase + x * 4] = r
                        rowRGBA[outRowBase + x * 4 + 1] = g
                        rowRGBA[outRowBase + x * 4 + 2] = b
                        rowRGBA[outRowBase + x * 4 + 3] = 255
                    }
                } else if pixelSize == 32 {
                    for x in 0..<srcW where x * 4 + 3 < raw.count {
                        rowRGBA[outRowBase + x * 4] = raw[x * 4 + 1]
                        rowRGBA[outRowBase + x * 4 + 1] = raw[x * 4 + 2]
                        rowRGBA[outRowBase + x * 4 + 2] = raw[x * 4 + 3]
                        rowRGBA[outRowBase + x * 4 + 3] = 255
                    }
                } else if pixelSize == 24 {
                    for x in 0..<srcW where x * 3 + 2 < raw.count {
                        rowRGBA[outRowBase + x * 4] = raw[x * 3]
                        rowRGBA[outRowBase + x * 4 + 1] = raw[x * 3 + 1]
                        rowRGBA[outRowBase + x * 4 + 2] = raw[x * 3 + 2]
                        rowRGBA[outRowBase + x * 4 + 3] = 255
                    }
                }
            } else if packType == 2 {
                // Unpacked 24-bit RGB
                guard let raw = reader.readBytes(srcW * 3) else { return }
                for x in 0..<srcW {
                    rowRGBA[outRowBase + x * 4] = raw[x * 3]
                    rowRGBA[outRowBase + x * 4 + 1] = raw[x * 3 + 1]
                    rowRGBA[outRowBase + x * 4 + 2] = raw[x * 3 + 2]
                    rowRGBA[outRowBase + x * 4 + 3] = 255
                }
            } else if packType == 3 {
                // 16-bit word-based PackBits (RGB555)
                let packedLen: Int
                if rowBytes > 250 {
                    guard let l = reader.readUInt16Checked() else { return }
                    packedLen = Int(l)
                } else {
                    guard let l = reader.readUInt8Checked() else { return }
                    packedLen = Int(l)
                }
                guard let packedRow = reader.readBytes(packedLen) else { return }
                let words = unpackBitsWords16(packedRow, expectedWords: srcW)
                for x in 0..<min(srcW, words.count) {
                    let (r, g, b) = rgb555To888(words[x])
                    rowRGBA[outRowBase + x * 4] = r
                    rowRGBA[outRowBase + x * 4 + 1] = g
                    rowRGBA[outRowBase + x * 4 + 2] = b
                    rowRGBA[outRowBase + x * 4 + 3] = 255
                }
            } else if packType == 4 {
                // 32-bit component-planar PackBits: [R...][G...][B...] or [A...][R...][G...][B...]
                let packedLen: Int
                if rowBytes > 250 {
                    guard let l = reader.readUInt16Checked() else { return }
                    packedLen = Int(l)
                } else {
                    guard let l = reader.readUInt8Checked() else { return }
                    packedLen = Int(l)
                }
                guard let packedRow = reader.readBytes(packedLen) else { return }
                let planes = cmpCount == 4 ? 4 : 3
                let expectedBytes = planes * srcW
                let unpacked = unpackBitsBytes(packedRow, expectedCount: expectedBytes)
                guard unpacked.count >= expectedBytes else { continue }

                if planes == 4 {
                    for x in 0..<srcW {
                        rowRGBA[outRowBase + x * 4] = unpacked[srcW + x]
                        rowRGBA[outRowBase + x * 4 + 1] = unpacked[srcW * 2 + x]
                        rowRGBA[outRowBase + x * 4 + 2] = unpacked[srcW * 3 + x]
                        rowRGBA[outRowBase + x * 4 + 3] = 255
                    }
                } else {
                    for x in 0..<srcW {
                        rowRGBA[outRowBase + x * 4] = unpacked[x]
                        rowRGBA[outRowBase + x * 4 + 1] = unpacked[srcW + x]
                        rowRGBA[outRowBase + x * 4 + 2] = unpacked[srcW * 2 + x]
                        rowRGBA[outRowBase + x * 4 + 3] = 255
                    }
                }
            } else {
                return
            }
        }

        // Blit srcRect -> dstRect
        let copySrcW = max(1, srcRect.width)
        let copySrcH = max(1, srcRect.height)
        let copyDstW = dstRect.width
        let copyDstH = dstRect.height
        guard copyDstW > 0, copyDstH > 0 else { return }

        for dy in 0..<copyDstH {
            let sy = (srcRect.top - bounds.top) + (dy * copySrcH) / copyDstH
            guard sy >= 0, sy < srcH else { continue }
            for dx in 0..<copyDstW {
                let sx = (srcRect.left - bounds.left) + (dx * copySrcW) / copyDstW
                guard sx >= 0, sx < srcW else { continue }
                let idx = (sy * srcW + sx) * 4
                let color = RGB(r: rowRGBA[idx], g: rowRGBA[idx + 1], b: rowRGBA[idx + 2])
                canvas.setPixel(qdX: dstRect.left + dx, qdY: dstRect.top + dy, color: color)
            }
        }
    }

    private static func readColorTable(_ reader: inout ByteReader) -> [RGB]? {
        guard reader.remaining >= 8 else { return nil }
        _ = reader.readUInt32() // ctSeed
        let ctFlags = reader.readUInt16()
        let ctSize = Int(reader.readUInt16()) + 1
        guard ctSize > 0, ctSize <= 256, reader.remaining >= ctSize * 8 else { return nil }

        let isDeviceTable = (ctFlags & 0x8000) != 0
        var palette = [RGB](repeating: RGB(r: 0, g: 0, b: 0), count: max(256, ctSize))
        for i in 0..<ctSize {
            let val = Int(reader.readUInt16())
            let r = UInt8(reader.readUInt16() >> 8)
            let g = UInt8(reader.readUInt16() >> 8)
            let b = UInt8(reader.readUInt16() >> 8)
            let slot = isDeviceTable ? i : (val < palette.count ? val : i)
            palette[slot] = RGB(r: r, g: g, b: b)
        }
        return palette
    }

    // MARK: - PackBits Unpackers

    private static func unpackBitsBytes(_ packed: [UInt8], expectedCount: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(expectedCount)
        var i = 0
        while i < packed.count && out.count < expectedCount {
            let n = Int8(bitPattern: packed[i])
            i += 1
            if n >= 0 {
                let count = Int(n) + 1
                let avail = min(count, packed.count - i)
                for j in 0..<avail where out.count < expectedCount {
                    out.append(packed[i + j])
                }
                i += avail
            } else if n != -128 {
                let count = 1 - Int(n)
                guard i < packed.count else { break }
                let val = packed[i]
                i += 1
                for _ in 0..<count where out.count < expectedCount {
                    out.append(val)
                }
            }
        }
        return out
    }

    private static func unpackBitsWords16(_ packed: [UInt8], expectedWords: Int) -> [UInt16] {
        var out: [UInt16] = []
        out.reserveCapacity(expectedWords)
        var i = 0
        while i < packed.count && out.count < expectedWords {
            let n = Int8(bitPattern: packed[i])
            i += 1
            if n >= 0 {
                let count = Int(n) + 1
                for _ in 0..<count where i + 1 < packed.count && out.count < expectedWords {
                    let w = UInt16(packed[i]) << 8 | UInt16(packed[i + 1])
                    out.append(w)
                    i += 2
                }
            } else if n != -128 {
                let count = 1 - Int(n)
                guard i + 1 < packed.count else { break }
                let w = UInt16(packed[i]) << 8 | UInt16(packed[i + 1])
                i += 2
                for _ in 0..<count where out.count < expectedWords {
                    out.append(w)
                }
            }
        }
        return out
    }

    private static func rgb555To888(_ word: UInt16) -> (UInt8, UInt8, UInt8) {
        let r5 = UInt8((word >> 10) & 0x1F)
        let g5 = UInt8((word >> 5) & 0x1F)
        let b5 = UInt8(word & 0x1F)
        return ((r5 << 3) | (r5 >> 2), (g5 << 3) | (g5 >> 2), (b5 << 3) | (b5 >> 2))
    }

    // MARK: - Embedded QuickTime Payload Scanner (0x8200)

    private static func extractEmbeddedQuickTimeImage(from payload: Data) -> (data: Data, format: String)? {
        // Scan for embedded JPEG SOI (FF D8 FF) or PNG signature (89 50 4E 47 0D 0A 1A 0A)
        let count = payload.count
        let base = payload.startIndex
        for i in 0..<count {
            if i + 8 <= count,
               payload[base + i] == 0x89, payload[base + i + 1] == 0x50,
               payload[base + i + 2] == 0x4E, payload[base + i + 3] == 0x47,
               payload[base + i + 4] == 0x0D, payload[base + i + 5] == 0x0A,
               payload[base + i + 6] == 0x1A, payload[base + i + 7] == 0x0A {
                if let sub = payload.safeSubdata(offset: i, length: count - i) {
                    return (sub, "PNG")
                }
            }
            if i + 4 <= count,
               payload[base + i] == 0xFF, payload[base + i + 1] == 0xD8, payload[base + i + 2] == 0xFF {
                if let sub = payload.safeSubdata(offset: i, length: count - i) {
                    return (sub, "JPEG")
                }
            }
        }
        return nil
    }

    // MARK: - Helpers & Opcode Skipper

    private static func classicQDColor(_ code: UInt32) -> RGB {
        switch code {
        case 30: return RGB(r: 255, g: 255, b: 255)  // whiteColor
        case 33: return RGB(r: 0, g: 0, b: 0)        // blackColor
        case 69: return RGB(r: 255, g: 255, b: 0)    // yellowColor
        case 137: return RGB(r: 255, g: 0, b: 255)   // magentaColor
        case 205: return RGB(r: 221, g: 9, b: 7)     // redColor
        case 273: return RGB(r: 2, g: 171, b: 234)   // cyanColor
        case 341: return RGB(r: 0, g: 135, b: 0)     // greenColor
        case 409: return RGB(r: 0, g: 0, b: 212)     // blueColor
        default: return RGB(r: 0, g: 0, b: 0)
        }
    }

    private static func skipPixPat(_ reader: inout ByteReader) {
        guard let patType = reader.readUInt16Checked() else { return }
        reader.skip(8) // pat1Data (8-byte B&W fallback pattern)
        if patType == 1 {
            // Indexed PixPat: PixMap (no baseAddr -> 46 bytes) + ColorTable + pixel data
            guard let rawRowBytes = reader.readUInt16Checked() else { return }
            let rowBytes = Int(rawRowBytes & 0x3FFF)
            guard let bounds = reader.readRectChecked() else { return }
            reader.skip(36)
            _ = readColorTable(&reader)
            let h = max(0, bounds.height)
            if rowBytes < 8 {
                reader.skip(rowBytes * h)
            } else {
                for _ in 0..<h {
                    let len = rowBytes > 250 ? Int(reader.readUInt16()) : Int(reader.readUInt8())
                    reader.skip(len)
                }
            }
        } else if patType == 2 {
            // Dither pattern: 6-byte RGBColor
            reader.skip(6)
        }
    }

    private static func applyRectOp(
        _ op: UInt16,
        rect: QDRect,
        canvas: inout CanvasBuffer,
        penSize: (w: Int, h: Int),
        penPattern: [UInt8],
        fillPattern: [UInt8],
        fg: RGB,
        bg: RGB
    ) {
        switch op {
        case 0: canvas.frameRect(rect, penW: penSize.w, penH: penSize.h, color: fg)
        case 1: canvas.fillRect(rect, pattern: penPattern, fg: fg, bg: bg)
        case 2: canvas.fillRectSolid(rect, color: bg)
        case 3: canvas.invertRect(rect)
        case 4: canvas.fillRect(rect, pattern: fillPattern, fg: fg, bg: bg)
        default: break
        }
    }

    private static func applyOvalOp(
        _ op: UInt16,
        rect: QDRect,
        canvas: inout CanvasBuffer,
        penSize: (w: Int, h: Int),
        fg: RGB,
        bg: RGB
    ) {
        switch op {
        case 0: canvas.frameOval(rect, penW: penSize.w, penH: penSize.h, color: fg)
        case 1, 4: canvas.fillOval(rect, color: fg)
        case 2: canvas.fillOval(rect, color: bg)
        default: break
        }
    }

    private static func skipUnknownOpcode(_ opcode: UInt16, isV2: Bool, reader: inout ByteReader) -> Bool {
        if !isV2 {
            // Unrecognized v1 opcode: cannot safely determine length
            return false
        }
        switch opcode {
        case 0x0017...0x0019, 0x0024...0x0027, 0x002F, 0x0035...0x0037, 0x003D...0x003F,
             0x0045...0x0047, 0x004D...0x004F, 0x0055...0x0057, 0x005D...0x005F,
             0x0065...0x0067, 0x006D...0x006F, 0x0075...0x0077, 0x007D...0x007F,
             0x0085...0x0087, 0x008D...0x008F, 0x0092...0x0097, 0x009C...0x009F,
             0x00A2...0x00AF:
            guard let len = reader.readUInt16Checked() else { return false }
            reader.skip(Int(len))
            return true
        case 0x00B0...0x00CF:
            return true // 0 bytes
        case 0x00D0...0x00FE:
            guard let len = reader.readUInt32Checked() else { return false }
            reader.skip(Int(min(len, UInt32(reader.remaining))))
            return true
        case 0x0100...0x7FFF:
            // Fixed size = (opcode >> 8) * 2 bytes
            let byteCount = Int(opcode >> 8) * 2
            reader.skip(byteCount)
            return true
        case 0x8000...0x80FF:
            return true // 0 bytes
        case 0x8100...0xFFFF:
            guard let len = reader.readUInt32Checked() else { return false }
            reader.skip(Int(min(len, UInt32(reader.remaining))))
            return true
        default:
            return false
        }
    }

    // MARK: - ByteReader

    private struct ByteReader {
        let data: Data
        let pictStart: Int
        var cursor: Int

        var remaining: Int { max(0, data.count - cursor) }

        mutating func alignToWord() {
            if ((cursor - pictStart) & 1) != 0 && cursor < data.count {
                cursor += 1
            }
        }

        mutating func skip(_ count: Int) {
            guard count > 0 else { return }
            cursor = min(data.count, cursor + count)
        }

        mutating func readUInt8() -> UInt8 {
            guard let b = data.byte(at: cursor) else { return 0 }
            cursor += 1
            return b
        }

        mutating func readUInt8Checked() -> UInt8? {
            guard let b = data.byte(at: cursor) else { return nil }
            cursor += 1
            return b
        }

        mutating func readUInt16() -> UInt16 {
            guard remaining >= 2 else { cursor = data.count; return 0 }
            let v = data.readUInt16(at: cursor)
            cursor += 2
            return v
        }

        mutating func readUInt16Checked() -> UInt16? {
            guard remaining >= 2 else { return nil }
            let v = data.readUInt16(at: cursor)
            cursor += 2
            return v
        }

        mutating func readInt16() -> Int16 {
            Int16(bitPattern: readUInt16())
        }

        mutating func readUInt32() -> UInt32 {
            guard remaining >= 4 else { cursor = data.count; return 0 }
            let v = data.readUInt32(at: cursor)
            cursor += 4
            return v
        }

        mutating func readUInt32Checked() -> UInt32? {
            guard remaining >= 4 else { return nil }
            let v = data.readUInt32(at: cursor)
            cursor += 4
            return v
        }

        mutating func readRectChecked() -> QDRect? {
            guard remaining >= 8 else { return nil }
            let top = Int(Int16(bitPattern: data.readUInt16(at: cursor)))
            let left = Int(Int16(bitPattern: data.readUInt16(at: cursor + 2)))
            let bottom = Int(Int16(bitPattern: data.readUInt16(at: cursor + 4)))
            let right = Int(Int16(bitPattern: data.readUInt16(at: cursor + 6)))
            cursor += 8
            return QDRect(top: top, left: left, bottom: bottom, right: right)
        }

        mutating func readBytes(_ count: Int) -> [UInt8]? {
            guard count >= 0, remaining >= count else { return nil }
            var out = [UInt8](repeating: 0, count: count)
            for i in 0..<count {
                out[i] = data.byte(at: cursor + i) ?? 0
            }
            cursor += count
            return out
        }
    }

    // MARK: - Software Rasterizer (RGBA8888)

    private struct CanvasBuffer {
        let width: Int
        let height: Int
        var originX: Int
        var originY: Int
        var clipRect: QDRect?
        var rgba: [UInt8]

        init(width: Int, height: Int, originX: Int, originY: Int) {
            self.width = width
            self.height = height
            self.originX = originX
            self.originY = originY
            // QuickDraw white background
            self.rgba = [UInt8](repeating: 255, count: width * height * 4)
        }

        mutating func setPixel(qdX: Int, qdY: Int, color: RGB) {
            if let clip = clipRect {
                guard qdX >= clip.left, qdX < clip.right, qdY >= clip.top, qdY < clip.bottom else {
                    return
                }
            }
            let x = qdX - originX
            let y = qdY - originY
            guard x >= 0, x < width, y >= 0, y < height else { return }
            let idx = (y * width + x) * 4
            rgba[idx] = color.r
            rgba[idx + 1] = color.g
            rgba[idx + 2] = color.b
            rgba[idx + 3] = 255
        }

        mutating func fillRectSolid(_ rect: QDRect, color: RGB) {
            let x0 = max(originX, rect.left)
            let x1 = min(originX + width, rect.right)
            let y0 = max(originY, rect.top)
            let y1 = min(originY + height, rect.bottom)
            guard x0 < x1, y0 < y1 else { return }
            for y in y0..<y1 {
                for x in x0..<x1 {
                    setPixel(qdX: x, qdY: y, color: color)
                }
            }
        }

        mutating func fillRect(_ rect: QDRect, pattern: [UInt8], fg: RGB, bg: RGB) {
            let x0 = max(originX, rect.left)
            let x1 = min(originX + width, rect.right)
            let y0 = max(originY, rect.top)
            let y1 = min(originY + height, rect.bottom)
            guard x0 < x1, y0 < y1 else { return }
            for y in y0..<y1 {
                let patRow = pattern[(y & 7)]
                for x in x0..<x1 {
                    let bit = (patRow >> (7 - (x & 7))) & 1
                    setPixel(qdX: x, qdY: y, color: bit == 1 ? fg : bg)
                }
            }
        }

        mutating func invertRect(_ rect: QDRect) {
            let x0 = max(originX, rect.left)
            let x1 = min(originX + width, rect.right)
            let y0 = max(originY, rect.top)
            let y1 = min(originY + height, rect.bottom)
            guard x0 < x1, y0 < y1 else { return }
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let cx = x - originX
                    let cy = y - originY
                    let idx = (cy * width + cx) * 4
                    rgba[idx] = 255 &- rgba[idx]
                    rgba[idx + 1] = 255 &- rgba[idx + 1]
                    rgba[idx + 2] = 255 &- rgba[idx + 2]
                }
            }
        }

        mutating func frameRect(_ rect: QDRect, penW: Int, penH: Int, color: RGB) {
            guard rect.width > 0, rect.height > 0 else { return }
            let pw = max(1, min(penW, rect.width))
            let ph = max(1, min(penH, rect.height))
            fillRectSolid(QDRect(top: rect.top, left: rect.left, bottom: rect.top + ph, right: rect.right), color: color)
            fillRectSolid(QDRect(top: rect.bottom - ph, left: rect.left, bottom: rect.bottom, right: rect.right), color: color)
            fillRectSolid(QDRect(top: rect.top, left: rect.left, bottom: rect.bottom, right: rect.left + pw), color: color)
            fillRectSolid(QDRect(top: rect.top, left: rect.right - pw, bottom: rect.bottom, right: rect.right), color: color)
        }

        mutating func drawLine(x0: Int, y0: Int, x1: Int, y1: Int, penW: Int, penH: Int, color: RGB) {
            var cx = x0
            var cy = y0
            let dx = abs(x1 - x0)
            let dy = abs(y1 - y0)
            let sx = x0 < x1 ? 1 : -1
            let sy = y0 < y1 ? 1 : -1
            var err = dx - dy
            let pw = max(1, min(penW, 32))
            let ph = max(1, min(penH, 32))

            while true {
                for py in 0..<ph {
                    for px in 0..<pw {
                        setPixel(qdX: cx + px, qdY: cy + py, color: color)
                    }
                }
                if cx == x1 && cy == y1 { break }
                let e2 = err * 2
                if e2 > -dy { err -= dy; cx += sx }
                if e2 < dx { err += dx; cy += sy }
            }
        }

        mutating func fillOval(_ rect: QDRect, color: RGB) {
            guard rect.width > 0, rect.height > 0 else { return }
            let cx = Double(rect.left + rect.right) / 2.0
            let cy = Double(rect.top + rect.bottom) / 2.0
            let rx = Double(rect.width) / 2.0
            let ry = Double(rect.height) / 2.0
            for y in max(originY, rect.top)..<min(originY + height, rect.bottom) {
                let ny = (Double(y) + 0.5 - cy) / ry
                let ny2 = ny * ny
                if ny2 > 1.0 { continue }
                for x in max(originX, rect.left)..<min(originX + width, rect.right) {
                    let nx = (Double(x) + 0.5 - cx) / rx
                    if nx * nx + ny2 <= 1.0 {
                        setPixel(qdX: x, qdY: y, color: color)
                    }
                }
            }
        }

        mutating func frameOval(_ rect: QDRect, penW: Int, penH: Int, color: RGB) {
            guard rect.width > 0, rect.height > 0 else { return }
            let cx = Double(rect.left + rect.right) / 2.0
            let cy = Double(rect.top + rect.bottom) / 2.0
            let rx = Double(rect.width) / 2.0
            let ry = Double(rect.height) / 2.0
            let irx = max(0.0, rx - Double(max(1, penW)))
            let iry = max(0.0, ry - Double(max(1, penH)))
            for y in max(originY, rect.top)..<min(originY + height, rect.bottom) {
                let dy = Double(y) + 0.5 - cy
                for x in max(originX, rect.left)..<min(originX + width, rect.right) {
                    let dx = Double(x) + 0.5 - cx
                    let outer = (dx * dx) / (rx * rx) + (dy * dy) / (ry * ry)
                    if outer <= 1.0 {
                        if irx <= 0 || iry <= 0 {
                            setPixel(qdX: x, qdY: y, color: color)
                        } else {
                            let inner = (dx * dx) / (irx * irx) + (dy * dy) / (iry * iry)
                            if inner >= 1.0 {
                                setPixel(qdX: x, qdY: y, color: color)
                            }
                        }
                    }
                }
            }
        }

        mutating func fillPolygon(_ pts: [(x: Int, y: Int)], color: RGB) {
            guard pts.count >= 3 else { return }
            let minY = max(originY, pts.map(\.y).min() ?? originY)
            let maxY = min(originY + height - 1, pts.map(\.y).max() ?? originY)
            guard minY <= maxY else { return }

            for y in minY...maxY {
                var nodes: [Int] = []
                var j = pts.count - 1
                for i in 0..<pts.count {
                    let yi = pts[i].y
                    let yj = pts[j].y
                    if (yi < y && yj >= y) || (yj < y && yi >= y) {
                        let x = pts[i].x + (y - yi) * (pts[j].x - pts[i].x) / (yj - yi)
                        nodes.append(x)
                    }
                    j = i
                }
                nodes.sort()
                var k = 0
                while k + 1 < nodes.count {
                    let x0 = max(originX, nodes[k])
                    let x1 = min(originX + width - 1, nodes[k + 1])
                    if x0 <= x1 {
                        for x in x0...x1 {
                            setPixel(qdX: x, qdY: y, color: color)
                        }
                    }
                    k += 2
                }
            }
        }

        /// Minimal 5x7 pixel bitmap font renderer for QuickDraw LongText/DHText/DVText.
        mutating func drawText(_ text: String, x: Int, baselineY: Int, size: Int, color: RGB) {
            let scale = max(1, min(4, (size + 5) / 10))
            var penX = x
            let topY = baselineY - 7 * scale
            for scalar in text.unicodeScalars {
                let code = scalar.value
                let glyph = Self.glyph5x7(code)
                for row in 0..<7 {
                    let bits = glyph[row]
                    for col in 0..<5 {
                        if (bits & (1 << (4 - col))) != 0 {
                            for sy in 0..<scale {
                                for sx in 0..<scale {
                                    setPixel(qdX: penX + col * scale + sx, qdY: topY + row * scale + sy, color: color)
                                }
                            }
                        }
                    }
                }
                penX += 6 * scale
            }
        }

        private static func glyph5x7(_ code: UInt32) -> [UInt8] {
            switch code {
            case 0x20: return [0, 0, 0, 0, 0, 0, 0]
            case 0x21: return [0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04] // !
            case 0x2D: return [0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00] // -
            case 0x2E: return [0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C] // .
            case 0x2F: return [0x01, 0x02, 0x04, 0x04, 0x08, 0x10, 0x00] // /
            case 0x30: return [0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E] // 0
            case 0x31: return [0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E] // 1
            case 0x32: return [0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F] // 2
            case 0x33: return [0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E] // 3
            case 0x34: return [0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02] // 4
            case 0x35: return [0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E] // 5
            case 0x36: return [0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E] // 6
            case 0x37: return [0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08] // 7
            case 0x38: return [0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E] // 8
            case 0x39: return [0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C] // 9
            case 0x3A: return [0x00, 0x04, 0x04, 0x00, 0x04, 0x04, 0x00] // :
            case 0x41, 0x61: return [0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11] // A
            case 0x42, 0x62: return [0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E] // B
            case 0x43, 0x63: return [0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E] // C
            case 0x44, 0x64: return [0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C] // D
            case 0x45, 0x65: return [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F] // E
            case 0x46, 0x66: return [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10] // F
            case 0x47, 0x67: return [0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F] // G
            case 0x48, 0x68: return [0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11] // H
            case 0x49, 0x69: return [0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E] // I
            case 0x4A, 0x6A: return [0x07, 0x02, 0x02, 0x02, 0x02, 0x12, 0x0C] // J
            case 0x4B, 0x6B: return [0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11] // K
            case 0x4C, 0x6C: return [0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F] // L
            case 0x4D, 0x6D: return [0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11] // M
            case 0x4E, 0x6E: return [0x11, 0x19, 0x15, 0x13, 0x11, 0x11, 0x11] // N
            case 0x4F, 0x6F: return [0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E] // O
            case 0x50, 0x70: return [0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10] // P
            case 0x51, 0x71: return [0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D] // Q
            case 0x52, 0x72: return [0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11] // R
            case 0x53, 0x73: return [0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E] // S
            case 0x54, 0x74: return [0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04] // T
            case 0x55, 0x75: return [0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E] // U
            case 0x56, 0x76: return [0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04] // V
            case 0x57, 0x77: return [0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11] // W
            case 0x58, 0x78: return [0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11] // X
            case 0x59, 0x79: return [0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04] // Y
            case 0x5A, 0x7A: return [0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F] // Z
            default: return [0x0E, 0x11, 0x01, 0x06, 0x04, 0x00, 0x04] // ?
            }
        }
    }
}
