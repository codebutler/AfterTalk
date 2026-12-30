// HyperTalkSyntaxHighlighter.swift
// Utilities
//
// Pure-Swift, WASI-safe deterministic byte-level lexer for Classic Mac HyperCard
// HyperTalk scripts, producing contiguous UTF-8 byte spans for syntax highlighting.
//
// Grammar reference:
// - *HyperCard Script Language Guide: The HyperTalk Language* (Apple Computer, 1993),
//   Chapters 1–5 (Handlers, Commands, Control Structures, Comments `--`, Double-Quoted
//   String Literals `"..."`, Numeric Constants, Chunk Expressions, and Line Continuation
//   `¬` U+00AC).
//
// Design invariants:
// - Zero regexes and zero external dependencies: scanned by a single-pass deterministic
//   finite-state lexer over UTF-8 bytes.
// - Contiguous, non-overlapping spans covering `0..<source.utf8.count` without ever
//   splitting a multi-byte UTF-8 code point.
// - Case-insensitive ASCII keyword matching per HyperTalk lexical rules.

import Foundation

/// Semantic token category emitted by ``HyperTalkSyntaxHighlighter``.
///
/// Mirrors Classic Mac OS Script Editor / HyperCard 2.x colorized script styling across
/// control structures, handler names, built-in object/property nouns, strings, numbers,
/// `--` line comments, and operators.
public enum HyperTalkTokenKind: String, Sendable, Equatable, CaseIterable {
    /// Control-flow and command keywords (`on`, `end`, `if`, `then`, `else`, `repeat`,
    /// `put`, `into`, `get`, `set`, `go`, `to`, `global`, `local`, `return`, `pass`,
    /// `exit`, `answer`, `ask`, `play`, `beep`, `visual`, `effect`, `send`, etc.).
    case keyword
    /// Handler or function name immediately following `on`, `function`, or `end`
    /// (e.g. `openStack`, `mouseUp`, `arrowKey`).
    case handlerName
    /// Built-in HyperCard object types, constants, ordinals, and system properties
    /// (`card`, `stack`, `background`, `button`, `field`, `message`, `the`, `userLevel`,
    /// `next`, `prev`, `true`, `false`, `empty`, `me`, `it`, etc.).
    case builtin
    /// Double-quoted string literal (`"..."`, *HyperCard Script Language Guide*, Ch. 2).
    case string
    /// Numeric literal (integer or decimal floating-point constant).
    case number
    /// Line comment starting with `--` through end of line (*HyperCard Script Language Guide*, Ch. 1).
    case comment
    /// Punctuation, comparison/concatenation operators (`&`, `&&`, `=`, `<`, `>`, `<>`,
    /// `<=`, `>=`, `+`, `-`, `*`, `/`, `^`, `(`, `)`, `,`, and line-continuation `¬`).
    case operatorSymbol
    /// User identifiers (variables, parameters) and whitespace.
    case plain
}

/// One classified UTF-8 byte span produced by ``HyperTalkSyntaxHighlighter``.
public struct HyperTalkHighlightToken: Equatable, Sendable {
    /// Half-open UTF-8 byte range in the source text.
    public let utf8Range: Range<Int>
    /// Semantic token category.
    public let kind: HyperTalkTokenKind
    /// Whether this token renders with subtle bold emphasis (control keywords & handler names).
    public let isBold: Bool

    /// Creates a classified HyperTalk syntax token.
    public init(utf8Range: Range<Int>, kind: HyperTalkTokenKind, isBold: Bool = false) {
        self.utf8Range = utf8Range
        self.kind = kind
        self.isBold = isBold
    }
}

/// Deterministic byte-level HyperTalk tokenizer for read-only HyperCard script highlighting.
///
/// Follows the lexical specification in *HyperCard Script Language Guide: The HyperTalk
/// Language* (Apple Computer, 1993):
/// - `--` introduces a comment extending to the end of the physical line (CR or LF).
/// - `"..."` delimits a single-line string literal (HyperTalk has no backslash escapes;
///   literal quotes are built via the `quote` constant and `&`).
/// - Identifiers start with an ASCII letter or `_` and continue with ASCII letters, digits,
///   or `_`, compared case-insensitively against HyperTalk keyword and built-in tables.
/// - The identifier immediately following `on`, `function`, or `end` (at the start of a
///   statement, excluding `end if` / `end repeat`) is tagged as `.handlerName`.
public enum HyperTalkSyntaxHighlighter {

    /// Core HyperTalk handler, control-flow, and command keywords (lowercased ASCII).
    /// Reference: *HyperCard Script Language Guide* (1993), Chapters 2–5.
    private static let keywords: Set<String> = [
        // Handler & scope declarations
        "on", "end", "function", "pass", "exit", "return", "global", "local",
        // Control structures
        "if", "then", "else", "repeat", "with", "while", "until", "forever", "down", "for",
        // Core commands & messaging
        "put", "get", "set", "go", "send", "do", "answer", "ask", "play", "beep",
        "visual", "effect", "wait", "show", "hide", "lock", "unlock", "open", "close",
        "read", "write", "delete", "create", "select", "click", "drag", "find", "sort",
        "mark", "unmark", "push", "pop", "reset", "print", "enable", "disable", "hilite",
        "choose", "convert", "add", "subtract", "multiply", "divide", "start", "stop",
        "debug", "dial", "domenu", "edit", "export", "flash", "import", "key", "paste",
        "copy", "cut", "type", "save", "quit",
        // Prepositions, conjunctions, and English-like operators
        "into", "before", "after", "to", "from", "of", "in", "at", "by", "as",
        "and", "or", "not", "is", "contains", "within", "there", "mod", "div",
    ]

    /// HyperCard object classes, chunk nouns, built-in constants, ordinals, and common
    /// system properties (lowercased ASCII).
    private static let builtins: Set<String> = [
        // Determiners & self-references
        "the", "me", "it", "target", "result", "param", "params", "paramcount",
        // HyperCard object hierarchy
        "card", "cards", "cd", "cds",
        "background", "backgrounds", "bkgnd", "bkgnds", "bg", "bgs",
        "stack", "stacks", "button", "buttons", "btn", "btns",
        "field", "fields", "fld", "flds",
        "window", "windows", "message", "msg", "box", "menubar", "menu", "menus",
        "hypercard", "home", "screen", "cursor", "picture", "tool",
        // Navigation ordinals & relative positions
        "this", "next", "prev", "previous", "first", "second", "third", "fourth",
        "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
        "last", "middle", "mid", "any", "back", "recent", "forth",
        // Chunk expression nouns
        "char", "chars", "character", "characters",
        "word", "words", "item", "items", "line", "lines",
        "number", "short", "long", "abbreviated", "abbrev", "abbr",
        // Common constants
        "true", "false", "empty", "space", "quote", "tab", "linefeed", "formfeed",
        "comma", "colon", "pi",
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "up", "down", "left", "right",
        // Common HyperCard system & object properties
        "id", "name", "rect", "rectangle", "loc", "location", "visible", "enabled",
        "userlevel", "cantmodify", "cantdelete", "cantabort", "cantpeek",
        "script", "style", "hilite", "autohilite", "sharedhilite", "sharedtext",
        "textfont", "textsize", "textstyle", "textalign", "lockscreen", "lockmessages",
        "lockrecent", "itemdelimiter", "version", "ticks", "seconds", "date", "time",
        "sound", "mouse", "mouseloc", "mouseclick", "shiftkey", "optionkey", "commandkey",
    ]

    /// Keywords that do NOT name a handler when following `end` (block closers: `end if`, `end repeat`).
    private static let endBlockClosers: Set<String> = ["if", "repeat"]

    /// Tokenize a HyperTalk script into contiguous, non-overlapping UTF-8 byte spans
    /// covering `0..<source.utf8.count`.
    ///
    /// - Parameter source: HyperTalk source code (LF or CR line endings).
    /// - Returns: Ordered array of ``HyperTalkHighlightToken`` spans covering the entire input.
    public static func tokenize(_ source: String) -> [HyperTalkHighlightToken] {
        let bytes = Array(source.utf8)
        guard !bytes.isEmpty else { return [] }

        var tokens: [HyperTalkHighlightToken] = []
        tokens.reserveCapacity(bytes.count / 4 + 8)

        let n = bytes.count
        var i = 0
        // Tracks whether the next non-whitespace identifier is at the start of a statement
        // (for `on <handler>`, `function <name>`, and `end <handler>` recognition).
        var atLineStart = true
        // When true, the immediately following identifier is a handler name unless it is
        // `if` or `repeat` after `end`.
        var expectHandlerName = false
        var expectingAfterEnd = false

        while i < n {
            let b = bytes[i]

            // Line break resets statement-start and handler-expectation state.
            if b == 0x0A || b == 0x0D {
                let start = i
                while i < n && (bytes[i] == 0x0A || bytes[i] == 0x0D) { i += 1 }
                appendMerged(&tokens, range: start..<i, kind: .plain)
                atLineStart = true
                expectHandlerName = false
                expectingAfterEnd = false
                continue
            }

            // Horizontal whitespace preserves `atLineStart` and `expectHandlerName`.
            if b == 0x20 || b == 0x09 {
                let start = i
                while i < n && (bytes[i] == 0x20 || bytes[i] == 0x09) { i += 1 }
                appendMerged(&tokens, range: start..<i, kind: .plain)
                continue
            }

            // Line comment `-- ...` through end of physical line.
            if b == 0x2D && i + 1 < n && bytes[i + 1] == 0x2D {
                let start = i
                i += 2
                while i < n && bytes[i] != 0x0A && bytes[i] != 0x0D {
                    i = advanceUTF8Scalar(bytes, from: i)
                }
                tokens.append(HyperTalkHighlightToken(utf8Range: start..<i, kind: .comment))
                atLineStart = false
                expectHandlerName = false
                expectingAfterEnd = false
                continue
            }

            // Double-quoted string literal `"..."` (bounded by end of line so unclosed quotes
            // cannot swallow subsequent handlers).
            if b == 0x22 {
                let start = i
                i += 1
                while i < n && bytes[i] != 0x0A && bytes[i] != 0x0D {
                    if bytes[i] == 0x22 {
                        i += 1
                        break
                    }
                    i = advanceUTF8Scalar(bytes, from: i)
                }
                tokens.append(HyperTalkHighlightToken(utf8Range: start..<i, kind: .string))
                atLineStart = false
                expectHandlerName = false
                expectingAfterEnd = false
                continue
            }

            // Numeric literal (digits with optional decimal fraction, e.g. `5`, `3.14`).
            if isDigit(b) {
                let start = i
                while i < n && isDigit(bytes[i]) { i += 1 }
                if i < n && bytes[i] == 0x2E && i + 1 < n && isDigit(bytes[i + 1]) {
                    i += 1
                    while i < n && isDigit(bytes[i]) { i += 1 }
                }
                tokens.append(HyperTalkHighlightToken(utf8Range: start..<i, kind: .number))
                atLineStart = false
                expectHandlerName = false
                expectingAfterEnd = false
                continue
            }

            // Identifier or case-insensitive HyperTalk keyword / built-in noun.
            if isASCIIAlpha(b) || b == 0x5F {
                let start = i
                i += 1
                while i < n && (isASCIIAlnum(bytes[i]) || bytes[i] == 0x5F) {
                    i += 1
                }
                let lower = lowercaseASCII(bytes, range: start..<i)

                if expectHandlerName {
                    let isBlockCloser = expectingAfterEnd && endBlockClosers.contains(lower)
                    expectHandlerName = false
                    expectingAfterEnd = false
                    atLineStart = false
                    if isBlockCloser {
                        tokens.append(HyperTalkHighlightToken(utf8Range: start..<i, kind: .keyword, isBold: true))
                    } else {
                        tokens.append(HyperTalkHighlightToken(utf8Range: start..<i, kind: .handlerName, isBold: true))
                    }
                    continue
                }

                if atLineStart && (lower == "on" || lower == "function" || lower == "end") {
                    tokens.append(HyperTalkHighlightToken(utf8Range: start..<i, kind: .keyword, isBold: true))
                    atLineStart = false
                    expectHandlerName = true
                    expectingAfterEnd = (lower == "end")
                    continue
                }

                atLineStart = false
                if keywords.contains(lower) {
                    tokens.append(HyperTalkHighlightToken(utf8Range: start..<i, kind: .keyword, isBold: true))
                } else if builtins.contains(lower) {
                    tokens.append(HyperTalkHighlightToken(utf8Range: start..<i, kind: .builtin))
                } else {
                    appendMerged(&tokens, range: start..<i, kind: .plain)
                }
                continue
            }

            // HyperTalk line-continuation symbol `¬` (UTF-8: 0xC2 0xAC) or `≠`/`≤`/`≥` (0xE2 0x89 ...).
            if b == 0xC2 && i + 1 < n && bytes[i + 1] == 0xAC {
                let start = i
                i += 2
                appendMerged(&tokens, range: start..<i, kind: .operatorSymbol)
                atLineStart = false
                expectHandlerName = false
                expectingAfterEnd = false
                continue
            }
            if b == 0xE2 && i + 2 < n && bytes[i + 1] == 0x89
                && (bytes[i + 2] == 0xA0 || bytes[i + 2] == 0xA4 || bytes[i + 2] == 0xA5) {
                let start = i
                i += 3
                appendMerged(&tokens, range: start..<i, kind: .operatorSymbol)
                atLineStart = false
                expectHandlerName = false
                expectingAfterEnd = false
                continue
            }

            // ASCII operators and punctuation: & = < > + - * / ^ ( ) , :
            if isOperatorASCII(b) {
                let start = i
                i += 1
                // Consume 2-char operators (`&&`, `<=`, `>=`, `<>`) together.
                if i < n {
                    let next = bytes[i]
                    if (b == 0x26 && next == 0x26)
                        || (b == 0x3C && (next == 0x3D || next == 0x3E))
                        || (b == 0x3E && next == 0x3D) {
                        i += 1
                    }
                }
                appendMerged(&tokens, range: start..<i, kind: .operatorSymbol)
                atLineStart = false
                expectHandlerName = false
                expectingAfterEnd = false
                continue
            }

            // Any other scalar falls back safely to `.plain`.
            let start = i
            i = advanceUTF8Scalar(bytes, from: i)
            appendMerged(&tokens, range: start..<i, kind: .plain)
            atLineStart = false
            expectHandlerName = false
            expectingAfterEnd = false
        }

        return tokens
    }

    // MARK: - Low-Level Byte Helpers

    private static func isDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    private static func isASCIIAlnum(_ b: UInt8) -> Bool {
        isASCIIAlpha(b) || isDigit(b)
    }

    private static func isOperatorASCII(_ b: UInt8) -> Bool {
        switch b {
        case 0x26, // &
             0x3D, // =
             0x3C, // <
             0x3E, // >
             0x2B, // +
             0x2D, // -
             0x2A, // *
             0x2F, // /
             0x5E, // ^
             0x28, // (
             0x29, // )
             0x2C, // ,
             0x3A: // :
            return true
        default:
            return false
        }
    }

    private static func lowercaseASCII(_ bytes: [UInt8], range: Range<Int>) -> String {
        var lowered: [UInt8] = []
        lowered.reserveCapacity(range.count)
        for idx in range {
            let b = bytes[idx]
            if b >= 0x41 && b <= 0x5A {
                lowered.append(b + 32)
            } else {
                lowered.append(b)
            }
        }
        return String(decoding: lowered, as: UTF8.self)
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

    /// Coalesce adjacent tokens of identical kind and boldness to minimize draw-list spans.
    private static func appendMerged(
        _ tokens: inout [HyperTalkHighlightToken],
        range: Range<Int>,
        kind: HyperTalkTokenKind,
        isBold: Bool = false
    ) {
        guard !range.isEmpty else { return }
        if let last = tokens.last,
           last.kind == kind,
           last.isBold == isBold,
           last.utf8Range.upperBound == range.lowerBound {
            tokens[tokens.count - 1] = HyperTalkHighlightToken(
                utf8Range: last.utf8Range.lowerBound..<range.upperBound,
                kind: kind,
                isBold: isBold
            )
        } else {
            tokens.append(HyperTalkHighlightToken(utf8Range: range, kind: kind, isBold: isBold))
        }
    }
}
