// PostScriptSyntaxHighlighter.swift
// PAPProtocol
//
// Pure-Swift, deterministic, zero-regex byte-level PostScript tokenizer for
// real-time syntax highlighting in the LaserWriter Utility PostScript Console.
//
// Authoritative specifications:
// - PostScript Language Reference Manual, Second Edition (PLRM), §3.2 ("Syntax"):
//   - §3.2.1: Whitespace (`NUL`, `TAB`, `LF`, `FF`, `CR`, `SP`) and delimiter characters
//     (`(`, `)`, `<`, `>`, `[`, `]`, `{`, `}`, `/`, `%`)
//   - §3.2.2: Comments (`%...`, DSC `%%...`, error framing `%%[ Error: ... ]%%`),
//     literal strings `(...)` with balanced parentheses and backslash escapes,
//     hexadecimal strings `<...>`, ASCII85 strings `<~...~>`, literal/immediately-evaluated
//     names `/Name` and `//Name`, integers, reals, and radix integers (`base#digits`)
//   - §8.2 & Appendix D: Built-in PostScript operators and `statusdict`/`serverdict` keys
//
// Design invariants:
// - Contiguous, non-overlapping UTF-8 byte spans covering `0..<source.utf8.count`
//   (never splitting multi-byte UTF-8 scalars).
// - Pure `Foundation`-free / `SwiftImGui`-free value types (`Sendable`, `Equatable`) so
//   the lexer lives in `PAPProtocol` and is reusable across macOS, Linux, and WASI.

/// Semantic token category emitted by ``PostScriptSyntaxHighlighter``.
///
/// Maps directly to PostScript lexical classes in PLRM 2nd Ed., §3.2.2, plus
/// printer `%stderr` error framing (`%%[ Error: ... ]%%`).
public enum PostScriptTokenKind: String, Equatable, Sendable, CaseIterable {
    /// PostScript comment (`%...`, DSC `%%...`) per PLRM §3.2.2.
    case comment
    /// Printer PostScript error or offending-command diagnostic (`%%[ Error: ... ]%%`).
    case errorDiagnostic
    /// Parenthesized literal string `(...)`, hexadecimal `<...>`, or ASCII85 `<~...~>` string.
    case string
    /// Literal name `/Name` or immediately evaluated name `//Name` per PLRM §3.2.2.
    case name
    /// Signed/unsigned integer, floating-point real, or radix integer (`16#FF`) per PLRM §3.2.2.
    case number
    /// Built-in PostScript operator, dictionary, boolean, or `statusdict`/`serverdict` keyword.
    case `operator`
    /// Structural procedure, array, or dictionary delimiter (`{ }`, `[ ]`, `<< >>`).
    case delimiter
    /// Whitespace and user-defined executable identifiers.
    case plain
}

/// One classified UTF-8 byte span produced by ``PostScriptSyntaxHighlighter``.
public struct PostScriptHighlightToken: Equatable, Sendable {
    /// Half-open UTF-8 byte range within the tokenized source string.
    public let utf8Range: Range<Int>
    /// Semantic PostScript lexical class.
    public let kind: PostScriptTokenKind
    /// `true` when this token benefits from subtle bold emphasis (operators, delimiters, errors).
    public let isBold: Bool

    /// Creates a classified PostScript highlight token.
    public init(utf8Range: Range<Int>, kind: PostScriptTokenKind, isBold: Bool = false) {
        self.utf8Range = utf8Range
        self.kind = kind
        self.isBold = isBold
    }
}

/// Pure-Swift, finite-state PostScript lexical scanner producing contiguous UTF-8 byte spans
/// for real-time syntax highlighting of PostScript Level 1/2/3 snippets and printer output.
///
/// Implements the exact delimiter, comment, string, name, and numeric rules of the
/// *PostScript Language Reference Manual, Second Edition* (PLRM §3.2).
public enum PostScriptSyntaxHighlighter {

    /// Built-in PostScript Level 1/2/3 operators, system dictionaries, booleans, and
    /// Apple LaserWriter `statusdict`/`serverdict` administrative operators (PLRM §8.2 & Appendix D).
    public static let builtinOperators: Set<String> = [
        // Dictionaries & definitions
        "def", "bind", "load", "store", "where", "known", "get", "put",
        "begin", "end", "dict", "maxlength", "undef", "currentdict",
        "systemdict", "userdict", "statusdict", "serverdict", "globaldict",
        "errordict", "exitserver", "startjob",
        // Stack manipulation
        "dup", "exch", "pop", "copy", "roll", "index", "clear", "count",
        "mark", "cleartomark", "counttomark",
        // Control flow
        "if", "ifelse", "for", "forall", "repeat", "loop", "exit",
        "stopped", "stop", "exec", "run", "quit", "executive",
        // Math & comparison
        "add", "sub", "mul", "div", "idiv", "mod", "neg", "abs", "ceiling",
        "floor", "round", "truncate", "sqrt", "exp", "ln", "log", "sin", "cos",
        "eq", "ne", "gt", "ge", "lt", "le", "and", "or", "not", "xor", "bitshift",
        // Booleans & constants
        "true", "false", "null",
        // Console / stream I/O & file operators
        "flush", "flushfile", "print", "=", "==", "pstack", "stack",
        "currentfile", "file", "closefile", "read", "readline", "readstring",
        "readhexstring", "write", "writestring", "writehexstring", "bytesavailable",
        "deletefile", "renamefile", "filenameforall", "status", "eexec",
        // Strings, arrays, type inspection
        "string", "array", "packedarray", "length", "getinterval", "putinterval",
        "aload", "astore", "cvs", "cvi", "cvr", "cvn", "cvx", "cvlit", "type",
        // Fonts & Level 2 resources
        "findfont", "scalefont", "makefont", "setfont", "selectfont",
        "definefont", "undefinefont", "currentfont", "FontDirectory",
        "GlobalFontDirectory", "ISOLatin1Encoding", "StandardEncoding",
        "findresource", "defineresource", "undefineresource", "resourcestatus",
        "resourceforall",
        // Graphics & imaging
        "show", "ashow", "widthshow", "awidthshow", "kshow", "xyshow", "stringwidth",
        "showpage", "copypage", "erasepage", "gsave", "grestore", "grestoreall",
        "initgraphics", "newpath", "moveto", "rmoveto", "lineto", "rlineto",
        "curveto", "rcurveto", "arc", "arcn", "closepath", "stroke", "fill",
        "eofill", "clip", "eoclip", "setrgbcolor", "setcmykcolor", "setgray",
        "setlinewidth", "setlinecap", "setlinejoin", "setdash", "translate",
        "scale", "rotate", "concat", "image", "colorimage", "imagemask",
        // VM & LaserWriter statusdict diagnostics/admin
        "save", "restore", "vmstatus", "setglobal", "currentglobal",
        "product", "version", "revision", "languagelevel", "serialnumber",
        "pagecount", "dostartpage", "setdostartpage", "printername",
        "setprintername", "pagestackorder", "setpagestackorder",
        "defaulttimeouts", "setdefaulttimeouts", "setpagedevice", "currentpagedevice",
    ]

    /// Tokenize `source` into contiguous, non-overlapping UTF-8 byte spans covering
    /// `0..<source.utf8.count`.
    public static func tokenize(_ source: String) -> [PostScriptHighlightToken] {
        let bytes = Array(source.utf8)
        let n = bytes.count
        guard n > 0 else { return [] }

        var tokens: [PostScriptHighlightToken] = []
        var i = 0

        while i < n {
            let b = bytes[i]

            // 1. Whitespace (PLRM §3.2.1: NUL, TAB, LF, FF, CR, SP)
            if isWhitespace(b) {
                let start = i
                while i < n && isWhitespace(bytes[i]) { i += 1 }
                appendMerged(&tokens, range: start..<i, kind: .plain, isBold: false)
                continue
            }

            // 2. Comment (`%` to end of line, PLRM §3.2.2)
            if b == 0x25 { // '%'
                let start = i
                while i < n && bytes[i] != 0x0A && bytes[i] != 0x0D {
                    i += 1
                }
                let isErrorDiag = isPostScriptErrorComment(bytes, range: start..<i)
                tokens.append(PostScriptHighlightToken(
                    utf8Range: start..<i,
                    kind: isErrorDiag ? .errorDiagnostic : .comment,
                    isBold: isErrorDiag
                ))
                continue
            }

            // 3. Parenthesized literal string `(...)` with balanced parens & `\` escapes (PLRM §3.2.2)
            if b == 0x28 { // '('
                let start = i
                i = scanParenthesizedString(bytes, from: start)
                tokens.append(PostScriptHighlightToken(utf8Range: start..<i, kind: .string))
                continue
            }

            // 4. Dictionary delimiters `<<` / `>>`, ASCII85 `<~...~>`, or hex string `<...>` (PLRM §3.2.2)
            if b == 0x3C { // '<'
                if i + 1 < n && bytes[i + 1] == 0x3C {
                    // Level 2 dictionary opening `<<`
                    tokens.append(PostScriptHighlightToken(utf8Range: i..<(i + 2), kind: .delimiter, isBold: true))
                    i += 2
                    continue
                }
                if i + 1 < n && bytes[i + 1] == 0x7E {
                    // Level 2 ASCII85 base-85 string `<~...~>`
                    let start = i
                    i = scanASCII85String(bytes, from: start)
                    tokens.append(PostScriptHighlightToken(utf8Range: start..<i, kind: .string))
                    continue
                }
                // Hexadecimal string `<...>`
                let start = i
                i = scanHexString(bytes, from: start)
                tokens.append(PostScriptHighlightToken(utf8Range: start..<i, kind: .string))
                continue
            }

            if b == 0x3E { // '>'
                if i + 1 < n && bytes[i + 1] == 0x3E {
                    // Level 2 dictionary closing `>>`
                    tokens.append(PostScriptHighlightToken(utf8Range: i..<(i + 2), kind: .delimiter, isBold: true))
                    i += 2
                    continue
                }
                tokens.append(PostScriptHighlightToken(utf8Range: i..<(i + 1), kind: .delimiter, isBold: true))
                i += 1
                continue
            }

            // 5. Procedure / array delimiters `{ }`, `[ ]`, or stray `)` (PLRM §3.2.1)
            if b == 0x7B || b == 0x7D || b == 0x5B || b == 0x5D || b == 0x29 {
                tokens.append(PostScriptHighlightToken(utf8Range: i..<(i + 1), kind: .delimiter, isBold: true))
                i += 1
                continue
            }

            // 6. Literal name `/Name` or immediately evaluated name `//Name` (PLRM §3.2.2)
            if b == 0x2F { // '/'
                let start = i
                i += 1
                if i < n && bytes[i] == 0x2F { // '//'
                    i += 1
                }
                while i < n && !isWhitespace(bytes[i]) && !isDelimiter(bytes[i]) {
                    i += 1
                }
                tokens.append(PostScriptHighlightToken(utf8Range: start..<i, kind: .name))
                continue
            }

            // 7. Regular token: number, built-in operator/keyword, or plain identifier
            let start = i
            while i < n && !isWhitespace(bytes[i]) && !isDelimiter(bytes[i]) {
                i += 1
            }
            let range = start..<i

            if isPostScriptNumber(bytes, range: range) {
                tokens.append(PostScriptHighlightToken(utf8Range: range, kind: .number))
            } else if builtinOperators.contains(String(decoding: bytes[range], as: UTF8.self)) {
                tokens.append(PostScriptHighlightToken(utf8Range: range, kind: .operator, isBold: true))
            } else {
                appendMerged(&tokens, range: range, kind: .plain, isBold: false)
            }
        }

        return tokens
    }

    // MARK: - Character Classification (PLRM §3.2.1)

    /// PostScript whitespace bytes per PLRM §3.2.1 Table 3.1: NUL, TAB, LF, FF, CR, SP.
    private static func isWhitespace(_ b: UInt8) -> Bool {
        b == 0x00 || b == 0x09 || b == 0x0A || b == 0x0C || b == 0x0D || b == 0x20
    }

    /// PostScript special delimiter bytes per PLRM §3.2.1 Table 3.2: `()<>[]{}/%`.
    private static func isDelimiter(_ b: UInt8) -> Bool {
        switch b {
        case 0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25:
            return true
        default:
            return false
        }
    }

    private static func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    // MARK: - String & Comment Scanners (PLRM §3.2.2)

    /// Scan a parenthesized literal string `(...)`, honoring balanced nested parentheses
    /// and backslash escapes (`\(`, `\)`, `\\`, `\n`, `\r`, `\t`, `\ddd`, `\<EOL>`).
    private static func scanParenthesizedString(_ bytes: [UInt8], from start: Int) -> Int {
        let n = bytes.count
        var i = start + 1 // skip opening '('
        var depth = 1
        while i < n && depth > 0 {
            let b = bytes[i]
            if b == 0x5C { // '\'
                i += 1
                if i < n {
                    // Handle CRLF line continuation (`\<CR><LF>`) cleanly as one escape.
                    if bytes[i] == 0x0D && i + 1 < n && bytes[i + 1] == 0x0A {
                        i += 2
                    } else {
                        i += 1
                    }
                }
                continue
            }
            if b == 0x28 { // '('
                depth += 1
            } else if b == 0x29 { // ')'
                depth -= 1
            }
            i += 1
        }
        return i
    }

    /// Scan a PostScript hexadecimal string `<...>` up to its closing `>`.
    private static func scanHexString(_ bytes: [UInt8], from start: Int) -> Int {
        let n = bytes.count
        var i = start + 1
        while i < n {
            if bytes[i] == 0x3E { // '>'
                return i + 1
            }
            i += 1
        }
        return n
    }

    /// Scan a PostScript Level 2 ASCII85 string `<~...~>` up to its closing `~>`.
    private static func scanASCII85String(_ bytes: [UInt8], from start: Int) -> Int {
        let n = bytes.count
        var i = start + 2
        while i < n {
            if bytes[i] == 0x7E && i + 1 < n && bytes[i + 1] == 0x3E { // '~>'
                return i + 2
            }
            i += 1
        }
        return n
    }

    /// Detect printer error framing comments (`%%[ Error: ... ]%%` / `%%[ OffendingCommand: ... ]%%`).
    private static func isPostScriptErrorComment(_ bytes: [UInt8], range: Range<Int>) -> Bool {
        guard range.count >= 6 else { return false }
        guard bytes[range.lowerBound] == 0x25,
              bytes[range.lowerBound + 1] == 0x25,
              bytes[range.lowerBound + 2] == 0x5B else { // "%%["
            return false
        }
        let lowered = String(decoding: bytes[range], as: UTF8.self).lowercased()
        return lowered.contains("error:") || lowered.contains("offendingcommand:")
    }

    // MARK: - Numeric Literal Recognizer (PLRM §3.2.2)

    /// Validate a PostScript integer, real (`-3.14`, `.5`, `1e-3`), or radix integer (`16#FF`)
    /// per PLRM §3.2.2 without regular expressions.
    private static func isPostScriptNumber(_ bytes: [UInt8], range: Range<Int>) -> Bool {
        let lo = range.lowerBound
        let hi = range.upperBound
        guard lo < hi else { return false }

        // Check for radix integer `<base>#<digits>` where base is decimal 2...36 (PLRM §3.2.2).
        if let hashIdx = bytes[range].firstIndex(of: 0x23) { // '#'
            guard hashIdx > lo, hashIdx + 1 < hi else { return false }
            var base = 0
            for idx in lo..<hashIdx {
                let d = bytes[idx]
                guard isASCIIDigit(d) else { return false }
                base = base * 10 + Int(d - 0x30)
                if base > 36 { return false }
            }
            guard base >= 2 && base <= 36 else { return false }
            for idx in (hashIdx + 1)..<hi {
                guard let val = radixDigitValue(bytes[idx]), val < base else { return false }
            }
            return true
        }

        // Standard signed integer or floating-point real.
        var idx = lo
        if bytes[idx] == 0x2B || bytes[idx] == 0x2D { // '+' or '-'
            idx += 1
            guard idx < hi else { return false }
        }

        var sawDigitsBeforeDot = false
        while idx < hi && isASCIIDigit(bytes[idx]) {
            sawDigitsBeforeDot = true
            idx += 1
        }

        var sawDot = false
        var sawDigitsAfterDot = false
        if idx < hi && bytes[idx] == 0x2E { // '.'
            sawDot = true
            idx += 1
            while idx < hi && isASCIIDigit(bytes[idx]) {
                sawDigitsAfterDot = true
                idx += 1
            }
        }

        guard sawDigitsBeforeDot || sawDigitsAfterDot else { return false }

        if idx < hi && (bytes[idx] == 0x65 || bytes[idx] == 0x45) { // 'e' or 'E'
            idx += 1
            if idx < hi && (bytes[idx] == 0x2B || bytes[idx] == 0x2D) {
                idx += 1
            }
            var sawExpDigits = false
            while idx < hi && isASCIIDigit(bytes[idx]) {
                sawExpDigits = true
                idx += 1
            }
            guard sawExpDigits else { return false }
        } else if sawDot && !sawDigitsBeforeDot && !sawDigitsAfterDot {
            return false
        }

        return idx == hi
    }

    private static func radixDigitValue(_ b: UInt8) -> Int? {
        if b >= 0x30 && b <= 0x39 { return Int(b - 0x30) }         // '0'...'9'
        if b >= 0x41 && b <= 0x5A { return Int(b - 0x41) + 10 }    // 'A'...'Z'
        if b >= 0x61 && b <= 0x7A { return Int(b - 0x61) + 10 }    // 'a'...'z'
        return nil
    }

    // MARK: - Span Coalescing

    private static func appendMerged(
        _ tokens: inout [PostScriptHighlightToken],
        range: Range<Int>,
        kind: PostScriptTokenKind,
        isBold: Bool
    ) {
        if let last = tokens.last,
           last.kind == kind,
           last.isBold == isBold,
           last.utf8Range.upperBound == range.lowerBound {
            tokens[tokens.count - 1] = PostScriptHighlightToken(
                utf8Range: last.utf8Range.lowerBound..<range.upperBound,
                kind: kind,
                isBold: isBold
            )
        } else {
            tokens.append(PostScriptHighlightToken(utf8Range: range, kind: kind, isBold: isBold))
        }
    }
}
