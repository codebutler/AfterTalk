// PrintOutputBackend.swift
// PAPProtocol
//
// Host-side print output backends (save .ps, convert .ps -> .pdf, spool to CUPS)
// and client-side input preparation (.ps passthrough, .txt -> PostScript, .pdf -> .ps).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Output Configuration & Result

public enum PrintOutputMode: Equatable, Sendable {
    /// Save PostScript and convert to PDF if a host converter (`pstopdf`/`gs`/`cupsfilter`) is available;
    /// cleanly falls back to keeping `.ps` when no converter is installed.
    case savePDF(directory: URL)
    /// Save raw PostScript `.ps` file directly.
    case savePostScript(directory: URL)
    /// Spool job to a local CUPS printer via `lp -d <printer>`.
    case cupsPrinter(name: String)
}

public struct PrintOutputResult: Equatable, Sendable {
    public let outputURL: URL?
    public let format: String
    public let detail: String

    public init(outputURL: URL?, format: String, detail: String) {
        self.outputURL = outputURL
        self.format = format
        self.detail = detail
    }
}

public enum PrintBackendError: Error, Sendable, Equatable, CustomStringConvertible {
    case unsupportedOnPlatform
    case directoryCreationFailed(String)
    case writeFailed(String)
    case cupsSpoolFailed(String)
    case inputReadFailed(String)
    case pdfConversionUnavailable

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

public protocol PrintJobOutputBackend: Sendable {
    func process(data: Data, title: String?, receivedAt: Date, mode: PrintOutputMode) throws -> PrintOutputResult
}

public struct SystemPrintOutputBackend: PrintJobOutputBackend {
    public init() {}

    public func process(data: Data, title: String?, receivedAt: Date, mode: PrintOutputMode) throws -> PrintOutputResult {
        try PrintOutputBackend.process(data: data, title: title, receivedAt: receivedAt, mode: mode)
    }
}

public enum PrintOutputBackend {
    /// Handle a received PAP print job according to `mode`.
    public static func process(job: PAPReceivedJob, mode: PrintOutputMode) throws -> PrintOutputResult {
        try process(data: job.data, title: job.metadata.title, receivedAt: job.receivedAt, mode: mode)
    }

    /// Handle a received RFC 1179 LPR print job according to `mode`.
    public static func process(job: LPRReceivedJob, mode: PrintOutputMode) throws -> PrintOutputResult {
        try process(data: job.data, title: job.title, receivedAt: job.receivedAt, mode: mode)
    }

    /// Handle raw received PostScript/print data according to `mode`.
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
            let summary = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return PrintOutputResult(
                outputURL: nil,
                format: "CUPS",
                detail: summary.isEmpty ? "Sent to \(printerName)" : summary
            )
        }
        #endif
    }

    /// Discover locally configured CUPS printers via `lpstat -a`.
    public static func listCUPSPrinters() -> [String] {
        #if os(WASI)
        return []
        #else
        let (status, stdout, _) = runTool(executable: "lpstat", arguments: ["-a"])
        guard status == 0 else { return [] }
        var printers: [String] = []
        for rawLine in stdout.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if let name = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first {
                printers.append(String(name))
            }
        }
        return printers.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        #endif
    }

    // MARK: - Client Input Preparation (.ps / .pdf / .txt -> PostScript)

    /// Prepare a local file for sending to a PostScript LaserWriter over PAP:
    /// - `.ps` / `.eps` (or `%!` magic) -> passed through directly
    /// - `.pdf` (or `%PDF-` magic) -> converted to PostScript via `gs` or `pdftops`
    /// - Plain text -> wrapped in a clean DSC 2.0 PostScript document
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
        let isPostScriptMagic = rawData.starts(with: Data("%!".utf8))
            || rawData.starts(with: Data("\u{04}%!".utf8))
        if ext == "ps" || ext == "eps" || isPostScriptMagic {
            return rawData
        }

        let isPDFMagic = rawData.starts(with: Data("%PDF-".utf8))
        if ext == "pdf" || isPDFMagic {
            if let ps = convertPDFToPostScript(inputPDF: fileURL) {
                return ps
            }
            throw PrintBackendError.pdfConversionUnavailable
        }

        // Plain text -> minimal DSC 2.0 PostScript
        let text = String(data: rawData, encoding: .utf8)
            ?? String(decoding: rawData, as: UTF8.self)
        return wrapPlainTextAsPostScript(text, title: fileURL.lastPathComponent)
        #endif
    }

    /// Wrap plain text into a clean, multi-page DSC 2.0 PostScript document.
    public static func wrapPlainTextAsPostScript(_ text: String, title: String = "Untitled") -> Data {
        let escapedTitle = escapePostScriptString(title)
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Wrap long lines at 80 columns for Courier 10pt on US Letter (72pt margins)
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

        let linesPerPage = 54
        let pageCount = max(1, (wrappedLines.count + linesPerPage - 1) / linesPerPage)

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

        ps += "%%Trailer\n%%EOF\n"
        return Data(ps.utf8)
    }

    // MARK: - Private Helpers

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

    #if !os(WASI)
    private static func ensureDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw PrintBackendError.directoryCreationFailed(error.localizedDescription)
        }
    }

    private static func makeSafeBaseName(title: String?, date: Date) -> String {
        let rawTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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

    private static func uniqueFileURL(in directory: URL, baseName: String, ext: String) -> URL {
        var candidate = directory.appendingPathComponent("\(baseName).\(ext)")
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)-\(counter).\(ext)")
            counter += 1
        }
        return candidate
    }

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

        // 2. Ghostscript (gs)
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

        // 3. CUPS filter (cupsfilter)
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

    private static func convertPDFToPostScript(inputPDF: URL) -> Data? {
        // 1. Ghostscript (gs)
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
