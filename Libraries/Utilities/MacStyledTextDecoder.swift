// MacStyledTextDecoder.swift
// Utilities
//
// Pure-Swift, cross-platform (macOS / Linux / WASI) decoder for Classic Macintosh
// SimpleText / TeachText TextEdit 'styl' resources (StScrpRec + ScrpSTElement)
// paired with MacRoman 'TEXT' data.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Classic QuickDraw text face style bitmask (`ScrpSTElement.scrpFace`).
public struct MacTextFace: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let bold      = MacTextFace(rawValue: 0x01)
    public static let italic    = MacTextFace(rawValue: 0x02)
    public static let underline = MacTextFace(rawValue: 0x04)
    public static let outline   = MacTextFace(rawValue: 0x08)
    public static let shadow    = MacTextFace(rawValue: 0x10)
    public static let condense  = MacTextFace(rawValue: 0x20)
    public static let extend    = MacTextFace(rawValue: 0x40)

    /// Human-readable style summary (e.g. "Plain", "Bold, Italic").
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

/// 48-bit QuickDraw RGBColor (`ScrpSTElement.scrpColor`).
public struct MacRGBColor: Sendable, Equatable, Hashable {
    public let red16: UInt16
    public let green16: UInt16
    public let blue16: UInt16

    public init(red16: UInt16, green16: UInt16, blue16: UInt16) {
        self.red16 = red16
        self.green16 = green16
        self.blue16 = blue16
    }

    public static let black = MacRGBColor(red16: 0, green16: 0, blue16: 0)

    public var r: UInt8 { UInt8(red16 >> 8) }
    public var g: UInt8 { UInt8(green16 >> 8) }
    public var b: UInt8 { UInt8(blue16 >> 8) }

    public var rf: Float { Float(red16) / 65535.0 }
    public var gf: Float { Float(green16) / 65535.0 }
    public var bf: Float { Float(blue16) / 65535.0 }

    /// Standard uppercase hex string `#RRGGBB` (WASI-safe).
    public var hexString: String {
        "#" + r.hex(2) + g.hex(2) + b.hex(2)
    }
}

/// Broad font category used to map Classic Mac font IDs to available GUI fonts.
public enum MacFontCategory: String, Sendable, Equatable {
    case system
    case sansSerif
    case serif
    case monospace
    case symbol
}

/// A parsed 20-byte `ScrpSTElement` style record from a `styl` resource.
public struct MacStyleRecord: Sendable, Equatable {
    public let startChar: Int
    public let lineHeight: Int16
    public let ascent: Int16
    public let fontID: Int16
    public let fontName: String
    public let fontCategory: MacFontCategory
    public let face: MacTextFace
    public let fontSize: Int16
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

/// A contiguous run of decoded text sharing one Classic Mac style record.
public struct MacStyledTextRun: Sendable, Equatable {
    public let text: String
    public let style: MacStyleRecord

    public init(text: String, style: MacStyleRecord) {
        self.text = text
        self.style = style
    }
}

/// Complete decoded SimpleText / TeachText styled document.
public struct DecodedMacStyledText: Sendable, Equatable {
    public let runs: [MacStyledTextRun]
    public let styleRecords: [MacStyleRecord]
    public let plainText: String

    /// Distinct Classic Mac font family names referenced by this document, in order of appearance.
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

/// Decoder for Classic Macintosh `styl` (`StScrpRec`) resources paired with `TEXT` forks.
public enum MacStyledTextDecoder {
    /// Maximum style runs permitted in a single `styl` resource.
    public static let maxStyleCount: Int = 32_767

    /// Parse a raw `styl` (`StScrpRec`) resource into `MacStyleRecord` entries.
    public static func parseStyleRecords(_ stylData: Data) -> [MacStyleRecord]? {
        guard stylData.count >= 2 else { return nil }
        let count = Int(stylData.readUInt16(at: 0))
        guard count >= 0, count <= maxStyleCount else { return nil }
        let maxAvailable = (stylData.count - 2) / 20
        let actualCount = min(count, maxAvailable)
        guard count == 0 || actualCount > 0 else { return nil }

        var records: [MacStyleRecord] = []
        records.reserveCapacity(actualCount)

        for i in 0..<actualCount {
            let base = 2 + i * 20
            let startChar = max(0, Int(Int32(bitPattern: stylData.readUInt32(at: base))))
            let lineHeight = Int16(bitPattern: stylData.readUInt16(at: base + 4))
            let ascent = Int16(bitPattern: stylData.readUInt16(at: base + 6))
            let fontID = Int16(bitPattern: stylData.readUInt16(at: base + 8))
            let faceByte = stylData.byte(at: base + 10) ?? 0
            // byte +11 is filler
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

    /// Combine a MacRoman `TEXT` fork (or `TEXT` resource) with a `styl` resource.
    ///
    /// Note: `scrpStartChar` values are 0-based byte offsets into the raw MacRoman byte stream.
    public static func decode(textData: Data, stylData: Data) -> DecodedMacStyledText? {
        guard let parsed = parseStyleRecords(stylData) else { return nil }

        let fullPlain = normalizeLineEndings(MacRomanCodec.decode(textData) ?? "")
        if parsed.isEmpty || textData.isEmpty {
            let fallbackRuns: [MacStyledTextRun] = fullPlain.isEmpty
                ? []
                : [MacStyledTextRun(text: fullPlain, style: parsed.first ?? .defaultPlain)]
            return DecodedMacStyledText(runs: fallbackRuns, styleRecords: parsed, plainText: fullPlain)
        }

        // Preserve original order when offsets tie, otherwise sort ascending by startChar.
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

        // If first style run starts past byte 0, cover leading bytes with default plain style.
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

    /// Map a Classic Macintosh QuickDraw font ID to its standard font family name.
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

    /// Classify a Classic Mac font ID into a rendering font family category.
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

    /// Pure-Swift line-ending normalization (`\r\n` and `\r` -> `\n`), WASI-safe.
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
