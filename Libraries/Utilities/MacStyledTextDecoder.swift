// MacStyledTextDecoder.swift
// Utilities
//
// Pure-Swift, cross-platform (macOS / Linux / WASI) decoder for Classic Macintosh
// SimpleText / TeachText TextEdit 'styl' resources (StScrpRec + ScrpSTElement)
// paired with MacRoman 'TEXT' data.
//
// Authoritative specifications:
// - Inside Macintosh: Text (Apple Computer, 1993):
//   - Chapter 2 "TextEdit", "Data Structures in TextEdit":
//     StScrpRec (2-byte scrpNStyles + ScrpSTTable) and 20-byte ScrpSTElement records
//   - Chapter 4 "Font Manager": QuickDraw classic font family IDs
// - Inside Macintosh: Imaging with QuickDraw (Apple Computer, 1994):
//   - Chapter 3 "QuickDraw Text": Style character-face bitmask
//   - Chapter 4 "Color QuickDraw": 48-bit RGBColor record

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Classic QuickDraw text face bitmask stored in `ScrpSTElement.scrpFace`.
///
/// Reference: *Inside Macintosh: Text*, Chapter 2 ("TextEdit"), `ScrpSTElement`, and
/// *Inside Macintosh: Imaging with QuickDraw*, Chapter 3 ("QuickDraw Text"):
/// `bold = 0x01`, `italic = 0x02`, `underline = 0x04`, `outline = 0x08`,
/// `shadow = 0x10`, `condense = 0x20`, `extend = 0x40`.
public struct MacTextFace: OptionSet, Sendable, Hashable {
    /// Raw 8-bit QuickDraw `Style` bitmask (`0x00` = plain).
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Bold face (`0x01`).
    public static let bold      = MacTextFace(rawValue: 0x01)
    /// Italic face (`0x02`).
    public static let italic    = MacTextFace(rawValue: 0x02)
    /// Underlined face (`0x04`).
    public static let underline = MacTextFace(rawValue: 0x04)
    /// Outlined face (`0x08`).
    public static let outline   = MacTextFace(rawValue: 0x08)
    /// Drop-shadow face (`0x10`).
    public static let shadow    = MacTextFace(rawValue: 0x10)
    /// Condensed character spacing (`0x20`).
    public static let condense  = MacTextFace(rawValue: 0x20)
    /// Extended character spacing (`0x40`).
    public static let extend    = MacTextFace(rawValue: 0x40)

    /// Human-readable comma-separated style summary (e.g. `"Plain"`, `"Bold, Italic"`).
    public var label: String {
        var parts: [String] = []
        if contains(.bold) { parts.append("Bold") }
        if contains(.italic) { parts.append("Italic") }
        if contains(.underline) { parts.append("Underline") }
        if contains(.outline) { parts.append("Outline") }
        if contains(.shadow) { parts.append("Shadow") }
        if contains(.condense) { parts.append("Condense") }
        if contains(.extend) { parts.append("Extend") }
        return parts.isEmpty ? "Plain" : parts.joined(separator: ", ")
    }
}

/// 48-bit Color QuickDraw `RGBColor` record (`ScrpSTElement.scrpColor`).
///
/// Reference: *Inside Macintosh: Imaging with QuickDraw*, Chapter 4 ("Color QuickDraw"),
/// "RGBColor": three big-endian unsigned 16-bit channels in `0...65535`.
public struct MacRGBColor: Sendable, Equatable, Hashable {
    /// 16-bit red intensity (`0...65535`).
    public let red16: UInt16
    /// 16-bit green intensity (`0...65535`).
    public let green16: UInt16
    /// 16-bit blue intensity (`0...65535`).
    public let blue16: UInt16

    public init(red16: UInt16, green16: UInt16, blue16: UInt16) {
        self.red16 = red16
        self.green16 = green16
        self.blue16 = blue16
    }

    /// Standard black foreground color (`0, 0, 0`).
    public static let black = MacRGBColor(red16: 0, green16: 0, blue16: 0)

    /// 8-bit red channel (`red16 >> 8`).
    public var r: UInt8 { UInt8(red16 >> 8) }
    /// 8-bit green channel (`green16 >> 8`).
    public var g: UInt8 { UInt8(green16 >> 8) }
    /// 8-bit blue channel (`blue16 >> 8`).
    public var b: UInt8 { UInt8(blue16 >> 8) }

    /// Normalized red component in `[0.0, 1.0]`.
    public var rf: Float { Float(red16) / 65535.0 }
    /// Normalized green component in `[0.0, 1.0]`.
    public var gf: Float { Float(green16) / 65535.0 }
    /// Normalized blue component in `[0.0, 1.0]`.
    public var bf: Float { Float(blue16) / 65535.0 }

    /// Uppercase `#RRGGBB` hex string formatted without Foundation `String(format:)` (WASI-safe).
    public var hexString: String {
        "#" + r.hex(2) + g.hex(2) + b.hex(2)
    }
}

/// Broad typographic family classification used to map Classic Macintosh QuickDraw font IDs
/// onto available system/bundled fonts in the GUI viewer.
public enum MacFontCategory: String, Sendable, Equatable {
    /// Classic Macintosh UI system fonts (Chicago, Charcoal, Capitals).
    case system
    /// Proportional sans-serif fonts (Geneva, Helvetica, Avant Garde, Skia).
    case sansSerif
    /// Proportional serif fonts (New York, Times, Palatino, Bookman, Hoefler Text).
    case serif
    /// Fixed-width monospace fonts (Monaco, Courier).
    case monospace
    /// Symbol and pictographic fonts (Symbol, Cairo, Zapf Dingbats).
    case symbol
}

/// A parsed 20-byte `ScrpSTElement` record from a TextEdit `'styl'` (`StScrpRec`) resource.
///
/// Binary layout (*Inside Macintosh: Text*, Chapter 2 "TextEdit", `ScrpSTElement`):
/// - `+0..+3` (`Int32`): `scrpStartChar` — 0-based byte offset in the MacRoman `TEXT` stream
/// - `+4..+5` (`Int16`): `scrpHeight` — line height in pixels
/// - `+6..+7` (`Int16`): `scrpAscent` — font ascent in pixels
/// - `+8..+9` (`Int16`): `scrpFont` — QuickDraw font family ID
/// - `+10` (`UInt8`): `scrpFace` — QuickDraw `Style` bitmask
/// - `+11` (`UInt8`): `filler` — alignment padding byte
/// - `+12..+13` (`Int16`): `scrpSize` — point size
/// - `+14..+19` (`3 x UInt16`): `scrpColor` — 48-bit `RGBColor`
public struct MacStyleRecord: Sendable, Equatable {
    /// 0-based byte offset into the raw MacRoman `TEXT` stream where this style run begins.
    public let startChar: Int
    /// Line height in pixels (`scrpHeight`).
    public let lineHeight: Int16
    /// Font ascent in pixels (`scrpAscent`).
    public let ascent: Int16
    /// Classic Mac QuickDraw font family ID (`scrpFont`).
    public let fontID: Int16
    /// Resolved Classic Mac font family name (e.g. `"Chicago"`, `"Geneva"`, `"Monaco"`).
    public let fontName: String
    /// Broad typographic category for GUI font fallback mapping.
    public let fontCategory: MacFontCategory
    /// QuickDraw text face flags (`scrpFace`).
    public let face: MacTextFace
    /// Font size in points (`scrpSize`, defaulting to `12` if stored as `<= 0`).
    public let fontSize: Int16
    /// 48-bit foreground color (`scrpColor`).
    public let color: MacRGBColor

    public init(
        startChar: Int,
        lineHeight: Int16,
        ascent: Int16,
        fontID: Int16,
        fontName: String,
        fontCategory: MacFontCategory,
        face: MacTextFace,
        fontSize: Int16,
        color: MacRGBColor
    ) {
        self.startChar = startChar
        self.lineHeight = lineHeight
        self.ascent = ascent
        self.fontID = fontID
        self.fontName = fontName
        self.fontCategory = fontCategory
        self.face = face
        self.fontSize = fontSize
        self.color = color
    }

    /// Default Classic Mac application style (Geneva 12pt Plain Black) used for uncovered leading bytes.
    public static let defaultPlain = MacStyleRecord(
        startChar: 0,
        lineHeight: 16,
        ascent: 12,
        fontID: 3,
        fontName: "Geneva",
        fontCategory: .sansSerif,
        face: [],
        fontSize: 12,
        color: .black
    )
}

/// A contiguous run of MacRoman-decoded text paired with its active `MacStyleRecord`.
public struct MacStyledTextRun: Sendable, Equatable {
    /// Decoded Unicode text for this run (with Classic Mac `\r` line endings normalized to `\n`).
    public let text: String
    /// Style attributes governing this run.
    public let style: MacStyleRecord

    public init(text: String, style: MacStyleRecord) {
        self.text = text
        self.style = style
    }
}

/// Complete decoded SimpleText / TeachText styled document combining `TEXT` bytes and `'styl'` runs.
public struct DecodedMacStyledText: Sendable, Equatable {
    /// Ordered, non-empty styled text runs ready for rich rendering.
    public let runs: [MacStyledTextRun]
    /// All parsed `ScrpSTElement` records from the `'styl'` resource, sorted by `startChar`.
    public let styleRecords: [MacStyleRecord]
    /// Complete MacRoman-decoded plain text with `\r` / `\r\n` normalized to `\n`.
    public let plainText: String

    /// Distinct Classic Mac font family names referenced by this document, in order of first appearance.
    public var uniqueFontNames: [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for rec in styleRecords {
            if seen.insert(rec.fontName).inserted {
                result.append(rec.fontName)
            }
        }
        return result
    }

    public init(runs: [MacStyledTextRun], styleRecords: [MacStyleRecord], plainText: String) {
        self.runs = runs
        self.styleRecords = styleRecords
        self.plainText = plainText
    }
}

/// Binary parser for Classic Macintosh SimpleText / TeachText `'styl'` (`StScrpRec`) resources
/// paired with MacRoman `'TEXT'` forks or `'TEXT'` resources.
///
/// Reference: *Inside Macintosh: Text*, Chapter 2 ("TextEdit"), "Data Structures in TextEdit":
/// `StScrpRec` begins with a big-endian `Int16`/`UInt16` style count (`scrpNStyles`) followed by
/// `scrpNStyles` consecutive 20-byte `ScrpSTElement` records.
public enum MacStyledTextDecoder {
    /// Maximum `scrpNStyles` entry count accepted from a single `'styl'` resource.
    public static let maxStyleCount: Int = 32_767

    /// Parses a raw `'styl'` (`StScrpRec`) resource into `MacStyleRecord` entries.
    ///
    /// - Parameter stylData: Raw bytes of a `'styl'` resource (typically ID `128` in SimpleText files).
    /// - Returns: Parsed `MacStyleRecord` array, or `nil` if the header is missing or truncated.
    public static func parseStyleRecords(_ stylData: Data) -> [MacStyleRecord]? {
        // StScrpRec header: 2-byte big-endian scrpNStyles count (Inside Macintosh: Text, Ch. 2).
        guard stylData.count >= 2 else { return nil }
        let count = Int(stylData.readUInt16(at: 0))
        guard count >= 0, count <= maxStyleCount else { return nil }
        // Each ScrpSTElement occupies exactly 20 bytes immediately following scrpNStyles.
        let maxAvailable = (stylData.count - 2) / 20
        let actualCount = min(count, maxAvailable)
        guard count == 0 || actualCount > 0 else { return nil }

        var records: [MacStyleRecord] = []
        records.reserveCapacity(actualCount)

        for i in 0..<actualCount {
            let base = 2 + i * 20
            // ScrpSTElement binary offsets (+0..+19):
            // +0: scrpStartChar (Int32), +4: scrpHeight (Int16), +6: scrpAscent (Int16),
            // +8: scrpFont (Int16), +10: scrpFace (UInt8), +11: filler (UInt8),
            // +12: scrpSize (Int16), +14..+19: scrpColor (RGBColor: 3 x UInt16).
            let startChar = max(0, Int(Int32(bitPattern: stylData.readUInt32(at: base))))
            let lineHeight = Int16(bitPattern: stylData.readUInt16(at: base + 4))
            let ascent = Int16(bitPattern: stylData.readUInt16(at: base + 6))
            let fontID = Int16(bitPattern: stylData.readUInt16(at: base + 8))
            let faceByte = stylData.byte(at: base + 10) ?? 0
            let rawSize = Int16(bitPattern: stylData.readUInt16(at: base + 12))
            let fontSize = rawSize > 0 ? rawSize : 12
            let red = stylData.readUInt16(at: base + 14)
            let green = stylData.readUInt16(at: base + 16)
            let blue = stylData.readUInt16(at: base + 18)

            records.append(MacStyleRecord(
                startChar: startChar,
                lineHeight: lineHeight,
                ascent: ascent,
                fontID: fontID,
                fontName: fontName(for: fontID),
                fontCategory: fontCategory(for: fontID),
                face: MacTextFace(rawValue: faceByte),
                fontSize: fontSize,
                color: MacRGBColor(red16: red, green16: green, blue16: blue)
            ))
        }

        return records
    }

    /// Combines a raw MacRoman `TEXT` fork (or `'TEXT'` resource) with a `'styl'` resource.
    ///
    /// **Important Classic Mac detail**: `ScrpSTElement.scrpStartChar` is a **byte offset** into
    /// the single-byte MacRoman `TEXT` stream (not a UTF-8 or Unicode scalar index). Raw bytes
    /// are sliced first before decoding each run via `MacRomanCodec.decode(_:)`.
    ///
    /// - Parameters:
    ///   - textData: Raw MacRoman text bytes.
    ///   - stylData: Raw `StScrpRec` (`'styl'`) resource bytes.
    /// - Returns: A `DecodedMacStyledText` document, or `nil` if `stylData` cannot be parsed.
    public static func decode(textData: Data, stylData: Data) -> DecodedMacStyledText? {
        guard let parsed = parseStyleRecords(stylData) else { return nil }

        let fullPlain = normalizeLineEndings(MacRomanCodec.decode(textData) ?? "")
        if parsed.isEmpty || textData.isEmpty {
            let fallbackRuns: [MacStyledTextRun] = fullPlain.isEmpty
                ? []
                : [MacStyledTextRun(text: fullPlain, style: parsed.first ?? .defaultPlain)]
            return DecodedMacStyledText(runs: fallbackRuns, styleRecords: parsed, plainText: fullPlain)
        }

        // Stable sort by scrpStartChar so out-of-order style tables still slice cleanly.
        let sorted = parsed.enumerated()
            .sorted { a, b in
                if a.element.startChar != b.element.startChar {
                    return a.element.startChar < b.element.startChar
                }
                return a.offset < b.offset
            }
            .map(\.element)

        var runs: [MacStyledTextRun] = []
        runs.reserveCapacity(sorted.count + 1)

        // Cover any leading text bytes prior to the first run's scrpStartChar with default plain style.
        if let first = sorted.first, first.startChar > 0 {
            let leadEnd = min(first.startChar, textData.count)
            if let slice = textData.safeSubdata(offset: 0, length: leadEnd),
               let decoded = MacRomanCodec.decode(slice), !decoded.isEmpty {
                runs.append(MacStyledTextRun(text: normalizeLineEndings(decoded), style: .defaultPlain))
            }
        }

        for idx in 0..<sorted.count {
            let rec = sorted[idx]
            let start = min(rec.startChar, textData.count)
            let end: Int
            if idx + 1 < sorted.count {
                end = min(max(start, sorted[idx + 1].startChar), textData.count)
            } else {
                end = textData.count
            }
            guard end > start else { continue }
            if let slice = textData.safeSubdata(offset: start, length: end - start),
               let decoded = MacRomanCodec.decode(slice) {
                runs.append(MacStyledTextRun(text: normalizeLineEndings(decoded), style: rec))
            }
        }

        return DecodedMacStyledText(runs: runs, styleRecords: sorted, plainText: fullPlain)
    }

    /// Maps a Classic Macintosh Font Manager family ID (`scrpFont`) to its standard font name.
    ///
    /// Reference: *Inside Macintosh: Text*, Chapter 4 ("Font Manager") and Mac OS 8/9 standard
    /// Appearance/FOND family IDs (`0` = `systemFont`/Chicago, `1` = `applFont`/Geneva,
    /// `2` = New York, `3` = Geneva, `4` = Monaco, `20` = Times, `21` = Helvetica, `22` = Courier,
    /// `23` = Symbol, `2001` = Charcoal).
    public static func fontName(for fontID: Int16) -> String {
        switch fontID {
        case 0: return "Chicago"
        case 1: return "Geneva"
        case 2: return "New York"
        case 3: return "Geneva"
        case 4: return "Monaco"
        case 5: return "Venice"
        case 6: return "London"
        case 7: return "Athens"
        case 8: return "San Francisco"
        case 9: return "Toronto"
        case 11: return "Cairo"
        case 12: return "Los Angeles"
        case 13: return "Zapf Dingbats"
        case 14: return "Bookman"
        case 15: return "Helvetica Narrow"
        case 16: return "Palatino"
        case 18: return "Zapf Chancery"
        case 20: return "Times"
        case 21: return "Helvetica"
        case 22: return "Courier"
        case 23: return "Symbol"
        case 24: return "Taliesin"
        case 33: return "Avant Garde"
        case 34: return "New Century Schlbk"
        case 2001: return "Charcoal"
        case 2002: return "Sand"
        case 2003: return "Techno"
        case 2004: return "Textile"
        case 2005: return "Hoefler Text"
        case 2006: return "Skia"
        case 2007: return "Capitals"
        default: return "Font #\(fontID)"
        }
    }

    /// Classifies a Classic Macintosh QuickDraw font family ID into a GUI rendering category.
    public static func fontCategory(for fontID: Int16) -> MacFontCategory {
        switch fontID {
        case 0, 2001, 2007:
            return .system
        case 4, 22:
            return .monospace
        case 2, 5, 6, 7, 14, 16, 18, 20, 34, 2005:
            return .serif
        case 11, 13, 23:
            return .symbol
        default:
            return .sansSerif
        }
    }

    /// Pure-Swift line-ending normalizer converting Classic Mac CR (`\r`) and CRLF (`\r\n`)
    /// to LF (`\n`) without full-Foundation `String.replacingOccurrences` (WASI-safe).
    private static func normalizeLineEndings(_ input: String) -> String {
        var out = String()
        out.reserveCapacity(input.utf8.count)
        var prevCR = false
        for scalar in input.unicodeScalars {
            if scalar == "\r" {
                out.unicodeScalars.append("\n")
                prevCR = true
            } else if scalar == "\n" {
                if !prevCR {
                    out.unicodeScalars.append("\n")
                }
                prevCR = false
            } else {
                out.unicodeScalars.append(scalar)
                prevCR = false
            }
        }
        return out
    }
}
