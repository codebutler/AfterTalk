// LaserWriterUtility.swift
// PAPProtocol
//
// Bidirectional PostScript LaserWriter Utility engine over AppleTalk PAP:
// - Printer diagnostics (`product`, `version`, `revision`, `languagelevel`,
//   `statusdict/pagecount`, `vmstatus`, `statusdict/dostartpage`, `statusdict/printername`,
//   and live connectionless PAP `SendStatus`)
// - Installed ROM & disk font enumeration (`%%?BeginFontListQuery` / `FontDirectory`)
// - Startup page query & persistent toggle (`exitserver` + `statusdict/setdostartpage`)
// - AppleTalk NBP printer rename (`exitserver` + `statusdict/setprintername`) with
//   31-byte MacRoman NBP validation and safe PostScript literal escaping
// - Type 1 font download (`.pfa`, `.pfb`, Classic Mac `'LWFN'`) to printer RAM or disk
// - Interactive PostScript snippet / `executive` runner over PAP
//
// Authoritative specifications:
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (p. 7-4:
//   31-byte entity name limit and forbidden wildcard/delimiter characters)
// - Inside AppleTalk, Second Edition (1990), Chapter 10: Printer Access Protocol
//   (pp. 10-10–10-18: bidirectional pull-driven `SendData`/`Data`/EOF; p. 10-12: `SendStatus`)
// - Inside AppleTalk, Second Edition (1990), Chapter 14: Print Spooling Architecture
//   (pp. 14-28–14-43: DSC 2.0 `%%?Begin...` queries and `exitserver`)
// - PostScript Language Reference Manual, Second Edition (PLRM), §3.2.2 (string literals),
//   §8.2 (`vmstatus`, `version`, `languagelevel`), Appendix D (`statusdict`/`serverdict`)

public import Foundation
public import AppleTalkCore
import Utilities

// MARK: - Result & Error Models

/// Comprehensive hardware, firmware, memory, and status snapshot queried from a
/// PostScript printer over AppleTalk PAP.
///
/// Combines connectionless PAP `SendStatus` (*Inside AppleTalk*, Ch. 10 p. 10-12) with
/// bidirectional `statusdict` / `vmstatus` queries (PLRM 2nd Ed., §8.2 & Appendix D).
public struct LaserWriterDiagnostics: Equatable, Sendable, Codable {
    /// PostScript `statusdict/product` string (e.g. `"LaserWriter 16/600 PS"`).
    public var product: String?
    /// PostScript interpreter `version` string (e.g. `"2014.106"`).
    public var version: String?
    /// PostScript `statusdict/revision` number/string (e.g. `"1"`).
    public var revision: String?
    /// PostScript `languagelevel` (`1`, `2`, or `3`; defaults to `1` on Level 1 printers lacking the key).
    public var languageLevel: Int?
    /// Engine lifetime page count from `statusdict/pagecount` (`nil` if unsupported by printer).
    public var pageCount: Int?
    /// Maximum PostScript VM bytes returned by `vmstatus` (top of stack).
    public var vmTotalBytes: Int?
    /// Currently used PostScript VM bytes returned by `vmstatus` (second on stack).
    public var vmUsedBytes: Int?
    /// Save nesting level returned by `vmstatus` (bottom of stack).
    public var vmSaveLevel: Int?
    /// Whether printing the startup/test page on power-up is enabled (`statusdict/dostartpage`).
    public var doStartPage: Bool?
    /// AppleTalk NBP printer name reported by `statusdict/printername`.
    public var printerName: String?
    /// Live PAP status string obtained via connectionless `SendStatus` / `Status`.
    public var papStatus: String
    /// Raw text returned by the PostScript diagnostics query (useful for troubleshooting).
    public var rawOutput: String

    /// Free PostScript VM in bytes (`max(0, vmTotalBytes - vmUsedBytes)`), when both are available.
    public var vmFreeBytes: Int? {
        guard let total = vmTotalBytes, let used = vmUsedBytes else { return nil }
        return max(0, total - used)
    }

    /// Formatted PostScript version summary (e.g. `"2014.106 (Rev 1, Level 2)"`).
    public var formattedPostScriptVersion: String {
        var parts: [String] = []
        if let version, !version.isEmpty {
            parts.append(version)
        }
        var details: [String] = []
        if let revision, !revision.isEmpty {
            details.append("Rev \(revision)")
        }
        if let languageLevel {
            details.append("Level \(languageLevel)")
        }
        if !details.isEmpty {
            parts.append("(\(details.joined(separator: ", ")))")
        }
        return parts.isEmpty ? "Unknown" : parts.joined(separator: " ")
    }

    /// Creates a `LaserWriterDiagnostics` snapshot.
    public init(
        product: String? = nil,
        version: String? = nil,
        revision: String? = nil,
        languageLevel: Int? = nil,
        pageCount: Int? = nil,
        vmTotalBytes: Int? = nil,
        vmUsedBytes: Int? = nil,
        vmSaveLevel: Int? = nil,
        doStartPage: Bool? = nil,
        printerName: String? = nil,
        papStatus: String = "",
        rawOutput: String = ""
    ) {
        self.product = product
        self.version = version
        self.revision = revision
        self.languageLevel = languageLevel
        self.pageCount = pageCount
        self.vmTotalBytes = vmTotalBytes
        self.vmUsedBytes = vmUsedBytes
        self.vmSaveLevel = vmSaveLevel
        self.doStartPage = doStartPage
        self.printerName = printerName
        self.papStatus = papStatus
        self.rawOutput = rawOutput
    }
}

/// Output captured from executing a PostScript snippet or administrative job over PAP.
///
/// Separates standard `%stdout` output from PostScript error / status framing
/// (`%%[ Error: ... ]%%`, `%%[ OffendingCommand: ... ]%%`, `%%[ Flushing: ... ]%%`).
public struct LaserWriterExecutiveResult: Equatable, Sendable, Codable {
    /// Standard output lines printed to `%stdout` (excluding PostScript `%%[ ... ]%%` diagnostics).
    public let stdout: String
    /// PostScript error or status diagnostic lines (`%%[ Error: ... ]%%`, etc.).
    public let stderr: String
    /// Complete raw decoded text received from the printer over PAP.
    public let rawOutput: String
    /// `true` if `stderr` contains a PostScript `%%[ Error:` diagnostic.
    public let hasPostScriptError: Bool

    /// Creates a `LaserWriterExecutiveResult`.
    public init(stdout: String, stderr: String, rawOutput: String, hasPostScriptError: Bool) {
        self.stdout = stdout
        self.stderr = stderr
        self.rawOutput = rawOutput
        self.hasPostScriptError = hasPostScriptError
    }
}

/// Validation and runtime errors surfaced by ``LaserWriterUtility`` and ``LaserWriterPostScriptBuilder``.
public enum LaserWriterUtilityError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidPrinterName(String)
    case emptyScript
    case postScriptError(String)

    public var description: String {
        switch self {
        case .invalidPrinterName(let reason):
            return "Invalid AppleTalk printer name: \(reason)"
        case .emptyScript:
            return "PostScript input is empty."
        case .postScriptError(let detail):
            return "Printer reported PostScript error: \(detail)"
        }
    }
}

#if !os(WASI)
extension LaserWriterUtilityError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

// MARK: - Pure-Swift PostScript Query/Command Builders & Parsers

/// Pure-Swift, hardware-independent PostScript query generators, administrative command
/// formatters, NBP name validators, and response parsers for Apple LaserWriter & PostScript printers.
///
/// Every method in this namespace is synchronous, deterministic, WASI-safe, and unit-testable
/// without requiring live printer hardware.
public enum LaserWriterPostScriptBuilder {
    /// Maximum byte length of an AppleTalk NBP entity object name in MacRoman encoding
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 7 p. 7-4: 1–31 bytes).
    public static let maxNBPNameBytes = 31

    // MARK: - Escaping & Validation

    /// Escape a Swift string for safe inclusion inside PostScript literal string parentheses `(...)`
    /// per PostScript Language Reference Manual (2nd Ed.), §3.2.2 ("Strings").
    ///
    /// Encodes the string in MacRoman (matching Classic AppleTalk / LaserWriter ROM encoding)
    /// and escapes:
    /// - `\` → `\\`, `(` → `\(`, `)` → `\)`
    /// - `\r` → `\r`, `\n` → `\n`, `\t` → `\t`
    /// - Any other control (`< 0x20`, `0x7F`) or non-ASCII (`>= 0x80`) byte as 3-digit octal `\nnn`.
    ///
    /// This guarantees user-supplied printer names or font paths can never break out of a
    /// PostScript string literal and inject arbitrary PostScript operators.
    public static func escapePostScriptString(_ value: String) -> String {
        let bytes = AppleTalkNameCodec.encode(value, maxBytes: Int.max)
        var out = ""
        out.reserveCapacity(bytes.count)
        for byte in bytes {
            switch byte {
            case 0x5C: // backslash
                out += "\\\\"
            case 0x28: // (
                out += "\\("
            case 0x29: // )
                out += "\\)"
            case 0x0D: // CR
                out += "\\r"
            case 0x0A: // LF
                out += "\\n"
            case 0x09: // TAB
                out += "\\t"
            case 0x20...0x7E:
                out.unicodeScalars.append(UnicodeScalar(byte))
            default:
                // 3-digit octal escape per PLRM §3.2.2 (`\ddd`).
                let d2 = (byte >> 6) & 0x07
                let d1 = (byte >> 3) & 0x07
                let d0 = byte & 0x07
                out += "\\\(d2)\(d1)\(d0)"
            }
        }
        return out
    }

    /// Validate a candidate AppleTalk NBP printer name against *Inside AppleTalk, 2nd Ed.*,
    /// Ch. 7 p. 7-4 (1–31 bytes in MacRoman; no `:`, `@`, `=`, `*`, `≈` (0xC5), or control characters).
    ///
    /// - Returns: The validated MacRoman-encoded name bytes (`1...31` bytes).
    @discardableResult
    public static func validateNBPPrinterName(_ name: String) throws -> Data {
        let trimmed = trimWhitespace(name)
        guard !trimmed.isEmpty else {
            throw LaserWriterUtilityError.invalidPrinterName("Printer name cannot be empty.")
        }

        // Check forbidden NBP entity delimiter / wildcard characters (Inside AppleTalk Ch. 7 p. 7-4).
        let forbiddenChars: [Character] = [":", "@", "=", "*", "\u{2248}"]
        for ch in trimmed {
            if forbiddenChars.contains(ch) {
                throw LaserWriterUtilityError.invalidPrinterName(
                    "Printer name cannot contain NBP metacharacter '\(ch)'."
                )
            }
        }

        // Encode without truncation to verify exact MacRoman byte length <= 31.
        let encoded = AppleTalkNameCodec.encode(trimmed, maxBytes: Int.max)
        for byte in encoded {
            if byte < 0x20 || byte == 0x7F {
                throw LaserWriterUtilityError.invalidPrinterName(
                    "Printer name cannot contain control characters."
                )
            }
            // MacRoman 0xC5 is '≈' (NBP partial-match wildcard).
            if byte == 0xC5 {
                throw LaserWriterUtilityError.invalidPrinterName(
                    "Printer name cannot contain NBP wildcard '≈'."
                )
            }
        }

        guard encoded.count <= maxNBPNameBytes else {
            throw LaserWriterUtilityError.invalidPrinterName(
                "Printer name is \(encoded.count) bytes in MacRoman (maximum is \(maxNBPNameBytes) bytes)."
            )
        }

        return Data(encoded)
    }

    // MARK: - Query & Admin Command Builders

    /// Build a PostScript Level 1/2/3–safe diagnostics query job that queries `product`, `version`,
    /// `revision`, `languagelevel`, `statusdict/pagecount`, `vmstatus`, `statusdict/dostartpage`,
    /// and `statusdict/printername`.
    ///
    /// Uses `known` / `where` guards so PostScript Level 1 printers (LaserWriter Plus, IINT, IINTX)
    /// that lack `languagelevel` or optional `statusdict` keys never raise `undefined` errors.
    /// Per PLRM §8.2, `vmstatus` pushes `level used maximum`, so three consecutive `==` pop
    /// `maximum` (total VM), `used`, and `level` in that exact order.
    public static func buildDiagnosticsQuery() -> Data {
        let script = """
        %!PS-Adobe-2.0 Query\r\
        %%Title: AfterTalk LaserWriter Diagnostics\r\
        %%EndComments\r\
        statusdict begin\r\
        (@@PRODUCT:) print /product where { pop product }{ (Unknown) } ifelse ==\r\
        (@@VERSION:) print /version where { pop version }{ () } ifelse ==\r\
        (@@REVISION:) print /revision where { pop revision }{ () } ifelse ==\r\
        (@@LANGLEVEL:) print /languagelevel where { pop languagelevel }{ 1 } ifelse ==\r\
        (@@PAGECOUNT:) print statusdict /pagecount known { pagecount }{ -1 } ifelse ==\r\
        (@@VMMAX:) print vmstatus ==\r\
        (@@VMUSED:) print ==\r\
        (@@VMLEVEL:) print ==\r\
        (@@DOSTARTPAGE:) print statusdict /dostartpage known { dostartpage }{ (unknown) } ifelse ==\r\
        (@@PRINTERNAME:) print statusdict /printername known { 64 string printername }{ () } ifelse ==\r\
        end flush\r\
        %%EOF\r
        """
        return Data(script.utf8)
    }

    /// Build a standard DSC 2.0 `%%?BeginFontListQuery` job per *Inside AppleTalk, 2nd Ed.*,
    /// Ch. 14 p. 14-38, enumerating `FontDirectory` (plus Level 2 `(*) ... /Font resourceforall`
    /// when available so attached disk/ROM fonts not yet loaded in `FontDirectory` are included).
    public static func buildFontListQuery() -> Data {
        let script = """
        %!PS-Adobe-2.0 Query\r\
        %%Title: AfterTalk Font List Query\r\
        %%EndComments\r\
        %%?BeginFontListQuery\r\
        /resourcestatus where {\r\
          pop (*) { (/) print print (\\r) print flush } 128 string /Font resourceforall\r\
        }{\r\
          FontDirectory { pop == flush } forall\r\
        } ifelse\r\
        (*) = flush\r\
        %%?EndFontListQuery: *\r\
        %%EOF\r
        """
        return Data(script.utf8)
    }

    /// Build a PostScript query checking the current `statusdict/dostartpage` boolean state.
    public static func buildStartupPageQuery() -> Data {
        let script = """
        %!PS-Adobe-2.0 Query\r\
        %%Title: AfterTalk Startup Page Query\r\
        %%EndComments\r\
        (@@DOSTARTPAGE:) print statusdict /dostartpage known { statusdict begin dostartpage end }{ (unknown) } ifelse == flush\r\
        %%EOF\r
        """
        return Data(script.utf8)
    }

    /// Build an `exitserver` PostScript administrative command to persistently enable or disable
    /// the printer's power-on startup page (`statusdict/setdostartpage`, PLRM Appendix D).
    public static func buildSetStartupPageCommand(enabled: Bool, password: UInt32 = 0) -> Data {
        let boolToken = enabled ? "true" : "false"
        let script = """
        %!PS-Adobe-2.0 ExitServer\r\
        %%Title: AfterTalk Set Startup Page\r\
        %%EndComments\r\
        %%BeginExitServer: \(password)\r\
        serverdict begin \(password) exitserver\r\
        %%EndExitServer\r\
        statusdict begin \(boolToken) setdostartpage\r\
        (@@DOSTARTPAGE:) print statusdict /dostartpage known { dostartpage }{ \(boolToken) } ifelse == flush end\r
        """
        return Data(script.utf8)
    }

    /// Build an `exitserver` PostScript administrative command to persistently rename an
    /// AppleTalk printer (`statusdict/setprintername`, PLRM Appendix D).
    ///
    /// Validates `newName` against the 31-byte MacRoman NBP name rules (*Inside AppleTalk*,
    /// Ch. 7 p. 7-4) and escapes all PostScript string metacharacters before emitting the job.
    public static func buildRenamePrinterCommand(newName: String, password: UInt32 = 0) throws -> Data {
        let trimmed = trimWhitespace(newName)
        _ = try validateNBPPrinterName(trimmed)
        let escaped = escapePostScriptString(trimmed)
        let script = """
        %!PS-Adobe-2.0 ExitServer\r\
        %%Title: AfterTalk Rename Printer\r\
        %%EndComments\r\
        %%BeginExitServer: \(password)\r\
        serverdict begin \(password) exitserver\r\
        %%EndExitServer\r\
        statusdict begin (\(escaped)) setprintername\r\
        (@@PRINTERNAME:) print statusdict /printername known { 64 string printername }{ (\(escaped)) } ifelse == flush end\r
        """
        return Data(script.utf8)
    }

    /// Build an interactive PostScript execution payload from a user snippet, appending a
    /// trailing `flush` so `%stdout` output is sent immediately over PAP before EOF.
    public static func buildExecutiveSnippet(_ postScript: String) throws -> Data {
        let trimmed = trimWhitespace(postScript)
        guard !trimmed.isEmpty else {
            throw LaserWriterUtilityError.emptyScript
        }
        var payload = postScript
        if !payload.hasSuffix("\r") && !payload.hasSuffix("\n") {
            payload += "\r"
        }
        // Always flush stdout so the printer emits buffered output over PAP before closing the job.
        if !trimmed.lowercased().hasSuffix("flush") {
            payload += "flush\r"
        }
        return Data(payload.utf8)
    }

    // MARK: - Response Parsers

    /// Parse raw PostScript output from ``buildDiagnosticsQuery()`` (or compatible `statusdict`
    /// / DSC printer queries) into a structured ``LaserWriterDiagnostics`` snapshot.
    public static func parseDiagnosticsOutput(_ data: Data, papStatus: String = "") -> LaserWriterDiagnostics {
        let text = decodePostScriptReply(data)
        let lines = splitPostScriptLines(text)

        var diag = LaserWriterDiagnostics(papStatus: papStatus, rawOutput: text)

        for rawLine in lines {
            let line = trimWhitespace(rawLine)
            if line.isEmpty { continue }

            if let value = taggedValue(in: line, prefix: "@@PRODUCT:") {
                let cleaned = unquotePostScriptValue(value)
                if !cleaned.isEmpty && cleaned.lowercased() != "unknown" {
                    diag.product = cleaned
                }
            } else if let value = taggedValue(in: line, prefix: "@@VERSION:") {
                let cleaned = unquotePostScriptValue(value)
                if !cleaned.isEmpty {
                    diag.version = cleaned
                }
            } else if let value = taggedValue(in: line, prefix: "@@REVISION:") {
                let cleaned = unquotePostScriptValue(value)
                if !cleaned.isEmpty {
                    diag.revision = cleaned
                }
            } else if let value = taggedValue(in: line, prefix: "@@LANGLEVEL:") {
                if let level = Int(unquotePostScriptValue(value)) {
                    diag.languageLevel = level
                }
            } else if let value = taggedValue(in: line, prefix: "@@PAGECOUNT:") {
                if let count = Int(unquotePostScriptValue(value)), count >= 0 {
                    diag.pageCount = count
                }
            } else if let value = taggedValue(in: line, prefix: "@@VMMAX:") {
                if let maxBytes = Int(unquotePostScriptValue(value)), maxBytes >= 0 {
                    diag.vmTotalBytes = maxBytes
                }
            } else if let value = taggedValue(in: line, prefix: "@@VMUSED:") {
                if let usedBytes = Int(unquotePostScriptValue(value)), usedBytes >= 0 {
                    diag.vmUsedBytes = usedBytes
                }
            } else if let value = taggedValue(in: line, prefix: "@@VMLEVEL:") {
                if let level = Int(unquotePostScriptValue(value)), level >= 0 {
                    diag.vmSaveLevel = level
                }
            } else if let value = taggedValue(in: line, prefix: "@@DOSTARTPAGE:") {
                diag.doStartPage = parsePostScriptBool(value)
            } else if let value = taggedValue(in: line, prefix: "@@PRINTERNAME:") {
                let cleaned = unquotePostScriptValue(value)
                if !cleaned.isEmpty {
                    diag.printerName = cleaned
                }
            }
        }

        // Fallback for untagged 3-line `%%?BeginPrinterQuery` replies (product, version, revision).
        if diag.product == nil && diag.version == nil {
            let nonDiagLines = lines
                .map { trimWhitespace($0) }
                .filter { !$0.isEmpty && !$0.hasPrefix("%%[") }
            if nonDiagLines.count >= 3,
               !nonDiagLines[0].hasPrefix("@@") {
                diag.product = unquotePostScriptValue(nonDiagLines[0])
                diag.version = unquotePostScriptValue(nonDiagLines[1])
                diag.revision = unquotePostScriptValue(nonDiagLines[2])
            }
        }

        return diag
    }

    /// Parse raw PostScript output from ``buildFontListQuery()`` (`%%?BeginFontListQuery` /
    /// `FontDirectory`) into a deduplicated, alphabetically sorted list of PostScript font names.
    ///
    /// Handles both `/FontName` (from `==`) and bare `FontName` (from `=`) lines, stops at the
    /// DSC `*` terminator (*Inside AppleTalk*, Ch. 14 p. 14-38), and ignores `%%[ ... ]%%` noise.
    public static func parseFontListOutput(_ data: Data) -> [String] {
        let text = decodePostScriptReply(data)
        let lines = splitPostScriptLines(text)

        var seen = Set<String>()
        var fonts: [String] = []

        for rawLine in lines {
            let line = trimWhitespace(rawLine)
            if line.isEmpty { continue }
            if line == "*" || line == "/*" || line == "(*)" {
                break
            }
            if line.hasPrefix("%%[") || line.hasPrefix("%") {
                continue
            }
            var candidate = unquotePostScriptValue(line)
            if candidate.hasPrefix("/") {
                candidate = String(candidate.dropFirst())
            }
            candidate = trimWhitespace(candidate)
            guard !candidate.isEmpty, candidate != "*" else { continue }
            if seen.insert(candidate).inserted {
                fonts.append(candidate)
            }
        }

        return fonts.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Parse the boolean response of ``buildStartupPageQuery()`` or ``buildSetStartupPageCommand(enabled:password:)``.
    public static func parseStartupPageOutput(_ data: Data) -> Bool? {
        let text = decodePostScriptReply(data)
        for rawLine in splitPostScriptLines(text) {
            let line = trimWhitespace(rawLine)
            if let value = taggedValue(in: line, prefix: "@@DOSTARTPAGE:") {
                return parsePostScriptBool(value)
            }
            if let direct = parsePostScriptBool(line) {
                return direct
            }
        }
        return nil
    }

    /// Split raw PostScript PAP output into clean `stdout` and `stderr` (`%%[ Error: ... ]%%` /
    /// `%%[ OffendingCommand: ... ]%%` / `%%[ Flushing: ... ]%%`) streams.
    public static func parseExecutiveOutput(_ data: Data) -> LaserWriterExecutiveResult {
        let raw = decodePostScriptReply(data)
        let lines = splitPostScriptLines(raw)

        var stdoutLines: [String] = []
        var stderrLines: [String] = []
        var hasError = false

        for line in lines {
            let trimmed = trimWhitespace(line)
            if trimmed.hasPrefix("%%[") && trimmed.hasSuffix("]%%") {
                stderrLines.append(trimmed)
                let lowered = trimmed.lowercased()
                if lowered.contains("error:") || lowered.contains("offendingcommand:") {
                    hasError = true
                }
            } else {
                stdoutLines.append(line)
            }
        }

        // Trim leading/trailing blank lines from stdout while preserving internal formatting.
        while stdoutLines.first.map({ trimWhitespace($0).isEmpty }) == true {
            stdoutLines.removeFirst()
        }
        while stdoutLines.last.map({ trimWhitespace($0).isEmpty }) == true {
            stdoutLines.removeLast()
        }

        return LaserWriterExecutiveResult(
            stdout: stdoutLines.joined(separator: "\n"),
            stderr: stderrLines.joined(separator: "\n"),
            rawOutput: raw,
            hasPostScriptError: hasError
        )
    }

    // MARK: - Private Parsing Helpers

    private static func decodePostScriptReply(_ data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return MacRomanCodec.decode(data) ?? String(decoding: data, as: UTF8.self)
    }

    private static func splitPostScriptLines(_ text: String) -> [String] {
        var lines: [String] = []
        var current = ""
        var prevCR = false
        for scalar in text.unicodeScalars {
            if scalar == "\u{04}" {
                // Ignore ASCII EOT (Ctrl-D) emitted by some serial/LocalTalk PostScript interpreters.
                continue
            }
            if scalar == "\r" {
                lines.append(current)
                current = ""
                prevCR = true
            } else if scalar == "\n" {
                if !prevCR {
                    lines.append(current)
                    current = ""
                }
                prevCR = false
            } else {
                prevCR = false
                current.unicodeScalars.append(scalar)
            }
        }
        if !current.isEmpty {
            lines.append(current)
        }
        return lines
    }

    private static func taggedValue(in line: String, prefix: String) -> String? {
        guard line.hasPrefix(prefix) else { return nil }
        return trimWhitespace(String(line.dropFirst(prefix.count)))
    }

    /// Unquote a PostScript `==` literal string `(LaserWriter 16/600 PS)` or `"..."` and
    /// unescape PostScript backslash escapes (`\(`, `\)`, `\\`, `\r`, `\n`, `\t`, `\nnn`).
    internal static func unquotePostScriptValue(_ raw: String) -> String {
        let trimmed = trimWhitespace(raw)
        guard trimmed.count >= 2 else { return trimmed }

        if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") {
            return String(trimmed.dropFirst().dropLast())
        }
        guard trimmed.hasPrefix("(") && trimmed.hasSuffix(")") else {
            return trimmed
        }

        let inner = trimmed.dropFirst().dropLast()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(inner.utf8.count)
        var idx = inner.startIndex
        while idx < inner.endIndex {
            let ch = inner[idx]
            if ch == "\\" {
                let next = inner.index(after: idx)
                guard next < inner.endIndex else { break }
                let esc = inner[next]
                switch esc {
                case "n":
                    bytes.append(0x0A)
                    idx = inner.index(after: next)
                case "r":
                    bytes.append(0x0D)
                    idx = inner.index(after: next)
                case "t":
                    bytes.append(0x09)
                    idx = inner.index(after: next)
                case "\\", "(", ")":
                    bytes.append(contentsOf: String(esc).utf8)
                    idx = inner.index(after: next)
                case "0"..."7":
                    // Up to 3 octal digits per PLRM §3.2.2.
                    var octVal = 0
                    var cursor = next
                    var digits = 0
                    while cursor < inner.endIndex, digits < 3,
                          let ascii = inner[cursor].asciiValue,
                          ascii >= 0x30 && ascii <= 0x37 {
                        octVal = (octVal * 8) + Int(ascii - 0x30)
                        cursor = inner.index(after: cursor)
                        digits += 1
                    }
                    bytes.append(UInt8(octVal & 0xFF))
                    idx = cursor
                default:
                    bytes.append(contentsOf: String(esc).utf8)
                    idx = inner.index(after: next)
                }
            } else {
                bytes.append(contentsOf: String(ch).utf8)
                idx = inner.index(after: idx)
            }
        }
        let data = Data(bytes)
        return String(data: data, encoding: .utf8) ?? AppleTalkNameCodec.decode(data)
    }

    private static func parsePostScriptBool(_ raw: String) -> Bool? {
        switch unquotePostScriptValue(raw).lowercased() {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    private static func trimWhitespace(_ text: String) -> String {
        var s = text[...]
        while let first = s.first, first == " " || first == "\t" || first == "\r" || first == "\n" {
            s = s.dropFirst()
        }
        while let last = s.last, last == " " || last == "\t" || last == "\r" || last == "\n" {
            s = s.dropLast()
        }
        return String(s)
    }
}

// MARK: - Bidirectional PAP LaserWriter Utility Client

/// High-level bidirectional LaserWriter Utility client operating over ``PAPClient``.
///
/// Mirrors Apple's Classic Mac *LaserWriter Utility* / *Apple Printer Utility* over AppleTalk PAP
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 10 pp. 10-10–10-18 & Ch. 14 pp. 14-28–14-43):
/// - Connectionless PAP `SendStatus` + bidirectional PostScript diagnostics (`pagecount`,
///   `vmstatus`, `product`, `version`, `revision`, `languagelevel`, `dostartpage`, `printername`)
/// - Installed font enumeration (`%%?BeginFontListQuery` / `FontDirectory`)
/// - Startup page toggle (`exitserver` + `setdostartpage`)
/// - AppleTalk NBP printer rename (`exitserver` + `setprintername`)
/// - Type 1 font download (`.pfa`, `.pfb`, Classic Mac `'LWFN'`) to RAM or printer disk
/// - Interactive PostScript snippet execution returning separated `stdout` and `stderr`
public struct LaserWriterUtility: Sendable {
    /// Underlying PAP workstation client.
    public let client: PAPClient
    /// Target printer's PAP Server Listening Socket (SLS) AppleTalk address.
    public let sls: AppleTalkAddress
    /// PAP flow quantum negotiated for utility queries and font transfers (default `8` = 4096 B).
    public let flowQuantum: UInt8

    /// Create a LaserWriter Utility session bound to a `PAPClient` and target printer SLS address.
    public init(
        client: PAPClient,
        sls: AppleTalkAddress,
        flowQuantum: UInt8 = PAPConstants.defaultFlowQuantum
    ) {
        self.client = client
        self.sls = sls
        self.flowQuantum = flowQuantum
    }

    /// Query live PAP status and full PostScript printer diagnostics (product, version, revision,
    /// language level, engine page count, VM RAM, startup page setting, and NBP printer name).
    public func queryDiagnostics(
        statusHandler: (@Sendable (String) -> Void)? = nil
    ) async throws -> LaserWriterDiagnostics {
        // 1. Fetch live connectionless PAP status first (tolerate failure if printer only answers OpenConn).
        let papStatus = (try? await client.getStatus(at: sls)) ?? ""
        statusHandler?(papStatus)

        // 2. Run bidirectional PostScript diagnostics query over PAP.
        let query = LaserWriterPostScriptBuilder.buildDiagnosticsQuery()
        let reply = try await client.sendQuery(
            query,
            to: sls,
            flowQuantum: flowQuantum,
            statusHandler: statusHandler
        )
        return LaserWriterPostScriptBuilder.parseDiagnosticsOutput(reply, papStatus: papStatus)
    }

    /// Query installed ROM, RAM, and disk fonts from the printer via `%%?BeginFontListQuery` / `FontDirectory`.
    public func listFonts(
        statusHandler: (@Sendable (String) -> Void)? = nil
    ) async throws -> [String] {
        let query = LaserWriterPostScriptBuilder.buildFontListQuery()
        let reply = try await client.sendQuery(
            query,
            to: sls,
            flowQuantum: flowQuantum,
            statusHandler: statusHandler
        )
        return LaserWriterPostScriptBuilder.parseFontListOutput(reply)
    }

    /// Query whether the printer's power-on startup page (`statusdict/dostartpage`) is enabled.
    public func queryStartupPage(
        statusHandler: (@Sendable (String) -> Void)? = nil
    ) async throws -> Bool? {
        let query = LaserWriterPostScriptBuilder.buildStartupPageQuery()
        let reply = try await client.sendQuery(
            query,
            to: sls,
            flowQuantum: flowQuantum,
            statusHandler: statusHandler
        )
        return LaserWriterPostScriptBuilder.parseStartupPageOutput(reply)
    }

    /// Enable or disable the printer's persistent power-on startup page (`setdostartpage`) via `exitserver`.
    ///
    /// - Returns: Confirmed `dostartpage` state reported by the printer (or `enabled` if silent).
    @discardableResult
    public func setStartupPage(
        enabled: Bool,
        password: UInt32 = 0,
        statusHandler: (@Sendable (String) -> Void)? = nil
    ) async throws -> Bool {
        let command = LaserWriterPostScriptBuilder.buildSetStartupPageCommand(enabled: enabled, password: password)
        let reply = try await client.sendQuery(
            command,
            to: sls,
            flowQuantum: flowQuantum,
            statusHandler: statusHandler
        )
        let exec = LaserWriterPostScriptBuilder.parseExecutiveOutput(reply)
        if exec.hasPostScriptError {
            throw LaserWriterUtilityError.postScriptError(exec.stderr)
        }
        return LaserWriterPostScriptBuilder.parseStartupPageOutput(reply) ?? enabled
    }

    /// Persistently rename the printer's AppleTalk NBP name (`statusdict/setprintername`) via `exitserver`.
    ///
    /// Validates `newName` against the 31-byte MacRoman NBP name specification before sending.
    public func renamePrinter(
        to newName: String,
        password: UInt32 = 0,
        statusHandler: (@Sendable (String) -> Void)? = nil
    ) async throws {
        let command = try LaserWriterPostScriptBuilder.buildRenamePrinterCommand(newName: newName, password: password)
        let reply = try await client.sendQuery(
            command,
            to: sls,
            flowQuantum: flowQuantum,
            statusHandler: statusHandler
        )
        let exec = LaserWriterPostScriptBuilder.parseExecutiveOutput(reply)
        if exec.hasPostScriptError {
            throw LaserWriterUtilityError.postScriptError(exec.stderr)
        }
    }

    /// Download a converted PostScript Type 1 font (`.pfa`, `.pfb`, or Classic Mac `'LWFN'`)
    /// to printer RAM or an attached printer font disk over PAP.
    @discardableResult
    public func downloadFont(
        _ font: ConvertedPostScriptFont,
        destination: PostScriptFontDestination = .ram,
        password: UInt32 = 0,
        statusHandler: (@Sendable (String) -> Void)? = nil,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> LaserWriterExecutiveResult {
        let payload = try PostScriptFontConverter.wrapForDownload(
            font,
            destination: destination,
            password: password
        )
        let reply = try await client.sendQuery(
            payload,
            to: sls,
            flowQuantum: flowQuantum,
            statusHandler: statusHandler,
            progress: progress
        )
        let exec = LaserWriterPostScriptBuilder.parseExecutiveOutput(reply)
        if exec.hasPostScriptError {
            throw LaserWriterUtilityError.postScriptError(exec.stderr)
        }
        return exec
    }

    /// Execute an arbitrary PostScript snippet over PAP and return separated `stdout` and `stderr`.
    public func execute(
        _ postScript: String,
        statusHandler: (@Sendable (String) -> Void)? = nil
    ) async throws -> LaserWriterExecutiveResult {
        let payload = try LaserWriterPostScriptBuilder.buildExecutiveSnippet(postScript)
        let reply = try await client.sendQuery(
            payload,
            to: sls,
            flowQuantum: flowQuantum,
            statusHandler: statusHandler
        )
        return LaserWriterPostScriptBuilder.parseExecutiveOutput(reply)
    }
}

/// Alias matching the alternative naming referenced in issue #354.
public typealias PAPPrinterUtility = LaserWriterUtility
