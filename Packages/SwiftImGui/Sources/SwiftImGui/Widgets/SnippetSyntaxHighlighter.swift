// SnippetSyntaxHighlighter.swift
// SwiftImGui
//
// Pure-Swift, byte-level syntax highlighter for read-only configuration and command
// snippets (JSON, TOML, POSIX shell commands, and URLs) rendered inside
// `HighlightedTextView`.
//
// Design invariants:
// - Zero external dependencies and zero regexes: each language is scanned by a small,
//   deterministic finite-state lexer over UTF-8 bytes (RFC 8259 for JSON, TOML v1.0.0
//   for TOML, POSIX.1-2017 XCU §2 for shell words, RFC 3986 for URLs).
// - Contiguous, non-overlapping spans covering the exact UTF-8 byte range
//   `0..<source.utf8.count` (never splitting multi-byte UTF-8 code points).
// - Light Platinum (`#FFFFFF`) and Dark Platinum (`#1B1B1F`) palette harmonized with
//   AfterTalk's Classic Mac OS Script Editor highlighting.

import CImGui

/// Structured language supported by ``SnippetSyntaxHighlighter``.
public enum SnippetLanguage: String, CaseIterable, Sendable, Hashable {
    /// RFC 8259 JSON document (e.g. `claude_desktop_config.json`, `mcp.json`).
    case json
    /// TOML v1.0.0 configuration file (e.g. `~/.codex/config.toml`).
    case toml
    /// POSIX shell command line (e.g. `claude mcp add ...`, `codex mcp add ...`).
    case shell
    /// RFC 3986 HTTP/HTTPS endpoint URL (e.g. `http://127.0.0.1:8748/mcp`).
    case url
}

/// Semantic token role emitted by ``SnippetSyntaxHighlighter``.
public enum SnippetTokenKind: String, Sendable, Equatable {
    /// Object property key (JSON) or key-value key (TOML).
    case key
    /// TOML table header (`[mcp_servers.aftertalk]`).
    case section
    /// Shell executable / command word (position 0 of a simple command) or URL host.
    case command
    /// Immediate shell subcommand word (e.g. `mcp` in `claude mcp add`) or URL scheme.
    case subcommand
    /// Shell option flag or end-of-options marker (`--`, `-p`, `--port`).
    case flag
    /// Quoted string literal (JSON string value, TOML basic/literal string, shell quoted arg).
    case string
    /// Unquoted filesystem path argument in a shell command or URL path.
    case path
    /// Numeric literal (JSON/TOML numbers, URL port).
    case number
    /// Boolean or null keyword (`true`, `false`, `null`).
    case boolean
    /// Line comment (`# ...`).
    case comment
    /// Structural delimiters and operators (`{ } [ ] : , = && | ;`).
    case punctuation
    /// Whitespace and plain unquoted tokens.
    case plain
}

/// One classified UTF-8 byte span produced by ``SnippetSyntaxHighlighter``.
public struct SnippetHighlightToken: Equatable, Sendable {
    /// Half-open UTF-8 byte range in the source text.
    public let utf8Range: Range<Int>
    /// Semantic token kind.
    public let kind: SnippetTokenKind
    /// Whether this token renders with subtle faux-bold emphasis.
    public let isBold: Bool

    public init(utf8Range: Range<Int>, kind: SnippetTokenKind, isBold: Bool = false) {
        self.utf8Range = utf8Range
        self.kind = kind
        self.isBold = isBold
    }
}

/// Pure-Swift syntax highlighter producing contiguous `[CodeEditorSpan]` lists for
/// JSON, TOML, POSIX shell commands, and URLs in both Light and Dark Platinum themes.
public enum SnippetSyntaxHighlighter {

    // MARK: - Public API

    /// Tokenize `source` into contiguous, non-overlapping spans covering `0..<source.utf8.count`.
    public static func tokenize(_ source: String, language: SnippetLanguage) -> [SnippetHighlightToken] {
        let bytes = Array(source.utf8)
        guard !bytes.isEmpty else { return [] }
        switch language {
        case .json:
            return tokenizeJSON(bytes)
        case .toml:
            return tokenizeTOML(bytes)
        case .shell:
            return tokenizeShell(bytes)
        case .url:
            return tokenizeURL(bytes)
        }
    }

    /// Highlight `source` directly into styled ``CodeEditorSpan`` entries for ``HighlightedTextView``.
    public static func highlight(
        _ source: String,
        language: SnippetLanguage,
        darkMode: Bool
    ) -> [CodeEditorSpan] {
        tokenize(source, language: language).map { tok in
            CodeEditorSpan(
                utf8Range: tok.utf8Range,
                color: color(for: tok.kind, darkMode: darkMode),
                isBold: tok.isBold
            )
        }
    }

    /// High-contrast syntax palette tuned for Light Platinum (`#FFFFFF`) and Dark Platinum (`#1B1B1F`),
    /// harmonized with AfterTalk's Classic Mac OS Script Editor palette.
    public static func color(for kind: SnippetTokenKind, darkMode: Bool) -> ImU32 {
        if darkMode {
            switch kind {
            case .key:         return CodeEditorSpan.packColor(r: 0x56, g: 0xD4, b: 0xE8) // Bright sky cyan
            case .section:     return CodeEditorSpan.packColor(r: 0x7A, g: 0xA8, b: 0xFF) // Crisp periwinkle blue
            case .command:     return CodeEditorSpan.packColor(r: 0x7A, g: 0xA8, b: 0xFF) // Crisp periwinkle blue
            case .subcommand:  return CodeEditorSpan.packColor(r: 0x56, g: 0xD4, b: 0xE8) // Bright sky cyan
            case .flag:        return CodeEditorSpan.packColor(r: 0xD2, g: 0x9B, b: 0xFF) // Soft lavender
            case .string:      return CodeEditorSpan.packColor(r: 0xFF, g: 0x85, b: 0x7A) // Warm coral red
            case .path:        return CodeEditorSpan.packColor(r: 0xFF, g: 0x85, b: 0x7A) // Warm coral red
            case .number:      return CodeEditorSpan.packColor(r: 0x7D, g: 0xE2, b: 0xB8) // Mint emerald
            case .boolean:     return CodeEditorSpan.packColor(r: 0x7A, g: 0xA8, b: 0xFF) // Crisp periwinkle blue
            case .comment:     return CodeEditorSpan.packColor(r: 0x8E, g: 0x96, b: 0xA4) // Soft cool gray
            case .punctuation: return CodeEditorSpan.packColor(r: 0xA6, g: 0xAA, b: 0xBB) // Cool silver
            case .plain:       return CodeEditorSpan.packColor(r: 0xEC, g: 0xEC, b: 0xF2) // Crisp off-white
            }
        } else {
            switch kind {
            case .key:         return CodeEditorSpan.packColor(r: 0x00, g: 0x5A, b: 0x8D) // Royal blue-teal
            case .section:     return CodeEditorSpan.packColor(r: 0x00, g: 0x00, b: 0xA8) // Classic Script Editor navy
            case .command:     return CodeEditorSpan.packColor(r: 0x00, g: 0x00, b: 0xA8) // Classic Script Editor navy
            case .subcommand:  return CodeEditorSpan.packColor(r: 0x00, g: 0x5A, b: 0x8D) // Royal blue-teal
            case .flag:        return CodeEditorSpan.packColor(r: 0x6B, g: 0x3F, b: 0xA0) // Deep plum
            case .string:      return CodeEditorSpan.packColor(r: 0xA3, g: 0x15, b: 0x15) // Deep crimson
            case .path:        return CodeEditorSpan.packColor(r: 0xA3, g: 0x15, b: 0x15) // Deep crimson
            case .number:      return CodeEditorSpan.packColor(r: 0x09, g: 0x69, b: 0x5B) // Deep emerald teal
            case .boolean:     return CodeEditorSpan.packColor(r: 0x00, g: 0x00, b: 0xA8) // Classic Script Editor navy
            case .comment:     return CodeEditorSpan.packColor(r: 0x5C, g: 0x66, b: 0x70) // Muted slate gray
            case .punctuation: return CodeEditorSpan.packColor(r: 0x4A, g: 0x4A, b: 0x52) // Crisp slate
            case .plain:       return CodeEditorSpan.packColor(r: 0x00, g: 0x00, b: 0x00) // Black
            }
        }
    }

    // MARK: - JSON Lexer (RFC 8259)

    /// Byte-level JSON tokenizer distinguishing object property keys (quoted string followed
    /// by optional JSON whitespace and `:`) from string values, numbers, booleans/`null`,
    /// and structural punctuation.
    private static func tokenizeJSON(_ bytes: [UInt8]) -> [SnippetHighlightToken] {
        var tokens: [SnippetHighlightToken] = []
        let n = bytes.count
        var i = 0

        while i < n {
            let b = bytes[i]

            // RFC 8259 §2 whitespace: space, tab, LF, CR
            if isWhitespace(b) {
                let start = i
                while i < n && isWhitespace(bytes[i]) { i += 1 }
                appendMerged(&tokens, range: start..<i, kind: .plain)
                continue
            }

            // Quoted string literal (RFC 8259 §7)
            if b == 0x22 { // '"'
                let start = i
                i = scanDoubleQuotedString(bytes, from: start)
                // Look ahead past whitespace to determine whether this string is an object key
                var look = i
                while look < n && isWhitespace(bytes[look]) { look += 1 }
                let isKey = look < n && bytes[look] == 0x3A // ':'
                tokens.append(SnippetHighlightToken(utf8Range: start..<i, kind: isKey ? .key : .string))
                continue
            }

            // Structural punctuation: { } [ ] : ,
            if b == 0x7B || b == 0x7D || b == 0x5B || b == 0x5D || b == 0x3A || b == 0x2C {
                let start = i
                i += 1
                appendMerged(&tokens, range: start..<i, kind: .punctuation)
                continue
            }

            // Number (RFC 8259 §6): optional '-', digits, optional fraction, optional exponent
            if isDigit(b) || (b == 0x2D && i + 1 < n && isDigit(bytes[i + 1])) {
                let start = i
                i = scanNumber(bytes, from: start, allowTOMLPrefixes: false)
                tokens.append(SnippetHighlightToken(utf8Range: start..<i, kind: .number))
                continue
            }

            // Keywords: true, false, null (or unknown bare identifier)
            if isASCIIAlpha(b) {
                let start = i
                while i < n && (isASCIIAlnum(bytes[i]) || bytes[i] == 0x5F) { i += 1 }
                let isKeyword = matchesASCII(bytes, range: start..<i, "true")
                    || matchesASCII(bytes, range: start..<i, "false")
                    || matchesASCII(bytes, range: start..<i, "null")
                tokens.append(SnippetHighlightToken(
                    utf8Range: start..<i,
                    kind: isKeyword ? .boolean : .plain,
                    isBold: isKeyword
                ))
                continue
            }

            // Any other byte / UTF-8 sequence falls back cleanly to `.plain`
            let start = i
            i = advanceUTF8Scalar(bytes, from: i)
            appendMerged(&tokens, range: start..<i, kind: .plain)
        }

        return tokens
    }

    // MARK: - TOML Lexer (TOML v1.0.0)

    /// Line-oriented TOML v1.0.0 tokenizer classifying `[section]` / `[[array]]` headers,
    /// bare/quoted keys before `=`, basic & literal strings, numbers, booleans, punctuation,
    /// and `#` comments.
    private static func tokenizeTOML(_ bytes: [UInt8]) -> [SnippetHighlightToken] {
        var tokens: [SnippetHighlightToken] = []
        let n = bytes.count
        var i = 0

        // Track whether we are still on the left-hand side of `=` on the current line
        // and whether any non-whitespace token has appeared on this line yet.
        var atLineStart = true
        var seenEqualsOnLine = false

        while i < n {
            let b = bytes[i]

            // Newline resets line state
            if b == 0x0A || b == 0x0D {
                let start = i
                while i < n && (bytes[i] == 0x0A || bytes[i] == 0x0D) { i += 1 }
                appendMerged(&tokens, range: start..<i, kind: .plain)
                atLineStart = true
                seenEqualsOnLine = false
                continue
            }

            // Horizontal whitespace preserves `atLineStart`
            if b == 0x20 || b == 0x09 {
                let start = i
                while i < n && (bytes[i] == 0x20 || bytes[i] == 0x09) { i += 1 }
                appendMerged(&tokens, range: start..<i, kind: .plain)
                continue
            }

            // Comment `# ...` to end of line
            if b == 0x23 { // '#'
                let start = i
                while i < n && bytes[i] != 0x0A && bytes[i] != 0x0D { i += 1 }
                tokens.append(SnippetHighlightToken(utf8Range: start..<i, kind: .comment))
                atLineStart = false
                continue
            }

            // Table header `[table.name]` or array-of-tables `[[table.name]]` at start of line
            if atLineStart && b == 0x5B { // '['
                let start = i
                let isDouble = (i + 1 < n && bytes[i + 1] == 0x5B)
                i += isDouble ? 2 : 1
                var inQuote: UInt8 = 0
                while i < n && bytes[i] != 0x0A && bytes[i] != 0x0D {
                    let c = bytes[i]
                    if inQuote != 0 {
                        if inQuote == 0x22 && c == 0x5C && i + 1 < n {
                            i += 2
                            continue
                        }
                        if c == inQuote { inQuote = 0 }
                        i += 1
                    } else if c == 0x22 || c == 0x27 {
                        inQuote = c
                        i += 1
                    } else if c == 0x5D { // ']'
                        i += 1
                        if isDouble && i < n && bytes[i] == 0x5D {
                            i += 1
                        }
                        break
                    } else {
                        i += 1
                    }
                }
                tokens.append(SnippetHighlightToken(utf8Range: start..<i, kind: .section, isBold: true))
                atLineStart = false
                continue
            }

            atLineStart = false

            // Basic string `"..."` (or multi-line `"""..."""`)
            if b == 0x22 { // '"'
                let start = i
                if i + 2 < n && bytes[i + 1] == 0x22 && bytes[i + 2] == 0x22 {
                    i = scanTripleQuotedString(bytes, from: start, quote: 0x22, allowEscapes: true)
                } else {
                    i = scanDoubleQuotedString(bytes, from: start)
                }
                let kind: SnippetTokenKind = !seenEqualsOnLine ? .key : .string
                tokens.append(SnippetHighlightToken(utf8Range: start..<i, kind: kind))
                continue
            }

            // Literal string `'...'` (or multi-line `'''...'''`)
            if b == 0x27 { // '\''
                let start = i
                if i + 2 < n && bytes[i + 1] == 0x27 && bytes[i + 2] == 0x27 {
                    i = scanTripleQuotedString(bytes, from: start, quote: 0x27, allowEscapes: false)
                } else {
                    i = scanSingleQuotedString(bytes, from: start)
                }
                let kind: SnippetTokenKind = !seenEqualsOnLine ? .key : .string
                tokens.append(SnippetHighlightToken(utf8Range: start..<i, kind: kind))
                continue
            }

            // `=` transitions from key side to value side
            if b == 0x3D { // '='
                let start = i
                i += 1
                appendMerged(&tokens, range: start..<i, kind: .punctuation)
                seenEqualsOnLine = true
                continue
            }

            // Punctuation: [ ] { } , .
            if b == 0x5B || b == 0x5D || b == 0x7B || b == 0x7D || b == 0x2C || b == 0x2E {
                let start = i
                i += 1
                appendMerged(&tokens, range: start..<i, kind: .punctuation)
                continue
            }

            // Bare key before `=` (TOML bare keys: A-Za-z0-9_-)
            if !seenEqualsOnLine && isTOMLBareKeyByte(b) {
                let start = i
                while i < n && isTOMLBareKeyByte(bytes[i]) { i += 1 }
                tokens.append(SnippetHighlightToken(utf8Range: start..<i, kind: .key))
                continue
            }

            // Value-side number (integers, floats, 0x/0o/0b, underscores)
            if seenEqualsOnLine && (isDigit(b) || ((b == 0x2D || b == 0x2B) && i + 1 < n && isDigit(bytes[i + 1]))) {
                let start = i
                i = scanNumber(bytes, from: start, allowTOMLPrefixes: true)
                tokens.append(SnippetHighlightToken(utf8Range: start..<i, kind: .number))
                continue
            }

            // Value-side identifier (booleans `true`/`false`, special floats `inf`/`nan`, or plain)
            if isASCIIAlpha(b) {
                let start = i
                while i < n && (isASCIIAlnum(bytes[i]) || bytes[i] == 0x5F || bytes[i] == 0x2D) { i += 1 }
                let isBool = matchesASCII(bytes, range: start..<i, "true")
                    || matchesASCII(bytes, range: start..<i, "false")
                let isSpecialFloat = matchesASCII(bytes, range: start..<i, "inf")
                    || matchesASCII(bytes, range: start..<i, "nan")
                if isBool {
                    tokens.append(SnippetHighlightToken(utf8Range: start..<i, kind: .boolean, isBold: true))
                } else if isSpecialFloat {
                    tokens.append(SnippetHighlightToken(utf8Range: start..<i, kind: .number))
                } else {
                    appendMerged(&tokens, range: start..<i, kind: .plain)
                }
                continue
            }

            let start = i
            i = advanceUTF8Scalar(bytes, from: i)
            appendMerged(&tokens, range: start..<i, kind: .plain)
        }

        return tokens
    }

    // MARK: - Shell Command Lexer (POSIX.1-2017 XCU §2)

    /// Tokenizes POSIX shell command snippets into command binary, immediate subcommand,
    /// flags/`--`, quoted strings, filesystem paths, shell operators, and `#` comments.
    private static func tokenizeShell(_ bytes: [UInt8]) -> [SnippetHighlightToken] {
        var tokens: [SnippetHighlightToken] = []
        let n = bytes.count
        var i = 0

        // Position within the current simple command (0 = command binary, 1 = first arg/subcommand, ...).
        var wordIndex = 0
        var seenEndOfOptions = false

        while i < n {
            let b = bytes[i]

            // Newline resets simple command position
            if b == 0x0A || b == 0x0D {
                let start = i
                while i < n && (bytes[i] == 0x0A || bytes[i] == 0x0D) { i += 1 }
                appendMerged(&tokens, range: start..<i, kind: .plain)
                wordIndex = 0
                seenEndOfOptions = false
                continue
            }

            // Horizontal whitespace
            if b == 0x20 || b == 0x09 {
                let start = i
                while i < n && (bytes[i] == 0x20 || bytes[i] == 0x09) { i += 1 }
                appendMerged(&tokens, range: start..<i, kind: .plain)
                continue
            }

            // Shell comment `# ...` (only begins a comment at token start)
            if b == 0x23 { // '#'
                let start = i
                while i < n && bytes[i] != 0x0A && bytes[i] != 0x0D { i += 1 }
                tokens.append(SnippetHighlightToken(utf8Range: start..<i, kind: .comment))
                continue
            }

            // Shell control operators (`&&`, `||`, `|`, `;`) start a new simple command
            if b == 0x7C || b == 0x3B || (b == 0x26 && i + 1 < n && bytes[i + 1] == 0x26) {
                let start = i
                if (b == 0x7C || b == 0x26) && i + 1 < n && bytes[i + 1] == b {
                    i += 2
                } else {
                    i += 1
                }
                appendMerged(&tokens, range: start..<i, kind: .punctuation)
                wordIndex = 0
                seenEndOfOptions = false
                continue
            }

            // Scan one shell word, respecting single quotes, double quotes, and backslash escapes.
            let wordStart = i
            var hasQuotes = false
            var hasSlash = false
            while i < n {
                let c = bytes[i]
                if isWhitespace(c) || c == 0x7C || c == 0x3B || (c == 0x26 && i + 1 < n && bytes[i + 1] == 0x26) {
                    break
                }
                if c == 0x27 { // '\''
                    hasQuotes = true
                    i = scanSingleQuotedString(bytes, from: i)
                } else if c == 0x22 { // '"'
                    hasQuotes = true
                    i = scanDoubleQuotedString(bytes, from: i)
                } else if c == 0x5C && i + 1 < n { // '\\'
                    i = advanceUTF8Scalar(bytes, from: i + 1)
                } else {
                    if c == 0x2F { hasSlash = true }
                    i = advanceUTF8Scalar(bytes, from: i)
                }
            }

            let wordRange = wordStart..<i
            let firstByte = bytes[wordStart]
            let isEndOfOptions = matchesASCII(bytes, range: wordRange, "--")

            if wordIndex == 0 {
                // Command binary (even if quoted or path-qualified, e.g. `'/My Apps/aft' mcp`)
                tokens.append(SnippetHighlightToken(utf8Range: wordRange, kind: .command, isBold: true))
            } else if !seenEndOfOptions && isEndOfOptions {
                // End-of-options separator `--`
                tokens.append(SnippetHighlightToken(utf8Range: wordRange, kind: .flag, isBold: true))
                seenEndOfOptions = true
            } else if !seenEndOfOptions && firstByte == 0x2D && wordRange.count > 1 {
                // Option flag (`-t`, `--transport`, `--port=8748`)
                tokens.append(SnippetHighlightToken(utf8Range: wordRange, kind: .flag, isBold: true))
            } else if hasQuotes {
                // Quoted argument (e.g. `'/Applications/After Talk.app/Contents/MacOS/aft'`)
                tokens.append(SnippetHighlightToken(utf8Range: wordRange, kind: .string))
            } else if hasSlash || firstByte == 0x7E { // '/' or '~'
                // Unquoted filesystem path argument
                tokens.append(SnippetHighlightToken(utf8Range: wordRange, kind: .path))
            } else if wordIndex == 1 && !seenEndOfOptions {
                // Immediate subcommand word (e.g. `mcp` in `claude mcp add` or `aft mcp`)
                tokens.append(SnippetHighlightToken(utf8Range: wordRange, kind: .subcommand))
            } else {
                appendMerged(&tokens, range: wordRange, kind: .plain)
            }

            wordIndex += 1
        }

        return tokens
    }

    // MARK: - URL Lexer (RFC 3986)

    /// Highlights scheme, `://`, host, `:port`, and `/path` of an HTTP/HTTPS endpoint URL.
    private static func tokenizeURL(_ bytes: [UInt8]) -> [SnippetHighlightToken] {
        var tokens: [SnippetHighlightToken] = []
        let n = bytes.count
        var i = 0

        // Leading whitespace
        if i < n && isWhitespace(bytes[i]) {
            let start = i
            while i < n && isWhitespace(bytes[i]) { i += 1 }
            appendMerged(&tokens, range: start..<i, kind: .plain)
        }

        // Scheme (`http`, `https`, etc.) followed by `://`
        var schemeEnd = i
        while schemeEnd < n && (isASCIIAlnum(bytes[schemeEnd]) || bytes[schemeEnd] == 0x2B || bytes[schemeEnd] == 0x2D || bytes[schemeEnd] == 0x2E) {
            schemeEnd += 1
        }
        if schemeEnd > i && schemeEnd + 2 < n
            && bytes[schemeEnd] == 0x3A && bytes[schemeEnd + 1] == 0x2F && bytes[schemeEnd + 2] == 0x2F {
            tokens.append(SnippetHighlightToken(utf8Range: i..<schemeEnd, kind: .subcommand))
            tokens.append(SnippetHighlightToken(utf8Range: schemeEnd..<(schemeEnd + 3), kind: .punctuation))
            i = schemeEnd + 3
        }

        // Host up to `:`, `/`, `?`, `#`, or whitespace
        let hostStart = i
        while i < n && bytes[i] != 0x3A && bytes[i] != 0x2F && bytes[i] != 0x3F && bytes[i] != 0x23 && !isWhitespace(bytes[i]) {
            i = advanceUTF8Scalar(bytes, from: i)
        }
        if i > hostStart {
            tokens.append(SnippetHighlightToken(utf8Range: hostStart..<i, kind: .command, isBold: true))
        }

        // Optional `:port`
        if i < n && bytes[i] == 0x3A {
            tokens.append(SnippetHighlightToken(utf8Range: i..<(i + 1), kind: .punctuation))
            i += 1
            let portStart = i
            while i < n && isDigit(bytes[i]) { i += 1 }
            if i > portStart {
                tokens.append(SnippetHighlightToken(utf8Range: portStart..<i, kind: .number))
            }
        }

        // Path + query + fragment
        let pathStart = i
        while i < n && !isWhitespace(bytes[i]) {
            i = advanceUTF8Scalar(bytes, from: i)
        }
        if i > pathStart {
            tokens.append(SnippetHighlightToken(utf8Range: pathStart..<i, kind: .path))
        }

        // Trailing whitespace (if any)
        if i < n {
            appendMerged(&tokens, range: i..<n, kind: .plain)
        }

        return tokens
    }

    // MARK: - Low-Level Byte Scanners

    private static func scanDoubleQuotedString(_ bytes: [UInt8], from start: Int) -> Int {
        let n = bytes.count
        var i = start + 1
        while i < n {
            let b = bytes[i]
            if b == 0x5C { // '\\'
                i = (i + 1 < n) ? advanceUTF8Scalar(bytes, from: i + 1) : n
            } else if b == 0x22 { // '"'
                return i + 1
            } else if b == 0x0A || b == 0x0D {
                // Stop at unclosed line break so malformed input never swallows the rest of the file
                return i
            } else {
                i = advanceUTF8Scalar(bytes, from: i)
            }
        }
        return n
    }

    private static func scanSingleQuotedString(_ bytes: [UInt8], from start: Int) -> Int {
        let n = bytes.count
        var i = start + 1
        while i < n {
            if bytes[i] == 0x27 { // '\''
                return i + 1
            }
            if bytes[i] == 0x0A || bytes[i] == 0x0D {
                return i
            }
            i = advanceUTF8Scalar(bytes, from: i)
        }
        return n
    }

    private static func scanTripleQuotedString(
        _ bytes: [UInt8],
        from start: Int,
        quote: UInt8,
        allowEscapes: Bool
    ) -> Int {
        let n = bytes.count
        var i = start + 3
        while i < n {
            let b = bytes[i]
            if allowEscapes && b == 0x5C {
                i = (i + 1 < n) ? advanceUTF8Scalar(bytes, from: i + 1) : n
            } else if b == quote && i + 2 < n && bytes[i + 1] == quote && bytes[i + 2] == quote {
                return i + 3
            } else {
                i = advanceUTF8Scalar(bytes, from: i)
            }
        }
        return n
    }

    private static func scanNumber(_ bytes: [UInt8], from start: Int, allowTOMLPrefixes: Bool) -> Int {
        let n = bytes.count
        var i = start
        if i < n && (bytes[i] == 0x2D || (allowTOMLPrefixes && bytes[i] == 0x2B)) {
            i += 1
        }
        // TOML hex (`0x`), octal (`0o`), binary (`0b`) integers
        if allowTOMLPrefixes && i + 1 < n && bytes[i] == 0x30 {
            let p = bytes[i + 1]
            if p == 0x78 || p == 0x58 || p == 0x6F || p == 0x4F || p == 0x62 || p == 0x42 {
                i += 2
                while i < n && (isASCIIHexDigit(bytes[i]) || bytes[i] == 0x5F) { i += 1 }
                return i
            }
        }
        while i < n && (isDigit(bytes[i]) || (allowTOMLPrefixes && bytes[i] == 0x5F)) { i += 1 }
        // Optional fractional part
        if i < n && bytes[i] == 0x2E && i + 1 < n && isDigit(bytes[i + 1]) {
            i += 1
            while i < n && (isDigit(bytes[i]) || (allowTOMLPrefixes && bytes[i] == 0x5F)) { i += 1 }
        }
        // Optional exponent (`e` / `E`)
        if i < n && (bytes[i] == 0x65 || bytes[i] == 0x45) {
            var exp = i + 1
            if exp < n && (bytes[exp] == 0x2B || bytes[exp] == 0x2D) { exp += 1 }
            if exp < n && isDigit(bytes[exp]) {
                i = exp
                while i < n && (isDigit(bytes[i]) || (allowTOMLPrefixes && bytes[i] == 0x5F)) { i += 1 }
            }
        }
        return i
    }

    /// Advance past one UTF-8 scalar without splitting multi-byte sequences.
    private static func advanceUTF8Scalar(_ bytes: [UInt8], from index: Int) -> Int {
        let n = bytes.count
        guard index < n else { return n }
        let lead = bytes[index]
        let width: Int
        if lead < 0x80 { width = 1 }
        else if (lead & 0xE0) == 0xC0 { width = 2 }
        else if (lead & 0xF0) == 0xE0 { width = 3 }
        else if (lead & 0xF8) == 0xF0 { width = 4 }
        else { width = 1 }
        return min(n, index + width)
    }

    /// Coalesce adjacent tokens of the same kind/boldness to minimize draw-list spans.
    private static func appendMerged(
        _ tokens: inout [SnippetHighlightToken],
        range: Range<Int>,
        kind: SnippetTokenKind,
        isBold: Bool = false
    ) {
        guard !range.isEmpty else { return }
        if let last = tokens.last,
           last.kind == kind,
           last.isBold == isBold,
           last.utf8Range.upperBound == range.lowerBound {
            tokens[tokens.count - 1] = SnippetHighlightToken(
                utf8Range: last.utf8Range.lowerBound..<range.upperBound,
                kind: kind,
                isBold: isBold
            )
        } else {
            tokens.append(SnippetHighlightToken(utf8Range: range, kind: kind, isBold: isBold))
        }
    }

    private static func isWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
    }

    private static func isDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    private static func isASCIIAlnum(_ b: UInt8) -> Bool {
        isASCIIAlpha(b) || isDigit(b)
    }

    private static func isASCIIHexDigit(_ b: UInt8) -> Bool {
        isDigit(b) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
    }

    private static func isTOMLBareKeyByte(_ b: UInt8) -> Bool {
        isASCIIAlnum(b) || b == 0x5F || b == 0x2D
    }

    private static func matchesASCII(_ bytes: [UInt8], range: Range<Int>, _ literal: StaticString) -> Bool {
        guard range.count == literal.utf8CodeUnitCount else { return false }
        return literal.withUTF8Buffer { buf in
            for offset in 0..<buf.count {
                if bytes[range.lowerBound + offset] != buf[offset] {
                    return false
                }
            }
            return true
        }
    }
}
