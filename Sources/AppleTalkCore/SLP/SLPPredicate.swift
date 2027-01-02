// SLPPredicate.swift
// AppleTalkCore

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

// MARK: - Recursive-Descent Predicate Parser (RFC 2254 §4 / RFC 2608 §8.1 / RFC 2165 §5.4)

/// Comparison operators supported by SLPv2 LDAPv3 search filters (RFC 2254 §4, RFC 2608 §8.1)
/// and SLPv1 `<where>` predicates (RFC 2165 §5.4).
public enum SLPPredicateOperator: Sendable, Equatable, Hashable {
    /// Equality / wildcard match (`=` in RFC 2254, `==` in RFC 2165 §5.4).
    case equal
    /// Inequality (`!=`, RFC 2165 §5.4).
    case notEqual
    /// Less than or equal (`<=`, RFC 2254 §4, RFC 2165 §5.4).
    case lessOrEqual
    /// Greater than or equal (`>=`, RFC 2254 §4, RFC 2165 §5.4).
    case greaterOrEqual
    /// Strictly less than (`<`, RFC 2165 §5.4).
    case lessThan
    /// Strictly greater than (`>`, RFC 2165 §5.4).
    case greaterThan
    /// Approximate match (`~=`, RFC 2254 §4).
    case approx
}

/// Compiled wildcard-aware value pattern inside an `SLPPredicateNode` comparison.
///
/// Preserves the RFC 2608 §8.1 / RFC 2254 §4 distinction between unescaped `*` wildcards and
/// escaped literal asterisks (`\2A` in SLPv2, `&#42;` in SLPv1) by splitting unescaped `*` tokens
/// BEFORE unescaping literal segments.
public struct SLPPredicatePattern: Sendable, Equatable {
    /// A single component of a compiled predicate pattern.
    public enum Segment: Sendable, Equatable {
        /// Literal text segment (already unescaped for the packet's SLP version).
        case literal(String)
        /// Unescaped `*` wildcard matching zero or more characters.
        case wildcard
    }

    /// Ordered segments composing this pattern.
    public let segments: [Segment]

    public init(segments: [Segment]) {
        self.segments = segments
    }

    /// Compile a raw (still-escaped) predicate RHS value into literal and wildcard segments
    /// according to `version` (RFC 2608 §6.4 `\XX` for v2; RFC 2165 §17.1.1 `&#NNN;` for v1).
    public static func compile(_ rawValue: String, version: SLPVersion) -> SLPPredicatePattern {
        let chars = Array(rawValue)
        var segments: [Segment] = []
        var buf = ""
        var i = 0

        func flushLiteral() {
            if !buf.isEmpty {
                segments.append(.literal(SLPAttributeCodec.unescapeValue(buf, version: version)))
                buf = ""
            }
        }

        while i < chars.count {
            let c = chars[i]
            if version == .v2, c == "\\", i + 2 < chars.count {
                // Keep `\XX` escape intact inside literal buffer (e.g. `\2A` becomes literal `*`, not wildcard).
                buf.append(c)
                buf.append(chars[i + 1])
                buf.append(chars[i + 2])
                i += 3
                continue
            }
            if version == .v1, c == "&", i + 3 < chars.count, chars[i + 1] == "#" {
                // Keep `&#NNN;` decimal entity intact inside literal buffer (e.g. `&#42;` becomes literal `*`).
                var j = i + 2
                while j < chars.count && chars[j].isNumber && j - (i + 2) < 4 {
                    j += 1
                }
                if j > i + 2, j < chars.count, chars[j] == ";" {
                    buf.append(contentsOf: chars[i...j])
                    i = j + 1
                    continue
                }
            }
            if c == "*" {
                flushLiteral()
                if segments.last != .wildcard {
                    segments.append(.wildcard)
                }
                i += 1
                continue
            }
            buf.append(c)
            i += 1
        }
        flushLiteral()
        return SLPPredicatePattern(segments: segments)
    }

    /// True if this pattern consists solely of a single unescaped `*` (attribute presence `(tag=*)`).
    public var isPureWildcard: Bool {
        segments == [.wildcard]
    }

    /// Flatten literal segments into a plain string for ordered comparisons (`<=`, `>=`, `<`, `>`).
    public var plainStringValue: String {
        segments.map { seg in
            switch seg {
            case .literal(let s): return s
            case .wildcard: return "*"
            }
        }.joined()
    }

    /// Match `value` against this compiled pattern (case-insensitive after SLP string normalization).
    public func matches(_ value: String) -> Bool {
        let target = SLPMatcher.normalize(value)
        if segments.isEmpty {
            return target.isEmpty
        }

        // Convert normalized segments into exact substring constraints separated by wildcards.
        let anchoredStart = (segments.first != .wildcard)
        let anchoredEnd = (segments.last != .wildcard)
        let literals = segments.compactMap { seg -> String? in
            if case .literal(let s) = seg { return SLPMatcher.normalize(s) }
            return nil
        }

        if literals.isEmpty {
            return true // Only `.wildcard`
        }
        if anchoredStart && anchoredEnd && literals.count == 1 {
            return target == literals[0]
        }

        var cursor = target.startIndex
        for (idx, lit) in literals.enumerated() {
            if idx == 0 && anchoredStart {
                guard target[cursor...].hasPrefix(lit) else { return false }
                cursor = target.index(cursor, offsetBy: lit.count)
            } else if idx == literals.count - 1 && anchoredEnd {
                guard target[cursor...].hasSuffix(lit) else { return false }
                // Ensure the suffix does not overlap bytes already consumed by earlier segments.
                let remainingCount = target.distance(from: cursor, to: target.endIndex)
                return remainingCount >= lit.count
            } else {
                guard let found = slpFindSubstring(in: String(target[cursor...]), of: lit) else {
                    return false
                }
                let advance = String(target[cursor...]).distance(
                    from: String(target[cursor...]).startIndex,
                    to: found.upperBound
                )
                cursor = target.index(cursor, offsetBy: advance)
            }
        }
        return true
    }
}

/// Abstract syntax tree node for a parsed SLPv1 / SLPv2 search predicate.
public indirect enum SLPPredicateNode: Sendable, Equatable {
    /// Logical conjunction `(& (f1) (f2) ...)` or RFC 2165 §5.4 comma-joined clauses.
    case and([SLPPredicateNode])
    /// Logical disjunction `(| (f1) (f2) ...)`.
    case or([SLPPredicateNode])
    /// Logical negation `(! (f))`.
    case not(SLPPredicateNode)
    /// Attribute or keyword presence test `(tag=*)` or `(keyword)` (RFC 2254 §4, RFC 2165 §5.4).
    case present(tag: String)
    /// Attribute comparison `(tag <op> pattern)` distinguishing unescaped `*` wildcards from literal `*`.
    case comparison(tag: String, op: SLPPredicateOperator, pattern: SLPPredicatePattern)
}

/// Parses the filter of an SLP service request.
///
/// SLPv2 has LDAPv3 search filters (RFC 2254 §4, RFC 2608 §8.1), and SLPv1 has `<where>` predicates (RFC 2165 §5.4).
///
/// Uses an explicit character cursor with zero regexes, respecting version-specific escapes
/// (`\XX` for SLPv2 per RFC 2608 §6.4; `&#NNN;` for SLPv1 per RFC 2165 §17.1.1) and preserving
/// the distinction between unescaped `*` wildcards and escaped literal asterisks (`\2A` / `&#42;`).
public struct SLPPredicateParser: Sendable {
    private let chars: [Character]
    let version: SLPVersion
    private var pos: Int = 0
    private var depth: Int = 0

    /// Deepest accepted nesting of parentheses. Neither RFC 2254 §4 nor RFC 2165 §5.4 sets a
    /// limit, but parsing, evaluating and freeing the tree are recursive and a single UDP request
    /// has room for thousands of levels, which would overflow the stack.
    public static let maxNesting = 32

    /// Parse `raw` into a structured `SLPPredicateNode` AST using escape rules for `version`.
    /// Returns `nil` for empty or malformed filters, and for ones nested deeper than ``maxNesting``.
    public static func parse(_ raw: String, version: SLPVersion = .v2) -> SLPPredicateNode? {
        let trimmed = raw.trimmingWhitespace()
        guard !trimmed.isEmpty else { return nil }
        var parser = SLPPredicateParser(chars: Array(trimmed), version: version)
        return parser.parseTopLevel()
    }

    private mutating func skipWhitespace() {
        while pos < chars.count && chars[pos].isWhitespace {
            pos += 1
        }
    }

    private func peek() -> Character? {
        pos < chars.count ? chars[pos] : nil
    }

    /// Parse either a single filter or an RFC 2165 §5.4 comma-separated `query-join` conjunction.
    private mutating func parseTopLevel() -> SLPPredicateNode? {
        skipWhitespace()
        guard let first = parseFilter() else { return nil }
        skipWhitespace()

        var items = [first]
        while peek() == "," {
            pos += 1 // consume ','
            skipWhitespace()
            guard let next = parseFilter() else { return nil }
            items.append(next)
            skipWhitespace()
        }
        guard pos == chars.count else { return nil }
        return items.count == 1 ? items[0] : .and(items)
    }

    /// Parse a single filter expression, either parenthesized `(...)` or a bare top-level item.
    private mutating func parseFilter() -> SLPPredicateNode? {
        skipWhitespace()
        guard let ch = peek() else { return nil }
        if ch == "(" {
            guard depth < Self.maxNesting else { return nil }
            depth += 1
            defer { depth -= 1 }
            pos += 1 // consume '('
            skipWhitespace()
            guard let inner = parseFilterComp() else { return nil }
            skipWhitespace()
            guard peek() == ")" else { return nil }
            pos += 1 // consume ')'
            return inner
        }
        return parseItem(stopAtCloseParen: false)
    }

    /// Parse the interior of `(...)`: `&` / `|` / `!` boolean combinator or comparison/presence item.
    private mutating func parseFilterComp() -> SLPPredicateNode? {
        guard let ch = peek() else { return nil }
        switch ch {
        case "&":
            pos += 1
            let children = parseFilterList()
            return children.isEmpty ? nil : .and(children)
        case "|":
            pos += 1
            let children = parseFilterList()
            return children.isEmpty ? nil : .or(children)
        case "!":
            pos += 1
            guard let child = parseFilter() else { return nil }
            return .not(child)
        default:
            return parseItem(stopAtCloseParen: true)
        }
    }

    /// Parse one or more consecutive `(...)` child filters inside `(& ...)` or `(| ...)`.
    private mutating func parseFilterList() -> [SLPPredicateNode] {
        var list: [SLPPredicateNode] = []
        while true {
            skipWhitespace()
            guard peek() == "(" else { break }
            guard let child = parseFilter() else { return [] }
            list.append(child)
        }
        return list
    }

    /// Parse an atomic `<tag> <op> <value>` comparison or keyword presence item.
    private mutating func parseItem(stopAtCloseParen: Bool) -> SLPPredicateNode? {
        let start = pos
        var opStart: Int?
        var opEnd: Int?
        var parsedOp: SLPPredicateOperator?

        // Scan forward until matching ')' (or top-level ','), recording the first operator encountered.
        while pos < chars.count {
            let c = chars[pos]
            if stopAtCloseParen && c == ")" { break }
            if !stopAtCloseParen && c == "," { break }

            // Skip version-specific escape sequences so escaped operators or ')' never split an item.
            if version == .v2 && c == "\\" && pos + 2 < chars.count {
                pos += 3
                continue
            }
            if version == .v1 && c == "&" && pos + 3 < chars.count && chars[pos + 1] == "#" {
                var j = pos + 2
                while j < chars.count && chars[j].isNumber && j - (pos + 2) < 4 {
                    j += 1
                }
                if j > pos + 2 && j < chars.count && chars[j] == ";" {
                    pos = j + 1
                    continue
                }
            }

            if parsedOp == nil {
                let next: Character? = (pos + 1 < chars.count) ? chars[pos + 1] : nil
                if c == "!" && next == "=" {
                    opStart = pos; opEnd = pos + 2; parsedOp = .notEqual; pos += 2; continue
                } else if c == "=" && next == "=" {
                    opStart = pos; opEnd = pos + 2; parsedOp = .equal; pos += 2; continue
                } else if c == "<" && next == "=" {
                    opStart = pos; opEnd = pos + 2; parsedOp = .lessOrEqual; pos += 2; continue
                } else if c == ">" && next == "=" {
                    opStart = pos; opEnd = pos + 2; parsedOp = .greaterOrEqual; pos += 2; continue
                } else if c == "~" && next == "=" {
                    opStart = pos; opEnd = pos + 2; parsedOp = .approx; pos += 2; continue
                } else if c == "=" {
                    opStart = pos; opEnd = pos + 1; parsedOp = .equal; pos += 1; continue
                } else if c == "<" {
                    opStart = pos; opEnd = pos + 1; parsedOp = .lessThan; pos += 1; continue
                } else if c == ">" {
                    opStart = pos; opEnd = pos + 1; parsedOp = .greaterThan; pos += 1; continue
                }
            }
            pos += 1
        }

        guard pos > start else { return nil }
        guard let op = parsedOp, let oStart = opStart, let oEnd = opEnd else {
            // No operator found: keyword presence test `(keyword)` (RFC 2165 §5.4).
            let kw = String(chars[start..<pos]).trimmingWhitespace()
            return kw.isEmpty ? nil : .present(tag: kw)
        }

        let tag = String(chars[start..<oStart]).trimmingWhitespace()
        guard !tag.isEmpty else { return nil }
        let rawVal = String(chars[oEnd..<pos]).trimmingWhitespace()
        let pattern = SLPPredicatePattern.compile(rawVal, version: version)
        if op == .equal && pattern.isPureWildcard {
            return .present(tag: tag)
        }
        return .comparison(tag: tag, op: op, pattern: pattern)
    }
}
