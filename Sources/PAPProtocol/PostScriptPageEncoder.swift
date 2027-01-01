// PostScriptPageEncoder.swift
// PAPProtocol
//
// Draws pictures of pages in PostScript, for LaserWriters.
//
// Specification references:
// - PostScript Language Reference Manual (2nd Ed.), §4.10 (`image`, `colorimage`, `readhexstring`)
// - Inside AppleTalk, Second Edition (1990), Chapter 14: PostScript DSC 2.0 (`%%Page:`, `%%EOF`)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Turns ``RasterPage`` values into a PostScript DSC 2.0 document
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 14; *PostScript Language Reference Manual*, 2nd Ed., §4.10).
///
/// - Without color: a Level 1 `image` of dithered black dots, read with `readhexstring`. Every Apple LaserWriter since
///   1985 knows it, and it is small enough for LocalTalk.
/// - In color: a 24-bit `colorimage`, which needs Level 2.
public enum PostScriptPageEncoder {
    public static func encode(_ pages: [RasterPage], title: String, color: Bool = false) -> Data {
        var body = Data()
        var paper = PostScriptPaper.letter
        for (index, page) in pages.enumerated() {
            appendPostScriptPage(page, number: index + 1, colorMode: color, paper: &paper, to: &body)
        }
        return postScriptDocument(title: title, pageCount: pages.count, body: body)
    }

    /// Encodes the pages that `producePages` delivers, without keeping the rasters in memory.
    ///
    /// - Parameter checkSize: Called with the bytes so far after each page. It throws to stop.
    public static func encode(
        title: String,
        color: Bool,
        checkSize: @escaping (Int) throws -> Void,
        producePages: ((RasterPage) throws -> Void) throws -> Void
    ) throws -> (data: Data, pageCount: Int) {
        var body = Data()
        var pageCount = 0
        var paper = PostScriptPaper.letter
        try producePages { page in
            pageCount += 1
            appendPostScriptPage(page, number: pageCount, colorMode: color, paper: &paper, to: &body)
            try checkSize(body.count)
        }
        return (postScriptDocument(title: title, pageCount: pageCount, body: body), pageCount)
    }

    /// Wrap encoded page descriptions in the DSC 2.0 header and trailer.
    private static func postScriptDocument(title: String, pageCount: Int, body: Data) -> Data {
        let escapedTitle = PrintOutputBackend.escapePostScriptString(title)
        let header = """
        %!PS-Adobe-2.0
        %%Title: (\(escapedTitle))
        %%Creator: AfterTalk
        %%Pages: \(pageCount)
        %%EndComments

        """
        var out = Data(header.utf8)
        out.append(body)
        out.append(contentsOf: "%%Trailer\n%%EOF\n".utf8)
        return out
    }

    /// Paper sizes a page can ask a PostScript printer for.
    private enum PostScriptPaper: String, CaseIterable {
        // The names are also the operators that select the size in PostScript Level 1.
        case letter, a4, legal

        var size: (width: Double, height: Double) {
            switch self {
            case .letter: return (612, 792)
            case .a4: return (595, 842)
            case .legal: return (612, 1008)
            }
        }

        /// The paper a page of this size (in points) was made for. Photos and odd sizes go on Letter.
        init(width: Double, height: Double) {
            self = Self.allCases.first { abs($0.size.width - width) <= 5 && abs($0.size.height - height) <= 5 } ?? .letter
        }

        /// Selects this paper: `setpagedevice` in Level 2 (PLRM 2nd Ed. §4.11), a named operator in Level 1.
        /// A printer without it raises an error, which is ignored.
        var selection: String {
            """
            { /setpagedevice where
              { pop 1 dict dup /PageSize [\(Int(size.width)) \(Int(size.height))] put setpagedevice }
              { /\(rawValue) where { /\(rawValue) get exec } if } ifelse
            } stopped { clear } if

            """
        }
    }

    /// Append one page description (`%%Page` to `showpage`) to `out`. `paper` is the paper in use, and is changed
    /// when the page needs another one.
    private static func appendPostScriptPage(
        _ rawPage: RasterPage,
        number pageNum: Int,
        colorMode: Bool,
        paper: inout PostScriptPaper,
        to out: inout Data
    ) {
        let hexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)

        // Compute original physical page size in PostScript points (1/72 inch) BEFORE
        // pixel downsampling so 300-DPI AirPrint URF/PWG-Raster US Letter pages
        // (2550x3300 @ 300 DPI = 612x792 pt) stay full-size on the LaserWriter page
        // rather than shrinking proportionally with the pixel width cap
        // (PostScript Language Reference Manual, 2nd Ed., §4.10).
        let rawPtW = rawPage.widthPoints
        let rawPtH = rawPage.heightPoints
        let wantedPaper = PostScriptPaper(width: rawPtW, height: rawPtH)
        let (paperW, paperH) = wantedPaper.size
        let scale = min(1.0, min(paperW / max(1.0, rawPtW), paperH / max(1.0, rawPtH)))
        let drawW = rawPtW * scale
        let drawH = rawPtH * scale
        let originX = (paperW - drawW) * 0.5
        let originY = (paperH - drawH) * 0.5

        var setup = "%%Page: \(pageNum) \(pageNum)\n"
        if wantedPaper != paper {
            setup += wantedPaper.selection
            paper = wantedPaper
        }
        setup += "gsave\n"
        if wantedPaper != .letter {
            // The printer may have no such paper. When its printable area ends well below the top of the page,
            // shrink the page to Letter instead of cutting it off.
            let fit = 792.0 / paperH
            setup += """
            gsave initclip clippath pathbbox grestore 4 1 roll pop pop pop
            \(formatPSDouble(paperH - 40)) lt { \(formatPSDouble((612.0 - paperW * fit) * 0.5)) 0 translate \
            \(formatPSDouble(fit)) \(formatPSDouble(fit)) scale } if

            """
        }

        // Cap LaserWriter raster width to 1200px (mono) or 600px (color) to keep AppleTalk PAP transfer fast,
        // scaling the resampled page's effective DPI proportionally to preserve physical dimensions.
        let maxW = colorMode ? 600 : 1200
        let page: RasterPage
        if rawPage.width > maxW {
            let effectiveDPI = max(1, Int((Double(rawPage.dpiX) * Double(maxW) / Double(rawPage.width)).rounded()))
            page = rawPage.reduced(maxWidth: maxW, dpi: effectiveDPI)
        } else {
            page = rawPage
        }

        if colorMode {
            let rowBytes = page.width * 3
            let preamble = setup + """
            \(formatPSDouble(originX)) \(formatPSDouble(originY)) translate
            \(formatPSDouble(drawW)) \(formatPSDouble(drawH)) scale
            /picstr \(rowBytes) string def
            \(page.width) \(page.height) 8 [\(page.width) 0 0 -\(page.height) 0 \(page.height)]
            { currentfile picstr readhexstring pop } false 3 colorimage

            """
            out.append(contentsOf: preamble.utf8)

            var hexLine: [UInt8] = []
            hexLine.reserveCapacity(80)
            for y in 0..<page.height {
                for x in 0..<page.width {
                    let px = page.pixel(x: x, y: y)
                    for b in [px.r, px.g, px.b] {
                        hexLine.append(hexDigits[Int(b >> 4)])
                        hexLine.append(hexDigits[Int(b & 0x0F)])
                        if hexLine.count >= 78 {
                            hexLine.append(0x0A)
                            out.append(contentsOf: hexLine)
                            hexLine.removeAll(keepingCapacity: true)
                        }
                    }
                }
            }
            if !hexLine.isEmpty {
                hexLine.append(0x0A)
                out.append(contentsOf: hexLine)
            }
        } else {
            // Monochrome 1-bit Floyd-Steinberg dithered Level 1 `image` (bit 1 = white, bit 0 = black).
            let dithered = page.dithered(color: false)
            let rowBytes = (dithered.width + 7) / 8
            let preamble = setup + """
            \(formatPSDouble(originX)) \(formatPSDouble(originY)) translate
            \(formatPSDouble(drawW)) \(formatPSDouble(drawH)) scale
            /picstr \(rowBytes) string def
            \(dithered.width) \(dithered.height) 1 [\(dithered.width) 0 0 -\(dithered.height) 0 \(dithered.height)]
            { currentfile picstr readhexstring pop } image

            """
            out.append(contentsOf: preamble.utf8)

            var hexLine: [UInt8] = []
            hexLine.reserveCapacity(80)
            for y in 0..<dithered.height {
                for byteCol in 0..<rowBytes {
                    var packed: UInt8 = 0
                    for bit in 0..<8 {
                        let x = byteCol * 8 + bit
                        let isWhite: Bool
                        if x < dithered.width {
                            let px = dithered.pixel(x: x, y: y)
                            isWhite = (Int(px.r) + Int(px.g) + Int(px.b)) >= 384
                        } else {
                            isWhite = true
                        }
                        if isWhite {
                            packed |= (0x80 >> bit)
                        }
                    }
                    hexLine.append(hexDigits[Int(packed >> 4)])
                    hexLine.append(hexDigits[Int(packed & 0x0F)])
                    if hexLine.count >= 78 {
                        hexLine.append(0x0A)
                        out.append(contentsOf: hexLine)
                        hexLine.removeAll(keepingCapacity: true)
                    }
                }
            }
            if !hexLine.isEmpty {
                hexLine.append(0x0A)
                out.append(contentsOf: hexLine)
            }
        }

        out.append(contentsOf: "grestore\nshowpage\n".utf8)
    }

    private static func formatPSDouble(_ value: Double) -> String {
        let scaled = Int((value * 100.0).rounded())
        let whole = scaled / 100
        let frac = abs(scaled % 100)
        return "\(whole).\(frac < 10 ? "0" : "")\(frac)"
    }
}
