// MacPICTDecoder.swift
// ClassicMacFormats
//
// Pure-Swift, cross-platform (macOS / Linux / WASI) decoder for Classic Macintosh
// QuickDraw PICT v1 and PICT v2 / Extended v2 files (with optional 512-byte file header)
// and PICT resources (SimpleText, Scrapbook, resource forks).
//
// Authoritative specifications:
// - Inside Macintosh: Imaging with QuickDraw (Apple Computer, 1994):
//   - Appendix A "Picture Opcodes": Version 1 opcodes, Version 2 opcodes,
//     "The Picture Header", "Version 2 Picture Format", "Extended Version 2 Picture Format"
//   - Chapter 3 "QuickDraw Drawing": PackBits compression, QuickDraw patterns & shapes
//   - Chapter 4 "Color QuickDraw": PixMap (50-byte record), ColorTable / ColorSpec, RGBColor
// - Apple Technical Note QD 14 "QuickDraw's Internal Picture Definition" (512-byte PICT file header)
// - Inside Macintosh: QuickTime, Chapter 3 "Image Compression Manager"
//   (CompressedQuickTime 0x8200 / UncompressedQuickTime 0x8201 opcodes)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Decoded Classic Macintosh QuickDraw `PICT` image containing an RGBA8888 bitmap and
/// stream metadata.
///
/// Reference: *Inside Macintosh: Imaging with QuickDraw*, Appendix A ("Picture Opcodes").
public struct DecodedPICT: Sendable, Equatable {
    /// QuickDraw picture format version (`1` for 1-byte opcodes, `2` for 2-byte word-aligned opcodes).
    public let version: Int
    /// Whether an Extended Version 2 `HeaderOp` (`0x0C00` with version marker `0xFFFE`) was present.
    public let isExtendedV2: Bool
    /// Whether a 512-byte standalone PICT file header preceded the `Picture` record.
    public let hadFileHeader: Bool
    /// Decoded picture width in pixels: that of `picFrame`, or of the source rectangle of an Extended Version 2
    /// picture, which has more pixels than `picFrame` if the picture's resolution is above 72 dpi.
    public let width: Int
    /// Decoded picture height in pixels. See ``width``.
    public let height: Int
    /// Decoded straight-alpha RGBA8888 pixel buffer (`width * height * 4` bytes).
    public let rgba: [UInt8]
    /// The JPEG and PNG files of all `CompressedQuickTime` (`0x8200`) opcodes, in the order in which they are drawn.
    ///
    /// The decoder can't read them. ``rgba`` shows a crossed box in the place of each, unless the files were decoded
    /// elsewhere and passed to ``MacPICTDecoder/decode(_:hasFileHeader:embeddedImages:)``.
    public let embeddedImages: [Data]
    /// The JPEG or PNG file that is the whole picture: the only one in it, with nothing else drawn.
    public let embeddedImageData: Data?
    /// Format label for any `CompressedQuickTime` payload (`"JPEG"`, `"PNG"`, or `"QuickTime"`).
    public let embeddedImageFormat: String?
    /// MacRoman text strings drawn via QuickDraw text opcodes (`LongText`, `DHText`, `DVText`, `DHDVText`).
    public let extractedText: [String]
    /// Total number of QuickDraw picture opcodes executed before `OpEndPic` (`0x00FF`).
    public let opcodeCount: Int

    /// Creates a decoded QuickDraw PICT result.
    public init(
        version: Int,
        isExtendedV2: Bool,
        hadFileHeader: Bool,
        width: Int,
        height: Int,
        rgba: [UInt8],
        embeddedImages: [Data] = [],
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
        self.embeddedImages = embeddedImages
        self.embeddedImageData = embeddedImageData
        self.embeddedImageFormat = embeddedImageFormat
        self.extractedText = extractedText
        self.opcodeCount = opcodeCount
    }
}

/// The pixels of an image file, with 4 bytes (RGBA) for each.
public struct DecodedPICTImage: Sendable {
    let rgba: [UInt8]
    let width: Int
    let height: Int

    /// Returns `nil` if there are fewer bytes than the size needs.
    public init?(rgba: [UInt8], width: Int, height: Int) {
        guard width > 0, height > 0, width <= MacPICTDecoder.maxPixels / height, rgba.count >= width * height * 4 else {
            return nil
        }
        self.rgba = rgba
        self.width = width
        self.height = height
    }
}

/// Pure-Swift binary opcode interpreter and software rasterizer for Classic Macintosh
/// QuickDraw `PICT` v1 and v2 / Extended v2 pictures.
///
/// Picture stream layout (*Inside Macintosh: Imaging with QuickDraw*, Appendix A):
/// - Standalone PICT files begin with 512 application-specific header bytes (Technical Note QD 14);
///   `PICT` resources begin directly at the 10-byte `Picture` record:
///   - `+0..+1`: `picSize` (`UInt16`, legacy v1 size; ignored for v2 streams > 32 KB)
///   - `+2..+9`: `picFrame` QuickDraw `Rect` (`top`, `left`, `bottom`, `right` as big-endian `Int16`)
/// - Immediately following `picFrame`:
///   - **Version 1**: `0x11` (`VersionOp`) followed by `0x01` (1-byte opcodes, unaligned)
///   - **Version 2 / Extended v2**: `0x0011` (`VersionOp`) followed by `0x02FF` (2-byte opcodes,
///     always word-aligned relative to the start of the `Picture` record)
/// - Terminated by `OpEndPic` (`0xFF` in v1 / `0x00FF` in v2).
public enum MacPICTDecoder {
    /// Maximum width or height permitted (pixels) to protect against malformed picture headers.
    public static let maxDimension: Int = 4096
    /// Maximum total pixel count permitted (16 megapixels).
    public static let maxPixels: Int = 4096 * 4096
    /// Maximum rasterizer work per picture, counted in pixels written plus source pixels expanded.
    ///
    /// Two-byte opcodes such as `PaintSameRect` (`0x0039`) can each repaint the whole canvas, so an
    /// opcode count alone does not bound decoding time. The limit is 16 full repaints of the largest
    /// canvas this decoder accepts (`maxPixels`), which is more than 800 full repaints of a 640 x 480
    /// picture. Drawings and scans paint each pixel a handful of times. When the budget runs out,
    /// decoding stops and the picture drawn so far is returned.
    static let maxPixelWork: Int = 16 * maxPixels

    /// QuickDraw coordinate rectangle (`top`, `left`, `bottom`, `right` in big-endian `Int16` order).
    private struct QDRect {
        var top: Int
        var left: Int
        var bottom: Int
        var right: Int
        var width: Int { right - left }
        var height: Int { bottom - top }
    }

    /// 8-bit sRGB pixel color used by the internal software rasterizer.
    private struct RGB: Equatable {
        var r: UInt8
        var g: UInt8
        var b: UInt8
    }

    /// Probes whether `data` starts with a valid QuickDraw `PICT` resource header (at offset `0`)
    /// or a standalone PICT file header (512-byte prefix followed by `Picture` at offset `512`).
    public static func looksLikePICT(_ data: Data) -> Bool {
        pictureData(in: data) != nil
    }

    /// The bare `Picture` in `data`, without the 512-byte header that a picture file has in front of it
    /// (*Inside Macintosh: Imaging With QuickDraw*, ch. 7, "Picture files"), or `nil` if there is none.
    ///
    /// The clipboard (`'PICT'` scrap flavor) and `'PICT'` resources hold the bare `Picture`.
    public static func pictureData(in data: Data) -> Data? {
        if probeHeader(in: data, at: 0) != nil { return data }
        if data.count > 512 + 12, probeHeader(in: data, at: 512) != nil { return Data(data.dropFirst(512)) }
        return nil
    }

    /// Decodes a QuickDraw `PICT` v1 or v2 / Extended v2 resource or standalone file into an
    /// RGBA8888 bitmap.
    ///
    /// - Parameters:
    ///   - data: Raw `PICT` bytes (resource fork payload or standalone `.pict`/`.pct` file).
    ///   - hasFileHeader: Pass `true` to skip the 512-byte standalone file header, `false` for
    ///     raw `PICT` resources, or `nil` (default) to auto-detect offset `0` vs `512`.
    /// - Returns: A `DecodedPICT` bitmap and metadata, or `nil` if the header is invalid.
    public static func decode(_ data: Data, hasFileHeader: Bool? = nil) -> DecodedPICT? {
        decode(data, hasFileHeader: hasFileHeader, pixelWorkLimit: maxPixelWork)
    }

    /// Decodes a picture again and draws the image files in it, which the caller has decoded.
    ///
    /// - Parameter embeddedImages: One entry for each of ``DecodedPICT/embeddedImages``, `nil` for a file that
    ///   could not be decoded.
    public static func decode(_ data: Data, hasFileHeader: Bool? = nil, embeddedImages: [DecodedPICTImage?]) -> DecodedPICT? {
        decode(data, hasFileHeader: hasFileHeader, pixelWorkLimit: maxPixelWork, images: embeddedImages)
    }

    /// Decodes a picture with an explicit rasterizer work limit (see ``maxPixelWork``).
    ///
    /// - Parameter omitsQuickTimeNotice: Leaves out the text for Macs without QuickTime from the start.
    static func decode(
        _ data: Data, hasFileHeader: Bool? = nil, pixelWorkLimit: Int, images: [DecodedPICTImage?] = [],
        omitsQuickTimeNotice: Bool = false
    ) -> DecodedPICT? {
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

        var width = header.frame.width
        var height = header.frame.height
        guard width > 0, height > 0,
              width <= maxDimension, height <= maxDimension,
              width * height <= maxPixels else {
            return nil
        }

        // Initialize QuickDraw GrafPort state with white background and black foreground
        // (Inside Macintosh: Imaging with QuickDraw, Chapter 2 "Basic QuickDraw").
        var canvas = CanvasBuffer(
            width: width,
            height: height,
            originX: header.frame.left,
            originY: header.frame.top,
            workLimit: pixelWorkLimit
        )
        var reader = ByteReader(data: data, pictStart: pictStart, cursor: header.opcodesStart)
        let isV2 = header.version == 2

        var fgColor = RGB(r: 0, g: 0, b: 0)
        var bgColor = RGB(r: 255, g: 255, b: 255)
        var penPos = (x: header.frame.left, y: header.frame.top)
        var penSize = (w: 1, h: 1)
        var penPattern: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        var fillPattern: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        /// The one color of a pen, fill or background pattern that was given as a color (`PixPat` type 2).
        var penColor: RGB?
        var fillColor: RGB?
        var backgroundPatternColor: RGB?
        var lastRect = QDRect(top: 0, left: 0, bottom: 0, right: 0)
        var textPos = (x: header.frame.left, y: header.frame.top)
        var textSize = 12
        var isExtendedV2 = false
        /// Whether the picture's own pixels are too many for the canvas, so that only a part of it would be drawn.
        var isTooLargeToDraw = false
        var embeddedImages: [Data] = []
        /// Whether an image leaves a margin, or is cropped or clipped.
        var isImageOnlyPart = false
        /// Whether the text for Macs without QuickTime was drawn before the first image was found.
        var hasDrawnNotice = false
        var embeddedImageFormat: String?
        var extractedText: [String] = []
        var opcodeCount = 0
        /// Corner size of rounded rectangles (`OvSize`).
        var ovalSize = (w: 0, h: 0)
        /// Shapes that the "same" opcodes repeat (`SamePoly`, `SameRgn`).
        var lastPolygon: [(x: Int, y: Int)] = []
        var lastRegion: Region?

        /// The colours of one of the five verbs Frame, Paint, Erase, Invert and Fill, in opcode order.
        func paint(verb: UInt16) -> Paint {
            switch verb {
            case 2: .solid(backgroundPatternColor ?? bgColor)
            case 3: .invert
            case 4: .pattern(fillPattern, fg: fillColor ?? fgColor, bg: fillColor ?? bgColor)
            default: .pattern(penPattern, fg: penColor ?? fgColor, bg: penColor ?? bgColor)
            }
        }
        func draw(_ kind: QuickDrawShape.Kind, in rect: QDRect, verb: UInt16) {
            let shape = QuickDrawShape(kind, left: rect.left, top: rect.top, right: rect.right, bottom: rect.bottom)
            canvas.drawShape(shape, paint: paint(verb: verb), pen: verb == 0 ? penSize : nil)
        }
        func drawText(_ bytes: [UInt8]?) {
            guard let bytes, let text = MacRomanCodec.decode(bytes), !text.isEmpty else { return }
            extractedText.append(text)
            if isQuickTimeNotice(text) {
                if omitsQuickTimeNotice || !embeddedImages.isEmpty { return }
                hasDrawnNotice = true
            }
            canvas.drawText(text, x: textPos.x, baselineY: textPos.y, size: textSize, color: fgColor)
        }
        func drawPolygon(_ points: [(x: Int, y: Int)], verb: UInt16) {
            // Going through the points takes time also when none is on the canvas, and one byte draws them all again.
            guard canvas.charge(points.count) else { return }
            if verb != 0 {
                canvas.drawShape(QuickDrawShape(polygon: points), paint: paint(verb: verb), pen: nil)
            } else if points.count >= 2 {
                for (from, to) in zip(points, points.dropFirst()) {
                    canvas.drawLine(x0: from.x, y0: from.y, x1: to.x, y1: to.y, penW: penSize.w, penH: penSize.h, pattern: penPattern, fg: penColor ?? fgColor, bg: penColor ?? bgColor)
                }
            }
        }

        let maxOpcodes = 200_000
        opcodeLoop: while reader.remaining > 0 && opcodeCount < maxOpcodes && !canvas.isWorkBudgetExhausted {
            if isV2 {
                // Inside Macintosh: Imaging with QuickDraw, Appendix A: all Version 2 opcodes
                // must begin on an even byte offset relative to the start of the Picture record.
                reader.alignToWord()
                guard reader.remaining >= 2 else { break }
            }
            let opcode: UInt16 = isV2 ? reader.readUInt16() : UInt16(reader.readUInt8())
            opcodeCount += 1

            // OpEndPic (0xFF in v1, 0x00FF in v2): end of picture stream.
            if opcode == 0x00FF {
                break
            }

            switch opcode {
            case 0x0000: // NOP (Appendix A)
                break

            case 0x0001: // Clip: Region record (rgnSize: UInt16, rgnBBox: Rect, optional scan data)
                guard let rgnSize = reader.readUInt16Checked(), rgnSize >= 2 else { break }
                let end = min(data.count, reader.cursor + Int(rgnSize) - 2)
                if let region = Region(&reader, end: end, canvas: &canvas) { canvas.clip = region }
                reader.cursor = end

            case 0x0002: // BkPat (8-byte 8x8 1-bit background pattern)
                backgroundPatternColor = nil
                reader.skip(8)

            case 0x0003: // TxFont (2-byte font family ID)
                reader.skip(2)

            case 0x0004: // TxFace (1-byte QuickDraw Style bitmask)
                reader.skip(1)

            case 0x0005: // TxMode (2-byte text transfer mode)
                reader.skip(2)

            case 0x0006: // SpExtra (4-byte Fixed extra space width)
                reader.skip(4)

            case 0x0007: // PnSize (Point: v Int16, h Int16 — QuickDraw Point is vertical first)
                let v = max(1, Int(reader.readInt16()))
                let h = max(1, Int(reader.readInt16()))
                penSize = (w: h, h: v)

            case 0x0008: // PnMode (2-byte pen transfer mode)
                reader.skip(2)

            case 0x0009: // PnPat (8-byte 8x8 pen pattern)
                if let pat = reader.readBytes(8) {
                    penPattern = pat
                    penColor = nil
                }

            case 0x000A: // FillPat (8-byte 8x8 fill pattern)
                if let pat = reader.readBytes(8) {
                    fillPattern = pat
                    fillColor = nil
                }

            case 0x000B: // OvSize (Point: oval corner diameter v, h)
                let v = Int(reader.readInt16())
                let h = Int(reader.readInt16())
                ovalSize = (w: h, h: v)

            case 0x000C: // Origin (dh: Int16, dv: Int16 — shifts coordinate origin)
                let dh = Int(reader.readInt16())
                let dv = Int(reader.readInt16())
                canvas.originX = advance(canvas.originX, by: dh)
                canvas.originY = advance(canvas.originY, by: dv)

            case 0x000D: // TxSize (UInt16 font size in points)
                textSize = max(6, min(72, Int(reader.readUInt16())))

            case 0x000E: // FgColor (4-byte classic QuickDraw 8-color constant)
                fgColor = classicQDColor(reader.readUInt32())

            case 0x000F: // BkColor (4-byte classic QuickDraw 8-color constant)
                bgColor = classicQDColor(reader.readUInt32())

            case 0x0010: // TxRatio (numer Point + denom Point = 8 bytes)
                reader.skip(8)

            case 0x0011: // VersionOp (ignore duplicate inside stream; 2-byte version word 0x02FF in v2, 1 byte in v1)
                reader.skip(isV2 ? 2 : 1)

            case 0x0012, 0x0013, 0x0014: // BkPixPat, PnPixPat, FillPixPat (Color QuickDraw PixPat)
                guard let pattern = readPixPat(&reader) else { break }
                switch opcode {
                case 0x0012: backgroundPatternColor = pattern.color
                case 0x0013: (penPattern, penColor) = pattern
                default: (fillPattern, fillColor) = pattern
                }

            case 0x0015, 0x0016: // PnLocHFrac, ChExtra (2 bytes each)
                reader.skip(2)

            case 0x001A: // RGBFgCol (48-bit Color QuickDraw RGBColor: UInt16 r, g, b -> top 8 bits)
                let r = UInt8(reader.readUInt16() >> 8)
                let g = UInt8(reader.readUInt16() >> 8)
                let b = UInt8(reader.readUInt16() >> 8)
                fgColor = RGB(r: r, g: g, b: b)

            case 0x001B: // RGBBkCol (48-bit Color QuickDraw RGBColor)
                let r = UInt8(reader.readUInt16() >> 8)
                let g = UInt8(reader.readUInt16() >> 8)
                let b = UInt8(reader.readUInt16() >> 8)
                bgColor = RGB(r: r, g: g, b: b)

            case 0x001C, 0x001E: // HiliteMode, DefHilite (0 bytes)
                break

            case 0x001D, 0x001F: // HiliteColor, OpColor (6-byte RGBColor)
                reader.skip(6)

            case 0x0020: // Line (pnLoc Point + newPt Point; each Point is v then h)
                let y0 = Int(reader.readInt16())
                let x0 = Int(reader.readInt16())
                let y1 = Int(reader.readInt16())
                let x1 = Int(reader.readInt16())
                canvas.drawLine(x0: x0, y0: y0, x1: x1, y1: y1, penW: penSize.w, penH: penSize.h, pattern: penPattern, fg: penColor ?? fgColor, bg: penColor ?? bgColor)
                penPos = (x: x1, y: y1)

            case 0x0021: // LineFrom (newPt Point relative to current penPos)
                let y1 = Int(reader.readInt16())
                let x1 = Int(reader.readInt16())
                canvas.drawLine(x0: penPos.x, y0: penPos.y, x1: x1, y1: y1, penW: penSize.w, penH: penSize.h, pattern: penPattern, fg: penColor ?? fgColor, bg: penColor ?? bgColor)
                penPos = (x: x1, y: y1)

            case 0x0022: // ShortLine (pnLoc Point + signed 8-bit dh, dv)
                let y0 = Int(reader.readInt16())
                let x0 = Int(reader.readInt16())
                let dh = Int(Int8(bitPattern: reader.readUInt8()))
                let dv = Int(Int8(bitPattern: reader.readUInt8()))
                let x1 = x0 + dh
                let y1 = y0 + dv
                canvas.drawLine(x0: x0, y0: y0, x1: x1, y1: y1, penW: penSize.w, penH: penSize.h, pattern: penPattern, fg: penColor ?? fgColor, bg: penColor ?? bgColor)
                penPos = (x: x1, y: y1)

            case 0x0023: // ShortLineFrom (signed 8-bit dh, dv from current penPos)
                let dh = Int(Int8(bitPattern: reader.readUInt8()))
                let dv = Int(Int8(bitPattern: reader.readUInt8()))
                let x1 = advance(penPos.x, by: dh)
                let y1 = advance(penPos.y, by: dv)
                canvas.drawLine(x0: penPos.x, y0: penPos.y, x1: x1, y1: y1, penW: penSize.w, penH: penSize.h, pattern: penPattern, fg: penColor ?? fgColor, bg: penColor ?? bgColor)
                penPos = (x: x1, y: y1)

            case 0x0028: // LongText (txLoc Point + 1-byte count + MacRoman text bytes)
                let y = Int(reader.readInt16())
                let x = Int(reader.readInt16())
                let count = Int(reader.readUInt8())
                textPos = (x: x, y: y)
                drawText(reader.readBytes(count))

            case 0x0029: // DHText (unsigned 8-bit dh + 1-byte count + MacRoman text bytes)
                let dh = Int(reader.readUInt8())
                let count = Int(reader.readUInt8())
                textPos.x = advance(textPos.x, by: dh)
                drawText(reader.readBytes(count))

            case 0x002A: // DVText (unsigned 8-bit dv + 1-byte count + MacRoman text bytes)
                let dv = Int(reader.readUInt8())
                let count = Int(reader.readUInt8())
                textPos.y = advance(textPos.y, by: dv)
                drawText(reader.readBytes(count))

            case 0x002B: // DHDVText (unsigned 8-bit dh, dv + 1-byte count + MacRoman text bytes)
                let dh = Int(reader.readUInt8())
                let dv = Int(reader.readUInt8())
                let count = Int(reader.readUInt8())
                textPos.x = advance(textPos.x, by: dh)
                textPos.y = advance(textPos.y, by: dv)
                drawText(reader.readBytes(count))

            case 0x002C, 0x002D, 0x002E: // fontName (2+len), lineJustify (10), glyphState (2+len)
                if opcode == 0x002D {
                    reader.skip(10)
                } else if let len = reader.readUInt16Checked() {
                    reader.skip(Int(len))
                }

            case 0x0030: // FrameRect (8-byte Rect)
                if let r = reader.readRectChecked() {
                    lastRect = r
                    canvas.frameRect(r, penW: penSize.w, penH: penSize.h, pattern: penPattern, fg: penColor ?? fgColor, bg: penColor ?? bgColor)
                }
            case 0x0031: // PaintRect (8-byte Rect filled with PnPat)
                if let r = reader.readRectChecked() {
                    lastRect = r
                    canvas.fillRect(r, pattern: penPattern, fg: penColor ?? fgColor, bg: penColor ?? bgColor)
                }
            case 0x0032: // EraseRect (8-byte Rect filled with BkColor)
                if let r = reader.readRectChecked() {
                    lastRect = r
                    canvas.fillRectSolid(r, color: backgroundPatternColor ?? bgColor)
                }
            case 0x0033: // InvertRect (8-byte Rect bitwise RGB inversion)
                if let r = reader.readRectChecked() {
                    lastRect = r
                    canvas.invertRect(r)
                }
            case 0x0034: // FillRect (8-byte Rect filled with FillPat)
                if let r = reader.readRectChecked() {
                    lastRect = r
                    canvas.fillRect(r, pattern: fillPattern, fg: fillColor ?? fgColor, bg: fillColor ?? bgColor)
                }

            case 0x0038: // FrameSameRect (reuses lastRect)
                canvas.frameRect(lastRect, penW: penSize.w, penH: penSize.h, pattern: penPattern, fg: penColor ?? fgColor, bg: penColor ?? bgColor)
            case 0x0039: // PaintSameRect
                canvas.fillRect(lastRect, pattern: penPattern, fg: penColor ?? fgColor, bg: penColor ?? bgColor)
            case 0x003A: // EraseSameRect
                canvas.fillRectSolid(lastRect, color: backgroundPatternColor ?? bgColor)
            case 0x003B: // InvertSameRect
                canvas.invertRect(lastRect)
            case 0x003C: // FillSameRect
                canvas.fillRect(lastRect, pattern: fillPattern, fg: fillColor ?? fgColor, bg: fillColor ?? bgColor)

            case 0x0040...0x0044: // RRect (Frame/Paint/Erase/Invert/Fill rounded rectangle)
                if let r = reader.readRectChecked() {
                    lastRect = r
                    draw(.roundRect(ovalWidth: ovalSize.w, ovalHeight: ovalSize.h), in: r, verb: opcode - 0x0040)
                }
            case 0x0048...0x004C: // SameRRect
                draw(.roundRect(ovalWidth: ovalSize.w, ovalHeight: ovalSize.h), in: lastRect, verb: opcode - 0x0048)

            case 0x0050...0x0054: // Oval (Frame/Paint/Erase/Invert/Fill ellipse)
                if let r = reader.readRectChecked() {
                    lastRect = r
                    draw(.oval, in: r, verb: opcode - 0x0050)
                }
            case 0x0058...0x005C: // SameOval
                draw(.oval, in: lastRect, verb: opcode - 0x0058)

            case 0x0060...0x0064: // Arc (8-byte Rect + startAngle Int16 + arcAngle Int16)
                if let r = reader.readRectChecked() {
                    lastRect = r
                    let startAngle = Int(reader.readInt16())
                    let arcAngle = Int(reader.readInt16())
                    draw(.arc(startAngle: startAngle, arcAngle: arcAngle), in: r, verb: opcode - 0x0060)
                }
            case 0x0068...0x006C: // SameArc (startAngle + arcAngle)
                let startAngle = Int(reader.readInt16())
                let arcAngle = Int(reader.readInt16())
                draw(.arc(startAngle: startAngle, arcAngle: arcAngle), in: lastRect, verb: opcode - 0x0068)

            case 0x0070...0x0074: // Poly (polySize UInt16 + polyBBox Rect + N Points)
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
                        lastPolygon = pts
                        drawPolygon(pts, verb: opcode - 0x0070)
                    }
                    reader.cursor = min(data.count, startCur + bodyLen)
                }
            case 0x0078...0x007C: // SamePoly (0 bytes)
                drawPolygon(lastPolygon, verb: opcode - 0x0078)

            case 0x0080...0x0084: // Rgn (rgnSize UInt16 + body)
                if let rgnSize = reader.readUInt16Checked(), rgnSize >= 2 {
                    let end = min(data.count, reader.cursor + Int(rgnSize) - 2)
                    if let region = Region(&reader, end: end, canvas: &canvas) {
                        lastRegion = region
                        canvas.drawRegion(region, paint: paint(verb: opcode - 0x0080), pen: opcode == 0x0080 ? penSize : nil)
                    }
                    reader.cursor = end
                }
            case 0x0088...0x008C: // SameRgn (0 bytes)
                if let region = lastRegion {
                    canvas.drawRegion(region, paint: paint(verb: opcode - 0x0088), pen: opcode == 0x0088 ? penSize : nil)
                }

            case 0x0090, 0x0091: // BitsRect, BitsRgn (unpacked BitMap or indexed PixMap)
                decodeIndexedBits(
                    reader: &reader,
                    packed: false,
                    hasRegion: opcode == 0x0091,
                    fg: fgColor,
                    bg: bgColor,
                    canvas: &canvas
                )

            case 0x0098, 0x0099: // PackBitsRect, PackBitsRgn (PackBits BitMap or indexed PixMap)
                decodeIndexedBits(
                    reader: &reader,
                    packed: true,
                    hasRegion: opcode == 0x0099,
                    fg: fgColor,
                    bg: bgColor,
                    canvas: &canvas
                )

            case 0x009A, 0x009B: // DirectBitsRect, DirectBitsRgn (16-bit RGB555 or 32-bit ARGB PixMap)
                decodeDirectBits(
                    reader: &reader,
                    hasRegion: opcode == 0x009B,
                    fg: fgColor,
                    bg: bgColor,
                    canvas: &canvas
                )

            case 0x00A0: // ShortComment (2-byte kind)
                reader.skip(2)

            case 0x00A1: // LongComment (2-byte kind + 2-byte byteCount + payload)
                reader.skip(2)
                if let commentSize = reader.readUInt16Checked() {
                    reader.skip(Int(commentSize))
                }

            case 0x0C00: // HeaderOp (24-byte v2 / Extended v2 header block; Appendix A)
                if reader.remaining >= 24 {
                    // 0xFFFE (-2) marks Extended Version 2; 0xFFFF (-1) marks standard Version 2.
                    let headerVer = reader.readUInt16()
                    if headerVer == 0xFFFE {
                        isExtendedV2 = true
                        // reserved (2), horizontal and vertical resolution (Fixed, 4 each), source rectangle (8),
                        // reserved (4). The opcodes that follow use the coordinates of the source rectangle;
                        // `picFrame` only gives the size at 72 dpi.
                        reader.skip(10)
                        let source = reader.readRectChecked()
                        reader.skip(4)
                        if let source, opcodeCount == 1, source.width > 0, source.height > 0 {
                            if source.width <= maxDimension, source.height <= maxDimension,
                               source.width * source.height <= maxPixels {
                                width = source.width
                                height = source.height
                                canvas = CanvasBuffer(
                                    width: width, height: height, originX: source.left, originY: source.top,
                                    workLimit: pixelWorkLimit
                                )
                                penPos = (x: source.left, y: source.top)
                                textPos = (x: source.left, y: source.top)
                            } else {
                                isTooLargeToDraw = true
                            }
                        }
                    } else {
                        reader.skip(22)
                    }
                } else {
                    reader.skip(reader.remaining)
                }

            case 0x8200, 0x8201: // CompressedQuickTime / UncompressedQuickTime (4-byte size + payload)
                guard let payloadLen = reader.readUInt32Checked() else { break }
                let len = Int(min(payloadLen, UInt32(reader.remaining)))
                let start = reader.cursor
                if opcode == 0x8200, let sub = data.safeSubdata(offset: start, length: len) {
                    if let extracted = extractEmbeddedQuickTimeImage(from: sub) {
                        let placement = QuickTimePlacement(payload: sub, canvas: &canvas)
                        if !placement.isWholePicture(of: canvas) { isImageOnlyPart = true }
                        if embeddedImages.count < images.count {
                            drawQuickTimeImage(
                                images[embeddedImages.count], at: placement, fg: fgColor, bg: bgColor, canvas: &canvas
                            )
                        }
                        embeddedImages.append(extracted.data)
                        embeddedImageFormat = extracted.format
                    } else if embeddedImageFormat == nil {
                        embeddedImageFormat = "QuickTime"
                    }
                }
                reader.skip(len)

            default:
                // Skip unrecognized Version 2 opcodes using Appendix A length rules. When the operand
                // length is unknown (any unlisted v1 opcode, or a truncated v2 length field) the next
                // opcode cannot be located, so stop instead of executing operand bytes as opcodes.
                if !skipUnknownOpcode(opcode, isV2: isV2, reader: &reader) {
                    break opcodeLoop
                }
            }
        }

        var embeddedImageData: Data?
        if images.isEmpty, !embeddedImages.isEmpty {
            if !hasDrawnNotice, !isImageOnlyPart, embeddedImages.count == 1, canvas.rgba.allSatisfy({ $0 == 255 }) {
                embeddedImageData = embeddedImages[0]
            } else {
                // Go through it again, now without the notice, or with a box in the place of each image.
                return decode(
                    data, hasFileHeader: hasFileHeader, pixelWorkLimit: pixelWorkLimit,
                    images: hasDrawnNotice ? [] : embeddedImages.map { _ in nil }, omitsQuickTimeNotice: true
                )
            }
        }
        if isTooLargeToDraw, embeddedImageData == nil { return nil }
        return DecodedPICT(
            version: header.version,
            isExtendedV2: isExtendedV2,
            hadFileHeader: hadHeader,
            width: width,
            height: height,
            rgba: canvas.rgba,
            embeddedImages: embeddedImages,
            embeddedImageData: embeddedImageData,
            embeddedImageFormat: embeddedImageFormat,
            extractedText: extractedText,
            opcodeCount: opcodeCount
        )
    }

    // MARK: - Header Probing

    /// Parsed header metadata returned by `probeHeader(in:at:)`.
    private struct ProbedHeader {
        let version: Int
        let frame: QDRect
        let opcodesStart: Int
    }

    /// Validates a QuickDraw `Picture` header (`picSize` + `picFrame` + `VersionOp`) starting at
    /// byte offset `start` (`0` for resources, `512` for standalone PICT files).
    ///
    /// Reference: *Inside Macintosh: Imaging with QuickDraw*, Appendix A, "The Picture Header".
    private static func probeHeader(in data: Data, at start: Int) -> ProbedHeader? {
        guard start >= 0, start + 12 <= data.count else { return nil }
        // Bytes +0..+1: picSize (legacy v1 16-bit size); bytes +2..+9: picFrame Rect.
        let top = Int(Int16(bitPattern: data.readUInt16(at: start + 2)))
        let left = Int(Int16(bitPattern: data.readUInt16(at: start + 4)))
        let bottom = Int(Int16(bitPattern: data.readUInt16(at: start + 6)))
        let right = Int(Int16(bitPattern: data.readUInt16(at: start + 8)))
        let frame = QDRect(top: top, left: left, bottom: bottom, right: right)
        guard frame.width > 0, frame.height > 0,
              frame.width <= maxDimension, frame.height <= maxDimension else {
            return nil
        }

        // PICT Version 1 signature at +10: VersionOp (0x11) + Version (0x01).
        if data.byte(at: start + 10) == 0x11, data.byte(at: start + 11) == 0x01 {
            return ProbedHeader(version: 1, frame: frame, opcodesStart: start + 12)
        }
        // PICT Version 2 / Extended v2 signature at +10: VersionOp (0x0011) + Version (0x02FF).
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

    /// Decodes `BitsRect` (`0x0090`), `BitsRgn` (`0x0091`), `PackBitsRect` (`0x0098`), and
    /// `PackBitsRgn` (`0x0099`) opcodes into the RGBA canvas.
    ///
    /// Binary layout (*Inside Macintosh: Imaging with QuickDraw*, Appendix A & Chapter 4):
    /// - `rowBytes` (`UInt16`): **bit 15 (`0x8000`) distinguishes a Color QuickDraw `PixMap` (46 bytes
    ///   without `baseAddr` + `ColorTable`) from a classic 1-bit `BitMap` (`bounds` only, no CLUT)**.
    ///   Bits `0..13` (`rowBytes & 0x3FFF`) hold the scanline stride in bytes.
    /// - Followed by `srcRect` (8), `dstRect` (8), `mode` (`UInt16`), optional `maskRgn`, and scanlines.
    /// - Classic QuickDraw PackBits quirk: even for `PackBitsRect`/`PackBitsRgn`, scanlines with
    ///   `rowBytes < 8` are stored **unpacked** with no per-line byte count prefix; for `rowBytes >= 8`,
    ///   each scanline is preceded by a 1-byte length (if `rowBytes <= 250`) or 2-byte big-endian
    ///   length (if `rowBytes > 250`).
    private static func decodeIndexedBits(
        reader: inout ByteReader,
        packed: Bool,
        hasRegion: Bool,
        fg: RGB,
        bg: RGB,
        canvas: inout CanvasBuffer
    ) {
        guard let rawRowBytes = reader.readUInt16Checked() else { return }
        // Bit 15 indicates PixMap vs legacy 1-bit BitMap; lower 14 bits hold actual row stride.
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
            // Remaining 36 bytes of PixMap after rowBytes (2) and bounds (8);
            // baseAddr (4 bytes) is omitted in 0x0090/0x0091/0x0098/0x0099 streams.
            guard reader.remaining >= 36 else { return }
            _ = reader.readUInt16() // pmVersion
            _ = reader.readUInt16() // packType
            _ = reader.readUInt32() // packSize
            _ = reader.readUInt32() // hRes (Fixed)
            _ = reader.readUInt32() // vRes (Fixed)
            _ = reader.readUInt16() // pixelType
            pixelSize = max(1, Int(reader.readUInt16()))
            _ = reader.readUInt16() // cmpCount
            _ = reader.readUInt16() // cmpSize
            _ = reader.readUInt32() // planeBytes
            _ = reader.readUInt32() // pmTable
            _ = reader.readUInt32() // pmReserved

            // Indexed PixMaps embed their ColorTable immediately following the PixMap record.
            guard let parsedPalette = readColorTable(&reader) else { return }
            palette = parsedPalette
        }

        guard let srcRect = reader.readRectChecked(),
              let dstRect = reader.readRectChecked(),
              let mode = reader.readUInt16Checked() else {
            return
        }

        let mask = hasRegion ? readMask(&reader, canvas: &canvas) : nil

        // QuickDraw stores PackBits rows uncompressed whenever rowBytes < 8.
        let usePackBits = packed && rowBytes >= 8
        // Every stored row takes at least its length byte (packed) or `rowBytes` bytes (unpacked).
        // Check that before allocating, so a truncated opcode cannot demand a 64 MB row buffer.
        guard reader.remaining >= srcH * (usePackBits ? 1 : rowBytes),
              canvas.charge(srcH * rowBytes) else {
            return
        }
        var pixels = [UInt8](repeating: 0, count: srcH * rowBytes)

        for y in 0..<srcH {
            if usePackBits {
                // Per-scanline packed byte count is UInt16 when rowBytes > 250, else UInt8.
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

        // `rowBytes` and `bounds` are independent fields of the BitMap/PixMap record, so a malformed
        // picture can claim more pixels per row than its rows hold. Only pixels backed by row data
        // are drawn; the rest of the destination keeps its previous contents.
        let storedPixelsPerRow: Int
        switch pixelSize {
        case 1, 2, 4: storedPixelsPerRow = rowBytes * 8 / pixelSize
        default: storedPixelsPerRow = rowBytes
        }
        let readableW = min(srcW, storedPixelsPerRow)

        canvas.copyBits(
            bounds: bounds, readableWidth: readableW, from: srcRect, to: dstRect, mode: mode, mask: mask, fg: fg, bg: bg
        ) { sx, sy in
            let rowBase = sy * rowBytes
            func bits(_ size: Int) -> Int {
                // The leftmost pixel is in the highest bits.
                let perByte = 8 / size
                return Int(pixels[rowBase + sx / perByte]) >> ((perByte - 1 - sx % perByte) * size) & ((1 << size) - 1)
            }
            guard isPixMap else { return .bit(bits(1) == 1) }
            let index = switch pixelSize {
            case 1, 2, 4: bits(pixelSize)
            default: Int(pixels[rowBase + sx])
            }
            return .color(index < palette.count ? palette[index] : RGB(r: 0, g: 0, b: 0))
        }
    }

    /// Reads the region that limits `BitsRgn`, `PackBitsRgn` and `DirectBitsRgn`, in the coordinates of the destination.
    private static func readMask(_ reader: inout ByteReader, canvas: inout CanvasBuffer) -> Region? {
        guard let size = reader.readUInt16Checked(), size >= 2 else { return nil }
        let end = min(reader.data.count, reader.cursor + Int(size) - 2)
        defer { reader.cursor = end }
        return Region(&reader, end: end, canvas: &canvas)
    }

    /// Decodes `DirectBitsRect` (`0x009A`) and `DirectBitsRgn` (`0x009B`) direct-RGB opcodes.
    ///
    /// Binary layout (*Inside Macintosh: Imaging with QuickDraw*, Appendix A & Chapter 4):
    /// - Unlike `PackBitsRect`, direct-bits opcodes **include** the 4-byte `baseAddr` field
    ///   (hardcoded to `0x000000FF` as a legacy safety sentinel) for a full 50-byte `PixMap`,
    ///   and **omit** the `ColorTable`.
    /// - Supported `packType` modes (*Inside Macintosh: Imaging with QuickDraw*, Ch. 4 p. 4-53 & App. A p. A-19):
    ///   - `0`: default packing — when `rowBytes >= 8`, QuickDraw selects `packType 3` for 16-bit pixels
    ///     and `packType 4` for 32-bit pixels (or uncompressed when `rowBytes < 8`)
    ///   - `1` (or `rowBytes < 8`): uncompressed 16-bit RGB555, 24-bit RGB, or 32-bit xRGB
    ///   - `2`: uncompressed 24-bit RGB (3 bytes/pixel, pad byte stripped)
    ///   - `3`: 16-bit word-based PackBits (RGB555)
    ///   - `4`: 32-bit component-planar byte PackBits (`[R...][G...][B...]` or `[A...][R...][G...][B...]`)
    private static func decodeDirectBits(
        reader: inout ByteReader,
        hasRegion: Bool,
        fg: RGB,
        bg: RGB,
        canvas: inout CanvasBuffer
    ) {
        // Full 50-byte PixMap starts with 4-byte baseAddr sentinel (0x000000FF).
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
        _ = reader.readUInt16() // pixelType (16 = RGBDirect)
        let pixelSize = Int(reader.readUInt16())
        let cmpCount = max(1, Int(reader.readUInt16()))
        _ = reader.readUInt16() // cmpSize
        _ = reader.readUInt32() // planeBytes
        _ = reader.readUInt32() // pmTable
        _ = reader.readUInt32() // pmReserved

        guard let srcRect = reader.readRectChecked(),
              let dstRect = reader.readRectChecked(),
              let mode = reader.readUInt16Checked() else {
            return
        }

        let mask = hasRegion ? readMask(&reader, canvas: &canvas) : nil

        // Inside Macintosh: Imaging with QuickDraw, Ch. 4 (p. 4-53) & Appendix A (p. A-19):
        // packType == 0 selects default packing whenever rowBytes >= 8 (packType 3 for 16-bit,
        // packType 4 for 32-bit). Only packType == 1 or rowBytes < 8 is uncompressed raw pixels.
        let effectivePackType: Int
        if rowBytes < 8 {
            effectivePackType = 1
        } else if packType == 0 {
            if pixelSize == 16 {
                effectivePackType = 3
            } else if pixelSize == 32 {
                effectivePackType = 4
            } else {
                effectivePackType = 1
            }
        } else {
            effectivePackType = packType
        }

        // Every stored row takes at least one byte; check before allocating the expanded image.
        guard reader.remaining >= srcH, canvas.charge(srcW.saturatingMultiply(srcH)) else { return }
        var rowRGBA = [UInt8](repeating: 255, count: srcW * srcH * 4)

        for y in 0..<srcH {
            let outRowBase = y * srcW * 4
            if effectivePackType == 1 {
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
                    // QuickDraw 32-bit direct pixels are big-endian [pad/A, R, G, B].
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
            } else if effectivePackType == 2 {
                // packType 2: pad byte stripped, 24-bit packed RGB (3 bytes per pixel).
                guard let raw = reader.readBytes(srcW * 3) else { return }
                for x in 0..<srcW {
                    rowRGBA[outRowBase + x * 4] = raw[x * 3]
                    rowRGBA[outRowBase + x * 4 + 1] = raw[x * 3 + 1]
                    rowRGBA[outRowBase + x * 4 + 2] = raw[x * 3 + 2]
                    rowRGBA[outRowBase + x * 4 + 3] = 255
                }
            } else if effectivePackType == 3 {
                // packType 3: 16-bit word-granularity PackBits for RGB555 direct pixels.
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
            } else if effectivePackType == 4 {
                // packType 4: byte-granularity PackBits over component-separated planar strips
                // ([R_0..R_{w-1}, G_0..G_{w-1}, B_0..B_{w-1}] for cmpCount == 3, or A+R+G+B for 4).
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

        canvas.copyBits(
            bounds: bounds, readableWidth: srcW, from: srcRect, to: dstRect, mode: mode, mask: mask, fg: fg, bg: bg
        ) { sx, sy in
            let index = (sy * srcW + sx) * 4
            return .color(RGB(r: rowRGBA[index], g: rowRGBA[index + 1], b: rowRGBA[index + 2]))
        }
    }

    /// Parses a Color QuickDraw `ColorTable` (`ctSeed`, `ctFlags`, `ctSize`, and `ctSize + 1`
    /// 8-byte `ColorSpec` records).
    ///
    /// Reference: *Inside Macintosh: Imaging with QuickDraw*, Chapter 4 ("Color QuickDraw"),
    /// "Color Tables": when bit 15 of `ctFlags` (`0x8000`) is set, entries are indexed
    /// sequentially (device CLUT); otherwise each `ColorSpec.value` specifies its explicit index.
    private static func readColorTable(_ reader: inout ByteReader) -> [RGB]? {
        guard reader.remaining >= 8 else { return nil }
        _ = reader.readUInt32() // ctSeed
        let ctFlags = reader.readUInt16()
        // ctSize stores (entryCount - 1).
        let ctSize = Int(reader.readUInt16()) + 1
        guard ctSize > 0, ctSize <= 256, reader.remaining >= ctSize * 8 else { return nil }

        let isDeviceTable = (ctFlags & 0x8000) != 0
        var palette = [RGB](repeating: RGB(r: 0, g: 0, b: 0), count: max(256, ctSize))
        for i in 0..<ctSize {
            let val = Int(reader.readUInt16())
            // Convert 16-bit RGBColor channels (0...65535) to 8-bit sRGB via top byte (>> 8).
            let r = UInt8(reader.readUInt16() >> 8)
            let g = UInt8(reader.readUInt16() >> 8)
            let b = UInt8(reader.readUInt16() >> 8)
            let slot = isDeviceTable ? i : (val < palette.count ? val : i)
            palette[slot] = RGB(r: r, g: g, b: b)
        }
        return palette
    }

    // MARK: - PackBits Unpackers

    /// Decompresses Apple byte-oriented `PackBits` data (*Inside Macintosh: Imaging with QuickDraw*,
    /// Chapter 3, "UnpackBits"):
    /// - Control byte `n` (`Int8`):
    ///   - `0...127`: copy `n + 1` literal bytes
    ///   - `-127...-1`: repeat the next single byte `1 - n` times
    ///   - `-128` (`0x80`): no-op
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

    /// Decompresses 16-bit word-oriented `PackBits` used by `DirectBitsRect` `packType == 3`
    /// (same signed control-byte rules as `UnpackBits`, operating on 2-byte big-endian pixel words).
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

    /// Expands a big-endian 16-bit QuickDraw RGB555 pixel (`0RRRRRGGGGGBBBBB`) into 8-bit RGB
    /// by replicating the top 3 bits of each 5-bit channel into the low 3 bits (`(c << 3) | (c >> 2)`).
    private static func rgb555To888(_ word: UInt16) -> (UInt8, UInt8, UInt8) {
        let r5 = UInt8((word >> 10) & 0x1F)
        let g5 = UInt8((word >> 5) & 0x1F)
        let b5 = UInt8(word & 0x1F)
        return ((r5 << 3) | (r5 >> 2), (g5 << 3) | (g5 >> 2), (b5 << 3) | (b5 >> 2))
    }

    // MARK: - Embedded QuickTime Payload Scanner (0x8200)

    /// Scans a `CompressedQuickTime` (`0x8200`) payload for an embedded JPEG (`FF D8 FF`) or
    /// PNG (`89 50 4E 47 0D 0A 1A 0A`) image stream following the QuickTime `ImageDescription`.
    private static func extractEmbeddedQuickTimeImage(from payload: Data) -> (data: Data, format: String)? {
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

    /// Whether `text` is a line of the notice that QuickTime puts into a picture for Macs without QuickTime:
    /// "QuickTime™ and a Photo - JPEG decompressor are needed to see this picture."
    private static func isQuickTimeNotice(_ text: String) -> Bool {
        text.hasPrefix("QuickTime\u{2122} and a") || text.hasSuffix(" decompressor") || text.hasPrefix("are needed to see this picture")
    }

    /// Where and how a compressed image is drawn.
    ///
    /// Layout of `CompressedQuickTime` (*Inside Macintosh: QuickTime*, ch. 3, "Compressed Picture Opcodes"): version (2),
    /// matrix (36), matte size (4), matte rectangle (8), transfer mode (2), source rectangle (8), accuracy (4),
    /// mask region size (4), matte, mask region, image description, image.
    private struct QuickTimePlacement {
        /// The part of the image that is drawn.
        let source: QDRect
        /// Its place in the picture, `nil` if the payload gives none.
        let target: QDRect?
        let mode: UInt16
        let mask: Region?
        /// The size of the whole image (`ImageDescription`, bytes 32 to 35), 0 if it is missing.
        let imageSize: (width: Int, height: Int)

        /// Rotated images are drawn upright.
        init(payload: Data, canvas: inout CanvasBuffer) {
            var reader = ByteReader(data: Data(payload), pictStart: 0, cursor: 2)
            // The matrix has 16.16 numbers, except for its third column.
            let matrix = (0..<9).map { _ in Double(Int32(bitPattern: reader.readUInt32())) / 65536 }
            let matteSize = reader.readUInt32()
            reader.skip(8)
            mode = reader.readUInt16()
            source = reader.readRectChecked() ?? QDRect(top: 0, left: 0, bottom: 0, right: 0)
            reader.skip(4)
            let maskSize = Int(min(reader.readUInt32(), 0xFFFF))
            reader.skip(Int(min(matteSize, UInt32(reader.remaining))))
            let maskEnd = min(payload.count, reader.cursor + maskSize)
            if maskSize >= 10 {
                _ = reader.readUInt16()
                mask = Region(&reader, end: maskEnd, canvas: &canvas)
            } else {
                mask = nil
            }
            reader.cursor = maskEnd
            reader.skip(32)
            let width = Int(reader.readUInt16())
            imageSize = (width, Int(reader.readUInt16()))

            func place(_ value: Int, scale: Double, offset: Double) -> Int {
                Int(min(max((Double(value) * scale + offset).rounded(), -32768), 32767))
            }
            let target = QDRect(
                top: place(source.top, scale: matrix[4], offset: matrix[7]),
                left: place(source.left, scale: matrix[0], offset: matrix[6]),
                bottom: place(source.bottom, scale: matrix[4], offset: matrix[7]),
                right: place(source.right, scale: matrix[0], offset: matrix[6])
            )
            self.target = target.width > 0 && target.height > 0 ? target : nil
        }

        /// Whether the image file by itself looks like the picture: all of it is drawn, over the whole canvas.
        func isWholePicture(of canvas: CanvasBuffer) -> Bool {
            guard let target else { return true }
            func covers(_ rect: QDRect) -> Bool {
                rect.top <= canvas.bounds.top && rect.left <= canvas.bounds.left
                    && rect.bottom >= canvas.bounds.bottom && rect.right >= canvas.bounds.right
            }
            let isCropped = imageSize.width > 0 && imageSize.height > 0
                && (source.width < imageSize.width || source.height < imageSize.height)
            let isClipped = canvas.clip.map { !$0.bands.isEmpty || !covers($0.bounds) } ?? false
            return covers(target) && target.width == canvas.width && target.height == canvas.height
                && mask == nil && !isCropped && !isClipped
        }
    }

    /// Draws a decoded image in its place, or a crossed box if it is `nil`.
    private static func drawQuickTimeImage(
        _ image: DecodedPICTImage?, at placement: QuickTimePlacement, fg: RGB, bg: RGB, canvas: inout CanvasBuffer
    ) {
        guard let image else {
            guard let target = placement.target else { return }
            let gray = RGB(r: 0xDD, g: 0xDD, b: 0xDD), black = RGB(r: 0, g: 0, b: 0)
            let solid = [UInt8](repeating: 0xFF, count: 8)
            canvas.fillRectSolid(target, color: gray)
            canvas.frameRect(target, penW: 1, penH: 1, pattern: solid, fg: black, bg: black)
            for (from, to) in [(target.left, target.right - 1), (target.right - 1, target.left)] {
                canvas.drawLine(
                    x0: from, y0: target.top, x1: to, y1: target.bottom - 1, penW: 1, penH: 1, pattern: solid, fg: black, bg: black
                )
            }
            return
        }
        let whole = QDRect(top: 0, left: 0, bottom: image.height, right: image.width)
        let source = placement.source
        canvas.copyBits(
            bounds: whole, readableWidth: image.width, from: source.width > 0 && source.height > 0 ? source : whole,
            to: placement.target ?? canvas.bounds, mode: placement.mode, mask: placement.mask, fg: fg, bg: bg
        ) { x, y in
            let index = (y * image.width + x) * 4
            return .color(RGB(r: image.rgba[index], g: image.rgba[index + 1], b: image.rgba[index + 2]))
        }
    }

    // MARK: - Helpers & Opcode Skipper

    /// Maps Classic Basic QuickDraw 8-color constants (`FgColor` `0x000E` / `BkColor` `0x000F`)
    /// to sRGB (*Inside Macintosh: Imaging with QuickDraw*, Chapter 2, "Basic QuickDraw Colors").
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

    /// Reads a Color QuickDraw `PixPat` payload (`BkPixPat` `0x0012`, `PnPixPat` `0x0013`,
    /// `FillPixPat` `0x0014`) per *Inside Macintosh: Imaging with QuickDraw*, Appendix A.
    ///
    /// - Returns: The color of a pattern that is one color (type 2). A pattern with its own pixels (type 1) is
    ///   drawn with `pat1Data`, the black and white pattern that it holds for old Macs. `nil` at the end of the data.
    private static func readPixPat(_ reader: inout ByteReader) -> (bits: [UInt8], color: RGB?)? {
        guard let patType = reader.readUInt16Checked(), let bits = reader.readBytes(8) else { return nil }
        if patType == 1 {
            // Type 1 (full color PixPat): PixMap (without baseAddr) + ColorTable + pixel rows.
            guard let rawRowBytes = reader.readUInt16Checked() else { return nil }
            let rowBytes = Int(rawRowBytes & 0x3FFF)
            guard let bounds = reader.readRectChecked() else { return nil }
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
            // Type 2 (RGB dither pattern): 6-byte RGBColor. `pat1Data` is only a gray of the same brightness.
            guard let rgb = reader.readBytes(6) else { return nil }
            return ([UInt8](repeating: 0xFF, count: 8), RGB(r: rgb[0], g: rgb[2], b: rgb[4]))
        }
        return (bits, nil)
    }

    /// A pixel of a bitmap that is copied into the picture.
    private enum SourcePixel {
        /// A pixel of a `BitMap`: black, which takes the foreground color, or white, which takes the background color.
        case bit(Bool)
        case color(RGB)
    }

    /// How a shape changes the pixels it covers.
    private enum Paint {
        case solid(RGB)
        /// 8x8 1-bit pattern (`PnPat` / `FillPat`).
        case pattern([UInt8], fg: RGB, bg: RGB)
        case invert
    }

    /// A region that has been read from the picture (*Inside Macintosh: Imaging with QuickDraw*, Ch. 2, "Regions").
    private struct Region {
        var bounds: QDRect
        /// The runs of all rows from `top` to the `top` of the next band. Empty for a rectangle.
        var bands: [(top: Int, spans: [Range<Int>])] = []

        /// Reads the bounds and the inversion points: for each row where the shape changes, the row, the
        /// x coordinates where the inside starts or stops being inside, and 0x7FFF.
        ///
        /// Keeping every band takes as much memory as the bands have runs, so `canvas` is charged for it.
        init?(_ reader: inout ByteReader, end: Int, canvas: inout CanvasBuffer) {
            guard let bounds = reader.readRectChecked() else { return nil }
            self.bounds = bounds
            var active: Set<Int> = []
            while reader.cursor + 2 <= end {
                let top = Int(reader.readInt16())
                if top == 0x7FFF { break }
                while reader.cursor + 2 <= end {
                    let x = Int(reader.readInt16())
                    if x == 0x7FFF { break }
                    if active.remove(x) == nil { active.insert(x) }
                }
                guard canvas.charge(16 * (active.count + 1)) else { return nil }
                let edges = active.sorted()
                bands.append((top, stride(from: 0, to: edges.count - 1, by: 2).map { edges[$0]..<edges[$0 + 1] }))
            }
        }

        /// The runs on row `y`.
        func spans(onRow y: Int) -> [Range<Int>] {
            guard y >= bounds.top, y < bounds.bottom, bounds.left < bounds.right else { return [] }
            guard !bands.isEmpty else { return [bounds.left..<bounds.right] }
            // The last band that starts at or above the row
            var low = 0, high = bands.count
            while low < high {
                let middle = (low + high) / 2
                if bands[middle].top <= y { low = middle + 1 } else { high = middle }
            }
            return low == 0 ? [] : bands[low - 1].spans
        }
    }

    /// Skips unrecognized PICT Version 2 opcodes using the exact reserved length table defined in
    /// *Inside Macintosh: Imaging with QuickDraw*, Appendix A, Table A-2 ("Version 2 Picture Opcodes"):
    /// - `0x0017...0x0019`, `0x003D...0x003F`, `0x004D...0x004F`, `0x005D...0x005F`,
    ///   `0x007D...0x007F`, `0x008D...0x008F`, `0x00B0...0x00CF`, `0x8000...0x80FF`: 0 bytes
    /// - `0x006D...0x006F` (`SameArc` reserved): 4 bytes (`startAngle`, `arcAngle`)
    /// - `0x0035...0x0037`, `0x0045...0x0047`, `0x0055...0x0057` (`Rect`/`RRect`/`Oval` reserved): 8 bytes (`Rect`)
    /// - `0x0065...0x0067` (`Arc` reserved): 12 bytes (`Rect` + `startAngle` + `arcAngle`)
    /// - `0x0075...0x0077` (`Poly` reserved), `0x0085...0x0087` (`Rgn` reserved): 2-byte **self-inclusive** length (`len - 2`)
    /// - `0x0024...0x0027`, `0x002F`, `0x0092...0x0097`, `0x009C...0x009F`, `0x00A2...0x00AF`: 2-byte exclusive length prefix
    /// - `0x00D0...0x00FE`, `0x8100...0xFFFF`: 4-byte `UInt32` payload size prefix
    /// - `0x0100...0x7FFF`: fixed `(opcode >> 8) * 2` bytes
    private static func skipUnknownOpcode(_ opcode: UInt16, isV2: Bool, reader: inout ByteReader) -> Bool {
        if !isV2 {
            // Version 1 opcodes have no uniform self-describing length rule.
            return false
        }
        switch opcode {
        case 0x0017...0x0019, 0x003D...0x003F, 0x004D...0x004F, 0x005D...0x005F,
             0x007D...0x007F, 0x008D...0x008F, 0x00B0...0x00CF, 0x8000...0x80FF:
            // Appendix A Table A-2: 0-byte reserved opcodes.
            return true
        case 0x006D...0x006F:
            // Appendix A Table A-2: reserved SameArc opcodes (4 bytes).
            reader.skip(4)
            return true
        case 0x0035...0x0037, 0x0045...0x0047, 0x0055...0x0057:
            // Appendix A Table A-2: reserved Rect/RRect/Oval opcodes (8-byte Rect).
            reader.skip(8)
            return true
        case 0x0065...0x0067:
            // Appendix A Table A-2: reserved Arc opcodes (12 bytes: Rect + 2 Int16 angles).
            reader.skip(12)
            return true
        case 0x0075...0x0077, 0x0085...0x0087:
            // Appendix A Table A-2: reserved Poly/Rgn opcodes carry a 2-byte size INCLUSIVE of the size word.
            guard let len = reader.readUInt16Checked(), len >= 2 else { return false }
            reader.skip(Int(len) - 2)
            return true
        case 0x0024...0x0027, 0x002F, 0x0092...0x0097, 0x009C...0x009F, 0x00A2...0x00AF:
            // Appendix A Table A-2: reserved opcodes preceded by a 2-byte exclusive data length.
            guard let len = reader.readUInt16Checked() else { return false }
            reader.skip(Int(len))
            return true
        case 0x00D0...0x00FE, 0x8100...0xFFFF:
            guard let len = reader.readUInt32Checked() else { return false }
            reader.skip(Int(min(len, UInt32(reader.remaining))))
            return true
        case 0x0100...0x7FFF:
            let byteCount = Int(opcode >> 8) * 2
            reader.skip(byteCount)
            return true
        default:
            return false
        }
    }

    // MARK: - Coordinate Arithmetic

    /// Returns `value * numerator / denominator`.
    ///
    /// Each factor is a difference of two `Int16` coordinates, up to 65,535. Their product does not fit
    /// in the 32-bit `Int` of the browser build, so it is computed with 64 bits.
    private static func scale(_ value: Int, by numerator: Int, over denominator: Int) -> Int {
        Int(clamping: Int64(value) * Int64(numerator) / Int64(denominator))
    }

    /// Moves a pen, text, or origin coordinate by a relative opcode's `delta`.
    ///
    /// QuickDraw coordinates are `Int16`, but nothing stops a crafted picture from repeating relative
    /// moves. The limit is far outside every canvas and keeps later sums and differences within a
    /// 32-bit `Int`.
    private static func advance(_ coordinate: Int, by delta: Int) -> Int {
        min(max(coordinate + delta, -(1 << 29)), 1 << 29)
    }

    // MARK: - ByteReader

    /// Bounds-checked big-endian sequential cursor for QuickDraw `PICT` binary streams.
    private struct ByteReader {
        let data: Data
        /// Offset of the `Picture` record (`0` or `512`), used as the reference for v2 word alignment.
        let pictStart: Int
        var cursor: Int

        var remaining: Int { max(0, data.count - cursor) }

        /// Advances by 1 padding byte if `(cursor - pictStart)` is odd (PICT v2 word alignment).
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

        /// Reads an 8-byte QuickDraw `Rect` (`top`, `left`, `bottom`, `right` as big-endian `Int16`).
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

    /// Clipped RGBA8888 software framebuffer for rasterizing QuickDraw bitmaps, shapes, and text.
    private struct CanvasBuffer {
        let width: Int
        let height: Int
        var originX: Int
        var originY: Int
        var clip: Region? { didSet { clipRun = nil } }
        /// The last run of pixels looked up in `clip`: all of them are visible, or none.
        private var clipRun: (y: Int, columns: Range<Int>, isVisible: Bool)?
        var rgba: [UInt8]
        /// Rasterizer work left for this picture (see `MacPICTDecoder.maxPixelWork`).
        private var remainingWork: Int
        /// Set once an operation did not fit in the remaining budget; the opcode loop then stops.
        private(set) var isWorkBudgetExhausted = false

        init(width: Int, height: Int, originX: Int, originY: Int, workLimit: Int) {
            self.remainingWork = workLimit
            self.width = width
            self.height = height
            self.originX = originX
            self.originY = originY
            // QuickDraw GrafPorts default to an opaque white canvas.
            self.rgba = [UInt8](repeating: 255, count: width * height * 4)
        }

        var bounds: QDRect { QDRect(top: originY, left: originX, bottom: originY + height, right: originX + width) }

        /// Whether the clipping region leaves the pixel visible. Most calls ask about the pixel next to the last one.
        private mutating func isInsideClip(_ x: Int, _ y: Int) -> Bool {
            guard let clip else { return true }
            if let clipRun, clipRun.y == y, clipRun.columns.contains(x) { return clipRun.isVisible }
            let spans = clip.spans(onRow: y)
            // The number of runs that start at or left of the pixel
            var low = 0, high = spans.count
            while low < high {
                let middle = (low + high) / 2
                if spans[middle].lowerBound <= x { low = middle + 1 } else { high = middle }
            }
            let isVisible = low > 0 && x < spans[low - 1].upperBound
            let start = low == 0 ? Int.min : isVisible ? spans[low - 1].lowerBound : spans[low - 1].upperBound
            let end = isVisible ? spans[low - 1].upperBound : low < spans.count ? spans[low].lowerBound : Int.max
            clipRun = (y, start..<end, isVisible)
            return isVisible
        }

        /// Copies a part of a bitmap into a rectangle of the picture, like `CopyBits`.
        ///
        /// - Parameters:
        ///   - bounds: The coordinates of the bitmap.
        ///   - readableWidth: How many pixels of each row there are.
        ///   - pixel: Returns the pixel in a column and row of the bitmap, both from 0.
        mutating func copyBits(
            bounds: QDRect, readableWidth: Int, from source: QDRect, to target: QDRect, mode: UInt16, mask: Region?,
            fg: RGB, bg: RGB, pixel: (Int, Int) -> SourcePixel
        ) {
            // `target` is any Int16 Rect (up to 65535 x 65535); walk only its visible part.
            guard target.width > 0, target.height > 0, let visible = visiblePart(of: target),
                  charge(visible.width * visible.height) else { return }
            let sourceWidth = max(1, source.width), sourceHeight = max(1, source.height)
            for y in visible.top..<visible.bottom {
                let sy = source.top - bounds.top + scale(y - target.top, by: sourceHeight, over: target.height)
                guard sy >= 0, sy < bounds.height else { continue }
                let columns = visible.left..<visible.right
                let spans = mask?.spans(onRow: y) ?? [columns]
                guard mask == nil || charge(spans.count) else { return }
                for span in spans {
                    for x in span.clamped(to: columns) {
                        let sx = source.left - bounds.left + scale(x - target.left, by: sourceWidth, over: target.width)
                        guard sx >= 0, sx < readableWidth else { continue }
                        combine(pixel(sx, sy), qdX: x, qdY: y, mode: mode, fg: fg, bg: bg)
                    }
                }
            }
        }

        /// Draws one pixel of a bitmap in a source transfer mode (*Inside Macintosh: Imaging with QuickDraw*, ch. 3,
        /// "Boolean Transfer Modes With 1-Bit Pixels", and ch. 4, "Boolean Transfer Modes With Color Pixels").
        ///
        /// Modes 0 to 7 are copy, or, xor and bic (clear), then the same with the source inverted. Black pixels act and
        /// white ones leave the picture alone. For colors QuickDraw combines the bits, where black is 0 in each channel.
        private mutating func combine(_ source: SourcePixel, qdX: Int, qdY: Int, mode: UInt16, fg: RGB, bg: RGB) {
            // `ditherCopy` (64) is added to another mode.
            let mode = mode & 0x3F
            let isInverted = mode < 8 && mode & 4 != 0
            let operation = mode < 8 ? mode & 3 : 0
            switch source {
            case .bit(let bit):
                let isBlack = bit != isInverted
                switch operation {
                case 0:
                    // 36 is `transparent`: the background color is not drawn.
                    if isBlack || mode != 36 { setPixel(qdX: qdX, qdY: qdY, color: isBlack ? fg : bg) }
                case 1: if isBlack { setPixel(qdX: qdX, qdY: qdY, color: fg) }
                case 2: if isBlack { changePixel(qdX: qdX, qdY: qdY) { old, _ in ~old } }
                default: if isBlack { setPixel(qdX: qdX, qdY: qdY, color: bg) }
                }
            case .color(var color):
                if mode == 36, color == bg { return }
                if isInverted { color = RGB(r: ~color.r, g: ~color.g, b: ~color.b) }
                let (r, g, b) = (color.r, color.g, color.b)
                switch operation {
                case 0: setPixel(qdX: qdX, qdY: qdY, color: color)
                case 1: changePixel(qdX: qdX, qdY: qdY, r: r, g: g, b: b) { $0 & $1 }
                case 2: changePixel(qdX: qdX, qdY: qdY, r: r, g: g, b: b) { $0 ^ ~$1 }
                default: changePixel(qdX: qdX, qdY: qdY, r: r, g: g, b: b) { $0 | ~$1 }
                }
            }
        }

        private mutating func changePixel(
            qdX: Int, qdY: Int, r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0, _ change: (UInt8, UInt8) -> UInt8
        ) {
            guard let index = visibleIndex(qdX: qdX, qdY: qdY) else { return }
            rgba[index] = change(rgba[index], r)
            rgba[index + 1] = change(rgba[index + 1], g)
            rgba[index + 2] = change(rgba[index + 2], b)
        }

        /// Where the pixel is in `rgba`, or `nil` if it is outside of the picture or the clipping region.
        private mutating func visibleIndex(qdX: Int, qdY: Int) -> Int? {
            let x = qdX - originX
            let y = qdY - originY
            guard x >= 0, x < width, y >= 0, y < height, isInsideClip(qdX, qdY) else { return nil }
            return (y * width + x) * 4
        }

        /// Reserves `pixels` units of rasterizer work before an operation starts.
        ///
        /// - Returns: `false` when the budget does not cover the operation, which must then draw nothing.
        mutating func charge(_ pixels: Int) -> Bool {
            guard !isWorkBudgetExhausted, pixels <= remainingWork else {
                isWorkBudgetExhausted = true
                return false
            }
            remainingWork -= pixels
            return true
        }

        /// Returns the part of `rect` inside both the canvas and the clip rectangle, in QuickDraw
        /// coordinates, or `nil` when nothing of it is visible. An `Origin` opcode or a cropped
        /// `picFrame` routinely leaves shapes entirely outside the canvas.
        func visiblePart(of rect: QDRect) -> QDRect? {
            var part = QDRect(
                top: max(originY, rect.top),
                left: max(originX, rect.left),
                bottom: min(originY + height, rect.bottom),
                right: min(originX + width, rect.right)
            )
            if let clip = clip?.bounds {
                part.top = max(part.top, clip.top)
                part.left = max(part.left, clip.left)
                part.bottom = min(part.bottom, clip.bottom)
                part.right = min(part.right, clip.right)
            }
            return part.width > 0 && part.height > 0 ? part : nil
        }

        mutating func setPixel(qdX: Int, qdY: Int, color: RGB) {
            guard let idx = visibleIndex(qdX: qdX, qdY: qdY) else { return }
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
            guard x0 < x1, y0 < y1, charge((x1 - x0) * (y1 - y0)) else { return }
            for y in y0..<y1 {
                for x in x0..<x1 {
                    setPixel(qdX: x, qdY: y, color: color)
                }
            }
        }

        /// Fills a rectangle tiled with an 8x8 QuickDraw 1-bit pattern (`PnPat` / `FillPat`).
        mutating func fillRect(_ rect: QDRect, pattern: [UInt8], fg: RGB, bg: RGB) {
            let x0 = max(originX, rect.left)
            let x1 = min(originX + width, rect.right)
            let y0 = max(originY, rect.top)
            let y1 = min(originY + height, rect.bottom)
            guard x0 < x1, y0 < y1, charge((x1 - x0) * (y1 - y0)) else { return }
            for y in y0..<y1 {
                let patRow = pattern[(y & 7)]
                for x in x0..<x1 {
                    let bit = (patRow >> (7 - (x & 7))) & 1
                    setPixel(qdX: x, qdY: y, color: bit == 1 ? fg : bg)
                }
            }
        }

        mutating func invertRect(_ rect: QDRect) {
            guard let visible = visiblePart(of: rect), charge(visible.width * visible.height) else { return }
            for y in visible.top..<visible.bottom {
                for x in visible.left..<visible.right {
                    changePixel(qdX: x, qdY: y) { old, _ in ~old }
                }
            }
        }

        mutating func frameRect(_ rect: QDRect, penW: Int, penH: Int, pattern: [UInt8], fg: RGB, bg: RGB) {
            guard rect.width > 0, rect.height > 0 else { return }
            let pw = max(1, min(penW, rect.width))
            let ph = max(1, min(penH, rect.height))
            fillRect(QDRect(top: rect.top, left: rect.left, bottom: rect.top + ph, right: rect.right), pattern: pattern, fg: fg, bg: bg)
            fillRect(QDRect(top: rect.bottom - ph, left: rect.left, bottom: rect.bottom, right: rect.right), pattern: pattern, fg: fg, bg: bg)
            fillRect(QDRect(top: rect.top, left: rect.left, bottom: rect.bottom, right: rect.left + pw), pattern: pattern, fg: fg, bg: bg)
            fillRect(QDRect(top: rect.top, left: rect.right - pw, bottom: rect.bottom, right: rect.right), pattern: pattern, fg: fg, bg: bg)
        }

        /// Draws a Bresenham line stamped with the active QuickDraw rectangular pen (`penW x penH`).
        ///
        /// The pen draws in its pattern, which is fixed to the picture's coordinates: a white pen erases
        /// (*Inside Macintosh: Imaging with QuickDraw*, Ch. 3, "The Graphics Pen").
        mutating func drawLine(
            x0: Int, y0: Int, x1: Int, y1: Int, penW: Int, penH: Int, pattern: [UInt8], fg: RGB, bg: RGB
        ) {
            var cx = x0
            var cy = y0
            let dx = abs(x1 - x0)
            let dy = abs(y1 - y0)
            let sx = x0 < x1 ? 1 : -1
            let sy = y0 < y1 ? 1 : -1
            var err = dx - dy
            let pw = max(1, min(penW, 32))
            let ph = max(1, min(penH, 32))
            guard charge((max(dx, dy) + 1).saturatingMultiply(pw * ph)) else { return }

            while true {
                for y in cy..<(cy + ph) {
                    for x in cx..<(cx + pw) {
                        let isForeground = pattern[y & 7] & (0x80 >> UInt8(x & 7)) != 0
                        setPixel(qdX: x, qdY: y, color: isForeground ? fg : bg)
                    }
                }
                if cx == x1 && cy == y1 { break }
                let e2 = err * 2
                if e2 > -dy { err -= dy; cx += sx }
                if e2 < dx { err += dx; cy += sy }
            }
        }

        /// Draws a shape, or only its outline when there is a `pen`.
        mutating func drawShape(_ shape: QuickDrawShape, paint: Paint, pen: (w: Int, h: Int)?) {
            let bounds = QDRect(top: shape.top, left: shape.left, bottom: shape.bottom, right: shape.right)
            guard let visible = visiblePart(of: bounds) else { return }
            var cost = visible.height * visible.width
            if case .polygon(let points) = shape.kind, var previous = points.last {
                // Each row tests every edge, which is cheaper than a pixel write, and sorts the places where edges
                // cross it, which costs much more.
                cost += visible.height * (points.count / 4)
                for point in points {
                    let first = max(visible.top, min(point.y, previous.y))
                    cost += 12 * max(0, min(visible.bottom, max(point.y, previous.y)) - first)
                    previous = point
                }
            }
            guard charge(cost) else { return }
            let columns = visible.left..<visible.right
            for y in visible.top..<visible.bottom {
                let spans = if let pen {
                    shape.frameSpans(onRow: y, within: columns, penWidth: max(1, pen.w), penHeight: max(1, pen.h))
                } else {
                    shape.spans(onRow: y, within: columns)
                }
                for span in spans { drawSpan(span, y: y, paint: paint) }
            }
        }

        /// Draws a region, or only its outline when there is a `pen`.
        mutating func drawRegion(_ region: Region, paint: Paint, pen: (w: Int, h: Int)?) {
            guard let visible = visiblePart(of: region.bounds), charge(visible.width * visible.height) else { return }
            let columns = visible.left..<visible.right
            for y in visible.top..<visible.bottom {
                let spans = region.spans(onRow: y)
                guard charge(spans.count) else { return }
                guard let pen else {
                    for span in spans { drawSpan(span.clamped(to: columns), y: y, paint: paint) }
                    continue
                }
                // The outline is what is left of the region without the region moved inwards by the pen on each side.
                let penW = max(1, pen.w), penH = max(1, pen.h)
                let above = region.spans(onRow: y - penH), below = region.spans(onRow: y + penH)
                guard charge(8 * (above.count + below.count)) else { return }
                let holes = Self.overlaps(of: above, and: below)
                // All runs are in order from left to right, so holes left of one run are left of the next ones too.
                var next = 0
                for span in spans {
                    let inner = (span.lowerBound + penW)..<max(span.lowerBound + penW, span.upperBound - penW)
                    var x = span.lowerBound
                    while next < holes.count, holes[next].upperBound <= inner.lowerBound { next += 1 }
                    var index = next
                    while index < holes.count, holes[index].lowerBound < inner.upperBound {
                        let hole = holes[index].clamped(to: inner)
                        index += 1
                        guard !hole.isEmpty else { continue }
                        drawSpan((x..<hole.lowerBound).clamped(to: columns), y: y, paint: paint)
                        x = hole.upperBound
                    }
                    next = max(next, index - 1)
                    drawSpan((x..<span.upperBound).clamped(to: columns), y: y, paint: paint)
                }
            }
        }

        /// The parts that are in both lists of runs. Each list is in order and its runs do not overlap.
        private static func overlaps(of first: [Range<Int>], and second: [Range<Int>]) -> [Range<Int>] {
            var result: [Range<Int>] = []
            var i = 0, j = 0
            while i < first.count, j < second.count {
                let part = first[i].clamped(to: second[j])
                if !part.isEmpty { result.append(part) }
                if first[i].upperBound < second[j].upperBound { i += 1 } else { j += 1 }
            }
            return result
        }

        /// Draws one run of pixels inside the canvas.
        private mutating func drawSpan(_ span: Range<Int>, y: Int, paint: Paint) {
            switch paint {
            case .solid(let color):
                for x in span { setPixel(qdX: x, qdY: y, color: color) }
            case .pattern(let pattern, let fg, let bg):
                let row = pattern[y & 7]
                for x in span { setPixel(qdX: x, qdY: y, color: (row >> (7 - (x & 7))) & 1 == 1 ? fg : bg) }
            case .invert:
                for x in span {
                    changePixel(qdX: x, qdY: y) { old, _ in ~old }
                }
            }
        }

        /// Rasterizes QuickDraw text opcodes (`LongText` / `DHText` / `DVText` / `DHDVText`)
        /// using an embedded 5x7 pixel font so vector-text PICTs render cleanly without OS font deps.
        mutating func drawText(_ text: String, x: Int, baselineY: Int, size: Int, color: RGB) {
            let scale = max(1, min(4, (size + 5) / 10))
            var penX = x
            let topY = baselineY - 7 * scale
            guard charge(text.unicodeScalars.count * 7 * 5 * scale * scale) else { return }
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
