// StyleWriterDecoder.swift
// PAPProtocol
//
// Pure-Swift, WASI-safe job analyzer and decoder for Apple Color StyleWriter /
// GrayShare / Printer Share print jobs received over ADSP (``GrayShareServer``)
// or diagnostic PAP streams.
//
// Reverse-engineered specification notes (`Printer Share` v1.1.3 `INIT`/`pbc2`,
// `StyleWriter 1200` v2.1.1, `Color SW 1500`/`2500` v2.2.1, `Color SW Pro` v1.5.2):
// - Authentic Classic Mac OS GrayShare / Color StyleWriter sharing runs exclusively
//   over **ADSP** (`CODE 13` `dspCLInit`/`dspCLListen`/`ocAccept`), advertising spaceless
//   NBP entity types `"StyleWriter1200"`, `"ColorStyleWriter2400"`, and `"ColorStyleWriterPro"`
//   (`STR -9001` / `PSEL -8192`).
// - GrayShare does NOT transmit raster bands over the network: the client uses the
//   12-opcode ADSP RPC (`0x00..0x17`, `CODE 12`) to stream a dual-fork **QuickDraw `strm`
//   spool file** (12 four-character stream tags from `strm 128`: `Indx`, `Shpe`, `Text`,
//   `Rgn `, `Poly`, `BitM`, `PixM`, `Mask`, `CTab`, `PixP`, `Stte`, `Patt` in the data fork,
//   plus `PREC` / ColorSync resources in the resource fork). Rasterization to Canon BubbleJet
//   or HP PCL3 ink bands occurs exclusively on the host Mac.
// - Protocol scope:
//   1. Authentic ADSP GrayShare dual-fork QuickDraw `strm` spool files are classified as
//      `.quickDrawStream`, summarized with detected `strm 128` record tags, and preserved
//      losslessly as `.swraw` via ``PrintOutputBackend``.
//   2. If an incoming stream contains HP PCL3 raster escapes (`ESC E` / `ESC *`) or plain
//      text (e.g., from `aft print send` or diagnostic tools), ``StyleWriterDecoder`` renders
//      crisp RGBA pages ready for PNG/PDF/CUPS output.
//   3. Other opaque binary spool streams are classified as `.proprietarySpool` and saved raw.

public import Foundation

/// The 12 authentic QuickDraw spool stream four-character record tags defined in
/// `StyleWriter 1200` / `Color SW 1500` / `Color SW 2500` / `Color SW Pro` resource `strm 128`.
public enum GrayShareQuickDrawTag: String, CaseIterable, Sendable, Equatable {
    /// `Indx`: Page / record index (`IndexStreamerWrite`).
    case index = "Indx"
    /// `Shpe`: QuickDraw vector shapes (`ShapesWrite`).
    case shapes = "Shpe"
    /// `Text`: QuickDraw text runs (`TextWrite`).
    case text = "Text"
    /// `Rgn `: QuickDraw regions.
    case region = "Rgn "
    /// `Poly`: QuickDraw polygons.
    case polygon = "Poly"
    /// `BitM`: 1-bit QuickDraw BitMaps (`BitMapWrite`).
    case bitmap = "BitM"
    /// `PixM`: Color QuickDraw PixMaps (`PixMapWrite`).
    case pixmap = "PixM"
    /// `Mask`: Clipping / transfer masks.
    case mask = "Mask"
    /// `CTab`: QuickDraw ColorTables.
    case colorTable = "CTab"
    /// `PixP`: Color PixPats.
    case pixPat = "PixP"
    /// `Stte`: GrafPort / CGrafPort drawing state (`StatesWrite`).
    case state = "Stte"
    /// `Patt`: 8x8 QuickDraw Patterns.
    case pattern = "Patt"

    /// 4-byte ASCII representation of this `strm 128` tag.
    public var fourBytes: [UInt8] {
        Array(rawValue.utf8)
    }
}

/// Detected stream format inside a StyleWriter / GrayShare job.
public enum StyleWriterStreamFormat: String, Sendable, Equatable {
    /// Authentic Classic Mac GrayShare dual-fork QuickDraw `strm` spool (`strm 128` tags:
    /// `Indx`, `Shpe`, `Text`, `Rgn `, `Poly`, `BitM`, `PixM`, `Mask`, `CTab`, `PixP`, `Stte`, `Patt`).
    case quickDrawStream
    /// The print file of a StyleWriter driver, with a QuickDraw picture per page (``StyleWriterPrintFile``).
    /// It is saved as received, as `.swraw`.
    case printFile
    /// Embedded HP PCL3 raster stream (e.g., Color StyleWriter Pro / compatible test senders).
    case pcl3Raster
    /// Printable plain text (e.g., diagnostic or CLI text print job).
    case plainText
    /// Other opaque Apple GrayShare / Canon BubbleJet binary spool stream (saved losslessly as `.swraw`).
    case proprietarySpool
}

/// Output produced by ``StyleWriterDecoder/decode(_:)``.
public struct StyleWriterDecodeResult: Equatable, Sendable {
    /// Detected payload format inside the PAP job.
    public let detectedFormat: StyleWriterStreamFormat
    /// Rendered RGBA pages when the stream could be decoded (`.pcl3Raster` or `.plainText`),
    /// or empty when the stream is an opaque `.proprietarySpool` that must be saved raw.
    public let pages: [RasterPage]
    /// Human-readable summary suitable for logs and GUI job details.
    public let summary: String
    /// Original raw bytes received over PAP.
    public let rawByteCount: Int
    /// True when rendering stopped early because the job reached its ``RasterJobLimits``.
    public let isTruncated: Bool

    public init(
        detectedFormat: StyleWriterStreamFormat,
        pages: [RasterPage],
        summary: String,
        rawByteCount: Int,
        isTruncated: Bool = false
    ) {
        self.isTruncated = isTruncated
        self.detectedFormat = detectedFormat
        self.pages = pages
        self.summary = summary
        self.rawByteCount = rawByteCount
    }
}

/// Analyzer and decoder for Apple Color StyleWriter / GrayShare PAP jobs.
///
/// Inspects the leading bytes of the received PAP data stream without regexes to
/// classify the job as PCL3 raster, plain text, or proprietary PrinterShare/GrayShare
/// binary spool data.
public struct StyleWriterDecoder: Sendable {
    /// Resolution used when rendering plain-text StyleWriter jobs (default 144 dpi).
    public let textDPI: Int

    /// Create a StyleWriter / GrayShare decoder.
    public init(textDPI: Int = 144) {
        self.textDPI = max(72, textDPI)
    }

    /// Analyze and (when supported) render a StyleWriter / GrayShare job stream.
    ///
    /// Keeps every page in memory, within ``RasterJobLimits/collected``. Use
    /// ``decode(_:limits:onPage:)`` for long jobs.
    public func decode(_ data: Data) -> StyleWriterDecodeResult {
        var pages: [RasterPage] = []
        let result = decode(data, limits: .collected) { pages.append($0) }
        return StyleWriterDecodeResult(
            detectedFormat: result.detectedFormat,
            pages: pages,
            summary: result.summary,
            rawByteCount: result.rawByteCount,
            isTruncated: result.isTruncated
        )
    }

    /// Analyze a job stream and render it page by page: `onPage` receives each page in document
    /// order and the returned result has an empty `pages` array.
    ///
    /// Rendering stops when the job exceeds `limits` (`isTruncated`) or `onPage` throws.
    public func decode(
        _ data: Data,
        limits: RasterJobLimits,
        onPage: (RasterPage) throws -> Void
    ) rethrows -> StyleWriterDecodeResult {
        guard !data.isEmpty else {
            return StyleWriterDecodeResult(
                detectedFormat: .proprietarySpool,
                pages: [],
                summary: "Empty StyleWriter job (0 bytes)",
                rawByteCount: 0
            )
        }

        if let pageCount = StyleWriterPrintFile.pageCount(ofDataFork: data) {
            return StyleWriterDecodeResult(
                detectedFormat: .printFile,
                pages: [],
                summary: "StyleWriter print file (\(pageCount) page(s), \(data.count) bytes)",
                rawByteCount: data.count
            )
        }

        // 1. Check for authentic GrayShare QuickDraw `strm` spool tags (`strm 128`:
        //    `Indx`, `Shpe`, `Text`, `Rgn `, `Poly`, `BitM`, `PixM`, `Mask`, `CTab`, `PixP`, `Stte`, `Patt`).
        //    Compressed PCL3 data can contain the same four bytes by chance, so a job that starts as PCL3
        //    is not searched further than its start.
        let isPCL3 = looksLikePCL3(data)
        let detectedTags = detectQuickDrawStreamTags(in: isPCL3 ? data.prefix(64) : data)
        if !detectedTags.isEmpty && !looksLikePlainText(data) {
            let tagNames = detectedTags.map(\.rawValue).joined(separator: ", ")
            return StyleWriterDecodeResult(
                detectedFormat: .quickDrawStream,
                pages: [],
                summary: "Captured GrayShare QuickDraw strm spool (\(data.count) bytes, tags: \(tagNames))",
                rawByteCount: data.count
            )
        }

        // 2. Check for PCL3 escape sequences (`ESC E` or `ESC *` / `ESC &`) used by
        //    Color StyleWriter Pro (HP DeskJet-based engine) or PCL3 test senders.
        if isPCL3 {
            var pageCount = 0
            let pclResult = try PCL3Decoder().decode(data, limits: limits) { page in
                pageCount += 1
                try onPage(page)
            }
            if pageCount > 0 {
                return StyleWriterDecodeResult(
                    detectedFormat: .pcl3Raster,
                    pages: [],
                    summary: "Decoded StyleWriter PCL3 stream (\(pageCount) page(s), \(pclResult.resolutionDPI) dpi)",
                    rawByteCount: data.count,
                    isTruncated: pclResult.isTruncated
                )
            }
        }

        // 2. Check for printable plain text (no NUL bytes, predominantly ASCII printable/whitespace).
        if looksLikePlainText(data) {
            let pageW = Int((8.5 * Double(textDPI)).rounded())
            let pageH = Int((11.0 * Double(textDPI)).rounded())
            let marginX = Int((0.5 * Double(textDPI)).rounded())
            let marginY = Int((0.5 * Double(textDPI)).rounded())
            let charAdvance = max(8, textDPI / 10)
            let lineHeight = max(12, textDPI / 6)
            let scaleX = max(1, charAdvance / 8)
            let scaleY = max(1, textDPI / 72)

            var budget = RasterJobBudget(limits: limits)
            var page = RasterPage(width: pageW, height: pageH, dpiX: textDPI, dpiY: textDPI)
            var x = marginX
            var y = marginY

            /// Deliver the finished page if the job's limits allow it and start a new one.
            func commitPage() throws {
                if budget.reservePage(width: pageW, height: pageH) {
                    try onPage(page)
                }
                page = RasterPage(width: pageW, height: pageH, dpiX: textDPI, dpiY: textDPI)
            }

            // Mac text ends its lines with CR alone. In text that also has LF, CR only returns to the margin,
            // as on a real printer (bold is printed by going over a line twice).
            let returnEndsLine = !data.contains(0x0A)

            /// Move to the next line, or to the next page when this one is full.
            func newLine() throws {
                x = marginX
                y += lineHeight
                if y + lineHeight > pageH - marginY {
                    // A page of blank lines is not printed, but the text after it starts at the top again.
                    if page.hasInk { try commitPage() }
                    y = marginY
                }
            }

            for byte in data {
                // Stop at the job's page or pixel limit instead of rendering without bound.
                if budget.isExhausted { break }
                switch byte {
                case 0x0D where !returnEndsLine:
                    x = marginX
                case 0x0A, 0x0D:
                    try newLine()
                case 0x0C:
                    if page.hasInk {
                        try commitPage()
                    }
                    x = marginX
                    y = marginY
                case 0x09:
                    let col = max(0, (x - marginX) / charAdvance)
                    x = marginX + ((col / 8) + 1) * 8 * charAdvance
                default:
                    if byte >= 0x20 {
                        if x + charAdvance > pageW - marginX {
                            try newLine()
                        }
                        page.drawGlyph(
                            byte: byte,
                            originX: x,
                            originY: y,
                            scaleX: scaleX,
                            scaleY: scaleY,
                            color: .black
                        )
                        x += charAdvance
                    }
                }
            }
            if !budget.isExhausted, page.hasInk || budget.pageCount == 0 {
                try commitPage()
            }
            return StyleWriterDecodeResult(
                detectedFormat: .plainText,
                pages: [],
                summary: "Rendered StyleWriter text job (\(budget.pageCount) page(s))",
                rawByteCount: data.count,
                isTruncated: budget.isExhausted
            )
        }

        // 3. Proprietary Apple GrayShare / ColorShare / Canon BJ binary raster spool stream.
        let headerHex = data.prefix(8).map { b in
            let hi = (b >> 4) & 0x0F
            let lo = b & 0x0F
            let hexChars: [UInt8] = Array("0123456789ABCDEF".utf8)
            return String(decoding: [hexChars[Int(hi)], hexChars[Int(lo)]], as: UTF8.self)
        }.joined(separator: " ")
        return StyleWriterDecodeResult(
            detectedFormat: .proprietarySpool,
            pages: [],
            summary: "Captured raw StyleWriter/GrayShare spool (\(data.count) bytes, header: \(headerHex))",
            rawByteCount: data.count
        )
    }

    /// Scan raw GrayShare spool bytes for authentic 4-character `strm 128` QuickDraw tags
    /// without using regular expressions.
    public func detectQuickDrawStreamTags(in data: Data) -> [GrayShareQuickDrawTag] {
        guard data.count >= 4 else { return [] }
        let bytes = Array(data)
        var found: [GrayShareQuickDrawTag] = []
        var seen: Set<GrayShareQuickDrawTag> = []

        for i in 0...(bytes.count - 4) {
            let b0 = bytes[i]
            let b1 = bytes[i + 1]
            let b2 = bytes[i + 2]
            let b3 = bytes[i + 3]
            for tag in GrayShareQuickDrawTag.allCases where !seen.contains(tag) {
                let tb = tag.fourBytes
                if b0 == tb[0] && b1 == tb[1] && b2 == tb[2] && b3 == tb[3] {
                    seen.insert(tag)
                    found.append(tag)
                    break
                }
            }
            if seen.count == GrayShareQuickDrawTag.allCases.count {
                break
            }
        }
        return found
    }

    private func looksLikePCL3(_ data: Data) -> Bool {
        let scan = data.prefix(64)
        var prevWasESC = false
        for b in scan {
            if prevWasESC {
                if b == 0x45 || b == 0x2A || b == 0x26 { // ESC E, ESC *, ESC &
                    return true
                }
                prevWasESC = false
            } else if b == 0x1B {
                prevWasESC = true
            }
        }
        return false
    }

    private func looksLikePlainText(_ data: Data) -> Bool {
        let sample = data.prefix(512)
        guard !sample.isEmpty else { return false }
        var printable = 0
        for b in sample {
            if b == 0x00 || b == 0x1B {
                return false
            }
            if (b >= 0x20 && b <= 0x7E) || b == 0x09 || b == 0x0A || b == 0x0C || b == 0x0D {
                printable += 1
            }
        }
        return Double(printable) / Double(sample.count) >= 0.90
    }
}
