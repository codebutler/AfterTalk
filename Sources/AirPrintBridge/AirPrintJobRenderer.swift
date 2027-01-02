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
    /// Number of pages, or 0 if it isn't known: PostScript need not say it, and a printer breaks plain text into pages
    /// by itself.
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
    /// Most pixels of one page at the printer's resolution: a sheet of 8 x 22 inches at the 360 dpi of an EPSON Stylus.
    /// An AirPrint page of a few bytes can claim to be many feet long.
    private static let maxPagePixels = 2_880 * 7_920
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
        case .styleWriter, .epsonShared, .canonShared, .laserWriter300:
            return try renderForSharedPrinter(
                targetPrinterType,
                documentData: documentData,
                format: format,
                title: title,
                colorMode: colorMode
            )
        case .imageWriterII, .imageWriterLQ, .deskWriter, .epsonStylus, .colorStyleWriter4500, .colorStyleWriter6500:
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
                pageCount: PostScriptMetadata.parse(documentData).pages ?? 0,
                summary: "PostScript passthrough (\(documentData.count) B)"
            )

        case .plainText:
            let text = String(data: documentData, encoding: .utf8)
                ?? String(decoding: documentData, as: UTF8.self)
            let ps = try PrintOutputBackend.wrapPlainTextAsPostScript(text, title: title)
            return AirPrintRenderedJob(
                wireData: ps,
                sourceFormat: .plainText,
                pageCount: PostScriptMetadata.parse(ps).pages ?? 0,
                summary: "Plain text -> PostScript DSC 2.0"
            )

        case .pdf:
            #if !os(WASI)
            // Prefer vector PDF -> PostScript Level 2 when `gs` or `pdftops` is installed.
            if let vectorPS = convertPDFDataToPostScriptViaTools(documentData) {
                return AirPrintRenderedJob(
                    wireData: vectorPS,
                    sourceFormat: .pdf,
                    pageCount: PostScriptMetadata.parse(vectorPS).pages ?? 0,
                    summary: "PDF -> PostScript Level 2"
                )
            }
            // Zero-dependency fallback on macOS: rasterize PDF via CoreGraphics -> PostScript image.
            let ps = try PostScriptPageEncoder.encode(title: title, color: colorMode, checkSize: checkWireSize) { onPage in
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
            let ps = try PostScriptPageEncoder.encode(title: title, color: colorMode, checkSize: checkWireSize) { onPage in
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
            case .deskWriter, .colorStyleWriter4500, .colorStyleWriter6500:
                wire = VintagePrinterEncoder.encodeTextForDeskWriter(text)
            case .epsonStylus:
                wire = ESCP2Encoder.encodeText(text)
            case .laserWriter, .styleWriter, .epsonShared, .canonShared, .laserWriter300: // Not raster printers
                wire = try PrintOutputBackend.wrapPlainTextAsPostScript(text)
            }
            return AirPrintRenderedJob(
                wireData: wire,
                sourceFormat: .plainText,
                pageCount: 0,
                summary: "Plain text -> \(targetPrinterType.displayName)"
            )
        }

        let area = targetPrinterType.printableArea
        // A picture has no paper size, so it must also fit on one page.
        let isPicture = format == .png || format == .jpeg
        // A sheet loses the edges that the printer can't reach. At the bottom, rows beyond them would move on to the
        // next sheet.
        func paper(for page: RasterPage) -> PCLPaper? {
            // A landscape page is on its side: its long edge names the paper.
            isPicture ? nil : PCLPaper(
                holding: max(Double(page.height) / Double(page.dpiY), Double(page.width) / Double(page.dpiX))
            )
        }
        func height(of page: RasterPage) -> Int {
            if isPicture { return area.height }
            guard let edges = targetPrinterType.sheetEdges(color: colorMode) else { return .max }
            // A page shorter than Letter paper, such as a label, goes on a Letter sheet and keeps its size.
            guard targetPrinterType == .epsonStylus else {
                return Int((paper(for: page) ?? .letter).height * Double(area.dpi)) - edges
            }
            let sheet = max(11 * area.dpi, page.height * area.dpi / page.dpiY)
            let rows = sheet - edges
            // Whole bands, so that the last one doesn't reach past the edge either.
            return rows / ESCP2Encoder.bandHeight * ESCP2Encoder.bandHeight
        }

        // Convert each page before decoding the next, so only one full-size page is in memory.
        var combined = Data()
        var pageCount = 0
        try forEachPage(documentData: documentData, format: format, dpi: area.dpi) { page in
            let scaled = page.sized(
                maxWidth: area.width, maxHeight: min(height(of: page), maxPagePixels / area.width), dpi: area.dpi
            )
            let dithered = scaled.dithered(color: colorMode)
            let encoded: Data
            switch targetPrinterType {
            case .imageWriterII:
                encoded = VintagePrinterEncoder.encodeImageForImageWriterII(
                    dithered,
                    colorMode: colorMode,
                    pitch: .extended72,
                    paper: paper(for: page)
                )
            case .imageWriterLQ:
                encoded = VintagePrinterEncoder.encodeImageForImageWriterLQ(
                    dithered,
                    colorMode: colorMode,
                    paper: paper(for: page)
                )
            case .colorStyleWriter4500:
                encoded = VintagePrinterEncoder.encodeImageForColorStyleWriter4500(
                    dithered, color: colorMode, paper: paper(for: page)
                )
            case .colorStyleWriter6500:
                encoded = VintagePrinterEncoder.encodeImageForColorStyleWriter6500(
                    dithered, color: colorMode, paper: paper(for: page)
                )
            case .deskWriter:
                encoded = VintagePrinterEncoder.encodeImageForDeskWriter(
                    dithered,
                    colorMode: colorMode ? .cmy : .monochrome,
                    compression: .tiffPackBits,
                    dpi: area.dpi,
                    setup: VintagePrinterEncoder.pageSetup(paper(for: page))
                )
            case .epsonStylus:
                encoded = ESCP2Encoder.encodeImage(dithered, color: colorMode)
            case .laserWriter, .styleWriter, .epsonShared, .canonShared, .laserWriter300: // Not raster printers
                encoded = PostScriptPageEncoder.encode([dithered], title: "AirPrint", color: colorMode)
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

    // MARK: - StyleWriter or LaserWriter 300 shared by a Mac

    /// Makes a print file. The Mac that shares the printer scales and dithers, so pages keep their grays and colors.
    private static func renderForSharedPrinter(
        _ printer: ClassicPrinterType,
        documentData: Data,
        format: AirPrintDocumentFormat,
        title: String,
        colorMode: Bool
    ) throws -> AirPrintRenderedJob {
        let model = StyleWriterPrintFile.Model(printer) ?? .styleWriter
        var file = StyleWriterPrintFile(for: model)
        if format == .plainText {
            try file.appendText(String(data: documentData, encoding: .utf8) ?? String(decoding: documentData, as: UTF8.self))
        } else {
            // A picture has no paper size, so it goes to the top left of the printable area.
            let isSheet = format != .png && format != .jpeg
            var size = 0
            let dpi = model.imageDPI(color: colorMode)
            try forEachPage(documentData: documentData, format: format, dpi: dpi) { page in
                try file.appendImage(page, isSheet: isSheet, color: colorMode)
                size += file.pages.last?.count ?? 0
                try checkWireSize(size)
            }
        }
        return AirPrintRenderedJob(
            wireData: file.job(title: title),
            sourceFormat: format,
            pageCount: file.pages.count,
            summary: "\(format.rawValue) (\(file.pages.count)p) -> \(printer.displayName)\(colorMode ? " Color" : "")"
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
            try deliver(RasterPage(onPaper: decoded, dpi: 150))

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
    static func rasterizePDFViaCoreGraphics(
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
        for pageIndex in 1...doc.numberOfPages {
            guard let pdfPage = doc.page(at: pageIndex) else { continue }
            // The MediaBox (ISO 32000-1 §7.7.3.3) comes from the document: clamp it before
            // converting to Int, which traps on NaN, infinity and out-of-range values.
            let mediaBox = pdfPage.getBoxRect(.mediaBox)
            guard mediaBox.origin.x.isFinite, mediaBox.origin.y.isFinite,
                  mediaBox.width.isFinite, mediaBox.height.isFinite else { continue }
            // `drawPDFPage` ignores the page's /Rotate entry (ISO 32000-1 §7.7.3.3), which scanners use for landscape
            // pages. It is clockwise and a multiple of 90.
            let turns = ((Int(pdfPage.rotationAngle) / 90) % 4 + 4) % 4
            let size = turns % 2 == 0 ? mediaBox.size : CGSize(width: mediaBox.height, height: mediaBox.width)
            // A page too large for the bitmap gets a lower resolution, the same in both directions to keep its shape.
            let fitting = min(4096 * 72 / max(1, size.width), 5600 * 72 / max(1, size.height))
            let pageDPI = max(1, min(dpi, Int(fitting)))
            let scale = CGFloat(pageDPI) / 72
            let width = Int(max(1, min(4096, (size.width * scale).rounded())))
            let height = Int(max(1, min(5600, (size.height * scale).rounded())))
            var page = RasterPage(width: width, height: height, dpiX: pageDPI, dpiY: pageDPI)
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
                ctx.scaleBy(x: CGFloat(width) / max(1, size.width), y: CGFloat(height) / max(1, size.height))
                switch turns {
                case 1: ctx.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: size.height))
                case 2: ctx.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: size.width, ty: size.height))
                case 3: ctx.concatenate(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: size.width, ty: 0))
                default: break
                }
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
        func convert(with tool: String, run: (URL) -> SubprocessRunner.Result?) throws -> [URL] {
            let outputDir = workDir.appendingPathComponent(tool, isDirectory: true)
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: false)
            guard let result = run(outputDir) else { return [] }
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
            PrintToolRunner.runGhostscript(
                arguments: [
                    "-r\(dpi)",
                    "-sDEVICE=png16m",
                    "-sOutputFile=\(PrintToolRunner.ghostscriptOutputPath(outputDir.path))/page-%06d.png",
                    inputURL.path,
                ],
                outputPath: outputDir.path
            )
        }
        if pageFiles.isEmpty, ext == "pdf" {
            pageFiles = try convert(with: "pdftoppm") { outputDir in
                SubprocessRunner.findExecutable("pdftoppm").map {
                    SubprocessRunner.run(
                        executablePath: $0,
                        arguments: ["-png", "-r", "\(dpi)", inputURL.path, outputDir.appendingPathComponent("page").path],
                        outputPath: outputDir.path
                    )
                }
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
            try onPage(RasterPage(onPaper: decoded, dpi: dpi))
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
              let cgImage = uprightImage(from: source) else {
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
}
