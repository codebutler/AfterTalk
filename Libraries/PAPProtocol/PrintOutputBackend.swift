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
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Output Configuration & Result

/// Host-side destination for print jobs received via PAP (*Inside AppleTalk*, Ch. 10)
/// or RFC 1179 LPR (`LPRServer`).
public enum PrintOutputMode: Equatable, Sendable {
    /// Save PostScript and convert to PDF if a host converter (`pstopdf` / `gs` / `cupsfilter`)
    /// is available; cleanly falls back to keeping `.ps` when no converter is installed.
    case savePDF(directory: URL)
    /// Save raw PostScript `.ps` file directly into `directory`.
    case savePostScript(directory: URL)
    /// Spool job to a local CUPS printer queue via `lp -d <name>`.
    case cupsPrinter(name: String)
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

/// Stateless host-side print job output pipeline and client-side PostScript preparation utilities.
public enum PrintOutputBackend {
    /// Handle a received AppleTalk PAP print job (*Inside AppleTalk*, Ch. 10) according to `mode`.
    public static func process(job: PAPReceivedJob, mode: PrintOutputMode) throws -> PrintOutputResult {
        try process(data: job.data, title: job.metadata.title, receivedAt: job.receivedAt, mode: mode)
    }

    /// Handle a received RFC 1179 LPR print job according to `mode`.
    public static func process(job: LPRReceivedJob, mode: PrintOutputMode) throws -> PrintOutputResult {
        try process(data: job.data, title: job.title, receivedAt: job.receivedAt, mode: mode)
    }

    /// Handle raw received PostScript/print data according to `mode`.
    ///
    /// Writes atomically using a timestamped, filesystem-sanitized base filename (deduplicated
    /// with `-2`, `-3`, ... suffixes on collision). In `.savePDF` mode, tries `pstopdf`, `gs`,
    /// and `cupsfilter` in order, retaining the `.ps` file if no converter succeeds.
    public static func process(
        data: Data,
        title: String?,
        receivedAt: Date = Date(),
        mode: PrintOutputMode
    ) throws -> PrintOutputResult {
        #if os(WASI)
        throw PrintBackendError.unsupportedOnPlatform
        #else
        let baseName = makeSafeBaseName(title: title, date: receivedAt)

        switch mode {
        case .savePostScript(let directory):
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
            let tempDir = FileManager.default.temporaryDirectory
            let tempPS = uniqueFileURL(in: tempDir, baseName: baseName, ext: "ps")
            do {
                try data.write(to: tempPS, options: .atomic)
            } catch {
                throw PrintBackendError.writeFailed(error.localizedDescription)
            }
            defer { try? FileManager.default.removeItem(at: tempPS) }

            let effectiveTitle = title ?? baseName
            let (status, stdout, stderr) = runTool(
                executable: "lp",
                arguments: ["-d", printerName, "-t", effectiveTitle, tempPS.path]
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

    // MARK: - Client Input Preparation (.ps / .pdf / .txt -> PostScript)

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
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (
                process.terminationStatus,
                String(data: outData, encoding: .utf8) ?? "",
                String(data: errData, encoding: .utf8) ?? ""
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
