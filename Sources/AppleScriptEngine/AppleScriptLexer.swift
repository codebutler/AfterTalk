// AppleScriptLexer.swift
// AppleScriptEngine
//
// Pure-Swift, WASI-safe AppleScript lexer and real-time syntax highlighter tokenizer.
//
// Authoritative references:
// - *AppleScript Language Guide: English Dialect* (Apple Computer, 1993/1999),
//   Ch. 2 ("Identifiers, Keywords, Comments, Literals, Operators, Line Continuation ¬").
// - *Inside Macintosh: Interapplication Communication* (1993), Ch. 8 (`'aete'` terminology).

import Foundation
public import PPCToolbox

// MARK: - Lexer Token Model

/// Discriminated lexical token produced by ``AppleScriptLexer``.
public enum AppleScriptTokenKind: Equatable, Sendable {
    /// End-of-statement newline separator (collapsed across consecutive blank lines).
    case newline
    /// Case-preserving identifier or keyword word (e.g. `tell`, `Finder`, `myVar`).
    case word(String)
    /// Double-quoted string literal with escape sequences decoded.
    case string(String)
    /// Signed 64-bit integer literal.
    case integer(Int64)
    /// 64-bit IEEE floating-point literal.
    case real(Double)
    /// Raw Apple Event chevron syntax such as `«class cdis»` or `«event fndrrest»`.
    case rawChevron(String)
    /// Possessive suffix `'s` (e.g. `disk 1's name`, `myList's length`).
    case possessive
    /// Punctuation & operator tokens.
    case lparen      // (
    case rparen      // )
    case lbrace      // {
    case rbrace      // }
    case comma       // ,
    case colon       // :
    case plus        // +
    case minus       // -
    case star        // *
    case slash       // / or ÷
    case caret       // ^
    case ampersand   // &
    case equal       // =
    case notEqual    // ≠, /=, !=
    case less        // <
    case lessEqual   // <=, ≤
    case greater     // >
    case greaterEqual // >=, ≥
    /// End-of-file sentinel.
    case eof
}

/// A single lexical token paired with its exact source span and location.
public struct AppleScriptToken: Equatable, Sendable {
    /// Token classification and decoded payload.
    public let kind: AppleScriptTokenKind
    /// Exact UTF-8 byte range inside the original source string.
    public let utf8Range: Range<Int>
    /// 1-based line and column where the token begins.
    public let location: AppleScriptSourceLocation

    /// Create a lexical token.
    public init(kind: AppleScriptTokenKind, utf8Range: Range<Int>, location: AppleScriptSourceLocation) {
        self.kind = kind
        self.utf8Range = utf8Range
        self.location = location
    }

    /// Lowercased word text if this token is `.word`, otherwise `nil`.
    public var lowercasedWord: String? {
        if case .word(let w) = kind { return w.lowercased() }
        return nil
    }

    /// `name` without the bars of `|name|`: `|total|` and `total` are the same variable (*AppleScript Language
    /// Guide*, Ch. 2, "Identifiers").
    static func bareName(_ name: String) -> String {
        name.count >= 2 && name.hasPrefix("|") && name.hasSuffix("|") ? String(name.dropFirst().dropLast()) : name
    }
}

// MARK: - Syntax Highlighting Token Model

/// Semantic highlight category emitted by ``AppleScriptSyntaxHighlighter`` for the
/// Platinum Script Editor (and any other frontend).
public enum AppleScriptHighlightKind: String, Hashable, CaseIterable, Sendable {
    /// Core AppleScript language keywords (`tell`, `end`, `if`, `then`, `else`, `repeat`, `set`, `to`, `try`, `on`, `return`, `whose`, `every`, etc.).
    case keyword
    /// Scripting dictionary commands, classes, properties, and enumerators (both built-in Standard/Finder suites and live fetched `'aete'` terms).
    case dictionaryTerm
    /// Double-quoted string literals (`"Macintosh HD"`).
    case string
    /// Integer and floating-point numeric literals (`42`, `3.14`).
    case number
    /// Line comments (`-- ...`, `# ...`) and nested block comments (`(* ... *)`).
    case comment
    /// Operators and punctuation (`=`, `≠`, `&`, `{`, `}`, `(`, `)`, `:`, `,`).
    case operatorPunctuation
    /// User-defined variables, handler names, and unrecognized identifiers.
    case identifier
    /// Whitespace and line continuations.
    case plain
}

/// A contiguous UTF-8 byte span tagged with an ``AppleScriptHighlightKind`` for rendering
/// syntax-highlighted AppleScript source code.
public struct AppleScriptHighlightToken: Equatable, Sendable {
    /// Half-open UTF-8 byte range within the source string.
    public let utf8Range: Range<Int>
    /// Semantic highlight category for color palette selection.
    public let kind: AppleScriptHighlightKind
    /// True when Classic Mac OS Script Editor convention styles this span bold (keywords).
    public let isBold: Bool

    /// Create a syntax highlight span.
    public init(utf8Range: Range<Int>, kind: AppleScriptHighlightKind, isBold: Bool = false) {
        self.utf8Range = utf8Range
        self.kind = kind
        self.isBold = isBold
    }
}

// MARK: - Lexer Implementation

/// Pure-Swift AppleScript lexical scanner supporting:
/// - `--` and `#` end-of-line comments
/// - Nested `(* ... *)` block comments (*AppleScript Language Guide*, Ch. 2 p. 29)
/// - `¬` (U+00AC) and `\` line continuation characters
/// - Double-quoted strings with `\"`, `\\`, `\n`, `\r`, `\t` escapes
/// - Integer and real numbers (including scientific notation)
/// - Classic Mac operators (`≠`, `≤`, `≥`, `÷`) alongside ASCII equivalents (`/=`, `!=`, `<=`, `>=`, `/`)
/// - Raw chevron codes (`«class cdis»`, `«event fndrrest»`)
/// - Possessive `'s`
public enum AppleScriptLexer {
    /// Tokenize `source` into parser tokens (stripping comments and line continuations).
    public static func tokenize(_ source: String) throws -> [AppleScriptToken] {
        var scanner = Scanner(source: source, strict: true)
        return try scanner.scanAllForParser()
    }

    /// Internal stateful UTF-8/UnicodeScalar scanner shared by the parser lexer and
    /// fault-tolerant real-time syntax highlighter.
    fileprivate struct Scanner {
        let source: String
        let utf8: String.UTF8View
        let strict: Bool
        var index: String.Index
        var utf8Offset: Int = 0
        var line: Int = 1
        var column: Int = 1

        init(source: String, strict: Bool) {
            self.source = source
            self.utf8 = source.utf8
            self.strict = strict
            self.index = source.startIndex
        }

        var isAtEnd: Bool { index >= source.endIndex }

        func currentLocation() -> AppleScriptSourceLocation {
            AppleScriptSourceLocation(line: line, column: column, utf8Offset: utf8Offset)
        }

        func peekChar(offset: Int = 0) -> Character? {
            var idx = index
            var steps = offset
            while steps > 0 && idx < source.endIndex {
                idx = source.index(after: idx)
                steps -= 1
            }
            guard idx < source.endIndex else { return nil }
            return source[idx]
        }

        @discardableResult
        mutating func advance() -> Character? {
            guard index < source.endIndex else { return nil }
            let ch = source[index]
            let next = source.index(after: index)
            let byteLen = utf8.distance(from: index, to: next)
            index = next
            utf8Offset += byteLen
            if ch == "\n" || ch == "\r" {
                // Handle CRLF as a single line advance if Character did not combine it
                line += 1
                column = 1
            } else if ch == "\r\n" {
                line += 1
                column = 1
            } else {
                column += 1
            }
            return ch
        }

        /// Scan parser token stream (comments stripped, line continuations collapsed).
        mutating func scanAllForParser() throws -> [AppleScriptToken] {
            var tokens: [AppleScriptToken] = []

            while !isAtEnd {
                guard let ch = peekChar() else { break }

                // Horizontal whitespace
                if ch == " " || ch == "\t" {
                    advance()
                    continue
                }

                // Line continuation: Classic Mac `¬` (U+00AC) or `\` followed by optional spaces + newline
                if ch == "¬" || ch == "\\" {
                    let savedIdx = index
                    let savedOff = utf8Offset
                    let savedLine = line
                    let savedCol = column
                    advance()
                    while let ws = peekChar(), ws == " " || ws == "\t" {
                        advance()
                    }
                    if let nl = peekChar(), nl == "\n" || nl == "\r" || nl == "\r\n" {
                        advance()
                        continue
                    } else if ch == "¬" {
                        // Standalone ¬ at end of file is harmless
                        continue
                    } else {
                        // Not a continuation; restore and handle error below
                        index = savedIdx
                        utf8Offset = savedOff
                        line = savedLine
                        column = savedCol
                    }
                }

                // Newlines (statement separators)
                if ch == "\n" || ch == "\r" || ch == "\r\n" {
                    let startOff = utf8Offset
                    let loc = currentLocation()
                    advance()
                    if tokens.last?.kind != .newline && !tokens.isEmpty {
                        tokens.append(AppleScriptToken(kind: .newline, utf8Range: startOff..<utf8Offset, location: loc))
                    }
                    continue
                }

                // Line comments: `-- ...` or `# ...`
                if (ch == "-" && peekChar(offset: 1) == "-") || ch == "#" {
                    skipLineComment()
                    continue
                }

                // Nested block comments: `(* ... *)`
                if ch == "(" && peekChar(offset: 1) == "*" {
                    try skipBlockComment()
                    continue
                }

                // String literal
                if ch == "\"" {
                    let tok = try scanString()
                    tokens.append(tok)
                    continue
                }

                // Raw chevron syntax `«...»`
                if ch == "«" {
                    let tok = try scanChevron()
                    tokens.append(tok)
                    continue
                }

                // Possessive `'s`
                if ch == "'" && (peekChar(offset: 1) == "s" || peekChar(offset: 1) == "S") {
                    let startOff = utf8Offset
                    let loc = currentLocation()
                    advance()
                    advance()
                    tokens.append(AppleScriptToken(kind: .possessive, utf8Range: startOff..<utf8Offset, location: loc))
                    continue
                }

                // Numbers
                if ch.isASCII && ch.isNumber {
                    tokens.append(scanNumber())
                    continue
                }

                // Words / identifiers (including piped identifiers `|my var|`)
                if ch == "|" {
                    let tok = try scanPipedIdentifier()
                    tokens.append(tok)
                    continue
                }
                if isIdentStart(ch) {
                    tokens.append(scanWord())
                    continue
                }

                // Multi-char and single-char operators / punctuation
                if let opToken = scanOperatorOrPunctuation() {
                    tokens.append(opToken)
                    continue
                }

                let loc = currentLocation()
                advance()
                if strict {
                    throw AppleScriptError.syntaxError(
                        message: "Unexpected character '\(ch)'",
                        location: loc
                    )
                }
            }

            let eofLoc = currentLocation()
            tokens.append(AppleScriptToken(kind: .eof, utf8Range: utf8Offset..<utf8Offset, location: eofLoc))
            return tokens
        }

        mutating func skipLineComment() {
            while let c = peekChar(), c != "\n" && c != "\r" && c != "\r\n" {
                advance()
            }
        }

        mutating func skipBlockComment() throws {
            let startLoc = currentLocation()
            advance() // (
            advance() // *
            var depth = 1
            while !isAtEnd && depth > 0 {
                if peekChar() == "(" && peekChar(offset: 1) == "*" {
                    advance()
                    advance()
                    depth += 1
                } else if peekChar() == "*" && peekChar(offset: 1) == ")" {
                    advance()
                    advance()
                    depth -= 1
                } else {
                    advance()
                }
            }
            if depth > 0 && strict {
                throw AppleScriptError.syntaxError(
                    message: "Unterminated block comment '(*'",
                    location: startLoc
                )
            }
        }

        mutating func scanString() throws -> AppleScriptToken {
            let startOff = utf8Offset
            let startLoc = currentLocation()
            advance() // opening "
            var decoded = ""
            var closed = false

            while let ch = peekChar() {
                if ch == "\"" {
                    advance()
                    closed = true
                    break
                }
                if ch == "\\" {
                    advance()
                    guard let escaped = advance() else { break }
                    switch escaped {
                    case "\"": decoded.append("\"")
                    case "\\": decoded.append("\\")
                    case "n": decoded.append("\n")
                    case "r": decoded.append("\r")
                    case "t": decoded.append("\t")
                    default: decoded.append(escaped)
                    }
                    continue
                }
                if ch == "\n" || ch == "\r" || ch == "\r\n" {
                    // Classic AppleScript allows literal newlines in strings only rarely; treat as unterminated in strict mode
                    if strict {
                        throw AppleScriptError.syntaxError(
                            message: "Unterminated string literal",
                            location: startLoc
                        )
                    }
                    break
                }
                decoded.append(ch)
                advance()
            }

            if !closed && strict {
                throw AppleScriptError.syntaxError(
                    message: "Unterminated string literal",
                    location: startLoc
                )
            }
            return AppleScriptToken(kind: .string(decoded), utf8Range: startOff..<utf8Offset, location: startLoc)
        }

        mutating func scanChevron() throws -> AppleScriptToken {
            let startOff = utf8Offset
            let startLoc = currentLocation()
            advance() // «
            var inner = ""
            var closed = false
            while let ch = peekChar() {
                if ch == "»" {
                    advance()
                    closed = true
                    break
                }
                inner.append(ch)
                advance()
            }
            if !closed && strict {
                throw AppleScriptError.syntaxError(
                    message: "Unterminated raw chevron expression '«'",
                    location: startLoc
                )
            }
            return AppleScriptToken(kind: .rawChevron(inner), utf8Range: startOff..<utf8Offset, location: startLoc)
        }

        mutating func scanPipedIdentifier() throws -> AppleScriptToken {
            let startOff = utf8Offset
            let startLoc = currentLocation()
            advance() // opening |
            var name = ""
            var closed = false
            while let ch = peekChar() {
                if ch == "|" {
                    advance()
                    closed = true
                    break
                }
                if ch == "\n" || ch == "\r" || ch == "\r\n" {
                    break
                }
                name.append(ch)
                advance()
            }
            if !closed && strict {
                throw AppleScriptError.syntaxError(
                    message: "Unterminated piped identifier '|...'",
                    location: startLoc
                )
            }
            // The bars stay, because `|name|` is never a word of the language or of a program.
            return AppleScriptToken(kind: .word("|\(name)|"), utf8Range: startOff..<utf8Offset, location: startLoc)
        }

        mutating func scanNumber() -> AppleScriptToken {
            let startOff = utf8Offset
            let startLoc = currentLocation()
            var text = ""
            var isReal = false

            while let ch = peekChar(), ch.isASCII && ch.isNumber {
                text.append(ch)
                advance()
            }
            if peekChar() == ".", let next = peekChar(offset: 1), next.isASCII && next.isNumber {
                isReal = true
                text.append(".")
                advance()
                while let ch = peekChar(), ch.isASCII && ch.isNumber {
                    text.append(ch)
                    advance()
                }
            }
            if let e = peekChar(), e == "e" || e == "E" {
                let afterE = peekChar(offset: 1)
                let afterSign = peekChar(offset: 2)
                let validExp = (afterE?.isASCII == true && afterE?.isNumber == true)
                    || ((afterE == "+" || afterE == "-") && afterSign?.isASCII == true && afterSign?.isNumber == true)
                if validExp {
                    isReal = true
                    text.append(e)
                    advance()
                    if let sign = peekChar(), sign == "+" || sign == "-" {
                        text.append(sign)
                        advance()
                    }
                    while let ch = peekChar(), ch.isASCII && ch.isNumber {
                        text.append(ch)
                        advance()
                    }
                }
            }

            if isReal, let d = Double(text) {
                return AppleScriptToken(kind: .real(d), utf8Range: startOff..<utf8Offset, location: startLoc)
            }
            if let i = Int64(text) {
                return AppleScriptToken(kind: .integer(i), utf8Range: startOff..<utf8Offset, location: startLoc)
            }
            return AppleScriptToken(kind: .real(Double(text) ?? 0), utf8Range: startOff..<utf8Offset, location: startLoc)
        }

        mutating func scanWord() -> AppleScriptToken {
            let startOff = utf8Offset
            let startLoc = currentLocation()
            var word = ""
            while let ch = peekChar(), isIdentContinue(ch) {
                word.append(ch)
                advance()
            }
            return AppleScriptToken(kind: .word(word), utf8Range: startOff..<utf8Offset, location: startLoc)
        }

        mutating func scanOperatorOrPunctuation() -> AppleScriptToken? {
            guard let ch = peekChar() else { return nil }
            let startOff = utf8Offset
            let loc = currentLocation()

            switch ch {
            case "(": advance(); return AppleScriptToken(kind: .lparen, utf8Range: startOff..<utf8Offset, location: loc)
            case ")": advance(); return AppleScriptToken(kind: .rparen, utf8Range: startOff..<utf8Offset, location: loc)
            case "{": advance(); return AppleScriptToken(kind: .lbrace, utf8Range: startOff..<utf8Offset, location: loc)
            case "}": advance(); return AppleScriptToken(kind: .rbrace, utf8Range: startOff..<utf8Offset, location: loc)
            case ",": advance(); return AppleScriptToken(kind: .comma, utf8Range: startOff..<utf8Offset, location: loc)
            case ":": advance(); return AppleScriptToken(kind: .colon, utf8Range: startOff..<utf8Offset, location: loc)
            case "+": advance(); return AppleScriptToken(kind: .plus, utf8Range: startOff..<utf8Offset, location: loc)
            case "-": advance(); return AppleScriptToken(kind: .minus, utf8Range: startOff..<utf8Offset, location: loc)
            case "*": advance(); return AppleScriptToken(kind: .star, utf8Range: startOff..<utf8Offset, location: loc)
            case "^": advance(); return AppleScriptToken(kind: .caret, utf8Range: startOff..<utf8Offset, location: loc)
            case "&": advance(); return AppleScriptToken(kind: .ampersand, utf8Range: startOff..<utf8Offset, location: loc)
            case "=": advance(); return AppleScriptToken(kind: .equal, utf8Range: startOff..<utf8Offset, location: loc)
            case "≠": advance(); return AppleScriptToken(kind: .notEqual, utf8Range: startOff..<utf8Offset, location: loc)
            case "÷": advance(); return AppleScriptToken(kind: .slash, utf8Range: startOff..<utf8Offset, location: loc)
            case "≤": advance(); return AppleScriptToken(kind: .lessEqual, utf8Range: startOff..<utf8Offset, location: loc)
            case "≥": advance(); return AppleScriptToken(kind: .greaterEqual, utf8Range: startOff..<utf8Offset, location: loc)
            case "/":
                if peekChar(offset: 1) == "=" {
                    advance(); advance()
                    return AppleScriptToken(kind: .notEqual, utf8Range: startOff..<utf8Offset, location: loc)
                }
                advance()
                return AppleScriptToken(kind: .slash, utf8Range: startOff..<utf8Offset, location: loc)
            case "!":
                if peekChar(offset: 1) == "=" {
                    advance(); advance()
                    return AppleScriptToken(kind: .notEqual, utf8Range: startOff..<utf8Offset, location: loc)
                }
                return nil
            case "<":
                if peekChar(offset: 1) == "=" {
                    advance(); advance()
                    return AppleScriptToken(kind: .lessEqual, utf8Range: startOff..<utf8Offset, location: loc)
                }
                if peekChar(offset: 1) == ">" {
                    advance(); advance()
                    return AppleScriptToken(kind: .notEqual, utf8Range: startOff..<utf8Offset, location: loc)
                }
                advance()
                return AppleScriptToken(kind: .less, utf8Range: startOff..<utf8Offset, location: loc)
            case ">":
                if peekChar(offset: 1) == "=" {
                    advance(); advance()
                    return AppleScriptToken(kind: .greaterEqual, utf8Range: startOff..<utf8Offset, location: loc)
                }
                advance()
                return AppleScriptToken(kind: .greater, utf8Range: startOff..<utf8Offset, location: loc)
            default:
                return nil
            }
        }

        func isIdentStart(_ ch: Character) -> Bool {
            ch == "_" || ch.isLetter
        }

        func isIdentContinue(_ ch: Character) -> Bool {
            ch == "_" || ch.isLetter || ch.isNumber
        }
    }
}

// MARK: - Fault-Tolerant Real-Time Syntax Highlighter

/// Fault-tolerant, pure-Swift AppleScript syntax highlighter designed for real-time
/// editor rendering (including incomplete/in-progress scripts while the user types).
///
/// Produces complete, non-overlapping UTF-8 byte spans covering every character of
/// `source`, classifying:
/// - **Keywords** (`tell`, `end`, `set`, `to`, `if`, `then`, `else`, `repeat`, `try`, `on`, `return`, `whose`, `every`, etc.)
/// - **Dictionary terms & commands** (merged from live fetched `'aete'` dictionaries + built-in Standard/Core/Finder vocabulary)
/// - **Strings**, **numbers**, **`--` / `#` / nested `(* ... *)` comments**, **operators/punctuation**, and **variables/identifiers**.
public enum AppleScriptSyntaxHighlighter {
    /// Core AppleScript English Dialect reserved keywords (*AppleScript Language Guide*, Appendix A).
    public static let coreKeywords: Set<String> = [
        "tell", "end", "to", "of", "in", "set", "copy", "as",
        "if", "then", "else", "repeat", "times", "while", "until", "with", "from", "by", "exit",
        "try", "on", "error", "number", "return", "delay", "log",
        "and", "or", "not", "is", "equal", "equals", "contains", "contain",
        "starts", "ends", "begins", "comes", "before", "after", "div", "mod",
        "true", "false", "missing", "value", "null", "it", "me", "my", "result",
        "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
        "last", "front", "back", "middle", "some", "every", "all",
        "whose", "where", "that", "the", "a", "an", "named", "thru", "through",
        "local", "global", "property", "script", "considering", "ignoring",
        "timeout", "seconds", "using", "terms", "given", "without",
        "tab", "space", "quote", "linefeed", "current", "does", "greater", "less", "than",
    ]

    /// Built-in Standard Suite, Core Suite, and Classic Mac OS Finder vocabulary highlighted as
    /// dictionary terms even before a remote `'aete'` dictionary has been fetched.
    public static let builtinDictionarySingleWords: Set<String> = [
        "application", "app", "machine", "zone",
        "get", "count", "exists", "length", "activate", "launch", "run",
        "open", "close", "quit", "save", "print", "make", "new", "delete",
        "duplicate", "move", "select", "empty", "restart", "sleep", "beep",
        "disk", "disks", "folder", "folders", "file", "files", "item", "items",
        "window", "windows", "document", "documents", "process", "processes",
        "container", "containers", "alias", "aliases",
        "desktop", "trash", "name", "version", "frontmost", "index", "bounds",
        "visible", "size", "kind", "capacity", "id", "properties", "class",
        "character", "characters", "word", "words", "paragraph", "paragraphs",
        "text", "string", "integer", "real", "boolean", "list", "record",
        "saving", "yes", "no", "ask", "each", "selection",
    ]

    /// Multi-word built-in dictionary phrases highlighted together as a single `.dictionaryTerm` span.
    public static let builtinDictionaryMultiWordPhrases: Set<String> = [
        "startup disk", "shut down", "empty trash", "free space",
        "creator type", "file type", "local volume", "display dialog",
        "current application", "creation date", "modification date",
        "entire contents", "system folder", "apple menu items folder",
        "document file", "document files", "application file", "application files",
        "alias file", "alias files", "physical size", "label index",
    ]

    /// Tokenize `source` into contiguous, non-overlapping syntax highlight spans covering
    /// the entire UTF-8 byte range `0..<source.utf8.count`.
    ///
    /// Never throws, even on unterminated strings or unclosed `(*` comments while editing.
    public static func tokenize(
        _ source: String,
        dictionaries: [AETEDictionary] = []
    ) -> [AppleScriptHighlightToken] {
        guard !source.isEmpty else { return [] }

        // Build dictionary single-word and multi-word lookup sets from live 'aete' dictionaries.
        var dictSingle = builtinDictionarySingleWords
        var dictMulti = builtinDictionaryMultiWordPhrases
        for dict in dictionaries {
            for suite in dict.suites {
                for ev in suite.events {
                    registerDictionaryTerm(ev.name, single: &dictSingle, multi: &dictMulti)
                    for param in ev.parameters {
                        registerDictionaryTerm(param.name, single: &dictSingle, multi: &dictMulti)
                    }
                }
                for cls in suite.classes {
                    registerDictionaryTerm(cls.name, single: &dictSingle, multi: &dictMulti)
                    for prop in cls.properties {
                        registerDictionaryTerm(prop.name, single: &dictSingle, multi: &dictMulti)
                    }
                }
                for en in suite.enumerations {
                    for val in en.enumerators {
                        registerDictionaryTerm(val.name, single: &dictSingle, multi: &dictMulti)
                    }
                }
            }
        }

        var rawSpans: [RawHighlightSpan] = []
        var scanner = AppleScriptLexer.Scanner(source: source, strict: false)

        while !scanner.isAtEnd {
            guard let ch = scanner.peekChar() else { break }
            let start = scanner.utf8Offset

            // Whitespace or newlines
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" || ch == "\r\n" || ch == "¬" {
                scanner.advance()
                while let next = scanner.peekChar(),
                      next == " " || next == "\t" || next == "\n" || next == "\r" || next == "\r\n" || next == "¬" {
                    scanner.advance()
                }
                rawSpans.append(RawHighlightSpan(range: start..<scanner.utf8Offset, rawKind: .plain, lowerText: ""))
                continue
            }

            // Line comments `--` or `#`
            if (ch == "-" && scanner.peekChar(offset: 1) == "-") || ch == "#" {
                scanner.skipLineComment()
                rawSpans.append(RawHighlightSpan(range: start..<scanner.utf8Offset, rawKind: .comment, lowerText: ""))
                continue
            }

            // Nested block comments `(* ... *)`
            if ch == "(" && scanner.peekChar(offset: 1) == "*" {
                try? scanner.skipBlockComment()
                rawSpans.append(RawHighlightSpan(range: start..<scanner.utf8Offset, rawKind: .comment, lowerText: ""))
                continue
            }

            // Strings
            if ch == "\"" {
                _ = try? scanner.scanString()
                rawSpans.append(RawHighlightSpan(range: start..<scanner.utf8Offset, rawKind: .string, lowerText: ""))
                continue
            }

            // Raw chevron syntax `«...»`
            if ch == "«" {
                _ = try? scanner.scanChevron()
                rawSpans.append(RawHighlightSpan(range: start..<scanner.utf8Offset, rawKind: .chevron, lowerText: ""))
                continue
            }

            // Possessive `'s`
            if ch == "'" && (scanner.peekChar(offset: 1) == "s" || scanner.peekChar(offset: 1) == "S") {
                scanner.advance()
                scanner.advance()
                rawSpans.append(RawHighlightSpan(range: start..<scanner.utf8Offset, rawKind: .op, lowerText: "'s"))
                continue
            }

            // Numbers
            if ch.isASCII && ch.isNumber {
                _ = scanner.scanNumber()
                rawSpans.append(RawHighlightSpan(range: start..<scanner.utf8Offset, rawKind: .number, lowerText: ""))
                continue
            }

            // Piped identifiers
            if ch == "|" {
                let tok = (try? scanner.scanPipedIdentifier())
                let word = tok?.lowercasedWord ?? ""
                rawSpans.append(RawHighlightSpan(range: start..<scanner.utf8Offset, rawKind: .word, lowerText: word))
                continue
            }

            // Words / identifiers
            if scanner.isIdentStart(ch) {
                let tok = scanner.scanWord()
                rawSpans.append(RawHighlightSpan(range: tok.utf8Range, rawKind: .word, lowerText: tok.lowercasedWord ?? ""))
                continue
            }

            // Operators / punctuation
            if let op = scanner.scanOperatorOrPunctuation() {
                rawSpans.append(RawHighlightSpan(range: op.utf8Range, rawKind: .op, lowerText: ""))
                continue
            }

            // Fallback single character
            scanner.advance()
            rawSpans.append(RawHighlightSpan(range: start..<scanner.utf8Offset, rawKind: .op, lowerText: ""))
        }

        // Second pass: classify words (with 2- and 3-word lookahead for multi-word dictionary terms).
        var result: [AppleScriptHighlightToken] = []
        result.reserveCapacity(rawSpans.count)

        var i = 0
        while i < rawSpans.count {
            let span = rawSpans[i]
            switch span.rawKind {
            case .plain:
                result.append(AppleScriptHighlightToken(utf8Range: span.range, kind: .plain))
                i += 1
            case .comment:
                result.append(AppleScriptHighlightToken(utf8Range: span.range, kind: .comment))
                i += 1
            case .string:
                result.append(AppleScriptHighlightToken(utf8Range: span.range, kind: .string))
                i += 1
            case .number:
                result.append(AppleScriptHighlightToken(utf8Range: span.range, kind: .number))
                i += 1
            case .op:
                result.append(AppleScriptHighlightToken(utf8Range: span.range, kind: .operatorPunctuation))
                i += 1
            case .chevron:
                result.append(AppleScriptHighlightToken(utf8Range: span.range, kind: .dictionaryTerm))
                i += 1
            case .word:
                // Try matching a 3-word or 2-word dictionary phrase separated only by horizontal spaces.
                if let matchEnd = matchMultiWordPhrase(
                    in: rawSpans,
                    startIndex: i,
                    source: source,
                    phrases: dictMulti
                ) {
                    let combinedRange = rawSpans[i].range.lowerBound..<rawSpans[matchEnd].range.upperBound
                    result.append(AppleScriptHighlightToken(utf8Range: combinedRange, kind: .dictionaryTerm))
                    i = matchEnd + 1
                    continue
                }

                let lower = span.lowerText
                if coreKeywords.contains(lower) {
                    result.append(AppleScriptHighlightToken(utf8Range: span.range, kind: .keyword, isBold: true))
                } else if dictSingle.contains(lower) {
                    result.append(AppleScriptHighlightToken(utf8Range: span.range, kind: .dictionaryTerm))
                } else {
                    result.append(AppleScriptHighlightToken(utf8Range: span.range, kind: .identifier))
                }
                i += 1
            }
        }

        return result
    }

    private enum RawHighlightKind {
        case plain
        case comment
        case string
        case number
        case op
        case word
        case chevron
    }

    private struct RawHighlightSpan {
        let range: Range<Int>
        let rawKind: RawHighlightKind
        let lowerText: String
    }

    private static func registerDictionaryTerm(
        _ rawName: String,
        single: inout Set<String>,
        multi: inout Set<String>
    ) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return }
        if trimmed.contains(" ") {
            multi.insert(trimmed)
        } else if !coreKeywords.contains(trimmed) {
            single.insert(trimmed)
        }
    }

    /// Match a 3-word or 2-word dictionary phrase (e.g. `startup disk`, `shut down`,
    /// `empty trash`, `apple menu items folder`) separated only by horizontal whitespace.
    private static func matchMultiWordPhrase(
        in rawSpans: [RawHighlightSpan],
        startIndex i: Int,
        source: String,
        phrases: Set<String>
    ) -> Int? {
        // Check 3-word phrase first (longest match)
        if i + 4 < rawSpans.count,
           rawSpans[i + 1].rawKind == .plain,
           !containsNewline(in: source, utf8Range: rawSpans[i + 1].range),
           rawSpans[i + 2].rawKind == .word,
           rawSpans[i + 3].rawKind == .plain,
           !containsNewline(in: source, utf8Range: rawSpans[i + 3].range),
           rawSpans[i + 4].rawKind == .word {
            let candidate = "\(rawSpans[i].lowerText) \(rawSpans[i + 2].lowerText) \(rawSpans[i + 4].lowerText)"
            if phrases.contains(candidate) {
                return i + 4
            }
        }
        // Check 2-word phrase
        if i + 2 < rawSpans.count,
           rawSpans[i + 1].rawKind == .plain,
           !containsNewline(in: source, utf8Range: rawSpans[i + 1].range),
           rawSpans[i + 2].rawKind == .word {
            let candidate = "\(rawSpans[i].lowerText) \(rawSpans[i + 2].lowerText)"
            if phrases.contains(candidate) {
                return i + 2
            }
        }
        return nil
    }
}

private extension AppleScriptSyntaxHighlighter {
    static func containsNewline(in source: String, utf8Range: Range<Int>) -> Bool {
        let utf8 = source.utf8
        let start = utf8.index(utf8.startIndex, offsetBy: utf8Range.lowerBound)
        let end = utf8.index(utf8.startIndex, offsetBy: utf8Range.upperBound)
        for byte in utf8[start..<end] {
            if byte == 0x0A || byte == 0x0D { return true }
        }
        return false
    }
}
