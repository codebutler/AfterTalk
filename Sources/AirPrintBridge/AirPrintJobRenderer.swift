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
import Dispatch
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
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let rendered = try render(
                        documentData: documentData,
                        declaredMimeType: declaredMimeType,
                        title: title,
                        targetPrinterType: targetPrinterType,
                        colorMode: colorMode
                    )
                    continuation.resume(returning: rendered)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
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
        case .imageWriterII, .imageWriterLQ, .deskWriter, .styleWriter:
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
            if let pages = rasterizePDFData(documentData, dpi: 150), !pages.isEmpty {
                let ps = encodePagesAsPostScript(pages, title: title, colorMode: colorMode)
                return AirPrintRenderedJob(
                    wireData: ps,
                    sourceFormat: .pdf,
                    pageCount: pages.count,
                    summary: "PDF (\(pages.count)p) -> PostScript raster"
                )
            }
            #endif
            throw AirPrintRenderError.pdfRenderingUnavailable

        case .urf, .pwgRaster, .png, .jpeg:
            let pages = try decodeRasterPages(documentData: documentData, format: format)
            let ps = encodePagesAsPostScript(pages, title: title, colorMode: colorMode)
            return AirPrintRenderedJob(
                wireData: ps,
                sourceFormat: format,
                pageCount: pages.count,
                summary: "\(format.rawValue) (\(pages.count)p) -> PostScript"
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
            case .deskWriter, .styleWriter:
                wire = VintagePrinterEncoder.encodeTextForDeskWriter(text)
            case .laserWriter:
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
        case .deskWriter, .styleWriter:
            // 8.0 inches at 150 DPI PCL3 raster.
            targetWidth = 1200
            targetDPI = 150
        case .laserWriter:
            targetWidth = 1200
            targetDPI = 150
        }

        let pages: [RasterPage]
        switch format {
        case .urf, .pwgRaster, .png, .jpeg:
            pages = try decodeRasterPages(documentData: documentData, format: format)
        case .pdf:
            #if !os(WASI)
            guard let rendered = rasterizePDFData(documentData, dpi: targetDPI), !rendered.isEmpty else {
                throw AirPrintRenderError.pdfRenderingUnavailable
            }
            pages = rendered
            #else
            throw AirPrintRenderError.pdfRenderingUnavailable
            #endif
        case .postscript:
            #if !os(WASI)
            guard let rendered = rasterizePostScriptData(documentData, dpi: targetDPI), !rendered.isEmpty else {
                throw AirPrintRenderError.pdfRenderingUnavailable
            }
            pages = rendered
            #else
            throw AirPrintRenderError.pdfRenderingUnavailable
            #endif
        case .plainText, .unknown:
            throw AirPrintRenderError.unsupportedDocumentFormat(format.rawValue)
        }

        var combined = Data()
        for page in pages {
            let scaled = resamplePage(page, maxWidth: targetWidth, targetDPI: targetDPI)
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
            case .deskWriter, .styleWriter:
                encoded = VintagePrinterEncoder.encodeImageForDeskWriter(
                    dithered,
                    colorMode: colorMode ? .kcmy : .monochrome,
                    compression: .tiffPackBits,
                    dpi: targetDPI
                )
            case .laserWriter:
                encoded = encodePagesAsPostScript([dithered], title: "AirPrint", colorMode: colorMode)
            }
            combined.append(encoded)
        }

        return AirPrintRenderedJob(
            wireData: combined,
            sourceFormat: format,
            pageCount: pages.count,
            summary: "\(format.rawValue) (\(pages.count)p) -> \(targetPrinterType.displayName)\(colorMode ? " Color" : "")"
        )
    }

    // MARK: - Raster Decoding Helpers

    private static func decodeRasterPages(
        documentData: Data,
        format: AirPrintDocumentFormat
    ) throws -> [RasterPage] {
        switch format {
        case .urf:
            do {
                let pages = try AppleURFCodec.decode(documentData)
                guard !pages.isEmpty else { throw AirPrintRenderError.rasterDecodeFailed("URF stream had 0 pages") }
                return pages
            } catch let err as AirPrintRenderError {
                throw err
            } catch {
                throw AirPrintRenderError.rasterDecodeFailed(String(describing: error))
            }

        case .pwgRaster:
            do {
                let pages = try PWGRasterCodec.decode(documentData)
                guard !pages.isEmpty else { throw AirPrintRenderError.rasterDecodeFailed("PWG-Raster stream had 0 pages") }
                return pages
            } catch let err as AirPrintRenderError {
                throw err
            } catch {
                throw AirPrintRenderError.rasterDecodeFailed(String(describing: error))
            }

        case .png:
            if let decoded = try? MacPNGDecoder.decode(documentData) {
                var page = RasterPage(width: decoded.width, height: decoded.height, dpiX: 150, dpiY: 150)
                page.rgba = decoded.rgba
                page.hasInk = true
                return [page]
            }
            throw AirPrintRenderError.rasterDecodeFailed("Invalid PNG image")

        case .jpeg:
            #if canImport(ImageIO) && canImport(CoreGraphics)
            if let page = decodeImageViaImageIO(documentData) {
                return [page]
            }
            #endif
            throw AirPrintRenderError.rasterDecodeFailed("JPEG decoding unavailable on this platform")

        default:
            throw AirPrintRenderError.unsupportedDocumentFormat(format.rawValue)
        }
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
        let escapedTitle = escapePostScriptLiteral(title)
        var out = Data()
        let header = """
        %!PS-Adobe-2.0
        %%Title: (\(escapedTitle))
        %%Creator: AfterTalk AirPrint Bridge
        %%Pages: \(pages.count)
        %%EndComments

        """
        out.append(contentsOf: header.utf8)

        let hexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)

        for (index, rawPage) in pages.enumerated() {
            let pageNum = index + 1
            // Compute original physical page size in PostScript points (1/72 inch) BEFORE
            // pixel downsampling so 300-DPI AirPrint URF/PWG-Raster US Letter pages
            // (2550x3300 @ 300 DPI = 612x792 pt) stay full-size on the LaserWriter page
            // rather than shrinking proportionally with the pixel width cap
            // (PostScript Language Reference Manual, 2nd Ed., §4.10).
            let rawPtW = rawPage.widthPoints
            let rawPtH = rawPage.heightPoints
            let scale = min(1.0, min(612.0 / max(1.0, rawPtW), 792.0 / max(1.0, rawPtH)))
            let drawW = rawPtW * scale
            let drawH = rawPtH * scale
            let originX = (612.0 - drawW) * 0.5
            let originY = (792.0 - drawH) * 0.5

            // Cap LaserWriter raster width to 1200px (mono) or 600px (color) to keep AppleTalk PAP transfer fast,
            // scaling the resampled page's effective DPI proportionally to preserve physical dimensions.
            let maxW = colorMode ? 600 : 1200
            let page: RasterPage
            if rawPage.width > maxW {
                let effectiveDPI = max(1, Int((Double(rawPage.dpiX) * Double(maxW) / Double(rawPage.width)).rounded()))
                page = resamplePage(rawPage, maxWidth: maxW, targetDPI: effectiveDPI)
            } else {
                page = rawPage
            }

            if colorMode {
                let rowBytes = page.width * 3
                let preamble = """
                %%Page: \(pageNum) \(pageNum)
                gsave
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
                let preamble = """
                %%Page: \(pageNum) \(pageNum)
                gsave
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

        out.append(contentsOf: "%%Trailer\n%%EOF\n".utf8)
        return out
    }

    // MARK: - Pure-Swift Resampling & Floyd-Steinberg Dithering

    /// Area-averaged / bilinear downscale of `page` to fit within `maxWidth` while preserving aspect ratio.
    public static func resamplePage(_ page: RasterPage, maxWidth: Int, targetDPI: Int) -> RasterPage {
        guard page.width > maxWidth else {
            return page
        }
        let dstW = max(1, maxWidth)
        let dstH = max(1, Int((Double(page.height) * Double(dstW) / Double(page.width)).rounded()))
        var out = RasterPage(width: dstW, height: dstH, dpiX: targetDPI, dpiY: targetDPI)

        let scaleX = Double(page.width) / Double(dstW)
        let scaleY = Double(page.height) / Double(dstH)

        for dy in 0..<dstH {
            let y0 = Int(Double(dy) * scaleY)
            let y1 = min(page.height, max(y0 + 1, Int(Double(dy + 1) * scaleY)))
            for dx in 0..<dstW {
                let x0 = Int(Double(dx) * scaleX)
                let x1 = min(page.width, max(x0 + 1, Int(Double(dx + 1) * scaleX)))
                var sumR = 0, sumG = 0, sumB = 0, count = 0
                for sy in y0..<y1 {
                    let rowOff = sy * page.width
                    for sx in x0..<x1 {
                        let idx = (rowOff + sx) * 4
                        sumR += Int(page.rgba[idx])
                        sumG += Int(page.rgba[idx + 1])
                        sumB += Int(page.rgba[idx + 2])
                        count += 1
                    }
                }
                if count > 0 {
                    out.setPixel(
                        x: dx,
                        y: dy,
                        color: RasterColor(
                            r: UInt8(sumR / count),
                            g: UInt8(sumG / count),
                            b: UInt8(sumB / count)
                        )
                    )
                }
            }
        }
        return out
    }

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
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-airprint-\(UUID().uuidString).pdf")
        do {
            try pdfData.write(to: tempURL, options: .atomic)
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }
        return try? PrintOutputBackend.preparePostScript(from: tempURL)
    }

    private static func rasterizePDFData(_ pdfData: Data, dpi: Int) -> [RasterPage]? {
        #if canImport(CoreGraphics)
        if let provider = CGDataProvider(data: pdfData as CFData),
           let doc = CGPDFDocument(provider),
           doc.numberOfPages > 0 {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            var pages: [RasterPage] = []
            let scale = CGFloat(dpi) / 72.0
            for pageIndex in 1...doc.numberOfPages {
                guard let pdfPage = doc.page(at: pageIndex) else { continue }
                let mediaBox = pdfPage.getBoxRect(.mediaBox)
                let width = max(1, min(4096, Int((mediaBox.width * scale).rounded())))
                let height = max(1, min(5600, Int((mediaBox.height * scale).rounded())))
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
                    pages.append(page)
                }
            }
            if !pages.isEmpty {
                return pages
            }
        }
        #endif

        // Cross-platform Linux / fallback: `gs -sDEVICE=png16m` or `pdftoppm -png` decoded by MacPNGDecoder.
        return rasterizeViaExternalPNGTool(data: pdfData, ext: "pdf", dpi: dpi)
    }

    private static func rasterizePostScriptData(_ psData: Data, dpi: Int) -> [RasterPage]? {
        rasterizeViaExternalPNGTool(data: psData, ext: "ps", dpi: dpi)
    }

    private static func rasterizeViaExternalPNGTool(data: Data, ext: String, dpi: Int) -> [RasterPage]? {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-airprint-rast-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: workDir) }

        let inputURL = workDir.appendingPathComponent("input.\(ext)")
        do {
            try data.write(to: inputURL, options: .atomic)
        } catch {
            return nil
        }

        if let gs = findExecutable("gs") {
            let pattern = workDir.appendingPathComponent("page-%04d.png").path
            let status = runSubprocess(
                executablePath: gs,
                arguments: [
                    "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER",
                    "-r\(dpi)",
                    "-sDEVICE=png16m",
                    "-sOutputFile=\(pattern)",
                    inputURL.path,
                ]
            )
            if status == 0 {
                let pages = loadSortedPNGPages(in: workDir, dpi: dpi)
                if !pages.isEmpty { return pages }
            }
        }

        if ext == "pdf", let pdftoppm = findExecutable("pdftoppm") {
            let prefix = workDir.appendingPathComponent("page").path
            let status = runSubprocess(
                executablePath: pdftoppm,
                arguments: ["-png", "-r", "\(dpi)", inputURL.path, prefix]
            )
            if status == 0 {
                let pages = loadSortedPNGPages(in: workDir, dpi: dpi)
                if !pages.isEmpty { return pages }
            }
        }
        return nil
    }

    private static func loadSortedPNGPages(in dir: URL, dpi: Int) -> [RasterPage] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            return []
        }
        var pages: [RasterPage] = []
        for name in names.sorted() where name.lowercased().hasSuffix(".png") {
            let url = dir.appendingPathComponent(name)
            if let pngData = try? Data(contentsOf: url),
               let decoded = try? MacPNGDecoder.decode(pngData) {
                var page = RasterPage(width: decoded.width, height: decoded.height, dpiX: dpi, dpiY: dpi)
                page.rgba = decoded.rgba
                page.hasInk = true
                pages.append(page)
            }
        }
        return pages
    }

    #if canImport(ImageIO) && canImport(CoreGraphics)
    private static func decodeImageViaImageIO(_ data: Data) -> RasterPage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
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

    private static func findExecutable(_ name: String) -> String? {
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let candidate = "\(dir)/\(name)"
                if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        for dir in ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin", "/bin"] {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static func runSubprocess(executablePath: String, arguments: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -1
        }
    }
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
