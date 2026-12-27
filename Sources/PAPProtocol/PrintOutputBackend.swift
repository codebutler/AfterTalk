// PrintOutputBackend.swift
// PAPProtocol
//
// Host-side print output backends (save .ps, convert .ps -> .pdf, spool to CUPS)
// and client-side input preparation (.ps passthrough, .txt -> DSC 2.0 PostScript,
// .pdf -> .ps).
//
// Specification references:
// - Inside AppleTalk, Second Edition (1990), Chapter 14: Print Spooling Architecture,
//   Document Structuring Conventions (pp. 14-18 to 14-33) for `%!PS-Adobe-2.0` headers,
//   `%%Title:`, `%%Pages:`, `%%Page:`, `%%Trailer`, and `%%EOF` structure comments.
// - PostScript Language Reference Manual (Red Book): literal string syntax `(...)` and
//   backslash escaping (`\\`, `\(`, `\)`), plus standard Ctrl-D (`0x04`) job-end prefix.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import Dispatch
#if canImport(ImageIO) && canImport(CoreGraphics)
import ImageIO
import CoreGraphics
#endif
#endif

// MARK: - Output Configuration & Result

/// Host-side destination for print jobs received via PAP (*Inside AppleTalk*, Ch. 10)
/// or RFC 1179 LPR (`LPRServer`).
public enum PrintOutputMode: Equatable, Sendable {
    /// Save as PDF (for PostScript via host converter `pstopdf`/`gs`/`cupsfilter`, falling back to `.ps`;
    /// for ImageWriter II/LQ, DeskWriter PCL3, and decodable StyleWriter jobs via pure-Swift PDF 1.4 writer).
    case savePDF(directory: URL)
    /// Save rendered pages as pure-Swift PNG files (falls back to `.ps` for PostScript when no PNG rasterizer is available).
    case savePNG(directory: URL)
    /// Save raw PostScript `.ps` (or raw printer stream for non-PostScript printers) directly into `directory`.
    case savePostScript(directory: URL)
    /// Save raw printer spool bytes directly into `directory` using the printer's native extension (`.ps`, `.iw2`, `.iwlq`, `.pcl`, `.swraw`).
    case saveRaw(directory: URL)
    /// Spool job to a local CUPS printer queue via `lp -d <name>`.
    case cupsPrinter(name: String)
}

/// Optional rendering settings applied when decoding non-PostScript classic printer jobs.
public struct PrintProcessingOptions: Equatable, Sendable {
    /// Render classic continuous-form green-bar tractor-feed paper behind ImageWriter II / LQ output.
    public var greenBarPaper: Bool

    /// Create print processing options.
    public init(greenBarPaper: Bool = false) {
        self.greenBarPaper = greenBarPaper
    }
}

/// Summary of a completed host-side print output operation.
public struct PrintOutputResult: Equatable, Sendable {
    /// Saved file URL for `.savePDF` and `.savePostScript`, or `nil` for `.cupsPrinter`.
    public let outputURL: URL?
    /// Output format label (`"PDF"`, `"PostScript"`, or `"CUPS"`).
    public let format: String
    /// Concise human-readable status message suitable for CLI/GUI notifications.
    public let detail: String

    /// Create a print output result summary.
    public init(outputURL: URL?, format: String, detail: String) {
        self.outputURL = outputURL
        self.format = format
        self.detail = detail
    }
}

/// Errors thrown by ``PrintOutputBackend`` when saving, converting, or spooling print jobs.
public enum PrintBackendError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Host process/filesystem printing tools are unavailable on this platform (e.g. WASI).
    case unsupportedOnPlatform
    /// Target output directory could not be created.
    case directoryCreationFailed(String)
    /// Output PostScript/PDF file could not be written atomically.
    case writeFailed(String)
    /// Local CUPS `lp` command returned a non-zero exit status.
    case cupsSpoolFailed(String)
    /// Client-side input file could not be read from disk.
    case inputReadFailed(String)
    /// Neither Ghostscript (`gs`) nor Poppler (`pdftops`) is available to convert PDF to PostScript.
    case pdfConversionUnavailable

    /// Human-readable error message.
    public var description: String {
        switch self {
        case .unsupportedOnPlatform:
            return "Host print backend commands are not available on this platform."
        case .directoryCreationFailed(let detail):
            return "Could not create print output directory: \(detail)"
        case .writeFailed(let detail):
            return "Could not write print output file: \(detail)"
        case .cupsSpoolFailed(let detail):
            return "Could not spool job to CUPS printer: \(detail)"
        case .inputReadFailed(let detail):
            return "Could not read input file: \(detail)"
        case .pdfConversionUnavailable:
            return "Cannot convert PDF to PostScript (install Ghostscript 'gs' or Poppler 'pdftops')."
        }
    }
}

// MARK: - Print Output Backend

/// Dependency-injection abstraction for processing received print jobs into files or CUPS queues.
public protocol PrintJobOutputBackend: Sendable {
    /// Persist, convert, or spool `data` according to `mode`.
    func process(data: Data, title: String?, receivedAt: Date, mode: PrintOutputMode) throws -> PrintOutputResult
}

/// Default ``PrintJobOutputBackend`` implementation backed by the host filesystem and CLI print tools.
public struct SystemPrintOutputBackend: PrintJobOutputBackend {
    /// Create a system-backed print output backend.
    public init() {}

    /// Delegate job processing to ``PrintOutputBackend/process(data:title:receivedAt:mode:)``.
    public func process(data: Data, title: String?, receivedAt: Date, mode: PrintOutputMode) throws -> PrintOutputResult {
        try PrintOutputBackend.process(data: data, title: title, receivedAt: receivedAt, mode: mode)
    }
}

/// Stateless host-side print job output pipeline and client-side job preparation utilities.
public enum PrintOutputBackend {
    /// Handle a received AppleTalk PAP print job (*Inside AppleTalk*, Ch. 10) according to `mode`
    /// and the receiving virtual printer's ``ClassicPrinterType``, running any host conversion or
    /// CUPS spool subprocess (`pstopdf`, `gs`, `cupsfilter`, `lp`) off Swift's cooperative pool.
    public static func processAsync(
        job: PAPReceivedJob,
        mode: PrintOutputMode,
        options: PrintProcessingOptions = PrintProcessingOptions()
    ) async throws -> PrintOutputResult {
        try await processAsync(
            data: job.data,
            title: job.metadata.title,
            receivedAt: job.receivedAt,
            mode: mode,
            printerType: job.printerType,
            options: options
        )
    }

    /// Handle a received RFC 1179 LPR print job according to `mode`, running any host conversion
    /// or CUPS spool subprocess off Swift's cooperative thread pool.
    public static func processAsync(job: LPRReceivedJob, mode: PrintOutputMode) async throws -> PrintOutputResult {
        try await processAsync(data: job.data, title: job.title, receivedAt: job.receivedAt, mode: mode, printerType: .laserWriter)
    }

    /// Async wrapper over ``process(data:title:receivedAt:mode:printerType:options:)`` that runs
    /// blocking host CLI tools (`pstopdf`, `gs`, `cupsfilter`, `lp`) on a non-cooperative GCD queue.
    public static func processAsync(
        data: Data,
        title: String?,
        receivedAt: Date = Date(),
        mode: PrintOutputMode,
        printerType: ClassicPrinterType = .laserWriter,
        options: PrintProcessingOptions = PrintProcessingOptions()
    ) async throws -> PrintOutputResult {
        #if os(WASI)
        return try process(
            data: data,
            title: title,
            receivedAt: receivedAt,
            mode: mode,
            printerType: printerType,
            options: options
        )
        #else
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try process(
                        data: data,
                        title: title,
                        receivedAt: receivedAt,
                        mode: mode,
                        printerType: printerType,
                        options: options
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        #endif
    }

    /// Handle a received AppleTalk PAP print job (*Inside AppleTalk*, Ch. 10) according to `mode`
    /// and the receiving virtual printer's ``ClassicPrinterType``.
    public static func process(
        job: PAPReceivedJob,
        mode: PrintOutputMode,
        options: PrintProcessingOptions = PrintProcessingOptions()
    ) throws -> PrintOutputResult {
        try process(
            data: job.data,
            title: job.metadata.title,
            receivedAt: job.receivedAt,
            mode: mode,
            printerType: job.printerType,
            options: options
        )
    }

    /// Handle a received RFC 1179 LPR print job according to `mode`.
    public static func process(job: LPRReceivedJob, mode: PrintOutputMode) throws -> PrintOutputResult {
        try process(data: job.data, title: job.title, receivedAt: job.receivedAt, mode: mode, printerType: .laserWriter)
    }

    /// Handle raw received print data according to `mode`, `printerType`, and `options`.
    ///
    /// - For `.laserWriter`: runs the PostScript DSC/PDF/CUPS pipeline.
    /// - For `.imageWriterII` / `.imageWriterLQ`: decodes via ``ImageWriterDecoder`` into RGBA
    ///   pages and writes pure-Swift PDF 1.4, pure-Swift PNG, raw `.iw2`/`.iwlq`, or CUPS PDF.
    /// - For `.deskWriter`: decodes via ``PCL3Decoder`` into RGBA pages and writes pure-Swift PDF/PNG/raw/CUPS.
    /// - For `.styleWriter`: analyzes/decodes via ``StyleWriterDecoder``; renders decodable text/PCL3
    ///   to PDF/PNG/CUPS and preserves proprietary GrayShare/ColorShare binary streams losslessly as `.swraw`.
    public static func process(
        data: Data,
        title: String?,
        receivedAt: Date = Date(),
        mode: PrintOutputMode,
        printerType: ClassicPrinterType = .laserWriter,
        options: PrintProcessingOptions = PrintProcessingOptions()
    ) throws -> PrintOutputResult {
        #if os(WASI)
        throw PrintBackendError.unsupportedOnPlatform
        #else
        if printerType != .laserWriter {
            return try processClassicRasterJob(
                data: data,
                title: title,
                receivedAt: receivedAt,
                mode: mode,
                printerType: printerType,
                options: options
            )
        }

        let baseName = makeSafeBaseName(title: title, date: receivedAt)

        switch mode {
        case .savePostScript(let directory), .saveRaw(let directory):
            try ensureDirectory(directory)
            let psURL = uniqueFileURL(in: directory, baseName: baseName, ext: "ps")
            do {
                try data.write(to: psURL, options: .atomic)
            } catch {
                throw PrintBackendError.writeFailed(error.localizedDescription)
            }
            return PrintOutputResult(
                outputURL: psURL,
                format: "PostScript",
                detail: "Saved \(psURL.lastPathComponent)"
            )

        case .savePNG(let directory):
            try ensureDirectory(directory)
            let psURL = uniqueFileURL(in: directory, baseName: baseName, ext: "ps")
            let pngURL = uniqueFileURL(in: directory, baseName: baseName, ext: "png")
            do {
                try data.write(to: psURL, options: .atomic)
            } catch {
                throw PrintBackendError.writeFailed(error.localizedDescription)
            }
            if convertPostScriptToPNG(inputPS: psURL, outputPNG: pngURL) {
                try? FileManager.default.removeItem(at: psURL)
                return PrintOutputResult(
                    outputURL: pngURL,
                    format: "PNG",
                    detail: "Saved \(pngURL.lastPathComponent)"
                )
            } else {
                try? FileManager.default.removeItem(at: pngURL)
                return PrintOutputResult(
                    outputURL: psURL,
                    format: "PostScript",
                    detail: "Saved \(psURL.lastPathComponent) (PNG converter unavailable)"
                )
            }

        case .savePDF(let directory):
            try ensureDirectory(directory)
            let psURL = uniqueFileURL(in: directory, baseName: baseName, ext: "ps")
            let pdfURL = uniqueFileURL(in: directory, baseName: baseName, ext: "pdf")
            do {
                try data.write(to: psURL, options: .atomic)
            } catch {
                throw PrintBackendError.writeFailed(error.localizedDescription)
            }

            // Convert staged .ps -> .pdf; remove staging .ps on success, or fall back to keeping .ps.
            if convertPostScriptToPDF(inputPS: psURL, outputPDF: pdfURL) {
                try? FileManager.default.removeItem(at: psURL)
                return PrintOutputResult(
                    outputURL: pdfURL,
                    format: "PDF",
                    detail: "Saved \(pdfURL.lastPathComponent)"
                )
            } else {
                try? FileManager.default.removeItem(at: pdfURL)
                return PrintOutputResult(
                    outputURL: psURL,
                    format: "PostScript",
                    detail: "Saved \(psURL.lastPathComponent) (PDF converter unavailable)"
                )
            }

        case .cupsPrinter(let printerName):
            return try spoolToCUPS(
                data: data,
                ext: "ps",
                baseName: baseName,
                title: title,
                printerName: printerName
            )
        }
        #endif
    }

    #if !os(WASI)
    /// Process non-PostScript classic AppleTalk printer streams (ImageWriter II, ImageWriter LQ,
    /// HP DeskWriter PCL3, and Color StyleWriter / GrayShare) into pure-Swift PDF, PNG, Raw, or CUPS.
    private static func processClassicRasterJob(
        data: Data,
        title: String?,
        receivedAt: Date,
        mode: PrintOutputMode,
        printerType: ClassicPrinterType,
        options: PrintProcessingOptions
    ) throws -> PrintOutputResult {
        let effectiveTitle = (title?.isEmpty == false) ? title! : "\(printerType.displayName) Job"
        let baseName = makeSafeBaseName(title: effectiveTitle, date: receivedAt)
        let rawExt = printerType.rawFileExtension

        // Raw output saves original wire bytes directly with no decoding.
        if case .saveRaw(let directory) = mode {
            return try writeRawSpool(data: data, directory: directory, baseName: baseName, ext: rawExt, formatLabel: "Raw (\(rawExt.uppercased()))")
        }
        if case .savePostScript(let directory) = mode {
            return try writeRawSpool(data: data, directory: directory, baseName: baseName, ext: rawExt, formatLabel: "Raw (\(rawExt.uppercased()))")
        }

        // Decode into pure-Swift RGBA pages
        let decodedPages: [RasterPage]
        let diagnosticNote: String?
        switch printerType {
        case .imageWriterII:
            let res = ImageWriterDecoder(
                options: ImageWriterDecoderOptions(model: .imageWriterII, greenBarPaper: options.greenBarPaper)
            ).decode(data)
            decodedPages = res.pages
            diagnosticNote = nil
        case .imageWriterLQ:
            let res = ImageWriterDecoder(
                options: ImageWriterDecoderOptions(model: .imageWriterLQ, greenBarPaper: options.greenBarPaper)
            ).decode(data)
            decodedPages = res.pages
            diagnosticNote = nil
        case .deskWriter:
            let res = PCL3Decoder().decode(data)
            decodedPages = res.pages
            diagnosticNote = nil
        case .styleWriter:
            let res = StyleWriterDecoder().decode(data)
            decodedPages = res.pages
            diagnosticNote = res.summary
        case .laserWriter:
            decodedPages = []
            diagnosticNote = nil
        }

        // If the stream is an opaque proprietary binary spool (e.g., ColorShare QuickDraw bands),
        // preserve it losslessly as raw spool bytes.
        if decodedPages.isEmpty {
            switch mode {
            case .savePDF(let directory), .savePNG(let directory), .savePostScript(let directory), .saveRaw(let directory):
                var res = try writeRawSpool(
                    data: data,
                    directory: directory,
                    baseName: baseName,
                    ext: rawExt,
                    formatLabel: "Raw"
                )
                if let note = diagnosticNote, let url = res.outputURL {
                    res = PrintOutputResult(outputURL: url, format: "Raw", detail: "Saved \(url.lastPathComponent) (\(note))")
                }
                return res
            case .cupsPrinter(let printerName):
                return try spoolToCUPS(
                    data: data,
                    ext: rawExt,
                    baseName: baseName,
                    title: effectiveTitle,
                    printerName: printerName
                )
            }
        }

        switch mode {
        case .savePDF(let directory):
            try ensureDirectory(directory)
            let pdfURL = uniqueFileURL(in: directory, baseName: baseName, ext: "pdf")
            let pdfData = RasterPageEncoder.encodePDF(decodedPages, title: effectiveTitle)
            do {
                try pdfData.write(to: pdfURL, options: .atomic)
            } catch {
                throw PrintBackendError.writeFailed(error.localizedDescription)
            }
            let pageSuffix = decodedPages.count > 1 ? " (\(decodedPages.count) pages)" : ""
            return PrintOutputResult(
                outputURL: pdfURL,
                format: "PDF",
                detail: "Saved \(pdfURL.lastPathComponent)\(pageSuffix)"
            )

        case .savePNG(let directory):
            try ensureDirectory(directory)
            var firstURL: URL?
            for (idx, page) in decodedPages.enumerated() {
                let stem = decodedPages.count == 1 ? baseName : "\(baseName)-p\(idx + 1)"
                let pngURL = uniqueFileURL(in: directory, baseName: stem, ext: "png")
                let pngData = RasterPageEncoder.encodePNG(page)
                do {
                    try pngData.write(to: pngURL, options: .atomic)
                } catch {
                    throw PrintBackendError.writeFailed(error.localizedDescription)
                }
                if firstURL == nil {
                    firstURL = pngURL
                }
            }
            let summary = decodedPages.count == 1
                ? "Saved \(firstURL?.lastPathComponent ?? "\(baseName).png")"
                : "Saved \(decodedPages.count) PNG pages (\(firstURL?.lastPathComponent ?? baseName)...)"
            return PrintOutputResult(outputURL: firstURL, format: "PNG", detail: summary)

        case .cupsPrinter(let printerName):
            let pdfData = RasterPageEncoder.encodePDF(decodedPages, title: effectiveTitle)
            return try spoolToCUPS(
                data: pdfData,
                ext: "pdf",
                baseName: baseName,
                title: effectiveTitle,
                printerName: printerName
            )

        case .savePostScript, .saveRaw:
            // Handled above
            fatalError("unreachable")
        }
    }

    private static func writeRawSpool(
        data: Data,
        directory: URL,
        baseName: String,
        ext: String,
        formatLabel: String
    ) throws -> PrintOutputResult {
        try ensureDirectory(directory)
        let url = uniqueFileURL(in: directory, baseName: baseName, ext: ext)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw PrintBackendError.writeFailed(error.localizedDescription)
        }
        return PrintOutputResult(
            outputURL: url,
            format: formatLabel,
            detail: "Saved \(url.lastPathComponent)"
        )
    }

    private static func spoolToCUPS(
        data: Data,
        ext: String,
        baseName: String,
        title: String?,
        printerName: String
    ) throws -> PrintOutputResult {
        let tempDir = FileManager.default.temporaryDirectory
        let tempFile = uniqueFileURL(in: tempDir, baseName: baseName, ext: ext)
        do {
            try data.write(to: tempFile, options: .atomic)
        } catch {
            throw PrintBackendError.writeFailed(error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let effectiveTitle = title ?? baseName
        let (status, stdout, stderr) = runTool(
            executable: "lp",
            arguments: ["-d", printerName, "-t", effectiveTitle, tempFile.path]
        )
        guard status == 0 else {
            let errMsg = stderr.isEmpty ? stdout : stderr
            throw PrintBackendError.cupsSpoolFailed(errMsg.isEmpty ? "lp exited with status \(status)" : errMsg)
        }
        let summary = trimWhitespaceAndNewlines(stdout)
        return PrintOutputResult(
            outputURL: nil,
            format: "CUPS",
            detail: summary.isEmpty ? "Sent to \(printerName)" : summary
        )
    }
    #endif

    /// Discover locally configured CUPS printer queue names asynchronously via `lpstat -a`
    /// off Swift's cooperative thread pool.
    public static func listCUPSPrintersAsync() async -> [String] {
        #if os(WASI)
        return []
        #else
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: listCUPSPrinters())
            }
        }
        #endif
    }

    /// Discover locally configured CUPS printer queue names via `lpstat -a`, sorted case-insensitively.
    public static func listCUPSPrinters() -> [String] {
        #if os(WASI)
        return []
        #else
        let (status, stdout, _) = runTool(executable: "lpstat", arguments: ["-a"])
        guard status == 0 else { return [] }
        var printers: [String] = []
        // `lpstat -a` emits one line per queue: "<queue-name> accepting requests since ...".
        for rawLine in stdout.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = trimWhitespace(String(rawLine))
            guard !line.isEmpty else { continue }
            if let name = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first {
                printers.append(String(name))
            }
        }
        return printers.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        #endif
    }

    // MARK: - Client Input Preparation (.ps / .pdf / .txt / images -> Printer Stream)

    /// Async wrapper over ``prepareJob(from:for:colorMode:)`` that runs any PDF-to-PostScript
    /// conversion subprocess (`gs` / `pdftops`) off Swift's cooperative thread pool.
    public static func prepareJobAsync(
        from fileURL: URL,
        for printerType: ClassicPrinterType,
        colorMode: Bool = false
    ) async throws -> Data {
        #if os(WASI)
        return try prepareJob(from: fileURL, for: printerType, colorMode: colorMode)
        #else
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try prepareJob(from: fileURL, for: printerType, colorMode: colorMode))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        #endif
    }

    /// Async wrapper over ``preparePostScript(from:)`` that runs any PDF-to-PostScript
    /// conversion subprocess (`gs` / `pdftops`) off Swift's cooperative thread pool.
    public static func preparePostScriptAsync(from fileURL: URL) async throws -> Data {
        #if os(WASI)
        return try preparePostScript(from: fileURL)
        #else
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try preparePostScript(from: fileURL))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        #endif
    }

    /// Prepare a local file for transmission to any classic AppleTalk printer over PAP:
    /// - `.laserWriter`: delegates to ``preparePostScript(from:)``.
    /// - `.imageWriterII`, `.imageWriterLQ`, `.deskWriter`, `.styleWriter`:
    ///   - Raw printer escape streams (`.iw2`, `.iwlq`, `.pcl`, `.prn`, `.raw`, or leading `ESC`) pass through verbatim.
    ///   - Raster images (`.png`, `.jpg`, `.jpeg`, `.bmp`, `.ppm`, `.tif`, `.tiff`, `.gif`) are decoded to RGBA
    ///     and encoded with ``VintagePrinterEncoder``.
    ///   - Plain text files are encoded with ``VintagePrinterEncoder`` for the target printer.
    public static func prepareJob(
        from fileURL: URL,
        for printerType: ClassicPrinterType,
        colorMode: Bool = false
    ) throws -> Data {
        if printerType == .laserWriter {
            return try preparePostScript(from: fileURL)
        }
        #if os(WASI)
        throw PrintBackendError.unsupportedOnPlatform
        #else
        let rawData: Data
        do {
            rawData = try Data(contentsOf: fileURL)
        } catch {
            throw PrintBackendError.inputReadFailed(error.localizedDescription)
        }

        let ext = fileURL.pathExtension.lowercased()
        let rawExts: Set<String> = ["iw2", "iwlq", "pcl", "prn", "raw", "swraw"]
        if rawExts.contains(ext) || rawData.first == 0x1B {
            return rawData
        }

        let imageExts: Set<String> = ["png", "jpg", "jpeg", "bmp", "ppm", "tif", "tiff", "gif"]
        if imageExts.contains(ext) || rawData.starts(with: Data(RasterPageEncoder.pngSignature)) {
            if let page = loadRasterImage(from: rawData, maxWidth: printerType == .imageWriterLQ ? 1440 : 576) {
                switch printerType {
                case .imageWriterII:
                    return VintagePrinterEncoder.encodeImageForImageWriterII(page, colorMode: colorMode, pitch: .extended72)
                case .imageWriterLQ:
                    return VintagePrinterEncoder.encodeImageForImageWriterLQ(page, colorMode: colorMode)
                case .deskWriter, .styleWriter:
                    return VintagePrinterEncoder.encodeImageForDeskWriter(
                        page,
                        colorMode: colorMode ? .cmy : .monochrome,
                        compression: .tiffPackBits,
                        dpi: 150
                    )
                case .laserWriter:
                    break
                }
            }
        }

        let text = String(data: rawData, encoding: .utf8)
            ?? String(decoding: rawData, as: UTF8.self)
        switch printerType {
        case .imageWriterII:
            return VintagePrinterEncoder.encodeTextForImageWriterII(text)
        case .imageWriterLQ:
            return VintagePrinterEncoder.encodeTextForImageWriterLQ(text)
        case .deskWriter, .styleWriter:
            return VintagePrinterEncoder.encodeTextForDeskWriter(text)
        case .laserWriter:
            return wrapPlainTextAsPostScript(text, title: fileURL.lastPathComponent)
        }
        #endif
    }

    /// Prepare a local file for transmission to a PostScript LaserWriter over PAP or LPR:
    /// - `.ps` / `.eps` (or `%!` / `\x04%!` PostScript magic) -> passed through verbatim
    /// - `.pdf` (or `%PDF-` magic) -> converted to PostScript Level 2 via `gs` or `pdftops`
    /// - Plain text -> wrapped in a DSC 2.0 PostScript document (*Inside AppleTalk*, Ch. 14)
    public static func preparePostScript(from fileURL: URL) throws -> Data {
        #if os(WASI)
        throw PrintBackendError.unsupportedOnPlatform
        #else
        let rawData: Data
        do {
            rawData = try Data(contentsOf: fileURL)
        } catch {
            throw PrintBackendError.inputReadFailed(error.localizedDescription)
        }

        let ext = fileURL.pathExtension.lowercased()
        // Detect PostScript magic (`%!`, Inside AppleTalk Ch. 14 p. 14-20) or Ctrl-D (0x04) prefixed `%!`.
        let isPostScriptMagic = rawData.starts(with: Data("%!".utf8))
            || rawData.starts(with: Data("\u{04}%!".utf8))
        if ext == "ps" || ext == "eps" || isPostScriptMagic {
            return rawData
        }

        // Detect PDF header signature (`%PDF-`, ISO 32000-1 §7.5.2).
        let isPDFMagic = rawData.starts(with: Data("%PDF-".utf8))
        if ext == "pdf" || isPDFMagic {
            if let ps = convertPDFToPostScript(inputPDF: fileURL) {
                return ps
            }
            throw PrintBackendError.pdfConversionUnavailable
        }

        // Plain text -> minimal DSC 2.0 PostScript document.
        let text = String(data: rawData, encoding: .utf8)
            ?? String(decoding: rawData, as: UTF8.self)
        return wrapPlainTextAsPostScript(text, title: fileURL.lastPathComponent)
        #endif
    }

    /// Wrap plain text into a clean, multi-page DSC 2.0 PostScript document
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 14 pp. 14-18–14-33).
    ///
    /// Renders Courier 10 pt with 12 pt leading, 1-inch (72 pt) margins on US Letter (612 × 792 pt),
    /// 80-column hard line wrapping, and 54 lines per page (`y = 720` down to `84`).
    public static func wrapPlainTextAsPostScript(_ text: String, title: String = "Untitled") -> Data {
        let escapedTitle = escapePostScriptString(title)
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Wrap long lines at 80 columns for Courier 10pt (6pt/char = 480pt <= 468pt + tolerance) on US Letter.
        var wrappedLines: [String] = []
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let expanded = rawLine.replacingOccurrences(of: "\t", with: "    ")
            if expanded.count <= 80 {
                wrappedLines.append(expanded)
            } else {
                var idx = expanded.startIndex
                while idx < expanded.endIndex {
                    let end = expanded.index(idx, offsetBy: 80, limitedBy: expanded.endIndex) ?? expanded.endIndex
                    wrappedLines.append(String(expanded[idx..<end]))
                    idx = end
                }
            }
        }
        if wrappedLines.isEmpty {
            wrappedLines.append("")
        }

        // US Letter height = 792pt; starting at y=720pt with 12pt leading fits 54 lines above 72pt bottom margin.
        let linesPerPage = 54
        let pageCount = max(1, (wrappedLines.count + linesPerPage - 1) / linesPerPage)

        // Emit DSC 2.0 header comments (Inside AppleTalk 2nd Ed., Ch. 14 pp. 14-20–14-27).
        var ps = """
        %!PS-Adobe-2.0
        %%Title: (\(escapedTitle))
        %%Creator: AfterTalk
        %%Pages: \(pageCount)
        %%DocumentFonts: Courier
        %%EndComments
        /Courier findfont 10 scalefont setfont
        /lm 72 def
        /lh 12 def

        """

        // Emit page-independent DSC 2.0 `%%Page:` sections (Ch. 14 p. 14-29).
        for pageIndex in 0..<pageCount {
            let pageNumber = pageIndex + 1
            let start = pageIndex * linesPerPage
            let end = min(wrappedLines.count, start + linesPerPage)
            ps += "%%Page: \(pageNumber) \(pageNumber)\n"
            ps += "gsave\n"
            var y = 720
            for i in start..<end {
                let escaped = escapePostScriptString(wrappedLines[i])
                ps += "lm \(y) moveto (\(escaped)) show\n"
                y -= 12
            }
            ps += "grestore\nshowpage\n"
        }

        // Emit DSC 2.0 trailer and EOF markers (Ch. 14 pp. 14-31–14-33).
        ps += "%%Trailer\n%%EOF\n"
        return Data(ps.utf8)
    }

    // MARK: - Private Helpers

    /// Escape a string for inclusion inside a PostScript literal `(...)` per the PostScript
    /// Language Reference Manual §3.2.2 (`\\`, `\(`, `\)`), replacing non-printable ASCII with `?`.
    private static func escapePostScriptString(_ string: String) -> String {
        var out = ""
        out.reserveCapacity(string.count)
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

    /// Trim leading/trailing ASCII space and tab characters (WASI-safe without `CharacterSet`).
    private static func trimWhitespace(_ text: String) -> String {
        var slice = text[...]
        while let first = slice.first, first == " " || first == "\t" {
            slice = slice.dropFirst()
        }
        while let last = slice.last, last == " " || last == "\t" {
            slice = slice.dropLast()
        }
        return String(slice)
    }

    /// Trim leading/trailing whitespace and newline characters (WASI-safe without `CharacterSet`).
    private static func trimWhitespaceAndNewlines(_ text: String) -> String {
        var slice = text[...]
        while let first = slice.first, first.isWhitespace || first.isNewline {
            slice = slice.dropFirst()
        }
        while let last = slice.last, last.isWhitespace || last.isNewline {
            slice = slice.dropLast()
        }
        return String(slice)
    }

    #if !os(WASI)
    /// Create `url` and any missing parent directories, wrapping errors as `.directoryCreationFailed`.
    private static func ensureDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw PrintBackendError.directoryCreationFailed(error.localizedDescription)
        }
    }

    /// Build a cross-platform filesystem-safe stem `<sanitized-title>-yyyyMMdd-HHmmss`.
    private static func makeSafeBaseName(title: String?, date: Date) -> String {
        let rawTitle = trimWhitespaceAndNewlines(title ?? "")
        // Strip path separators (`/`, `:`, `\`) and NUL bytes so untrusted job titles cannot traverse paths.
        let cleaned = rawTitle.isEmpty ? "Print Job" : rawTitle
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: "\0", with: "")
        let trimmed = String(cleaned.prefix(64)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let stem = trimmed.isEmpty ? "Print Job" : trimmed

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        return "\(stem)-\(stamp)"
    }

    /// Return a non-colliding file URL in `directory`, appending `-2`, `-3`, ... if needed.
    private static func uniqueFileURL(in directory: URL, baseName: String, ext: String) -> URL {
        var candidate = directory.appendingPathComponent("\(baseName).\(ext)")
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)-\(counter).\(ext)")
            counter += 1
        }
        return candidate
    }

    /// Convert a PostScript file to PDF using the first available host converter:
    /// 1. macOS built-in `pstopdf`
    /// 2. Ghostscript `gs -sDEVICE=pdfwrite -dSAFER`
    /// 3. CUPS `cupsfilter -m application/pdf`
    private static func convertPostScriptToPDF(inputPS: URL, outputPDF: URL) -> Bool {
        // 1. macOS built-in pstopdf
        if findExecutable("pstopdf") != nil {
            let (status, _, _) = runTool(
                executable: "pstopdf",
                arguments: [inputPS.path, "-o", outputPDF.path]
            )
            if status == 0, FileManager.default.fileExists(atPath: outputPDF.path) {
                return true
            }
        }

        // 2. Ghostscript (gs) with -dSAFER sandbox enabled for untrusted PostScript
        if findExecutable("gs") != nil {
            let (status, _, _) = runTool(
                executable: "gs",
                arguments: [
                    "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER",
                    "-sDEVICE=pdfwrite",
                    "-sOutputFile=\(outputPDF.path)",
                    inputPS.path,
                ]
            )
            if status == 0, FileManager.default.fileExists(atPath: outputPDF.path) {
                return true
            }
        }

        // 3. CUPS filter (cupsfilter) emitting PDF bytes to stdout
        if let cupsfilter = findExecutable("cupsfilter") ?? (FileManager.default.isExecutableFile(atPath: "/usr/sbin/cupsfilter") ? "/usr/sbin/cupsfilter" : nil) {
            let (status, data) = runToolBinaryOutput(
                executablePath: cupsfilter,
                arguments: ["-m", "application/pdf", inputPS.path]
            )
            if status == 0, data.starts(with: Data("%PDF-".utf8)) {
                if (try? data.write(to: outputPDF, options: .atomic)) != nil {
                    return true
                }
            }
        }

        return false
    }

    /// Rasterize a PostScript file to a PNG image via Ghostscript (`gs -sDEVICE=png16m`) if installed.
    private static func convertPostScriptToPNG(inputPS: URL, outputPNG: URL) -> Bool {
        if findExecutable("gs") != nil {
            let (status, _, _) = runTool(
                executable: "gs",
                arguments: [
                    "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER",
                    "-r144",
                    "-sDEVICE=png16m",
                    "-sOutputFile=\(outputPNG.path)",
                    inputPS.path,
                ]
            )
            if status == 0, FileManager.default.fileExists(atPath: outputPNG.path) {
                return true
            }
        }
        return false
    }

    /// Decode a local raster image file (PNG/JPEG/BMP/TIFF via ImageIO on macOS, or PPM P6 cross-platform)
    /// into a ``RasterPage`` scaled to fit `maxWidth`.
    private static func loadRasterImage(from data: Data, maxWidth: Int) -> RasterPage? {
        // Cross-platform PPM P6 ("P6\nW H\n255\n<RGB>") decoder (works on both macOS and Linux)
        if data.count > 10 && data[data.startIndex] == 0x50 && data[data.startIndex + 1] == 0x36 {
            if let ppm = decodeBinaryPPM(data) {
                return ppm
            }
        }
        #if canImport(ImageIO) && canImport(CoreGraphics)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else { return nil }
        let targetW = min(maxWidth, srcW)
        let targetH = max(1, Int((Double(srcH) * Double(targetW) / Double(srcW)).rounded()))
        var page = RasterPage(width: targetW, height: targetH, dpiX: 72, dpiY: 72)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ok = unsafe Self.withMutableRGBABuffer(&page.rgba) { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = unsafe CGContext(
                    data: base,
                    width: targetW,
                    height: targetH,
                    bitsPerComponent: 8,
                    bytesPerRow: targetW * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else { return false }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            return true
        }
        return ok ? page : nil
        #else
        return nil
        #endif
    }

    #if canImport(ImageIO) && canImport(CoreGraphics)
    @unsafe
    private static func withMutableRGBABuffer<R>(
        _ buffer: inout [UInt8],
        _ body: (UnsafeMutableRawBufferPointer) throws -> R
    ) rethrows -> R {
        #if compiler(>=6.4)
        return try buffer.withUnsafeMutableBytes { raw in
            try unsafe body(raw)
        }
        #else
        return try unsafe buffer.withUnsafeMutableBytes { raw in
            try unsafe body(raw)
        }
        #endif
    }
    #endif

    /// Minimal binary PPM (`P6`) parser for cross-platform Linux image-to-printer encoding without ImageIO.
    private static func decodeBinaryPPM(_ data: Data) -> RasterPage? {
        let bytes = Array(data)
        var idx = 2 // past "P6"
        func nextToken() -> String? {
            while idx < bytes.count {
                let b = bytes[idx]
                if b == 0x23 { // '#' comment to EOL
                    while idx < bytes.count && bytes[idx] != 0x0A { idx += 1 }
                } else if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    idx += 1
                } else {
                    break
                }
            }
            guard idx < bytes.count else { return nil }
            let start = idx
            while idx < bytes.count {
                let b = bytes[idx]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x23 { break }
                idx += 1
            }
            return String(decoding: bytes[start..<idx], as: UTF8.self)
        }
        guard let wStr = nextToken(), let hStr = nextToken(), let maxStr = nextToken(),
              let w = Int(wStr), let h = Int(hStr), let maxVal = Int(maxStr),
              w > 0, h > 0, maxVal == 255 else {
            return nil
        }
        if idx < bytes.count && (bytes[idx] == 0x0A || bytes[idx] == 0x20 || bytes[idx] == 0x0D || bytes[idx] == 0x09) {
            idx += 1
        }
        guard idx + w * h * 3 <= bytes.count else { return nil }
        var page = RasterPage(width: w, height: h, dpiX: 72, dpiY: 72)
        for y in 0..<h {
            for x in 0..<w {
                let p = idx + (y * w + x) * 3
                page.setPixel(x: x, y: y, color: RasterColor(r: bytes[p], g: bytes[p + 1], b: bytes[p + 2]))
            }
        }
        return page
    }

    /// Convert a PDF file to PostScript Level 2 using Ghostscript (`gs -sDEVICE=ps2write`)
    /// or Poppler (`pdftops`).
    private static func convertPDFToPostScript(inputPDF: URL) -> Data? {
        // 1. Ghostscript (gs) PostScript Level 2 writer
        if let gs = findExecutable("gs") {
            let (status, data) = runToolBinaryOutput(
                executablePath: gs,
                arguments: [
                    "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER",
                    "-sDEVICE=ps2write",
                    "-sOutputFile=-",
                    inputPDF.path,
                ]
            )
            if status == 0, !data.isEmpty {
                return data
            }
        }

        // 2. Poppler pdftops
        if let pdftops = findExecutable("pdftops") {
            let (status, data) = runToolBinaryOutput(
                executablePath: pdftops,
                arguments: [inputPDF.path, "-"]
            )
            if status == 0, !data.isEmpty {
                return data
            }
        }

        return nil
    }

    /// Resolve an executable name by searching `PATH` followed by standard Unix/Homebrew directories.
    private static func findExecutable(_ name: String) -> String? {
        let searchPaths = [
            "/usr/bin",
            "/usr/sbin",
            "/usr/local/bin",
            "/opt/homebrew/bin",
            "/bin",
        ]
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let candidate = "\(dir)/\(name)"
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        for dir in searchPaths {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Execute a host CLI tool capturing exit code, UTF-8 stdout, and UTF-8 stderr.
    private static func runTool(executable: String, arguments: [String]) -> (Int32, String, String) {
        guard let execPath = findExecutable(executable) else {
            return (-1, "", "\(executable) not found")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: execPath)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
            // Drain stdout and stderr concurrently so a verbose tool never deadlocks filling one
            // OS pipe buffer while the parent is blocked waiting for EOF on the other pipe.
            final class PipeBuffer: @unchecked Sendable {
                var data = Data()
            }
            let outBox = PipeBuffer()
            let errBox = PipeBuffer()
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            group.wait()
            process.waitUntilExit()
            return (
                process.terminationStatus,
                String(data: outBox.data, encoding: .utf8) ?? "",
                String(data: errBox.data, encoding: .utf8) ?? ""
            )
        } catch {
            return (-1, "", error.localizedDescription)
        }
    }

    /// Execute a host CLI tool capturing exit code and raw binary stdout (discarding stderr).
    private static func runToolBinaryOutput(executablePath: String, arguments: [String]) -> (Int32, Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, outData)
        } catch {
            return (-1, Data())
        }
    }
    #endif
}
