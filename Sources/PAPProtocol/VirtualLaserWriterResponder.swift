// VirtualLaserWriterResponder.swift
// PAPProtocol
//
// Stateful virtual PostScript printer responder for LaserWriter Utility queries,
// `exitserver` administration (`setdostartpage`, `setprintername`, font downloads),
// and interactive PostScript `executive` console snippets inside `PAPServer` and tests.
//
// Authoritative specifications:
// - Inside AppleTalk, Second Edition (1990), Chapter 14: Print Spooling Architecture
//   (pp. 14-28–14-43: DSC 2.0 queries and `exitserver`)
// - PostScript Language Reference Manual, Second Edition (PLRM), §8.2 & Appendix D

public import Foundation
import Utilities

/// Mutable runtime state and lightweight PostScript utility responder hosted inside
/// a virtual LaserWriter ``PAPServer`` (and reusable in loopback unit tests and WASI `/demo/`).
///
/// Tracks live `pageCount`, `doStartPage`, `printerName`, `fonts` (including dynamically
/// downloaded Type 1 fonts), and VM usage across sequential PAP utility connections.
public struct VirtualLaserWriterState: Sendable {
    public var profile: PostScriptPrinterProfile
    public var printerName: String
    public var pageCount: Int
    public var vmTotalBytes: Int
    public var vmUsedBytes: Int
    public var doStartPage: Bool
    public var fonts: [String]

    /// Creates initial virtual LaserWriter utility state from a `PostScriptPrinterProfile` and NBP name.
    public init(profile: PostScriptPrinterProfile = .laserWriter16_600PS, printerName: String = "AfterTalk LaserWriter") {
        self.profile = profile
        self.printerName = printerName
        self.pageCount = profile.pageCount
        self.vmTotalBytes = max(profile.vmTotalBytes, profile.freeVM + 1_048_576)
        self.vmUsedBytes = max(1_048_576, self.vmTotalBytes - profile.freeVM)
        self.doStartPage = profile.doStartPage
        self.fonts = profile.fonts
    }

    /// Snapshot an updated `PostScriptPrinterProfile` reflecting any downloaded fonts or state changes.
    public var effectiveProfile: PostScriptPrinterProfile {
        var copy = profile
        copy.fonts = fonts
        copy.pageCount = pageCount
        copy.vmTotalBytes = vmTotalBytes
        copy.freeVM = max(0, vmTotalBytes - vmUsedBytes)
        copy.doStartPage = doStartPage
        return copy
    }

    /// Record completed printed pages so `statusdict/pagecount` advances realistically.
    ///
    /// `count` originates from the client's `%%Pages:` comment (*Inside AppleTalk* Ch. 14
    /// p. 14-27), so the addition saturates instead of trapping on `Int` overflow.
    public mutating func recordPrintedPages(_ count: Int) {
        let (sum, overflow) = pageCount.addingReportingOverflow(max(1, count))
        pageCount = overflow ? Int.max : sum
    }

    /// Determine whether `data` is a LaserWriter Utility query, `exitserver` administrative job,
    /// or interactive PostScript snippet that should be answered directly instead of saved as a print job.
    public func isUtilityPayload(_ data: Data) -> Bool {
        let text = decodeText(data)
        // Never hijack standard printable PostScript documents containing `showpage` or `%%Page:`.
        if text.contains("showpage") || text.contains("%%Page:") || text.contains("copypage") {
            return false
        }
        // Tagged diagnostics / startup-page queries
        if text.contains("@@PRODUCT:") || text.contains("@@DOSTARTPAGE:") {
            return true
        }
        // ExitServer administrative commands & font downloads
        if text.contains("exitserver")
            && (text.contains("setdostartpage")
                || text.contains("setprintername")
                || text.contains("@@FONT_LOADED:")
                || text.contains("@@FONT_SAVED_DISK:")
                || text.contains("/FontName")) {
            return true
        }
        // Interactive console snippets (no `%!PS-Adobe` document header, explicitly prints/flushes output).
        // A query is never delivered as a print job, so everything in it must be PostScript: a text
        // file that merely contains the word "print" or an equals sign is a document.
        let trimmed = trim(text)
        if !trimmed.hasPrefix("%!PS-Adobe")
            && !trimmed.hasPrefix("%!PS")
            && (trimmed.contains("==")
                || trimmed.contains(" =")
                || trimmed.contains("\n=")
                || trimmed.contains("\r=")
                || trimmed.contains("print")
                || trimmed.contains("pstack")
                || trimmed.contains("vmstatus")
                || trimmed.contains("pagecount")
                || trimmed.contains("dostartpage")
                || trimmed.contains("FontDirectory")
                || trimmed.hasSuffix("flush")) {
            return isConsoleSnippet(trimmed)
        }
        return false
    }

    /// Longest console snippet, far above anything typed by hand.
    private static let maxSnippetBytes = 64 * 1024
    private static let maxOperandStack = 500
    /// Longest PostScript name (PLRM 2nd Ed., Appendix B).
    private static let maxFontNameBytes = 127
    /// Most fonts listed. They stay until the printer is stopped, and every font list query repeats them all.
    private static let maxFonts = 1_000
    private static let maxSnippetOutputBytes = 256 * 1024

    /// Whether `source` is short, ends with an operator, and consists only of PostScript literals,
    /// built-in operators and names it defines itself (PLRM 2nd Ed. §3.2.2).
    ///
    /// A mistyped operator must still get its "undefined" error, so other words are allowed when the
    /// last token only prints the operand stack (`==`, `=`, `pstack`) or is a `flush` on its own
    /// line, as ``LaserWriterPostScriptBuilder/buildExecutiveSnippet(_:)`` adds. No plain text ends so.
    private func isConsoleSnippet(_ source: String) -> Bool {
        let bytes = Array(source.utf8)
        guard bytes.count <= Self.maxSnippetBytes else { return false }
        let tokens = PostScriptSyntaxHighlighter.tokenize(source)
        func text(_ token: PostScriptHighlightToken) -> String {
            String(decoding: bytes[token.utf8Range], as: UTF8.self)
        }
        let defined = Set(tokens.lazy.filter { $0.kind == .name }.map { String(text($0).drop { $0 == "/" }) })
        let last = tokens.last { token in
            token.kind != .comment && !(token.kind == .plain && text(token).allSatisfy(\.isWhitespace))
        }
        guard let last, last.kind == .operator else { return false }
        let start = last.utf8Range.lowerBound
        let isOnOwnLine = start > 0 && (bytes[start - 1] == 0x0D || bytes[start - 1] == 0x0A)
        let allowsOtherWords = ["==", "=", "pstack"].contains(text(last)) || (text(last) == "flush" && isOnOwnLine)
        for token in tokens {
            switch token.kind {
            case .plain where !allowsOtherWords:
                // Adjacent unknown words and whitespace share one token.
                let words = text(token).split { $0.isWhitespace || $0 == "\0" }
                guard words.allSatisfy({ defined.contains(String($0)) }) else { return false }
            case .delimiter:
                if text(token) == ")" { return false }
            case .plain, .operator, .comment, .errorDiagnostic, .string, .name, .number:
                break
            }
        }
        return true
    }

    /// Evaluate a LaserWriter Utility query, `exitserver` admin command, font download, or
    /// interactive PostScript snippet against this virtual printer's state and return the
    /// CR-terminated `%stdout`/`%stderr` reply bytes to transmit over PAP.
    public mutating func handleUtilityPayload(_ data: Data) -> Data {
        let text = decodeText(data)

        // 1. Full diagnostics query (`LaserWriterPostScriptBuilder.buildDiagnosticsQuery()`).
        if text.contains("@@PRODUCT:") {
            let escapedProduct = LaserWriterPostScriptBuilder.escapePostScriptString(profile.product)
            let escapedVersion = LaserWriterPostScriptBuilder.escapePostScriptString(profile.version)
            let escapedName = LaserWriterPostScriptBuilder.escapePostScriptString(printerName)
            let reply = """
            @@PRODUCT:(\(escapedProduct))\r\
            @@VERSION:(\(escapedVersion))\r\
            @@REVISION:\(profile.revision)\r\
            @@LANGLEVEL:\(profile.languageLevel)\r\
            @@PAGECOUNT:\(pageCount)\r\
            @@VMMAX:\(vmTotalBytes)\r\
            @@VMUSED:\(vmUsedBytes)\r\
            @@VMLEVEL:0\r\
            @@DOSTARTPAGE:\(doStartPage ? "true" : "false")\r\
            @@PRINTERNAME:(\(escapedName))\r
            """
            return Data(reply.utf8)
        }

        // 2. Set startup page (`setdostartpage`).
        if text.contains("setdostartpage") {
            if text.contains("true setdostartpage") {
                doStartPage = true
            } else if text.contains("false setdostartpage") {
                doStartPage = false
            }
            return Data("@@DOSTARTPAGE:\(doStartPage ? "true" : "false")\r".utf8)
        }

        // 3. Startup page query only (`@@DOSTARTPAGE:` without `setdostartpage`).
        if text.contains("@@DOSTARTPAGE:") {
            return Data("@@DOSTARTPAGE:\(doStartPage ? "true" : "false")\r".utf8)
        }

        // 4. Rename printer (`setprintername`).
        if text.contains("setprintername") {
            if let extracted = extractParenLiteralBefore(marker: "setprintername", in: text) {
                let decoded = LaserWriterPostScriptBuilder.unquotePostScriptValue("(\(extracted))")
                if !decoded.isEmpty {
                    printerName = decoded
                }
            }
            let escapedName = LaserWriterPostScriptBuilder.escapePostScriptString(printerName)
            return Data("@@PRINTERNAME:(\(escapedName))\r".utf8)
        }

        // 5. Font download (RAM or disk `exitserver` job).
        if text.contains("@@FONT_LOADED:") || text.contains("@@FONT_SAVED_DISK:") || (text.contains("exitserver") && text.contains("/FontName")) {
            let fontName = PostScriptFontConverter.extractFontName(from: data)
                ?? extractParenLiteralAfter(marker: "AfterTalk Disk Font Download ", in: text)
                ?? extractParenLiteralAfter(marker: "AfterTalk Font Download ", in: text)
                ?? "DownloadedFont"
            // A name longer than PostScript allows, or one font too many, is taken but not listed.
            if !fonts.contains(fontName), fontName.utf8.count <= Self.maxFontNameBytes, fonts.count < Self.maxFonts {
                fonts.append(fontName)
                fonts.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                // Account for font dictionary VM consumption (~48 KiB typical Type 1 font).
                vmUsedBytes = min(vmTotalBytes, vmUsedBytes + max(16_384, data.count))
            }
            let tag = text.contains("@@FONT_SAVED_DISK:") ? "@@FONT_SAVED_DISK:" : "@@FONT_LOADED:"
            let escaped = LaserWriterPostScriptBuilder.escapePostScriptString(fontName)
            return Data("\(tag)(\(escaped))\r".utf8)
        }

        // 6. Standard DSC `%%?Begin...` queries (e.g. `%%?BeginFontListQuery`).
        let dscResponder = PostScriptQueryResponder(profile: effectiveProfile)
        if dscResponder.hasCompleteQueryBlock(data) {
            return dscResponder.respond(to: data)
        }

        // 7. Lightweight interactive PostScript stack evaluator for console/executive snippets.
        return Data(evaluateInteractiveSnippet(text).utf8)
    }

    // MARK: - Lightweight PostScript Console Evaluator

    private enum PSValue {
        case int(Int)
        case real(Double)
        case bool(Bool)
        case string(String)
        case name(String)

        var formattedEqual: String {
            switch self {
            case .int(let n): return "\(n)"
            case .real(let r): return "\(r)"
            case .bool(let b): return b ? "true" : "false"
            case .string(let s): return s
            case .name(let n): return n
            }
        }

        var formattedDoubleEqual: String {
            switch self {
            case .int(let n): return "\(n)"
            case .real(let r): return "\(r)"
            case .bool(let b): return b ? "true" : "false"
            case .string(let s): return "(\(LaserWriterPostScriptBuilder.escapePostScriptString(s)))"
            case .name(let n): return "/\(n)"
            }
        }
    }

    /// Evaluate common PostScript diagnostic & stack expressions (`product`, `version`,
    /// `revision`, `languagelevel`, `pagecount`, `vmstatus`, `dostartpage`, `printername`,
    /// `FontDirectory`, arithmetic, string/stack output) for virtual printer demos & tests.
    private func evaluateInteractiveSnippet(_ source: String) -> String {
        let tokens = tokenizePostScript(source)
        var stack: [PSValue] = []
        var output = ""

        var idx = 0
        while idx < tokens.count {
            // A LaserWriter's operand stack holds 500 objects (PLRM 2nd Ed., Appendix B). The output is limited too,
            // because every `pstack` prints the whole stack again.
            if stack.count > Self.maxOperandStack {
                return output + "%%[ Error: stackoverflow; OffendingCommand: \(tokens[idx - 1]) ]%%\r"
            }
            if output.utf8.count > Self.maxSnippetOutputBytes {
                return output + "%%[ Error: limitcheck; OffendingCommand: \(tokens[idx - 1]) ]%%\r"
            }
            let tok = tokens[idx]
            idx += 1

            // Skip dictionary / procedure noise tokens used in common idioms like `statusdict begin ... end`.
            switch tok {
            case "statusdict", "systemdict", "serverdict", "begin", "end", "flush", "exec":
                continue
            case "product":
                stack.append(.string(profile.product))
            case "version":
                stack.append(.string(profile.version))
            case "revision":
                stack.append(.int(Int(profile.revision) ?? 1))
            case "languagelevel":
                stack.append(.int(profile.languageLevel))
            case "pagecount":
                stack.append(.int(pageCount))
            case "dostartpage":
                stack.append(.bool(doStartPage))
            case "printername":
                // `printername` takes a string buffer on stack if present.
                if case .string = stack.last { _ = stack.popLast() }
                stack.append(.string(printerName))
            case "vmstatus":
                // PLRM §8.2: pushes `level used maximum`.
                stack.append(.int(0))
                stack.append(.int(vmUsedBytes))
                stack.append(.int(vmTotalBytes))
            case "FontDirectory":
                // Handle common `FontDirectory length` or `FontDirectory { ... } forall` idioms.
                if idx < tokens.count && tokens[idx] == "length" {
                    idx += 1
                    stack.append(.int(fonts.count))
                } else {
                    for font in fonts {
                        output += "/\(font)\r"
                    }
                    // Skip trailing `{ ... } forall` block if present.
                    if idx < tokens.count && tokens[idx] == "{" {
                        while idx < tokens.count && tokens[idx] != "forall" {
                            idx += 1
                        }
                        if idx < tokens.count && tokens[idx] == "forall" {
                            idx += 1
                        }
                    }
                }
            case "string":
                if case .int = stack.last { _ = stack.popLast() }
                stack.append(.string(""))
            case "true":
                stack.append(.bool(true))
            case "false":
                stack.append(.bool(false))
            case "pop":
                _ = stack.popLast()
            case "dup":
                if let top = stack.last { stack.append(top) }
            case "exch":
                if stack.count >= 2 {
                    let a = stack.removeLast()
                    let b = stack.removeLast()
                    stack.append(a)
                    stack.append(b)
                }
            case "clear":
                stack.removeAll()
            case "count":
                stack.append(.int(stack.count))
            case "add":
                if let b = popNumber(&stack), let a = popNumber(&stack) {
                    pushNumber(a + b, to: &stack)
                }
            case "sub":
                if let b = popNumber(&stack), let a = popNumber(&stack) {
                    pushNumber(a - b, to: &stack)
                }
            case "mul":
                if let b = popNumber(&stack), let a = popNumber(&stack) {
                    pushNumber(a * b, to: &stack)
                }
            case "div":
                if let b = popNumber(&stack), let a = popNumber(&stack), b != 0 {
                    stack.append(.real(a / b))
                }
            case "idiv":
                // PLRM §8.2 `idiv`: integer quotient truncated toward zero. `Int(Double)` traps
                // on NaN, infinity and out-of-range magnitudes, and `Int.min / -1` overflows, so
                // unrepresentable operands or results report a PostScript error instead.
                if let b = popNumber(&stack), let a = popNumber(&stack) {
                    guard let ai = Int(exactly: a.rounded(.towardZero)),
                          let bi = Int(exactly: b.rounded(.towardZero)) else {
                        output += "%%[ Error: rangecheck; OffendingCommand: idiv ]%%\r"
                        return output
                    }
                    guard bi != 0 else {
                        output += "%%[ Error: undefinedresult; OffendingCommand: idiv ]%%\r"
                        return output
                    }
                    let (quotient, overflow) = ai.dividedReportingOverflow(by: bi)
                    guard !overflow else {
                        output += "%%[ Error: undefinedresult; OffendingCommand: idiv ]%%\r"
                        return output
                    }
                    stack.append(.int(quotient))
                }
            case "=":
                if let top = stack.popLast() {
                    output += top.formattedEqual + "\r"
                } else {
                    output += "%%[ Error: stackunderflow; OffendingCommand: = ]%%\r"
                    return output
                }
            case "==":
                if let top = stack.popLast() {
                    output += top.formattedDoubleEqual + "\r"
                } else {
                    output += "%%[ Error: stackunderflow; OffendingCommand: == ]%%\r"
                    return output
                }
            case "print":
                if let top = stack.popLast() {
                    output += top.formattedEqual
                } else {
                    output += "%%[ Error: stackunderflow; OffendingCommand: print ]%%\r"
                    return output
                }
            case "pstack", "stack":
                for val in stack.reversed() {
                    output += (tok == "pstack" ? val.formattedDoubleEqual : val.formattedEqual) + "\r"
                }
            case ")":
                // Unmatched `)`: PostScript stops with `syntaxerror` (PLRM 3rd Ed. §3.2.2, §8.2).
                output += "%%[ Error: syntaxerror; OffendingCommand: ) ]%%\r"
                return output
            default:
                if tok.hasPrefix("(") && tok.hasSuffix(")") {
                    stack.append(.string(LaserWriterPostScriptBuilder.unquotePostScriptValue(tok)))
                } else if tok.hasPrefix("/") {
                    stack.append(.name(String(tok.dropFirst())))
                } else if let n = Int(tok) {
                    stack.append(.int(n))
                } else if let r = Double(tok) {
                    stack.append(.real(r))
                } else if tok == "{" || tok == "}" {
                    continue
                } else {
                    output += "%%[ Error: undefined; OffendingCommand: \(tok) ]%%\r"
                    return output
                }
            }
        }

        return output
    }

    private func popNumber(_ stack: inout [PSValue]) -> Double? {
        guard let last = stack.popLast() else { return nil }
        switch last {
        case .int(let n): return Double(n)
        case .real(let r): return r
        default: return nil
        }
    }

    private func pushNumber(_ value: Double, to stack: inout [PSValue]) {
        if value.rounded() == value, let i = Int(exactly: value) {
            stack.append(.int(i))
        } else {
            stack.append(.real(value))
        }
    }

    /// Minimal PostScript lexer handling comments (`%...`), nested literal strings `(...)`,
    /// literal names `/foo`, braces, and whitespace-delimited tokens.
    private func tokenizePostScript(_ text: String) -> [String] {
        // Scalars, not characters: Swift sees CR LF as one character that equals neither.
        let source = text.unicodeScalars
        var tokens: [String] = []
        var idx = source.startIndex

        while idx < source.endIndex {
            let ch = source[idx]
            // Whitespace
            if ch == " " || ch == "\t" || ch == "\r" || ch == "\n" {
                idx = source.index(after: idx)
                continue
            }
            // Comment until EOL
            if ch == "%" {
                while idx < source.endIndex && source[idx] != "\r" && source[idx] != "\n" {
                    idx = source.index(after: idx)
                }
                continue
            }
            // Literal string `(...)` with balanced parentheses and backslash escapes
            if ch == "(" {
                let start = idx
                var depth = 0
                while idx < source.endIndex {
                    let c = source[idx]
                    if c == "\\" {
                        idx = source.index(after: idx)
                        if idx < source.endIndex { idx = source.index(after: idx) }
                        continue
                    }
                    if c == "(" { depth += 1 }
                    if c == ")" {
                        depth -= 1
                        idx = source.index(after: idx)
                        if depth == 0 { break }
                        continue
                    }
                    idx = source.index(after: idx)
                }
                tokens.append(String(source[start..<idx]))
                continue
            }
            // Braces as standalone tokens
            if ch == "{" || ch == "}" {
                tokens.append(String(ch))
                idx = source.index(after: idx)
                continue
            }
            // Regular token (including `/name`)
            let start = idx
            while idx < source.endIndex {
                let c = source[idx]
                if c == " " || c == "\t" || c == "\r" || c == "\n" || c == "(" || c == ")" || c == "{" || c == "}" || c == "%" {
                    break
                }
                idx = source.index(after: idx)
            }
            if idx == start {
                // Only a `)` with no `(` before it stops here with nothing taken: every other
                // delimiter was handled above. Make it a token of its own (the evaluator reports
                // the syntax error), so that every pass of this loop moves forward.
                idx = source.index(after: idx)
            }
            tokens.append(String(source[start..<idx]))
        }
        return tokens
    }

    // MARK: - Private Text Helpers

    private func decodeText(_ data: Data) -> String {
        String(data: data, encoding: .utf8)
            ?? MacRomanCodec.decode(data)
            ?? String(decoding: data, as: UTF8.self)
    }

    private func trim(_ text: String) -> String {
        var s = text[...]
        while let first = s.first, first == " " || first == "\t" || first == "\r" || first == "\n" {
            s = s.dropFirst()
        }
        while let last = s.last, last == " " || last == "\t" || last == "\r" || last == "\n" {
            s = s.dropLast()
        }
        return String(s)
    }

    private func extractParenLiteralBefore(marker: String, in text: String) -> String? {
        guard let markerRange = text.range(of: marker) else { return nil }
        let prefix = text[..<markerRange.lowerBound]
        guard let closeIdx = prefix.lastIndex(of: ")") else { return nil }
        var depth = 0
        var idx = closeIdx
        while true {
            let ch = prefix[idx]
            if ch == ")" {
                depth += 1
            } else if ch == "(" {
                depth -= 1
                if depth == 0 {
                    let innerStart = prefix.index(after: idx)
                    return String(prefix[innerStart..<closeIdx])
                }
            }
            if idx == prefix.startIndex { break }
            idx = prefix.index(before: idx)
        }
        return nil
    }

    private func extractParenLiteralAfter(marker: String, in text: String) -> String? {
        guard let markerRange = text.range(of: marker) else { return nil }
        let suffix = text[markerRange.upperBound...]
        guard let openIdx = suffix.firstIndex(of: "(") else { return nil }
        guard let closeIdx = suffix[suffix.index(after: openIdx)...].firstIndex(of: ")") else { return nil }
        return String(suffix[suffix.index(after: openIdx)..<closeIdx])
    }
}
