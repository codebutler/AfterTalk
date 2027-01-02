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

public import Foundation
import Utilities
#if !os(WASI)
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
    /// Save as PDF (for PostScript via host converter `pstopdf`/`gs`, falling back to `.ps`;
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
    /// Folder that keeps the original data of a job that could not be processed and has no output
    /// folder that works (`nil`: ``PrintOutputBackend/defaultRecoveryDirectory``).
    public var recoveryDirectory: URL?

    /// Create print processing options.
    public init(greenBarPaper: Bool = false, recoveryDirectory: URL? = nil) {
        self.greenBarPaper = greenBarPaper
        self.recoveryDirectory = recoveryDirectory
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
    /// The PDF file could not be converted to PostScript, for the given reason.
    case pdfConversionFailed(String)
    /// Client-side input file is binary data that cannot be printed on the chosen printer.
    case unsupportedInputFormat(String)
    /// Jobs can't be sent to printers of this type.
    case printerNotSupported(ClassicPrinterType)
    /// The job could not be converted, saved or spooled. Its original data was kept at `path`.
    case originalKept(reason: String, path: String)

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
        case .pdfConversionFailed(let reason):
            return "Cannot convert PDF to PostScript: \(reason)."
        case .unsupportedInputFormat(let detail):
            return "Cannot print this file: \(detail)"
        case .printerNotSupported(let type):
            return "AfterTalk has no driver for a \(type.displayName). Only a Mac with the printer's own driver can print to it."
        case .originalKept(let reason, let path):
            // The reason may be the output of `lp` or `gs`, with or without a full stop.
            return "\(reason)\(reason.hasSuffix(".") ? "" : ".") The original was kept as \(path)"
        }
    }
}

// MARK: - Print Output Backend

/// Stateless host-side print job output pipeline and client-side job preparation utilities.
public enum PrintOutputBackend {
    /// Handle a received AppleTalk PAP print job (*Inside AppleTalk*, Ch. 10) according to `mode`
    /// and the receiving virtual printer's ``ClassicPrinterType``, running any host conversion or
    /// CUPS spool subprocess (`pstopdf`, `gs`, `lp`) off Swift's cooperative pool.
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
    /// blocking host CLI tools (`pstopdf`, `gs`, `lp`) on a non-cooperative GCD queue.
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
        do {
            return try await PrintToolRunner.runBlocking {
                try process(
                    data: data,
                    title: title,
                    receivedAt: receivedAt,
                    mode: mode,
                    printerType: printerType,
                    options: options
                )
            }
        } catch is CancellationError {
            // The print server stopped before the job's turn came. A new task is not cancelled.
            let kept = try await Task {
                try await PrintToolRunner.runBlocking {
                    keepOriginal(
                        data: data,
                        title: title,
                        receivedAt: receivedAt,
                        mode: mode,
                        printerType: printerType,
                        options: options
                    )
                }
            }.value
            guard let kept else { throw CancellationError() }
            throw PrintBackendError.originalKept(reason: "The print server was stopped.", path: kept.path)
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
    ///
    /// The sender was told that the job printed as soon as its last byte arrived (PAP `EOF`, *Inside
    /// AppleTalk* Ch. 10; RFC 1179 §6 acknowledgement), so it will not send the job again. When this
    /// throws, the original data has therefore been kept if any folder could take it, and the error
    /// is ``PrintBackendError/originalKept(reason:path:)``.
    public static func process(
        data: Data,
        title: String?,
        receivedAt: Date = Date(),
        mode: PrintOutputMode,
        printerType: ClassicPrinterType = .laserWriter,
        options: PrintProcessingOptions = PrintProcessingOptions()
    ) throws -> PrintOutputResult {
        do {
            return try processOnce(
                data: data,
                title: title,
                receivedAt: receivedAt,
                mode: mode,
                printerType: printerType,
                options: options
            )
        } catch {
            #if !os(WASI)
            if let kept = keepOriginal(
                data: data,
                title: title,
                receivedAt: receivedAt,
                mode: mode,
                printerType: printerType,
                options: options
            ) {
                let reason = (error as? PrintBackendError)?.description ?? error.localizedDescription
                throw PrintBackendError.originalKept(reason: reason, path: kept.path)
            }
            #endif
            throw error
        }
    }

    /// Folder for jobs that failed without a usable output folder, such as those for a CUPS queue.
    public static var defaultRecoveryDirectory: URL {
        #if os(WASI)
        URL(fileURLWithPath: "/AfterTalk Prints", isDirectory: true)
        #else
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads/AfterTalk Prints", isDirectory: true)
        #endif
    }

    #if !os(WASI)
    /// Write the unchanged data of a failed job to the first folder that takes it: the configured
    /// output folder, the recovery folder, or a private temporary folder.
    private static func keepOriginal(
        data: Data,
        title: String?,
        receivedAt: Date,
        mode: PrintOutputMode,
        printerType: ClassicPrinterType,
        options: PrintProcessingOptions
    ) -> URL? {
        let baseName = makeSafeBaseName(title: title, date: receivedAt)
        func keep(in directory: URL) -> URL? {
            try? writeRawSpool(
                data: data,
                directory: directory,
                baseName: baseName,
                ext: printerType.rawFileExtension,
                formatLabel: "Raw"
            ).outputURL
        }
        switch mode {
        case .savePDF(let directory), .savePNG(let directory), .savePostScript(let directory), .saveRaw(let directory):
            if let url = keep(in: directory) { return url }
        case .cupsPrinter:
            break
        }
        if let url = keep(in: options.recoveryDirectory ?? defaultRecoveryDirectory) { return url }
        return (try? PrintToolRunner.makePrivateTemporaryDirectory()).flatMap(keep)
    }
    #endif

    /// ``process(data:title:receivedAt:mode:printerType:options:)`` without keeping failed jobs.
    private static func processOnce(
        data: Data,
        title: String?,
        receivedAt: Date,
        mode: PrintOutputMode,
        printerType: ClassicPrinterType,
        options: PrintProcessingOptions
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
        let original = originalFormat(of: data)

        switch mode {
        case .savePostScript(let directory), .saveRaw(let directory):
            try ensureDirectory(directory)
            let url = try saveUnique(data, in: directory, baseName: baseName, ext: original.fileExtension)
            return PrintOutputResult(
                outputURL: url,
                format: original.name,
                detail: "Saved \(url.lastPathComponent)"
            )

        case .savePNG(let directory):
            try ensureDirectory(directory)
            let psURL = try saveUnique(data, in: directory, baseName: baseName, ext: original.fileExtension)
            let pngURLs: [URL]
            do {
                pngURLs = try convertPostScriptToPNG(inputPS: psURL, directory: directory, baseName: baseName)
            } catch {
                return PrintOutputResult(
                    outputURL: psURL, format: original.name, detail: "Saved \(psURL.lastPathComponent) (\(error.text(for: "PNG")))"
                )
            }
            if let firstURL = pngURLs.first {
                var detail = pngURLs.count == 1
                    ? "Saved \(firstURL.lastPathComponent)"
                    : "Saved \(pngURLs.count) PNG pages (\(firstURL.lastPathComponent)...)"
                // Drop the PostScript original only when no declared page (`%%Pages:`, *Inside
                // AppleTalk* Ch. 14 p. 14-27) is missing from the images.
                let declaredPages = PostScriptMetadata.parse(data).pages ?? 1
                if pngURLs.count >= declaredPages {
                    try? FileManager.default.removeItem(at: psURL)
                } else {
                    detail += ", expected \(declaredPages) pages, original kept as \(psURL.lastPathComponent)"
                }
                return PrintOutputResult(outputURL: firstURL, format: "PNG", detail: detail)
            } else {
                return PrintOutputResult(
                    outputURL: psURL,
                    format: original.name,
                    detail: "Saved \(psURL.lastPathComponent) (\(PrintConversionFailure.failed.text(for: "PNG")))"
                )
            }

        case .savePDF(let directory):
            try ensureDirectory(directory)
            let psURL = try saveUnique(data, in: directory, baseName: baseName, ext: original.fileExtension)
            if original.fileExtension == "pdf" {
                return PrintOutputResult(outputURL: psURL, format: "PDF", detail: "Saved \(psURL.lastPathComponent)")
            }
            let pdfURL = try reserveFileURL(in: directory, baseName: baseName, ext: "pdf")

            // Convert staged .ps -> .pdf; remove staging .ps on success, or fall back to keeping .ps.
            do {
                try convertPostScriptToPDF(inputPS: psURL, outputPDF: pdfURL)
                try? FileManager.default.removeItem(at: psURL)
                return PrintOutputResult(
                    outputURL: pdfURL,
                    format: "PDF",
                    detail: "Saved \(pdfURL.lastPathComponent)"
                )
            } catch {
                try? FileManager.default.removeItem(at: pdfURL)
                return PrintOutputResult(
                    outputURL: psURL,
                    format: original.name,
                    detail: "Saved \(psURL.lastPathComponent) (\(error.text(for: "PDF")))"
                )
            }

        case .cupsPrinter(let printerName):
            return try spoolToCUPS(
                data: data,
                ext: original.fileExtension,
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

        // CUPS receives a PDF; decoding streams straight into the writer.
        var pdfWriter = RasterPageEncoder.RasterPDFWriter()
        var pageCount = 0
        var firstPNG: URL?
        if case .savePNG(let directory) = mode {
            try ensureDirectory(directory)
        }

        /// Encode one page as soon as it is decoded, so only one uncompressed page is in memory.
        func output(_ page: RasterPage) throws {
            pageCount += 1
            guard case .savePNG(let directory) = mode else {
                pdfWriter.append(page)
                return
            }
            let pngURL = try saveUnique(
                RasterPageEncoder.encodePNG(page), in: directory, baseName: "\(baseName)-p\(pageCount)", ext: "png"
            )
            if firstPNG == nil {
                firstPNG = pngURL
            }
        }

        let diagnosticNote: String?
        let isTruncated: Bool
        switch printerType {
        case .imageWriterII, .imageWriterLQ:
            let model: ImageWriterModel = (printerType == .imageWriterLQ) ? .imageWriterLQ : .imageWriterII
            isTruncated = try ImageWriterDecoder(
                options: ImageWriterDecoderOptions(model: model, greenBarPaper: options.greenBarPaper)
            ).decode(data, limits: .streaming, onPage: output).isTruncated
            diagnosticNote = nil
        case .deskWriter:
            isTruncated = try PCL3Decoder().decode(data, limits: .streaming, onPage: output).isTruncated
            diagnosticNote = nil
        case .styleWriter:
            let res = try StyleWriterDecoder().decode(data, limits: .streaming, onPage: output)
            isTruncated = res.isTruncated
            diagnosticNote = res.summary
        case .laserWriter, .epsonStylus, .epsonShared, .canonShared, .colorStyleWriter4500, .colorStyleWriter6500, .laserWriter300:
            isTruncated = false
            diagnosticNote = nil
        }

        // If the stream is an opaque proprietary binary spool (e.g., ColorShare QuickDraw bands),
        // preserve it losslessly as raw spool bytes.
        if pageCount == 0 {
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

        /// A job cut off at the page limit keeps its original bytes next to the output.
        func truncationNote(directory: URL) throws -> String {
            guard isTruncated else { return "" }
            let raw = try writeRawSpool(data: data, directory: directory, baseName: baseName, ext: rawExt, formatLabel: "Raw")
            return ", stopped at the page limit, original job kept as \(raw.outputURL?.lastPathComponent ?? rawExt)"
        }

        switch mode {
        case .savePDF(let directory):
            try ensureDirectory(directory)
            let pdfURL = try saveUnique(
                pdfWriter.finish(title: effectiveTitle), in: directory, baseName: baseName, ext: "pdf"
            )
            let pageSuffix = pageCount > 1 ? " (\(pageCount) pages)" : ""
            return PrintOutputResult(
                outputURL: pdfURL,
                format: "PDF",
                detail: "Saved \(pdfURL.lastPathComponent)\(pageSuffix)\(try truncationNote(directory: directory))"
            )

        case .savePNG(let directory):
            // A single-page job is named after the job alone, without a page suffix.
            if pageCount == 1, let url = firstPNG {
                if let plainURL = try? moveToUnique(url, in: directory, baseName: baseName, ext: "png") {
                    firstPNG = plainURL
                }
            }
            let firstName = firstPNG?.lastPathComponent ?? "\(baseName).png"
            let summary = pageCount == 1
                ? "Saved \(firstName)"
                : "Saved \(pageCount) PNG pages (\(firstName)...)"
            return PrintOutputResult(
                outputURL: firstPNG,
                format: "PNG",
                detail: summary + (try truncationNote(directory: directory))
            )

        case .cupsPrinter(let printerName):
            let result = try spoolToCUPS(
                data: pdfWriter.finish(title: effectiveTitle),
                ext: "pdf",
                baseName: baseName,
                title: effectiveTitle,
                printerName: printerName
            )
            guard isTruncated else { return result }
            return PrintOutputResult(
                outputURL: nil,
                format: result.format,
                detail: "\(result.detail), stopped at the limit of \(pageCount) pages"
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
        let url = try saveUnique(data, in: directory, baseName: baseName, ext: ext)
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
        // Keep the job in a private directory: the shared temporary directory is world-readable
        // on Linux.
        let tempDir: URL
        let tempFile: URL
        do {
            tempDir = try PrintToolRunner.makePrivateTemporaryDirectory()
            tempFile = tempDir.appendingPathComponent("\(baseName).\(ext)")
        } catch {
            throw PrintBackendError.writeFailed(error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: tempDir) }
        do {
            try data.write(to: tempFile, options: .atomic)
        } catch {
            throw PrintBackendError.writeFailed(error.localizedDescription)
        }

        let effectiveTitle = title ?? baseName
        guard let lp = SubprocessRunner.findExecutable("lp") else {
            throw PrintBackendError.cupsSpoolFailed("lp not found")
        }
        let result = SubprocessRunner.run(
            executablePath: lp,
            arguments: ["-d", printerName, "-t", effectiveTitle, tempFile.path]
        )
        let stdout = String(decoding: result.stdout, as: UTF8.self)
        guard result.succeeded else {
            if result.stopReason == .timedOut {
                throw PrintBackendError.cupsSpoolFailed("lp did not respond in time")
            }
            let errMsg = result.stderr.isEmpty ? stdout : String(decoding: result.stderr, as: UTF8.self)
            throw PrintBackendError.cupsSpoolFailed(errMsg.isEmpty ? "lp exited with status \(result.status)" : errMsg)
        }
        let summary = stdout.trimmingWhitespace()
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
        guard let lpstat = SubprocessRunner.findExecutable("lpstat") else { return [] }
        let result = SubprocessRunner.run(
            executablePath: lpstat,
            arguments: ["-a"],
            limits: SubprocessRunner.Limits(timeout: 15, maxOutputBytes: 1 << 20)
        )
        guard result.succeeded else { return [] }
        let stdout = String(decoding: result.stdout, as: UTF8.self)
        var printers: [String] = []
        // `lpstat -a` emits one line per queue: "<queue-name> accepting requests since ...".
        for rawLine in stdout.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = String(rawLine).trimmingSpacesAndTabs()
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
        return try await PrintToolRunner.runBlocking {
            try prepareJob(from: fileURL, for: printerType, colorMode: colorMode)
        }
        #endif
    }

    /// Prepare a local file for transmission to any classic AppleTalk printer over PAP:
    /// - `.laserWriter`: delegates to ``preparePostScript(from:)``.
    /// - `.styleWriter`, `.laserWriter300`: throws ``PrintBackendError/printerNotSupported(_:)``. ``StyleWriterPrinterDriver`` makes its jobs.
    /// - `.imageWriterII`, `.imageWriterLQ`, `.deskWriter`, `.epsonStylus`, `.colorStyleWriter4500`, `.colorStyleWriter6500`:
    ///   - Raw printer escape streams (`.iw2`, `.iwlq`, `.pcl`, `.prn`, `.raw`, or leading `ESC`) pass through verbatim.
    ///   - Raster images (`.png`, `.jpg`, `.jpeg`, `.bmp`, `.ppm`, `.tif`, `.tiff`, `.gif`) are decoded to RGBA
    ///     and encoded with ``VintagePrinterEncoder``.
    ///   - Plain text files are encoded with ``VintagePrinterEncoder`` for the target printer.
    public static func prepareJob(
        from fileURL: URL,
        for printerType: ClassicPrinterType,
        colorMode: Bool = false
    ) throws -> Data {
        guard printerType.transport == .pap else { throw PrintBackendError.printerNotSupported(printerType) }
        if printerType == .laserWriter {
            return try preparePostScript(from: fileURL, colorMode: colorMode)
        }
        let rawData: Data
        do {
            rawData = try Data(contentsOf: fileURL)
        } catch {
            throw PrintBackendError.inputReadFailed(error.localizedDescription)
        }

        let ext = fileURL.pathExtension.lowercased()
        let rawExts: Set<String> = ["iw2", "iwlq", "pcl", "prn", "raw", "swraw", "escp2"]
        if rawExts.contains(ext) || rawData.first == 0x1B {
            return rawData
        }

        #if !os(WASI)
        if imageExts.contains(ext) || rawData.starts(with: Data(RasterPageEncoder.pngSignature)) {
            let area = printerType.printableArea
            if let image = loadRasterImage(from: rawData, maxWidth: area.width) {
                // One pixel per point, as on a Mac's screen, or smaller where the page can't hold that.
                let page = image.sized(maxWidth: area.width, maxHeight: area.height, dpi: area.dpi)
                    .dithered(color: colorMode)
                switch printerType {
                case .imageWriterII:
                    return VintagePrinterEncoder.encodeImageForImageWriterII(page, colorMode: colorMode, pitch: .extended72)
                case .imageWriterLQ:
                    return VintagePrinterEncoder.encodeImageForImageWriterLQ(page, colorMode: colorMode)
                case .colorStyleWriter4500:
                    return VintagePrinterEncoder.encodeImageForColorStyleWriter4500(page, color: colorMode)
                case .colorStyleWriter6500:
                    return VintagePrinterEncoder.encodeImageForColorStyleWriter6500(page, color: colorMode)
                case .deskWriter:
                    return VintagePrinterEncoder.encodeImageForDeskWriter(
                        page,
                        colorMode: colorMode ? .cmy : .monochrome,
                        compression: .tiffPackBits,
                        dpi: area.dpi,
                        setup: VintagePrinterEncoder.pageSetup(nil)
                    )
                case .epsonStylus:
                    return ESCP2Encoder.encodeImage(page, color: colorMode)
                case .laserWriter, .styleWriter, .epsonShared, .canonShared, .laserWriter300:
                    break
                }
            }
        }
        #endif

        // Everything that was not decoded above must be text, not binary printed as characters.
        try requirePlainText(rawData, fileExtension: ext)
        let text = plainText(rawData)
        switch printerType {
        case .imageWriterII:
            return VintagePrinterEncoder.encodeTextForImageWriterII(text)
        case .imageWriterLQ:
            return VintagePrinterEncoder.encodeTextForImageWriterLQ(text)
        case .deskWriter, .colorStyleWriter4500, .colorStyleWriter6500:
            return VintagePrinterEncoder.encodeTextForDeskWriter(text)
        case .epsonStylus:
            return ESCP2Encoder.encodeText(text)
        case .laserWriter:
            return try wrapPlainTextAsPostScript(text, title: fileURL.lastPathComponent)
        case .styleWriter, .epsonShared, .canonShared, .laserWriter300:
            throw PrintBackendError.printerNotSupported(printerType)
        }
    }

    /// File name extensions treated as raster images.
    private static let imageExts: Set<String> = ["png", "jpg", "jpeg", "bmp", "ppm", "tif", "tiff", "gif"]

    /// Throw ``PrintBackendError/unsupportedInputFormat(_:)`` unless `data` can be printed as text.
    ///
    /// Rejects images and PDF by extension or signature, and any data with a NUL byte, which no
    /// text encoding supported here (UTF-8, MacRoman, ASCII) uses.
    static func requirePlainText(_ data: Data, fileExtension ext: String) throws {
        try rejectPageDescription(data, fileExtension: ext)
        if isImage(data, fileExtension: ext) {
            #if canImport(ImageIO)
            throw PrintBackendError.unsupportedInputFormat("this image cannot be read")
            #else
            throw PrintBackendError.unsupportedInputFormat("this image cannot be read. On this system, images must be PNG or PPM files")
            #endif
        }
        if data.contains(0x00) {
            throw PrintBackendError.unsupportedInputFormat("it is binary data, not text, PostScript or a printer stream")
        }
    }

    /// What a job for a PostScript printer is. LPR programs may send a PDF or plain text instead.
    private static func originalFormat(of data: Data) -> (name: String, fileExtension: String) {
        if data.starts(with: Data("%PDF-".utf8)) { return ("PDF", "pdf") }
        // PostScript can lack its first line (`%!`), but without `showpage` it prints nothing.
        let isPostScript = data.contains(0x1B) || data.prefix(1024).range(of: Data("%!".utf8)) != nil
            || data.range(of: Data("showpage".utf8)) != nil
        let isText = (try? requirePlainText(data, fileExtension: "")) != nil
        return isText && !isPostScript ? ("Text", "txt") : ("PostScript", "ps")
    }

    /// The text of a file in UTF-8, or else in MacRoman, as text files of a classic Mac are. MacRoman has a character
    /// for every byte.
    static func plainText(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? MacRomanCodec.decode(data) ?? ""
    }

    /// Whether the extension or the first bytes say that this is an image.
    private static func isImage(_ data: Data, fileExtension ext: String) -> Bool {
        let signatures: [Data] = [
            Data(RasterPageEncoder.pngSignature),
            Data([0xFF, 0xD8, 0xFF]),
            Data("GIF87a".utf8),
            Data("GIF89a".utf8),
        ]
        return imageExts.contains(ext) || signatures.contains { data.starts(with: $0) }
    }

    /// Throw ``PrintBackendError/unsupportedInputFormat(_:)`` for PDF and PostScript, by extension or signature.
    ///
    /// Call it before ``loadRasterImage(from:maxWidth:)`` for a printer without PostScript: on macOS, ImageIO opens a
    /// PDF file as a picture of its first page.
    static func rejectPageDescription(_ data: Data, fileExtension ext: String) throws {
        if ext == "pdf" || data.starts(with: Data("%PDF-".utf8)) {
            throw PrintBackendError.unsupportedInputFormat("PDF files can only be sent to a PostScript printer")
        }
        // Printed as text, a PostScript file would come out as its source code.
        if ext == "ps" || ext == "eps" || data.starts(with: Data("%!".utf8)) || data.starts(with: Data("\u{04}%!".utf8)) {
            throw PrintBackendError.unsupportedInputFormat("PostScript files can only be sent to a PostScript printer")
        }
    }

    /// Prepare a local file for transmission to a PostScript LaserWriter over PAP or LPR:
    /// - `.ps` / `.eps` (or `%!` / `\x04%!` PostScript magic) -> passed through verbatim
    /// - `.pdf` (or `%PDF-` magic) -> converted to PostScript Level 2 via `gs` or `pdftops`
    /// - Images -> drawn by ``PostScriptPageEncoder``
    /// - Plain text -> wrapped in a DSC 2.0 PostScript document (*Inside AppleTalk*, Ch. 14)
    ///
    /// - Parameter colorMode: Whether images keep their colors, which needs a printer with PostScript Level 2.
    public static func preparePostScript(from fileURL: URL, colorMode: Bool = false) throws -> Data {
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
            #if !os(WASI)
            do {
                return try convertPDFToPostScript(inputPDF: fileURL)
            } catch .noProgram {
                throw PrintBackendError.pdfConversionUnavailable
            } catch {
                throw PrintBackendError.pdfConversionFailed(error.text(for: "PostScript"))
            }
            #else
            throw PrintBackendError.pdfConversionUnavailable
            #endif
        }

        #if !os(WASI)
        let area = ClassicPrinterType.laserWriter.printableArea
        if isImage(rawData, fileExtension: ext), let image = loadRasterImage(from: rawData, maxWidth: area.width) {
            // One pixel per point, as for the other printers, or smaller where the page can't hold that.
            let page = image.sized(maxWidth: area.width, maxHeight: area.height, dpi: area.dpi)
            return PostScriptPageEncoder.encode([page], title: fileURL.lastPathComponent, color: colorMode)
        }
        #endif

        // Plain text -> minimal DSC 2.0 PostScript document.
        try requirePlainText(rawData, fileExtension: ext)
        let text = plainText(rawData)
        return try wrapPlainTextAsPostScript(text, title: fileURL.lastPathComponent)
    }

    /// Most pages that plain text may have. A form feed is one byte and makes a page, so a small file could otherwise
    /// ask for millions of them.
    static let maxTextPages = RasterJobLimits.streaming.maxPages

    /// Wrap plain text into a clean, multi-page DSC 2.0 PostScript document
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 14 pp. 14-18–14-33).
    ///
    /// Renders Courier 10 pt with 12 pt leading, 1-inch (72 pt) margins on US Letter (612 × 792 pt),
    /// 80-column hard line wrapping, and 54 lines per page (`y = 720` down to `84`). A form feed starts a new page.
    /// Files with form feeds are often laid out for the 66 lines of a line printer, so a page of up to 66 lines
    /// that ends with one stays on one sheet, with the lines closer together.
    ///
    /// Throws ``PrintBackendError/unsupportedInputFormat(_:)`` for more than ``maxTextPages`` pages.
    public static func wrapPlainTextAsPostScript(_ text: String, title: String = "Untitled") throws -> Data {
        let escapedTitle = escapePostScriptString(title)
        let normalized = withoutByteOrderMark(text)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let tooLong = PrintBackendError.unsupportedInputFormat("it has more than \(maxTextPages) pages")
        // Before the text is split: every part of it takes memory, also an empty one.
        var lineFeeds = 0, formFeeds = 0
        for byte in normalized.utf8 {
            if byte == 0x0A { lineFeeds += 1 } else if byte == 0x0C { formFeeds += 1 }
        }
        guard formFeeds <= maxTextPages, lineFeeds <= maxTextPages * 66 else { throw tooLong }

        // Wrap long lines at 80 columns for Courier 10pt (6pt/char = 480pt <= 468pt + tolerance) on US Letter.
        func wrapped(_ section: Substring) -> [String] {
            var lines: [String] = []
            for rawLine in section.split(separator: "\n", omittingEmptySubsequences: false) {
                let expanded = rawLine.replacingOccurrences(of: "\t", with: "    ")
                if expanded.count <= 80 {
                    lines.append(expanded)
                } else {
                    var idx = expanded.startIndex
                    while idx < expanded.endIndex {
                        let end = expanded.index(idx, offsetBy: 80, limitedBy: expanded.endIndex) ?? expanded.endIndex
                        lines.append(String(expanded[idx..<end]))
                        idx = end
                    }
                }
            }
            return lines
        }

        // US Letter height = 792pt; starting at y=720pt with 12pt leading fits 54 lines above 72pt bottom margin.
        let linesPerPage = 54
        var sections = normalized.split(separator: "\u{0C}", omittingEmptySubsequences: false)
        let usesFormFeeds = sections.count > 1
        // A form feed at the end only ejects the last page.
        if usesFormFeeds, sections.last?.allSatisfy(\.isWhitespace) == true { sections.removeLast() }
        var pages: [[String]] = []
        for section in sections {
            guard pages.count < maxTextPages else { throw tooLong }
            var lines = wrapped(section)
            // Blank lines at the end, such as the one after the last line break, would start an empty page when
            // the page before them is full.
            while lines.count > 1, lines.last?.allSatisfy(\.isWhitespace) == true { lines.removeLast() }
            if usesFormFeeds, lines.count <= 66 {
                pages.append(lines)
                continue
            }
            for start in stride(from: 0, to: max(1, lines.count), by: linesPerPage) {
                pages.append(Array(lines[start..<min(lines.count, start + linesPerPage)]))
            }
            guard pages.count <= maxTextPages else { throw tooLong }
        }
        let pageCount = pages.count

        // Courier's own encoding has no accented letters where Latin-1 has them, so text with any of these gets
        // the font with `ISOLatin1Encoding` (PostScript Language Reference, Appendix E.5). A few printers with
        // PostScript Level 1 don't know that name, and keep the font as it is.
        // Latin-1 has the longer minus sign in the place of the hyphen.
        let font = normalized.unicodeScalars.contains { (0xA0...0xFF).contains($0.value) } ? """
            /Courier findfont
            /ISOLatin1Encoding where {
            pop dup length dict begin
            {1 index /FID ne {def} {pop pop} ifelse} forall
            /Encoding ISOLatin1Encoding 256 array copy dup 45 /hyphen put def
            currentdict end
            /Courier-Latin1 exch definefont
            } if
            10 scalefont setfont
            """ : "/Courier findfont 10 scalefont setfont"

        // Emit DSC 2.0 header comments (Inside AppleTalk 2nd Ed., Ch. 14 pp. 14-20–14-27).
        var ps = """
        %!PS-Adobe-2.0
        %%Title: (\(escapedTitle))
        %%Creator: AfterTalk
        %%Pages: \(pageCount)
        %%DocumentFonts: Courier
        %%EndComments
        \(font)
        /lm 72 def
        /lh 12 def

        """

        // Emit page-independent DSC 2.0 `%%Page:` sections (Ch. 14 p. 14-29).
        for (pageIndex, lines) in pages.enumerated() {
            let pageNumber = pageIndex + 1
            ps += "%%Page: \(pageNumber) \(pageNumber)\n"
            ps += "gsave\n"
            for (index, line) in lines.enumerated() {
                // 636 points lie between the first and the last of 54 lines.
                let y = 720 - (lines.count <= linesPerPage ? index * 12 : index * 636 / (lines.count - 1))
                let escaped = escapePostScriptString(line, latin1: true)
                ps += "lm \(y) moveto (\(escaped)) show\n"
            }
            ps += "grestore\nshowpage\n"
        }

        // Emit DSC 2.0 trailer and EOF markers (Ch. 14 pp. 14-31–14-33).
        ps += "%%Trailer\n%%EOF\n"
        return Data(ps.utf8)
    }

    /// The text without the byte order mark that some editors, such as Windows Notepad, put before it. It is not part
    /// of the text, and no printer has a character for it.
    static func withoutByteOrderMark(_ text: String) -> String {
        text.unicodeScalars.first == "\u{FEFF}" ? String(text.unicodeScalars.dropFirst()) : text
    }

    // MARK: - Private Helpers

    /// Escape a string for inclusion inside a PostScript literal `(...)` per the PostScript
    /// Language Reference Manual §3.2.2 (`\\`, `\(`, `\)`), replacing non-printable ASCII with `?`.
    /// With `latin1`, characters of the upper half of ISO 8859-1 become octal codes (`\351` for "é").
    static func escapePostScriptString(_ string: String, latin1: Bool = false) -> String {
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
                } else if latin1, (0xA0...0xFF).contains(scalar.value) {
                    out += "\\" + String(scalar.value, radix: 8)
                } else {
                    out.append("?")
                }
            }
        }
        return out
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
        let rawTitle = (title ?? "").trimmingWhitespace()
        // Leave out control characters, which a terminal that lists the folder obeys, and those that disguise a name.
        let printable = rawTitle.unicodeScalars.map(String.init).filter { $0.sanitizedForDisplay() == $0 }.joined()
        // Replace path separators (`/`, `:`, `\`), and `%`, which Ghostscript expands in output file names. This
        // works on scalars, as file systems do: Swift takes a separator and an accent after it for one character.
        var cleaned = String.UnicodeScalarView()
        for scalar in (printable.isEmpty ? "Print Job" : printable).unicodeScalars {
            cleaned.append(["/", ":", "\\", "%"].contains(scalar) ? "-" : scalar)
        }
        // File systems limit a name to 255 bytes, and one character can take many. The time stamp, a counter and
        // the extension need part of that.
        var shortened = String(String(cleaned).prefix(64))
        while shortened.utf8.count > 200 { shortened.removeLast() }
        let trimmed = shortened.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let stem = trimmed.isEmpty ? "Print Job" : trimmed

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        return "\(stem)-\(stamp)"
    }

    /// Create an empty file with a name no other job has, appending `-2`, `-3`, ... if needed.
    ///
    /// Jobs are processed in parallel, and the time in `baseName` counts whole seconds, so two jobs
    /// with one title often want the same name. `.withoutOverwriting` opens with `O_EXCL`: checking
    /// for the name and taking it are one step, and the loser moves on to the next name.
    private static func reserveFileURL(in directory: URL, baseName: String, ext: String) throws -> URL {
        var candidate = directory.appendingPathComponent("\(baseName).\(ext)")
        var counter = 2
        while true {
            do {
                try Data().write(to: candidate, options: .withoutOverwriting)
                return candidate
            } catch CocoaError.fileWriteFileExists {
                candidate = directory.appendingPathComponent("\(baseName)-\(counter).\(ext)")
                counter += 1
            } catch {
                throw PrintBackendError.writeFailed(error.localizedDescription)
            }
        }
    }

    /// Write `data` to a new file named by ``reserveFileURL(in:baseName:ext:)``.
    private static func saveUnique(_ data: Data, in directory: URL, baseName: String, ext: String) throws -> URL {
        let url = try reserveFileURL(in: directory, baseName: baseName, ext: ext)
        do {
            // Replaces the empty file that holds the name.
            try data.write(to: url, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw PrintBackendError.writeFailed(error.localizedDescription)
        }
        return url
    }

    /// Move `source` to a new file named by ``reserveFileURL(in:baseName:ext:)``.
    ///
    /// Copies the bytes: `FileManager.moveItem` refuses the reserved name, and `source` may be on
    /// another file system.
    private static func moveToUnique(_ source: URL, in directory: URL, baseName: String, ext: String) throws -> URL {
        let url = try saveUnique(Data(contentsOf: source), in: directory, baseName: baseName, ext: ext)
        try? FileManager.default.removeItem(at: source)
        return url
    }

    /// Whether a converter left a document in `url`, which exists from the start as an empty file.
    private static func hasContent(_ url: URL) -> Bool {
        let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        return (size?.intValue ?? 0) > 0
    }

    /// Convert a PostScript file to PDF using the first available host converter:
    /// 1. macOS built-in `pstopdf`
    /// 2. Ghostscript `gs -sDEVICE=pdfwrite -dSAFER`
    ///
    /// Conversion is kept to the converters this code drives with explicit options: `gs` via
    /// ``PrintToolRunner/runGhostscript`` always sets `-dSAFER`, a memory ceiling, and a private
    /// scratch `TMPDIR`. `cupsfilter` is intentionally not used here, because it would run the host
    /// Ghostscript without those options. Where neither converter is present, conversion fails and
    /// the caller falls back to passing the job through as `.ps`.
    ///
    /// A converter stopped by ``SubprocessRunner`` ends the search: the next one would run the
    /// same endless program.
    private static func convertPostScriptToPDF(inputPS: URL, outputPDF: URL) throws(PrintConversionFailure) {
        var failure = PrintConversionFailure.noProgram
        // 1. macOS built-in pstopdf
        if let pstopdf = SubprocessRunner.findExecutable("pstopdf") {
            let result = SubprocessRunner.run(
                executablePath: pstopdf,
                arguments: [inputPS.path, "-o", outputPDF.path],
                outputPath: outputPDF.path
            )
            if let reason = result.stopReason { throw .stopped(reason) }
            if result.succeeded, hasContent(outputPDF) { return }
            failure = .failed
        }

        // 2. Ghostscript (gs) with its sandbox enabled for untrusted PostScript
        if let result = PrintToolRunner.runGhostscript(
            arguments: [
                "-sDEVICE=pdfwrite",
                "-sOutputFile=\(PrintToolRunner.ghostscriptOutputPath(outputPDF.path))",
                inputPS.path,
            ],
            outputPath: outputPDF.path
        ) {
            if let reason = result.stopReason { throw .stopped(reason) }
            if result.succeeded, hasContent(outputPDF) { return }
            failure = .failed
        }

        throw failure
    }

    /// Rasterize a PostScript file to one PNG image per page via Ghostscript
    /// (`gs -sDEVICE=png16m`) if installed.
    ///
    /// Pages are written as `<baseName>.png` for a one-page job and `<baseName>-p<n>.png`
    /// otherwise. Returns the images in page order.
    private static func convertPostScriptToPNG(
        inputPS: URL, directory: URL, baseName: String
    ) throws(PrintConversionFailure) -> [URL] {
        guard let workDir = try? PrintToolRunner.makePrivateTemporaryDirectory() else { throw .failed }
        defer { try? FileManager.default.removeItem(at: workDir) }
        // A PNG file holds one page, so `%06d` gives every page its own file.
        let pattern = PrintToolRunner.ghostscriptOutputPath(workDir.path) + "/page-%06d.png"
        let result = PrintToolRunner.runGhostscript(
            arguments: [
                "-r144",
                "-sDEVICE=png16m",
                "-sOutputFile=\(pattern)",
                inputPS.path,
            ],
            outputPath: workDir.path
        )
        guard let result else { throw .noProgram }
        if let reason = result.stopReason { throw .stopped(reason) }
        guard result.succeeded, let names = try? FileManager.default.contentsOfDirectory(atPath: workDir.path) else {
            throw .failed
        }
        let pages = names.filter { $0.hasSuffix(".png") }.sorted()
        var outputs: [URL] = []
        for (index, name) in pages.enumerated() {
            let stem = pages.count == 1 ? baseName : "\(baseName)-p\(index + 1)"
            do {
                outputs.append(try moveToUnique(workDir.appendingPathComponent(name), in: directory, baseName: stem, ext: "png"))
            } catch {
                for url in outputs { try? FileManager.default.removeItem(at: url) }
                throw .failed
            }
        }
        return outputs
    }

    /// Decode a local raster image file (PNG and PPM P6 everywhere, JPEG/BMP/TIFF via ImageIO on macOS)
    /// into a ``RasterPage`` scaled to fit `maxWidth`.
    static func loadRasterImage(from data: Data, maxWidth: Int) -> RasterPage? {
        // Cross-platform PPM P6 ("P6\nW H\n255\n<RGB>") decoder (works on both macOS and Linux)
        if data.count > 10 && data[data.startIndex] == 0x50 && data[data.startIndex + 1] == 0x36 {
            if let ppm = decodeBinaryPPM(data) {
                return ppm.reduced(maxWidth: maxWidth, dpi: 72)
            }
        }
        #if canImport(ImageIO) && canImport(CoreGraphics)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = uprightImage(from: source) else {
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
        // The decoder's usual limit, 4,096 pixels a side, is less than the picture of a 5K screen.
        return (try? MacPNGDecoder.decode(data, maxDimension: 8_192)).map {
            RasterPage(onPaper: $0, dpi: 72).reduced(maxWidth: maxWidth, dpi: 72)
        }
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
              w > 0, h > 0, maxVal == 255,
              // Bound each side by the file size before multiplying, so a huge header cannot trap.
              w <= bytes.count, h <= bytes.count / (w * 3) else {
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
    private static func convertPDFToPostScript(inputPDF: URL) throws(PrintConversionFailure) -> Data {
        var failure = PrintConversionFailure.noProgram
        // 1. Ghostscript (gs) PostScript Level 2 writer
        if let result = PrintToolRunner.runGhostscript(
            arguments: ["-sDEVICE=ps2write", "-sOutputFile=-", inputPDF.path]
        ) {
            if let reason = result.stopReason { throw .stopped(reason) }
            if result.succeeded, !result.stdout.isEmpty {
                return result.stdout
            }
            failure = .failed
        }

        // 2. Poppler pdftops
        if let pdftops = SubprocessRunner.findExecutable("pdftops") {
            let result = SubprocessRunner.run(
                executablePath: pdftops,
                arguments: [inputPDF.path, "-"]
            )
            if let reason = result.stopReason { throw .stopped(reason) }
            if result.succeeded, !result.stdout.isEmpty {
                return result.stdout
            }
            failure = .failed
        }

        throw failure
    }
    #endif
}

#if !os(WASI)
/// Why a print job or file was not converted.
enum PrintConversionFailure: Error, Equatable {
    /// No program that could do it is installed.
    case noProgram
    /// The program was stopped before it was done.
    case stopped(SubprocessRunner.StopReason)
    /// The program ran and reported an error, as it does for a damaged file.
    case failed

    /// What went wrong, for a message to the user.
    func text(for format: String) -> String {
        switch self {
        case .noProgram: "\(format) converter unavailable"
        case .stopped(.cancelled): "stopped during the conversion to \(format)"
        case .stopped(.timedOut): "the conversion to \(format) took too long"
        case .stopped(.outputTooLarge): "the result of the conversion to \(format) is too large"
        case .failed: "the file has an error and can't be converted to \(format)"
        }
    }
}
#endif
