// SLPAttributeCodec.swift
// AppleTalkCore

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

// MARK: - Attribute List Codec (RFC 2608 §5, §6.4 & RFC 2165 §20.3)

/// Structured formatter, character-cursor parser, escaper, and wildcard tag filter for SLP attribute lists.
///
/// Implements the exact `<attr-list>` grammar from RFC 2608 §5 / RFC 2165 §20.3:
/// `attr-list = attribute / attribute "," attr-list`, where each `attribute` is either
/// `(` tag `=` val *(`,` val) `)` or a bare keyword `tag`.
public enum SLPAttributeCodec {

    /// Format attributes into a wire `<attr-list>` string using version-appropriate character escaping
    /// (`\XX` hex UTF-8 per RFC 2608 §6.4 for SLPv2; `&#NNN;` decimal per RFC 2165 §17.1.1 for SLPv1).
    public static func format(_ attributes: [SLPAttribute], version: SLPVersion = .v2) -> String {
        attributes.map { attr in
            if attr.values.isEmpty {
                return attr.tag
            }
            let escapedValues = attr.values.map { escapeValue($0, version: version) }
            return "(\(attr.tag)=\(escapedValues.joined(separator: ",")))"
        }.joined(separator: ",")
    }

    /// Parse a wire `<attr-list>` string into `[SLPAttribute]` using an explicit character-cursor state machine.
    public static func parse(_ raw: String, version: SLPVersion = .v2) -> [SLPAttribute] {
        let trimmed = raw.trimmingWhitespace()
        guard !trimmed.isEmpty else { return [] }

        var result: [SLPAttribute] = []
        var idx = trimmed.startIndex

        while idx < trimmed.endIndex {
            // State: skip inter-attribute commas and whitespace.
            while idx < trimmed.endIndex && (trimmed[idx] == "," || trimmed[idx].isWhitespace) {
                idx = trimmed.index(after: idx)
            }
            guard idx < trimmed.endIndex else { break }

            if trimmed[idx] == "(" {
                // State: parenthesized `(tag=val1,val2)` or `(keyword)` attribute.
                idx = trimmed.index(after: idx) // consume '('
                let contentStart = idx
                while idx < trimmed.endIndex && trimmed[idx] != ")" {
                    idx = trimmed.index(after: idx)
                }
                let inner = String(trimmed[contentStart..<idx])
                if idx < trimmed.endIndex && trimmed[idx] == ")" {
                    idx = trimmed.index(after: idx) // consume ')'
                }
                if let eqIdx = inner.firstIndex(of: "=") {
                    let tag = inner[..<eqIdx].trimmingWhitespace()
                    let valPart = String(inner[inner.index(after: eqIdx)...])
                    // Commas inside literal values are escaped (`\2C` / `&#44;`), so unescaped `,` separates values.
                    let vals = valPart.split(separator: ",", omittingEmptySubsequences: false)
                        .map { unescapeValue($0.trimmingWhitespace(), version: version) }
                    if !tag.isEmpty {
                        result.append(SLPAttribute(tag: tag, values: vals))
                    }
                } else {
                    let kw = inner.trimmingWhitespace()
                    if !kw.isEmpty {
                        result.append(SLPAttribute(keyword: kw))
                    }
                }
            } else {
                // State: bare keyword token terminated by `,` or end-of-string (RFC 2608 §5).
                let start = idx
                while idx < trimmed.endIndex && trimmed[idx] != "," {
                    idx = trimmed.index(after: idx)
                }
                let kw = trimmed[start..<idx].trimmingWhitespace()
                if !kw.isEmpty {
                    result.append(SLPAttribute(keyword: kw))
                }
            }
        }
        return result
    }

    /// Escape reserved SLP attribute value characters `(`, `)`, `,`, `\`, `!`, `<`, `=`, `>`, `~`
    /// and ASCII control bytes per RFC 2608 §6.4 (`\XX`) and RFC 2165 §17.1.1 (`&#NNN;`),
    /// while preserving all non-ASCII Unicode scalars intact (e.g. `Café`).
    public static func escapeValue(_ value: String, version: SLPVersion = .v2) -> String {
        let reserved: Set<UInt8> = [
            UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: ","),
            UInt8(ascii: "\\"), UInt8(ascii: "!"), UInt8(ascii: "<"),
            UInt8(ascii: "="), UInt8(ascii: ">"), UInt8(ascii: "~"),
        ]
        let hex: [Character] = Array("0123456789ABCDEF")
        var out = ""
        for scalar in value.unicodeScalars {
            if scalar.value < 0x80 {
                let byte = UInt8(scalar.value)
                if reserved.contains(byte) || byte < 0x20 {
                    if version == .v2 {
                        // RFC 2608 §6.4: backslash followed by 2 uppercase hex digits.
                        out.append("\\")
                        out.append(hex[Int(byte >> 4)])
                        out.append(hex[Int(byte & 0x0F)])
                    } else {
                        // RFC 2165 §17.1.1: decimal character entity `&#NNN;`.
                        out += "&#\(byte);"
                    }
                    continue
                }
            }
            // Preserve valid Unicode scalars directly (never re-interpret raw UTF-8 bytes as Latin-1 scalars).
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    /// Unescape `\XX` (SLPv2, RFC 2608 §6.4) or `&#NNN;` (SLPv1, RFC 2165 §17.1.1) sequences
    /// into raw UTF-8 bytes and decode to `String`.
    public static func unescapeValue(_ raw: String, version: SLPVersion = .v2) -> String {
        var bytes: [UInt8] = []
        let utf8 = Array(raw.utf8)
        var i = 0
        while i < utf8.count {
            if version == .v2, utf8[i] == UInt8(ascii: "\\"), i + 2 < utf8.count,
               let hi = hexValue(utf8[i + 1]), let lo = hexValue(utf8[i + 2]) {
                bytes.append((hi << 4) | lo)
                i += 3
                continue
            }
            if version == .v1, utf8[i] == UInt8(ascii: "&"), i + 3 < utf8.count, utf8[i + 1] == UInt8(ascii: "#") {
                var j = i + 2
                var acc = 0
                var digits = 0
                while j < utf8.count && utf8[j] >= UInt8(ascii: "0") && utf8[j] <= UInt8(ascii: "9") && digits < 4 {
                    acc = acc * 10 + Int(utf8[j] - UInt8(ascii: "0"))
                    j += 1
                    digits += 1
                }
                if digits > 0, j < utf8.count, utf8[j] == UInt8(ascii: ";"), acc <= 255 {
                    bytes.append(UInt8(acc))
                    i = j + 1
                    continue
                }
            }
            bytes.append(utf8[i])
            i += 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Filter an attribute list against requested `<tag-list>` patterns (RFC 2608 §9.4 / RFC 2165 §12).
    /// An empty `tags` list returns all attributes; non-empty entries support case-insensitive `*` wildcards.
    public static func filter(_ attributes: [SLPAttribute], matchingTags tags: [String]) -> [SLPAttribute] {
        guard !tags.isEmpty else { return attributes }
        return attributes.filter { attr in
            tags.contains { tagPattern in
                SLPMatcher.wildcardMatch(attr.tag, pattern: tagPattern)
            }
        }
    }

    private static func hexValue(_ b: UInt8) -> UInt8? {
        switch b {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return b - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return 10 + (b - UInt8(ascii: "a"))
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return 10 + (b - UInt8(ascii: "A"))
        default: return nil
        }
    }
}
