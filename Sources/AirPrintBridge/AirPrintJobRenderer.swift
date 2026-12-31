// AirPrintJobRenderer.swift
// AirPrintBridge
//
// Cross-platform AirPrint / IPP document rendering and wire-format conversion pipeline
// targeting vintage AppleTalk printers (`LaserWriter`, `ImageWriter II`, `ImageWriter LQ`,
// `HP DeskWriter`, and `Color StyleWriter`).
//
// Supported incoming MIME formats (plus automatic magic-byte sniffing for `application/octet-stream`):
// - `application/pdf` (`%PDF-`)
// - `image/urf` (`UNIRAST\0`, pure-Swift ``AppleURFCodec``)
// - `image/pwg-raster` (`RaS2` / `2SaR`, pure-Swift ``PWGRasterCodec``)
// - `application/postscript` (`%!` / `\x04%!`)
// - `text/plain`
// - `image/png` (pure-Swift ``MacPNGDecoder``) & `image/jpeg` (ImageIO on macOS)
//
// Specification references:
// - PostScript Language Reference Manual (2nd Ed.), §4.10 (`image`, `colorimage`, `readhexstring`)
// - Inside AppleTalk, Second Edition (1990), Chapter 14: PostScript DSC 2.0 (`%%Page:`, `%%EOF`)
// - Apple ImageWriter II Technical Reference Manual (1986), Ch. 4–5 (`ESC G`, `ESC K`)
// - Apple ImageWriter LQ Reference Manual (1988), Ch. 5 (`ESC C` 24-pin 216 dpi)
// - HP PCL 5 / PCL 5 Color Technical Reference Manual, Ch. 4 & Ch. 15 (`ESC * b` TIFF PackBits)
// - Floyd, R. W. & Steinberg, L. (1976), "An Adaptive Algorithm for Spatial Greyscale"

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#endif
public import PAPProtocol
import Utilities

// MARK: - Detected Document Format

/// Normalized document format classification for incoming IPP print payloads.
public enum AirPrintDocumentFormat: String, Equatable, Sendable {
    case pdf = "application/pdf"
    case urf = "image/urf"
    case pwgRaster = "image/pwg-raster"
    case postscript = "application/postscript"
    case plainText = "text/plain"
    case png = "image/png"
    case jpeg = "image/jpeg"
    case unknown = "application/octet-stream"

    /// Detect the effective document format from an optional IPP `document-format` MIME type
    /// combined with authoritative magic-byte inspection (so `application/octet-stream` works seamlessly).
    public static func detect(declaredMimeType: String?, data: Data) -> AirPrintDocumentFormat {
        // Magic bytes take precedence when declared MIME is absent or generic `application/octet-stream`.
        let declared = declaredMimeType?
            .split(separator: ";")
            .first
            .map { airPrintTrimWhitespace(String($0)).lowercased() }

        if let declared, !declared.isEmpty, declared != "application/octet-stream" {
            switch declared {
            case "application/pdf": return .pdf
            case "image/urf": return .urf
            case "image/pwg-raster": return .pwgRaster
            case "application/postscript", "application/eps": return .postscript
            case "text/plain": return .plainText
            case "image/png": return .png
            case "image/jpeg", "image/jpg": return .jpeg
            default: break
            }
        }

        // Magic-byte sniffing (strict prefix checks, zero regexes).
        if AppleURFCodec.isURF(data) { return .urf }
        if PWGRasterCodec.isPWGRaster(data) { return .pwgRaster }
        if data.starts(with: Data("%PDF-".utf8)) { return .pdf }
        if data.starts(with: Data("%!".utf8)) || data.starts(with: Data("\u{04}%!".utf8)) { return .postscript }
        if data.starts(with: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) { return .png }
        if data.count >= 3 && data[data.startIndex] == 0xFF && data[data.startIndex + 1] == 0xD8 && data[data.startIndex + 2] == 0xFF {
            return .jpeg
        }

        // Heuristic: treat printable UTF-8 text without NUL bytes as plain text.
        if !data.isEmpty && !data.contains(0x00), String(data: data, encoding: .utf8) != nil {
            return .plainText
        }
        return .unknown
    }
}

// MARK: - Rendering Errors

/// Errors raised when converting an incoming AirPrint / IPP job for a target AppleTalk printer.
public enum AirPrintRenderError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyDocument
    case unsupportedDocumentFormat(String)
    case pdfRenderingUnavailable
    case rasterDecodeFailed(String)

    public var description: String {
        switch self {
        case .emptyDocument:
            return "Print job document data is empty."
        case .unsupportedDocumentFormat(let mime):
            return "Unsupported IPP document format '\(mime)'."
        case .pdfRenderingUnavailable:
            return "PDF rendering requires macOS CoreGraphics, Ghostscript (gs), or Poppler (pdftops/pdftoppm)."
        case .rasterDecodeFailed(let reason):
            return "Failed to decode raster print job: \(reason)"
        }
    }
}

#if !os(WASI)
extension AirPrintRenderError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

// MARK: - Rendered Output Result

/// Output of ``AirPrintJobRenderer`` ready to stream over PAP (or ADSP) to a Classic AppleTalk printer.
public struct AirPrintRenderedJob: Equatable, Sendable {
    /// Wire-ready bytes for the target vintage printer (PostScript, ImageWriter ESC, or HP PCL3).
    public let wireData: Data
    /// Detected source MIME format.
    public let sourceFormat: AirPrintDocumentFormat
    /// Number of rendered pages (1+ for raster/PDF, 0 for passthrough PostScript).
    public let pageCount: Int
    /// Concise human-readable description of the conversion performed.
    public let summary: String

    public init(wireData: Data, sourceFormat: AirPrintDocumentFormat, pageCount: Int, summary: String) {
        self.wireData = wireData
        self.sourceFormat = sourceFormat
        self.pageCount = pageCount
        self.summary = summary
    }
}

// MARK: - AirPrint Job Renderer

/// Pure-Swift rendering and conversion pipeline transforming incoming AirPrint / IPP jobs
/// into native wire streams for Classic AppleTalk printers.
public enum AirPrintJobRenderer {
    /// Whether this platform can decode JPEG (ImageIO).
    public static let canDecodeJPEG: Bool = {
        #if canImport(ImageIO) && canImport(CoreGraphics)
        true
        #else
        false
        #endif
    }()

    /// Most pages rendered from one job.
    private static let pageLimits = RasterJobLimits(maxPages: 500, maxTotalPixels: 500 * 2_550 * 4_200)
    /// Largest wire stream produced for one job. LocalTalk carries this in more than two hours.
    private static let maxWireBytes = 256 * 1_048_576

    /// Render `documentData` asynchronously off Swift's cooperative thread pool so heavy
    /// rasterization, dithering, or PDF subprocess helpers never starve the executor.
    public static func renderAsync(
        documentData: Data,
        declaredMimeType: String?,
        title: String,
        targetPrinterType: ClassicPrinterType,
        colorMode: Bool
    ) async throws -> AirPrintRenderedJob {
        #if os(WASI)
        return try render(
            documentData: documentData,
            declaredMimeType: declaredMimeType,
            title: title,
            targetPrinterType: targetPrinterType,
            colorMode: colorMode
        )
        #else
        // Cancelling the calling task (Cancel-Job) stops the conversion and its helper tool.
        return try await PrintToolRunner.runBlocking {
            try render(
                documentData: documentData,
                declaredMimeType: declaredMimeType,
                title: title,
                targetPrinterType: targetPrinterType,
                colorMode: colorMode
            )
        }
        #endif
    }

    /// Synchronously render `documentData` into a wire-ready vintage printer stream.
    public static func render(
        documentData: Data,
        declaredMimeType: String?,
        title: String,
        targetPrinterType: ClassicPrinterType,
        colorMode: Bool
    ) throws -> AirPrintRenderedJob {
        guard !documentData.isEmpty else {
            throw AirPrintRenderError.emptyDocument
        }

        let format = AirPrintDocumentFormat.detect(declaredMimeType: declaredMimeType, data: documentData)
        switch targetPrinterType {
        case .laserWriter:
            return try renderForLaserWriter(
                documentData: documentData,
                format: format,
                title: title,
                colorMode: colorMode
            )
        case .styleWriter:
            return try renderForStyleWriter(
                documentData: documentData,
                format: format,
                title: title,
                colorMode: colorMode
            )
        case .imageWriterII, .imageWriterLQ, .deskWriter:
            return try renderForRasterPrinter(
                documentData: documentData,
                format: format,
                targetPrinterType: targetPrinterType,
                colorMode: colorMode
            )
        }
    }

    // MARK: - LaserWriter (PostScript) Pipeline

    private static func renderForLaserWriter(
        documentData: Data,
        format: AirPrintDocumentFormat,
        title: String,
        colorMode: Bool
    ) throws -> AirPrintRenderedJob {
        switch format {
        case .postscript:
            return AirPrintRenderedJob(
                wireData: documentData,
                sourceFormat: .postscript,
                pageCount: 0,
                summary: "PostScript passthrough (\(documentData.count) B)"
            )

        case .plainText:
            let text = String(data: documentData, encoding: .utf8)
                ?? String(decoding: documentData, as: UTF8.self)
            let ps = PrintOutputBackend.wrapPlainTextAsPostScript(text, title: title)
            return AirPrintRenderedJob(
                wireData: ps,
                sourceFormat: .plainText,
                pageCount: 1,
                summary: "Plain text -> PostScript DSC 2.0"
            )

        case .pdf:
            #if !os(WASI)
            // Prefer vector PDF -> PostScript Level 2 when `gs` or `pdftops` is installed.
            if let vectorPS = convertPDFDataToPostScriptViaTools(documentData) {
                return AirPrintRenderedJob(
                    wireData: vectorPS,
                    sourceFormat: .pdf,
                    pageCount: 0,
                    summary: "PDF -> PostScript Level 2"
                )
            }
            // Zero-dependency fallback on macOS: rasterize PDF via CoreGraphics -> PostScript image.
            let ps = try encodePostScript(title: title, colorMode: colorMode) { onPage in
                try forEachPage(documentData: documentData, format: .pdf, dpi: 150, onPage: onPage)
            }
            return AirPrintRenderedJob(
                wireData: ps.data,
                sourceFormat: .pdf,
                pageCount: ps.pageCount,
                summary: "PDF (\(ps.pageCount)p) -> PostScript raster"
            )
            #else
            throw AirPrintRenderError.pdfRenderingUnavailable
            #endif

        case .urf, .pwgRaster, .png, .jpeg:
            let ps = try encodePostScript(title: title, colorMode: colorMode) { onPage in
                try forEachPage(documentData: documentData, format: format, dpi: 150, onPage: onPage)
            }
            return AirPrintRenderedJob(
                wireData: ps.data,
                sourceFormat: format,
                pageCount: ps.pageCount,
                summary: "\(format.rawValue) (\(ps.pageCount)p) -> PostScript"
            )

        case .unknown:
            throw AirPrintRenderError.unsupportedDocumentFormat(format.rawValue)
        }
    }

    // MARK: - Vintage Raster Printers (ImageWriter II/LQ, DeskWriter, StyleWriter)

    private static func renderForRasterPrinter(
        documentData: Data,
        format: AirPrintDocumentFormat,
        targetPrinterType: ClassicPrinterType,
        colorMode: Bool
    ) throws -> AirPrintRenderedJob {
        if format == .plainText {
            let text = String(data: documentData, encoding: .utf8)
                ?? String(decoding: documentData, as: UTF8.self)
            let wire: Data
            switch targetPrinterType {
            case .imageWriterII:
                wire = VintagePrinterEncoder.encodeTextForImageWriterII(text)
            case .imageWriterLQ:
                wire = VintagePrinterEncoder.encodeTextForImageWriterLQ(text)
            case .deskWriter:
                wire = VintagePrinterEncoder.encodeTextForDeskWriter(text)
            case .laserWriter, .styleWriter: // Not raster printers
                wire = PrintOutputBackend.wrapPlainTextAsPostScript(text)
            }
            return AirPrintRenderedJob(
                wireData: wire,
                sourceFormat: .plainText,
                pageCount: 1,
                summary: "Plain text -> \(targetPrinterType.displayName)"
            )
        }

        let targetWidth: Int
        let targetDPI: Int
        switch targetPrinterType {
        case .imageWriterII:
            // 8.0 inches at 72 DPI (`ESC n` extended graphics pitch).
            targetWidth = 576
            targetDPI = 72
        case .imageWriterLQ:
            // ~6.67 inches at 216 DPI (`ESC C` 24-pin graphics).
            targetWidth = 1440
            targetDPI = 216
        case .deskWriter:
            // 8.0 inches at 150 DPI PCL3 raster.
            targetWidth = 1200
            targetDPI = 150
        case .laserWriter, .styleWriter: // Not raster printers
            targetWidth = 1200
            targetDPI = 150
        }

        // A picture has no paper size, so fit it on a Letter page with half an inch free above and below.
        let isPicture = format == .png || format == .jpeg
        let targetHeight = isPicture ? targetDPI * 10 : .max

        // Convert each page before decoding the next, so only one full-size page is in memory.
        var combined = Data()
        var pageCount = 0
        try forEachPage(documentData: documentData, format: format, dpi: targetDPI) { page in
            let scaled = page.reduced(maxWidth: targetWidth, maxHeight: targetHeight, dpi: targetDPI)
            let dithered = floydSteinbergDither(scaled, colorMode: colorMode)
            let encoded: Data
            switch targetPrinterType {
            case .imageWriterII:
                encoded = VintagePrinterEncoder.encodeImageForImageWriterII(
                    dithered,
                    colorMode: colorMode,
                    pitch: .extended72
                )
            case .imageWriterLQ:
                encoded = VintagePrinterEncoder.encodeImageForImageWriterLQ(
                    dithered,
                    colorMode: colorMode
                )
            case .deskWriter:
                encoded = VintagePrinterEncoder.encodeImageForDeskWriter(
                    dithered,
                    colorMode: colorMode ? .kcmy : .monochrome,
                    compression: .tiffPackBits,
                    dpi: targetDPI
                )
            case .laserWriter, .styleWriter: // Not raster printers
                encoded = encodePagesAsPostScript([dithered], title: "AirPrint", colorMode: colorMode)
            }
            combined.append(encoded)
            pageCount += 1
            try checkWireSize(combined.count)
        }

        return AirPrintRenderedJob(
            wireData: combined,
            sourceFormat: format,
            pageCount: pageCount,
            summary: "\(format.rawValue) (\(pageCount)p) -> \(targetPrinterType.displayName)\(colorMode ? " Color" : "")"
        )
    }

    // MARK: - StyleWriter shared by a Mac

    /// Makes a print file. The Mac that shares the printer scales and dithers, so pages keep their grays and colors.
    private static func renderForStyleWriter(
        documentData: Data,
        format: AirPrintDocumentFormat,
        title: String,
        colorMode: Bool
    ) throws -> AirPrintRenderedJob {
        var file = StyleWriterPrintFile()
        if format == .plainText {
            file.appendText(String(data: documentData, encoding: .utf8) ?? String(decoding: documentData, as: UTF8.self))
        } else {
            // A picture has no paper size, so it goes to the top left of the printable area.
            let isSheet = format != .png && format != .jpeg
            var size = 0
            try forEachPage(documentData: documentData, format: format, dpi: StyleWriterPrintFile.imageDPI) { page in
                file.appendImage(page, isSheet: isSheet, color: colorMode)
                size += file.pages.last?.count ?? 0
                try checkWireSize(size)
            }
        }
        let printer = ClassicPrinterType.styleWriter.displayName
        return AirPrintRenderedJob(
            wireData: file.job(title: title),
            sourceFormat: format,
            pageCount: file.pages.count,
            summary: "\(format.rawValue) (\(file.pages.count)p) -> \(printer)\(colorMode ? " Color" : "")"
        )
    }

    // MARK: - Raster Decoding Helpers

    /// Reject a job whose converted output grows past `maxWireBytes`.
    private static func checkWireSize(_ size: Int) throws {
        guard size <= maxWireBytes else {
            throw AirPrintRenderError.rasterDecodeFailed("Converted print job is too large")
        }
    }

    /// Decode or rasterize `documentData` and hand its pages to `onPage` one at a time.
    ///
    /// Throws when the document has no page, exceeds `pageLimits`, or the job was cancelled.
    private static func forEachPage(
        documentData: Data,
        format: AirPrintDocumentFormat,
        dpi: Int,
        onPage: (RasterPage) throws -> Void
    ) throws {
        var pageCount = 0
        func deliver(_ page: RasterPage) throws {
            #if !os(WASI)
            try PrintToolRunner.checkCancellation()
            #endif
            try onPage(page)
            pageCount += 1
        }

        switch format {
        case .urf, .pwgRaster:
            do {
                if format == .urf {
                    try AppleURFCodec.decode(documentData, limits: pageLimits, onPage: deliver)
                } else {
                    try PWGRasterCodec.decode(documentData, limits: pageLimits, onPage: deliver)
                }
            } catch let error as AirPrintRasterError {
                throw AirPrintRenderError.rasterDecodeFailed(String(describing: error))
            }
            guard pageCount > 0 else {
                throw AirPrintRenderError.rasterDecodeFailed("\(format.rawValue) stream had 0 pages")
            }

        case .png:
            guard let decoded = try? MacPNGDecoder.decode(documentData) else {
                throw AirPrintRenderError.rasterDecodeFailed("Invalid PNG image")
            }
            try deliver(rasterPage(from: decoded, dpi: 150))

        case .jpeg:
            #if canImport(ImageIO) && canImport(CoreGraphics)
            if let page = decodeImageViaImageIO(documentData) {
                try deliver(page)
                return
            }
            #endif
            throw AirPrintRenderError.rasterDecodeFailed("JPEG decoding unavailable on this platform")

        case .pdf, .postscript:
            #if !os(WASI)
            #if canImport(CoreGraphics)
            if format == .pdf {
                try rasterizePDFViaCoreGraphics(documentData, dpi: dpi, onPage: deliver)
            }
            #endif
            if pageCount == 0 {
                // Linux and fallback: `gs -sDEVICE=png16m` or `pdftoppm -png`.
                try rasterizeViaExternalPNGTool(
                    data: documentData,
                    ext: format == .pdf ? "pdf" : "ps",
                    dpi: dpi,
                    onPage: deliver
                )
            }
            #endif
            guard pageCount > 0 else {
                throw AirPrintRenderError.pdfRenderingUnavailable
            }

        case .plainText, .unknown:
            throw AirPrintRenderError.unsupportedDocumentFormat(format.rawValue)
        }
    }

    /// Wrap a decoded PNG as a page of `dpi` dots per inch.
    private static func rasterPage(from image: DecodedPNGImage, dpi: Int) -> RasterPage {
        var page = RasterPage(width: image.width, height: image.height, dpiX: dpi, dpiY: dpi)
        page.rgba = image.rgba
        // Paper is white: blend transparent areas, whose hidden color is usually black, onto it.
        for i in stride(from: 0, to: page.rgba.count - 3, by: 4) where page.rgba[i + 3] != 255 {
            let alpha = Int(page.rgba[i + 3])
            for channel in i..<(i + 3) {
                page.rgba[channel] = UInt8((Int(page.rgba[channel]) * alpha + 255 * (255 - alpha) + 127) / 255)
            }
            page.rgba[i + 3] = 255
        }
        page.hasInk = true
        return page
    }

    // MARK: - Pure-Swift PostScript Raster Encoder (DSC 2.0 + Level 1/2 `image` / `colorimage`)

    /// Encode one or more RGBA ``RasterPage`` values into a PostScript DSC 2.0 document
    /// (*Inside AppleTalk* Ch. 14; *PostScript Language Reference Manual* §4.10).
    ///
    /// - Monochrome (`colorMode == false`): emits universal PostScript Level 1 1-bit
    ///   Floyd-Steinberg dithered `image` with `readhexstring` — compatible with every
    ///   Apple LaserWriter from the 1985 original LaserWriter through LaserWriter 8500 and
    ///   compact over LocalTalk.
    /// - Color (`colorMode == true`): emits PostScript Level 2 24-bit RGB `colorimage`
    ///   with `readhexstring`.
    public static func encodePagesAsPostScript(
        _ pages: [RasterPage],
        title: String = "AirPrint Job",
        colorMode: Bool = false
    ) -> Data {
        var body = Data()
        var paper = PostScriptPaper.letter
        for (index, page) in pages.enumerated() {
            appendPostScriptPage(page, number: index + 1, colorMode: colorMode, paper: &paper, to: &body)
        }
        return postScriptDocument(title: title, pageCount: pages.count, body: body)
    }

    /// Encode the pages that `producePages` delivers, without keeping the rasters in memory.
    private static func encodePostScript(
        title: String,
        colorMode: Bool,
        producePages: ((RasterPage) throws -> Void) throws -> Void
    ) throws -> (data: Data, pageCount: Int) {
        var body = Data()
        var pageCount = 0
        var paper = PostScriptPaper.letter
        try producePages { page in
            pageCount += 1
            appendPostScriptPage(page, number: pageCount, colorMode: colorMode, paper: &paper, to: &body)
            try checkWireSize(body.count)
        }
        return (postScriptDocument(title: title, pageCount: pageCount, body: body), pageCount)
    }

    /// Wrap encoded page descriptions in the DSC 2.0 header and trailer.
    private static func postScriptDocument(title: String, pageCount: Int, body: Data) -> Data {
        let escapedTitle = escapePostScriptLiteral(title)
        let header = """
        %!PS-Adobe-2.0
        %%Title: (\(escapedTitle))
        %%Creator: AfterTalk AirPrint Bridge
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
            let dithered = floydSteinbergDither(page, colorMode: false)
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

    // MARK: - Pure-Swift Floyd-Steinberg Dithering

    /// Pure-Swift Floyd-Steinberg error-diffusion dithering (monochrome or 3-channel RGB -> 1-bit-per-channel
    /// primaries matching ImageWriter CMYK ribbon & HP DeskWriter PCL3 ink thresholds).
    public static func floydSteinbergDither(_ page: RasterPage, colorMode: Bool) -> RasterPage {
        let w = page.width
        let h = page.height
        var out = RasterPage(width: w, height: h, dpiX: page.dpiX, dpiY: page.dpiY)

        if !colorMode {
            var err = [Float](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    let idx = (y * w + x) * 4
                    let r = Int(page.rgba[idx]) * 299
                    let g = Int(page.rgba[idx + 1]) * 587
                    let b = Int(page.rgba[idx + 2]) * 114
                    err[y * w + x] = Float(r + g + b) / 1000.0
                }
            }
            for y in 0..<h {
                for x in 0..<w {
                    let p = y * w + x
                    let oldVal = err[p]
                    let newVal: Float = oldVal < 128.0 ? 0.0 : 255.0
                    let qErr = oldVal - newVal
                    let c = UInt8(newVal)
                    out.setPixel(x: x, y: y, color: RasterColor(r: c, g: c, b: c), markInk: c == 0)

                    // Floyd-Steinberg kernel: 7/16 right, 3/16 bottom-left, 5/16 bottom, 1/16 bottom-right.
                    if x + 1 < w { err[p + 1] += qErr * (7.0 / 16.0) }
                    if y + 1 < h {
                        if x > 0 { err[p + w - 1] += qErr * (3.0 / 16.0) }
                        err[p + w] += qErr * (5.0 / 16.0)
                        if x + 1 < w { err[p + w + 1] += qErr * (1.0 / 16.0) }
                    }
                }
            }
            return out
        }

        // Color Floyd-Steinberg per RGB channel (quantized to 0 or 255 for 4-color ribbon/CMYK separation).
        var rBuf = [Float](repeating: 255, count: w * h)
        var gBuf = [Float](repeating: 255, count: w * h)
        var bBuf = [Float](repeating: 255, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let p = y * w + x
                let idx = p * 4
                rBuf[p] = Float(page.rgba[idx])
                gBuf[p] = Float(page.rgba[idx + 1])
                bBuf[p] = Float(page.rgba[idx + 2])
            }
        }
        for y in 0..<h {
            for x in 0..<w {
                let p = y * w + x
                let oldR = rBuf[p], oldG = gBuf[p], oldB = bBuf[p]
                let newR: Float = oldR < 128.0 ? 0.0 : 255.0
                let newG: Float = oldG < 128.0 ? 0.0 : 255.0
                let newB: Float = oldB < 128.0 ? 0.0 : 255.0
                let eR = oldR - newR, eG = oldG - newG, eB = oldB - newB
                out.setPixel(
                    x: x,
                    y: y,
                    color: RasterColor(r: UInt8(newR), g: UInt8(newG), b: UInt8(newB)),
                    markInk: newR == 0 || newG == 0 || newB == 0
                )
                func spread(_ idx: Int, _ weight: Float) {
                    rBuf[idx] += eR * weight
                    gBuf[idx] += eG * weight
                    bBuf[idx] += eB * weight
                }
                if x + 1 < w { spread(p + 1, 7.0 / 16.0) }
                if y + 1 < h {
                    if x > 0 { spread(p + w - 1, 3.0 / 16.0) }
                    spread(p + w, 5.0 / 16.0)
                    if x + 1 < w { spread(p + w + 1, 1.0 / 16.0) }
                }
            }
        }
        return out
    }

    // MARK: - Platform PDF / PostScript / Image Rasterization Helpers

    #if !os(WASI)
    private static func convertPDFDataToPostScriptViaTools(_ pdfData: Data) -> Data? {
        guard let workDir = try? PrintToolRunner.makePrivateTemporaryDirectory() else { return nil }
        defer { try? FileManager.default.removeItem(at: workDir) }
        let inputURL = workDir.appendingPathComponent("input.pdf")
        guard (try? pdfData.write(to: inputURL)) != nil else { return nil }
        return try? PrintOutputBackend.preparePostScript(from: inputURL)
    }

    #if canImport(CoreGraphics)
    /// Rasterize a PDF with CoreGraphics, one page at a time. Delivers nothing when the
    /// document cannot be opened.
    private static func rasterizePDFViaCoreGraphics(
        _ pdfData: Data,
        dpi: Int,
        onPage: (RasterPage) throws -> Void
    ) throws {
        guard let provider = CGDataProvider(data: pdfData as CFData),
              let doc = CGPDFDocument(provider),
              doc.numberOfPages > 0 else { return }
        guard doc.numberOfPages <= pageLimits.maxPages else {
            throw AirPrintRenderError.rasterDecodeFailed("PDF has more than \(pageLimits.maxPages) pages")
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let scale = CGFloat(dpi) / 72.0
        for pageIndex in 1...doc.numberOfPages {
            guard let pdfPage = doc.page(at: pageIndex) else { continue }
            // The MediaBox (ISO 32000-1 §7.7.3.3) comes from the document: clamp it before
            // converting to Int, which traps on NaN, infinity and out-of-range values.
            let mediaBox = pdfPage.getBoxRect(.mediaBox)
            guard mediaBox.origin.x.isFinite, mediaBox.origin.y.isFinite,
                  mediaBox.width.isFinite, mediaBox.height.isFinite else { continue }
            let width = Int(max(1, min(4096, (mediaBox.width * scale).rounded())))
            let height = Int(max(1, min(5600, (mediaBox.height * scale).rounded())))
            var page = RasterPage(width: width, height: height, dpiX: dpi, dpiY: dpi)
            let ok: Bool = unsafe withMutableBytes(&page.rgba) { buf in
                guard let base = buf.baseAddress,
                      let ctx = unsafe CGContext(
                        data: base,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: width * 4,
                        space: colorSpace,
                        bitmapInfo: bitmapInfo
                      ) else { return false }
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                ctx.scaleBy(x: CGFloat(width) / max(1, mediaBox.width), y: CGFloat(height) / max(1, mediaBox.height))
                ctx.translateBy(x: -mediaBox.origin.x, y: -mediaBox.origin.y)
                ctx.drawPDFPage(pdfPage)
                return true
            }
            if ok {
                page.hasInk = true
                try onPage(page)
            }
        }
    }
    #endif

    /// Rasterize a PDF or PostScript file with Ghostscript, or a PDF with Poppler, and deliver
    /// its pages one at a time. Delivers nothing when no tool is installed or none succeeded.
    private static func rasterizeViaExternalPNGTool(
        data: Data,
        ext: String,
        dpi: Int,
        onPage: (RasterPage) throws -> Void
    ) throws {
        guard let workDir = try? PrintToolRunner.makePrivateTemporaryDirectory() else { return }
        defer { try? FileManager.default.removeItem(at: workDir) }
        let inputURL = workDir.appendingPathComponent("input.\(ext)")
        guard (try? data.write(to: inputURL)) != nil else { return }

        /// Run one converter that writes PNG pages into its own directory.
        func convert(with tool: String, arguments: (URL) -> [String]) throws -> [URL] {
            guard let executable = SubprocessRunner.findExecutable(tool) else { return [] }
            let outputDir = workDir.appendingPathComponent(tool, isDirectory: true)
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: false)
            let result = SubprocessRunner.run(
                executablePath: executable,
                arguments: arguments(outputDir),
                outputPath: outputDir.path
            )
            try PrintToolRunner.checkCancellation()
            if result.stopReason != nil {
                throw AirPrintRenderError.rasterDecodeFailed("\(tool) did not finish within its time and size limits")
            }
            guard result.succeeded else { return [] }
            // Page numbers are zero-padded by both tools, so names sort in page order.
            return try FileManager.default.contentsOfDirectory(atPath: outputDir.path)
                .filter { $0.hasSuffix(".png") }
                .sorted()
                .map { outputDir.appendingPathComponent($0) }
        }

        var pageFiles = try convert(with: "gs") { outputDir in
            [
                "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER",
                "-r\(dpi)",
                "-sDEVICE=png16m",
                "-sOutputFile=\(PrintToolRunner.ghostscriptOutputPath(outputDir.path))/page-%06d.png",
                inputURL.path,
            ]
        }
        if pageFiles.isEmpty, ext == "pdf" {
            pageFiles = try convert(with: "pdftoppm") { outputDir in
                ["-png", "-r", "\(dpi)", inputURL.path, outputDir.appendingPathComponent("page").path]
            }
        }
        guard pageFiles.count <= pageLimits.maxPages else {
            throw AirPrintRenderError.rasterDecodeFailed("Document has more than \(pageLimits.maxPages) pages")
        }
        for url in pageFiles {
            let png = try Data(contentsOf: url)
            let decoded: DecodedPNGImage
            do {
                // The default limit stops at 19 inches for 216 dpi.
                decoded = try MacPNGDecoder.decode(png, maxDimension: 8_192)
            } catch {
                throw AirPrintRenderError.rasterDecodeFailed("Page \(url.lastPathComponent): \(error)")
            }
            try onPage(rasterPage(from: decoded, dpi: dpi))
        }
    }

    #if canImport(ImageIO) && canImport(CoreGraphics)
    private static func decodeImageViaImageIO(_ data: Data) -> RasterPage? {
        // Check the declared size before decoding: a small JPEG can describe a huge image.
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let declaredWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.int64Value,
              let declaredHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.int64Value,
              (1...Int64(AppleURFCodec.maxPixelsPerPage)).contains(declaredWidth),
              (1...Int64(AppleURFCodec.maxPixelsPerPage)).contains(declaredHeight),
              declaredWidth * declaredHeight <= Int64(AppleURFCodec.maxPixelsPerPage),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }
        var page = RasterPage(width: w, height: h, dpiX: 150, dpiY: 150)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ok: Bool = unsafe withMutableBytes(&page.rgba) { buf in
            guard let base = buf.baseAddress,
                  let ctx = unsafe CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return false }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        if ok {
            page.hasInk = true
            return page
        }
        return nil
    }
    #endif

    #if canImport(CoreGraphics)
    @unsafe
    private static func withMutableBytes<R>(
        _ array: inout [UInt8],
        _ body: (UnsafeMutableRawBufferPointer) throws -> R
    ) rethrows -> R {
        #if compiler(>=6.4)
        return try array.withUnsafeMutableBytes { raw in
            try unsafe body(raw)
        }
        #else
        return try unsafe array.withUnsafeMutableBytes { raw in
            try unsafe body(raw)
        }
        #endif
    }
    #endif

    #endif

    private static func escapePostScriptLiteral(_ string: String) -> String {
        var out = ""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "(": out += "\\("
            case ")": out += "\\)"
            default:
                if scalar.value >= 0x20 && scalar.value < 0x7F {
                    out.unicodeScalars.append(scalar)
                } else {
                    out.append("?")
                }
            }
        }
        return out
    }

    private static func formatPSDouble(_ value: Double) -> String {
        let scaled = Int((value * 100.0).rounded())
        let whole = scaled / 100
        let frac = abs(scaled % 100)
        return "\(whole).\(frac < 10 ? "0" : "")\(frac)"
    }
}
