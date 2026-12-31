// MacScriptEncoding.swift
// Utilities
//
// Pure-Swift, WASI-safe Classic Mac OS script encodings (MacRoman & Shift-JIS / MacJapanese)
// and configurable Unicode canonical normalization (NFC / NFD / Preserve).
//
// References:
// - *Inside AppleTalk, Second Edition* (1990), Appendix D, Tables D-1 & D-2 (pp. D-1–D-3)
// - *Inside Macintosh: Text* & *Macintosh Toolbox Essentials* Ch. 7 p. 7-49 (`ScriptCode`:
//   `smRoman = 0`, `smJapanese` / `smKanji = 1`)
// - *Apple Filing Protocol Reference* (AFP 3.0+ UTF-8 NFD `UTF8-MAC` wire form vs host NFC)
// - AppleShare IP 6.2.0 `FastRelString @ 1018da44` (`docs/reverse-engineering/06-afp-appleshare.md` §5.4)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - Unicode Canonical Normalization Mode

/// Configurable Unicode canonical normalization strategy for AFP host filenames.
///
/// - ``nfc``: Precomposed canonical form (recommended for Linux ext4/tmpfs and cross-platform
///   host storage; incoming AFP 3.x NFD paths normalize cleanly to NFC).
/// - ``nfd``: Decomposed canonical form (Classic HFS+ / Apple `UTF8-MAC` convention).
/// - ``preserve``: Leave incoming and outgoing Unicode code points untouched.
public enum AFPUnicodeNormalization: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case nfc = "nfc"
    case nfd = "nfd"
    case preserve = "preserve"

    /// Human-readable label for CLI/MCP status output.
    public var displayName: String {
        switch self {
        case .nfc: return "NFC (Precomposed)"
        case .nfd: return "NFD (Decomposed)"
        case .preserve: return "Preserve"
        }
    }

    /// Parse a case-insensitive CLI/MCP normalization token (`"nfc"`, `"nfd"`, `"preserve"`, `"none"`).
    public static func parse(_ raw: String) -> AFPUnicodeNormalization? {
        switch trimASCIIWhitespace(raw).lowercased() {
        case "nfc", "precomposed":
            return .nfc
        case "nfd", "decomposed":
            return .nfd
        case "preserve", "none", "raw":
            return .preserve
        default:
            return nil
        }
    }

    /// Apply this normalization mode to `string` (100% WASI-safe; uses Foundation canonical
    /// mapping on macOS/Linux and pure-Swift Latin + Japanese kana composition/decomposition on WASI).
    public func normalize(_ string: String) -> String {
        switch self {
        case .nfc:
            return UnicodeCanonicalNormalizer.toNFC(string)
        case .nfd:
            return UnicodeCanonicalNormalizer.toNFD(string)
        case .preserve:
            return string
        }
    }
}

/// Pure-Swift, WASI-safe Unicode NFC/NFD canonical normalizer.
///
/// Off WASI, delegates to `String.precomposedStringWithCanonicalMapping` /
/// `decomposedStringWithCanonicalMapping` for complete Unicode coverage. On WASI (where ICU is
/// omitted to keep `AfterTalkEmbed.wasm` compact), handles all MacRoman Latin diacritic pairs
/// and Japanese Hiragana/Katakana dakuten (`U+3099`) & handakuten (`U+309A`) pairs deterministically.
public enum UnicodeCanonicalNormalizer {
    /// Normalize `string` to Unicode Canonical Composition (NFC).
    public static func toNFC(_ string: String) -> String {
        #if !os(WASI)
        return string.precomposedStringWithCanonicalMapping
        #else
        return pureSwiftToNFC(string)
        #endif
    }

    /// Normalize `string` to Unicode Canonical Decomposition (NFD).
    public static func toNFD(_ string: String) -> String {
        #if !os(WASI)
        return string.decomposedStringWithCanonicalMapping
        #else
        return pureSwiftToNFD(string)
        #endif
    }

    /// Pure-Swift Latin + Japanese kana NFC composition (used on WASI and unit-tested everywhere).
    internal static func pureSwiftToNFC(_ string: String) -> String {
        let scalars = Array(string.unicodeScalars)
        guard scalars.count >= 2 else { return string }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            if i + 1 < scalars.count {
                let pair = (scalars[i].value, scalars[i + 1].value)
                if let composed = composePair(base: pair.0, mark: pair.1),
                   let scalar = Unicode.Scalar(composed) {
                    out.append(scalar)
                    i += 2
                    continue
                }
            }
            out.append(scalars[i])
            i += 1
        }
        return String(out)
    }

    /// Pure-Swift Latin + Japanese kana NFD decomposition (used on WASI and unit-tested everywhere).
    internal static func pureSwiftToNFD(_ string: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(string.unicodeScalars.count)
        for scalar in string.unicodeScalars {
            if let (base, mark) = decomposeScalar(scalar.value),
               let s1 = Unicode.Scalar(base),
               let s2 = Unicode.Scalar(mark) {
                out.append(s1)
                out.append(s2)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// Pure-Swift canonical composition for Latin MacRoman diacritics and Japanese
    /// Hiragana/Katakana voiced/semi-voiced kana (zero heap allocations or Dictionary
    /// generic specializations, keeping `AfterTalkEmbed.wasm` compact).
    private static func composePair(base: UInt32, mark: UInt32) -> UInt32? {
        // Hiragana (U+3040..U+309F) and Katakana (U+30A0..U+30FF, exact +0x60 offset)
        // dakuten (U+3099) & handakuten (U+309A) composition.
        if mark == 0x3099 || mark == 0x309A {
            if (base >= 0x3046 && base <= 0x307B) || (base >= 0x30A6 && base <= 0x30DB) {
                let delta: UInt32 = base >= 0x30A0 ? 0x60 : 0
                let h = base - delta
                if mark == 0x3099 {
                    if h == 0x3046 { return 0x3094 + delta }
                    if h >= 0x304B && h <= 0x3061 && (h & 1) == 1 { return base + 1 }
                    if h >= 0x3064 && h <= 0x3068 && (h & 1) == 0 { return base + 1 }
                    if h >= 0x306F && h <= 0x307B && (h - 0x306F) % 3 == 0 { return base + 1 }
                } else if mark == 0x309A {
                    if h >= 0x306F && h <= 0x307B && (h - 0x306F) % 3 == 0 { return base + 2 }
                }
            }
            return nil
        }

        // Latin MacRoman diacritics (Inside AppleTalk Appendix D Table D-1)
        switch (base, mark) {
        case (0x0041, 0x0300): return 0x00C0; case (0x0041, 0x0301): return 0x00C1
        case (0x0041, 0x0302): return 0x00C2; case (0x0041, 0x0303): return 0x00C3
        case (0x0041, 0x0308): return 0x00C4; case (0x0041, 0x030A): return 0x00C5
        case (0x0043, 0x0327): return 0x00C7; case (0x0045, 0x0300): return 0x00C8
        case (0x0045, 0x0301): return 0x00C9; case (0x0045, 0x0302): return 0x00CA
        case (0x0045, 0x0308): return 0x00CB; case (0x0049, 0x0300): return 0x00CC
        case (0x0049, 0x0301): return 0x00CD; case (0x0049, 0x0302): return 0x00CE
        case (0x0049, 0x0308): return 0x00CF; case (0x004E, 0x0303): return 0x00D1
        case (0x004F, 0x0300): return 0x00D2; case (0x004F, 0x0301): return 0x00D3
        case (0x004F, 0x0302): return 0x00D4; case (0x004F, 0x0303): return 0x00D5
        case (0x004F, 0x0308): return 0x00D6; case (0x0055, 0x0300): return 0x00D9
        case (0x0055, 0x0301): return 0x00DA; case (0x0055, 0x0302): return 0x00DB
        case (0x0055, 0x0308): return 0x00DC; case (0x0059, 0x0308): return 0x0178
        case (0x0061, 0x0300): return 0x00E0; case (0x0061, 0x0301): return 0x00E1
        case (0x0061, 0x0302): return 0x00E2; case (0x0061, 0x0303): return 0x00E3
        case (0x0061, 0x0308): return 0x00E4; case (0x0061, 0x030A): return 0x00E5
        case (0x0063, 0x0327): return 0x00E7; case (0x0065, 0x0300): return 0x00E8
        case (0x0065, 0x0301): return 0x00E9; case (0x0065, 0x0302): return 0x00EA
        case (0x0065, 0x0308): return 0x00EB; case (0x0069, 0x0300): return 0x00EC
        case (0x0069, 0x0301): return 0x00ED; case (0x0069, 0x0302): return 0x00EE
        case (0x0069, 0x0308): return 0x00EF; case (0x006E, 0x0303): return 0x00F1
        case (0x006F, 0x0300): return 0x00F2; case (0x006F, 0x0301): return 0x00F3
        case (0x006F, 0x0302): return 0x00F4; case (0x006F, 0x0303): return 0x00F5
        case (0x006F, 0x0308): return 0x00F6; case (0x0075, 0x0300): return 0x00F9
        case (0x0075, 0x0301): return 0x00FA; case (0x0075, 0x0302): return 0x00FB
        case (0x0075, 0x0308): return 0x00FC; case (0x0079, 0x0308): return 0x00FF
        default: return nil
        }
    }

    /// Pure-Swift canonical decomposition for Latin MacRoman diacritics and Japanese kana.
    private static func decomposeScalar(_ scalar: UInt32) -> (UInt32, UInt32)? {
        if (scalar >= 0x304C && scalar <= 0x3094) || (scalar >= 0x30AC && scalar <= 0x30F4) {
            let delta: UInt32 = scalar >= 0x30A0 ? 0x60 : 0
            let h = scalar - delta
            if h == 0x3094 { return (0x3046 + delta, 0x3099) }
            if h >= 0x304C && h <= 0x3062 && (h & 1) == 0 { return (scalar - 1, 0x3099) }
            if h >= 0x3065 && h <= 0x3069 && (h & 1) == 1 { return (scalar - 1, 0x3099) }
            if h >= 0x3070 && h <= 0x307D {
                let rem = (h - 0x306F) % 3
                if rem == 1 { return (scalar - 1, 0x3099) }
                if rem == 2 { return (scalar - 2, 0x309A) }
            }
            return nil
        }

        switch scalar {
        case 0x00C0: return (0x0041, 0x0300); case 0x00C1: return (0x0041, 0x0301)
        case 0x00C2: return (0x0041, 0x0302); case 0x00C3: return (0x0041, 0x0303)
        case 0x00C4: return (0x0041, 0x0308); case 0x00C5: return (0x0041, 0x030A)
        case 0x00C7: return (0x0043, 0x0327); case 0x00C8: return (0x0045, 0x0300)
        case 0x00C9: return (0x0045, 0x0301); case 0x00CA: return (0x0045, 0x0302)
        case 0x00CB: return (0x0045, 0x0308); case 0x00CC: return (0x0049, 0x0300)
        case 0x00CD: return (0x0049, 0x0301); case 0x00CE: return (0x0049, 0x0302)
        case 0x00CF: return (0x0049, 0x0308); case 0x00D1: return (0x004E, 0x0303)
        case 0x00D2: return (0x004F, 0x0300); case 0x00D3: return (0x004F, 0x0301)
        case 0x00D4: return (0x004F, 0x0302); case 0x00D5: return (0x004F, 0x0303)
        case 0x00D6: return (0x004F, 0x0308); case 0x00D9: return (0x0055, 0x0300)
        case 0x00DA: return (0x0055, 0x0301); case 0x00DB: return (0x0055, 0x0302)
        case 0x00DC: return (0x0055, 0x0308); case 0x0178: return (0x0059, 0x0308)
        case 0x00E0: return (0x0061, 0x0300); case 0x00E1: return (0x0061, 0x0301)
        case 0x00E2: return (0x0061, 0x0302); case 0x00E3: return (0x0061, 0x0303)
        case 0x00E4: return (0x0061, 0x0308); case 0x00E5: return (0x0061, 0x030A)
        case 0x00E7: return (0x0063, 0x0327); case 0x00E8: return (0x0065, 0x0300)
        case 0x00E9: return (0x0065, 0x0301); case 0x00EA: return (0x0065, 0x0302)
        case 0x00EB: return (0x0065, 0x0308); case 0x00EC: return (0x0069, 0x0300)
        case 0x00ED: return (0x0069, 0x0301); case 0x00EE: return (0x0069, 0x0302)
        case 0x00EF: return (0x0069, 0x0308); case 0x00F1: return (0x006E, 0x0303)
        case 0x00F2: return (0x006F, 0x0300); case 0x00F3: return (0x006F, 0x0301)
        case 0x00F4: return (0x006F, 0x0302); case 0x00F5: return (0x006F, 0x0303)
        case 0x00F6: return (0x006F, 0x0308); case 0x00F9: return (0x0075, 0x0300)
        case 0x00FA: return (0x0075, 0x0301); case 0x00FB: return (0x0075, 0x0302)
        case 0x00FC: return (0x0075, 0x0308); case 0x00FF: return (0x0079, 0x0308)
        default: return nil
        }
    }
}

// MARK: - Selectable Classic Mac Script Encoding (MacRoman / Shift-JIS)

/// Selectable Classic Mac OS AFP 1.1–2.x character encoding (`ScriptCode` per
/// *Inside Macintosh: Text* & *Macintosh Toolbox Essentials* Ch. 7 p. 7-49).
///
/// - ``macRoman`` (`smRoman = 0`): Default Western European single-byte encoding
///   (*Inside AppleTalk, 2nd Ed.* Appendix D, Tables D-1 & D-2).
/// - ``shiftJIS`` (`smJapanese = 1` / `smKanji`): Classic MacJapanese double-byte encoding
///   (KanjiTalk / Japanese Mac OS 7.5–9.2, JIS X 0208 + half-width Katakana `0xA1...0xDF`).
///   Critically, Shift-JIS trail bytes (`0x40...0x7E`, `0x80...0xFC`) overlap ASCII letters,
///   so script-aware case folding and truncation MUST respect lead/trail byte boundaries.
public enum MacScriptEncoding: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case macRoman = "macroman"
    case shiftJIS = "shift-jis"

    /// Classic Mac OS Script Manager `ScriptCode` (`smRoman = 0`, `smJapanese = 1`).
    public var scriptCode: UInt8 {
        switch self {
        case .macRoman: return 0
        case .shiftJIS: return 1
        }
    }

    /// Human-readable display name.
    public var displayName: String {
        switch self {
        case .macRoman: return "MacRoman (smRoman)"
        case .shiftJIS: return "Shift-JIS / MacJapanese (smJapanese)"
        }
    }

    /// Parse a CLI/MCP script encoding token (`"macroman"`, `"shift-jis"`, `"shiftjis"`, `"sjis"`, `"macjapanese"`).
    public static func parse(_ raw: String) -> MacScriptEncoding? {
        switch trimASCIIWhitespace(raw).lowercased() {
        case "macroman", "mac_roman", "mac-roman", "roman", "smroman":
            return .macRoman
        case "shift-jis", "shift_jis", "shiftjis", "sjis", "macjapanese", "mac_japanese", "japanese", "kanji", "smjapanese", "smkanji":
            return .shiftJIS
        default:
            return nil
        }
    }

    /// Encode `string` strictly into this Mac script's wire bytes, returning `nil` if any scalar
    /// cannot be represented in the target script.
    public func encode(_ string: String) -> Data? {
        switch self {
        case .macRoman:
            return MacRomanCodec.encode(string)
        case .shiftJIS:
            return ShiftJISCodec.encode(string)
        }
    }

    /// Encode `string` into this Mac script's wire bytes, substituting `replacement` (default `'?'`)
    /// for unencodable scalars.
    public func encodeWithReplacement(_ string: String, replacement: UInt8 = 0x3F) -> Data {
        switch self {
        case .macRoman:
            return MacRomanCodec.encodeWithReplacement(string, replacement: replacement)
        case .shiftJIS:
            return ShiftJISCodec.encodeWithReplacement(string, replacement: replacement)
        }
    }

    /// Decode wire bytes in this Mac script into a Swift `String`, returning `nil` on invalid sequences.
    public func decode(_ bytes: some Collection<UInt8>) -> String? {
        switch self {
        case .macRoman:
            return MacRomanCodec.decode(Data(bytes))
        case .shiftJIS:
            return ShiftJISCodec.decode(bytes)
        }
    }

    /// Decode wire bytes into a Swift `String`, falling back cleanly to UTF-8 if a non-script sequence occurs.
    public func decodeLossy(_ bytes: some Collection<UInt8>) -> String {
        decode(bytes) ?? String(decoding: Array(bytes), as: UTF8.self)
    }

    /// Encode `string` and truncate to at most `maxBytes` WITHOUT splitting any multi-byte
    /// character (preventing dangling Shift-JIS lead bytes on 31-byte AFP 2.x names).
    public func encodeTruncated(_ string: String, maxBytes: Int, replacement: UInt8 = 0x3F) -> Data {
        guard maxBytes > 0 else { return Data() }
        let normalized = UnicodeCanonicalNormalizer.toNFC(string)
        var out = Data(capacity: min(maxBytes, normalized.utf8.count))
        for scalar in normalized.unicodeScalars {
            let chunk: Data
            switch self {
            case .macRoman:
                chunk = MacRomanCodec.encodeWithReplacement(String(scalar), replacement: replacement)
            case .shiftJIS:
                chunk = ShiftJISCodec.encodeScalarWithReplacement(scalar, replacement: replacement)
            }
            if out.count + chunk.count > maxBytes {
                break
            }
            out.append(chunk)
        }
        return out
    }

    /// Script-aware canonical case-folding key for filename equality checks.
    ///
    /// - `.macRoman`: Uses authentic ASIP 6.2.0 `MacRomanFastRelString.foldKey`.
    /// - `.shiftJIS`: Normalizes to NFC, encodes Shift-JIS, folds ONLY single-byte ASCII
    ///   `0x61...0x7A` (`a-z` → `A-Z`), and preserves all 2-byte Shift-JIS characters intact
    ///   (never corrupting trail bytes in `0x40...0x7E`!).
    public func foldKey(_ string: String) -> [UInt8] {
        switch self {
        case .macRoman:
            return MacRomanFastRelString.foldKey(string)
        case .shiftJIS:
            let normalized = UnicodeCanonicalNormalizer.toNFC(string)
            var key: [UInt8] = []
            key.reserveCapacity(normalized.utf8.count)
            for scalar in normalized.unicodeScalars {
                if scalar.value >= 0x61 && scalar.value <= 0x7A {
                    key.append(UInt8(scalar.value - 0x20))
                } else if scalar.value < 0x80 {
                    key.append(UInt8(scalar.value))
                } else if let encoded = ShiftJISCodec.encodeScalar(scalar) {
                    key.append(contentsOf: encoded)
                } else {
                    key.append(0xFF)
                    key.append(0x00)
                    key.append(contentsOf: String(scalar).utf8)
                }
            }
            return key
        }
    }

    /// Script-aware case-insensitive filename comparison.
    public func equal(_ lhs: String, _ rhs: String) -> Bool {
        foldKey(lhs) == foldKey(rhs)
    }

    /// Fold raw wire bytes encoded in this Mac script for case-insensitive matching
    /// (used by `FPCatSearch` LongName comparisons without corrupting Shift-JIS trail bytes).
    public func foldBytes(_ bytes: [UInt8]) -> [UInt8] {
        switch self {
        case .macRoman:
            return MacRomanFastRelString.foldBytes(bytes)
        case .shiftJIS:
            var out: [UInt8] = []
            out.reserveCapacity(bytes.count)
            var i = 0
            while i < bytes.count {
                let b = bytes[i]
                let isLead = (b >= 0x81 && b <= 0x9F) || (b >= 0xE0 && b <= 0xFC)
                if isLead && i + 1 < bytes.count {
                    // Preserve 2-byte Shift-JIS character intact so trail bytes in 0x40..0x7E
                    // are never mistakenly folded as ASCII letters.
                    out.append(b)
                    out.append(bytes[i + 1])
                    i += 2
                } else if b >= 0x61 && b <= 0x7A {
                    out.append(b - 0x20)
                    i += 1
                } else {
                    out.append(b)
                    i += 1
                }
            }
            return out
        }
    }
}

// MARK: - Pure-Swift Shift-JIS / MacJapanese Codec

/// Pure-Swift, WASI-safe Shift-JIS / MacJapanese (`smJapanese = 1`) codec backed by
/// ``MacJapaneseTable``.
///
/// Supports:
/// - Single-byte ASCII (`0x00...0x7F`, plus `U+00A5` `'¥'` → `0x5C` and `U+203E` `'‾'` → `0x7E`)
/// - Single-byte half-width Katakana (`0xA1...0xDF` ↔ `U+FF61...U+FF9F`)
/// - Double-byte JIS X 0208 + CP932 Kanji/Kana/Symbols (lead `0x81...0x9F`, `0xE0...0xFC`;
///   trail `0x40...0x7E`, `0x80...0xFC`)
public enum ShiftJISCodec {
    /// Strictly encode a Unicode string to Shift-JIS bytes, returning `nil` on unmappable scalars.
    public static func encode(_ string: String) -> Data? {
        let normalized = UnicodeCanonicalNormalizer.toNFC(string)
        var result = Data(capacity: normalized.utf8.count)
        for scalar in normalized.unicodeScalars {
            guard let bytes = encodeScalar(scalar) else { return nil }
            result.append(contentsOf: bytes)
        }
        return result
    }

    /// Encode a Unicode string to Shift-JIS bytes, substituting `replacement` for unmappable scalars.
    public static func encodeWithReplacement(_ string: String, replacement: UInt8 = 0x3F) -> Data {
        let normalized = UnicodeCanonicalNormalizer.toNFC(string)
        var result = Data(capacity: normalized.utf8.count)
        for scalar in normalized.unicodeScalars {
            result.append(encodeScalarWithReplacement(scalar, replacement: replacement))
        }
        return result
    }

    /// Decode Shift-JIS wire bytes into a Unicode `String`. Returns `nil` on truncated or unmapped pairs.
    public static func decode(_ bytes: some Collection<UInt8>) -> String? {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(bytes.count)
        var idx = bytes.startIndex
        let end = bytes.endIndex
        while idx < end {
            let b0 = bytes[idx]
            idx = bytes.index(after: idx)
            if b0 < 0x80 {
                guard let s = Unicode.Scalar(UInt32(b0)) else { return nil }
                scalars.append(s)
            } else if b0 >= 0xA1 && b0 <= 0xDF {
                // Half-width Katakana (JIS X 0201 right half): 0xA1..0xDF -> U+FF61..U+FF9F
                let codePoint = 0xFF61 + UInt32(b0 - 0xA1)
                guard let s = Unicode.Scalar(codePoint) else { return nil }
                scalars.append(s)
            } else if let s = macSingleBytes.first(where: { $0.byte == b0 })?.scalar {
                scalars.append(s)
            } else if let li = MacJapaneseTable.leadIndex(b0) {
                guard idx < end else { return nil }
                let b1 = bytes[idx]
                idx = bytes.index(after: idx)
                guard let ti = MacJapaneseTable.trailIndex(b1) else { return nil }
                let mapped = MacJapaneseTable.shiftJISToUnicode[li * MacJapaneseTable.trailCount + ti]
                guard mapped != 0, let s = Unicode.Scalar(UInt32(mapped)) else { return nil }
                scalars.append(s == cp932Dash ? emDash : s)
            } else {
                return nil
            }
        }
        return String(scalars)
    }

    /// The table has CP932's reading of 0x815C, U+2015; Apple's is the em dash.
    private static let cp932Dash: Unicode.Scalar = "\u{2015}", emDash: Unicode.Scalar = "\u{2014}"

    /// Single bytes that Mac OS adds to Shift-JIS (Unicode Consortium, `VENDORS/APPLE/JAPANESE.TXT`).
    ///
    /// Byte 0x80 is a backslash, because 0x5C looks like a yen sign on a Japanese Mac. ``decode(_:)`` turns 0x5C into
    /// a backslash too, as file servers expect, so 0x80 is only read and never written.
    private static let macSingleBytes: [(byte: UInt8, scalar: Unicode.Scalar)] = [
        (0x80, "\\"), (0xA0, "\u{A0}"), (0xFD, "\u{A9}"), (0xFE, "\u{2122}"), (0xFF, "\u{2026}"),
    ]

    internal static func encodeScalar(_ scalar: Unicode.Scalar) -> [UInt8]? {
        let v = scalar.value
        if v < 0x80 {
            return [UInt8(v)]
        }
        if scalar == emDash {
            return [0x81, 0x5C]
        }
        if let single = macSingleBytes.first(where: { $0.scalar == scalar }) {
            return [single.byte]
        }
        if v == 0x00A5 {
            // MacJapanese single-byte Yen sign maps to 0x5C
            return [0x5C]
        }
        if v == 0x203E {
            // MacJapanese single-byte Overline maps to 0x7E
            return [0x7E]
        }
        if v >= 0xFF61 && v <= 0xFF9F {
            // Half-width Katakana
            return [UInt8(0xA1 + (v - 0xFF61))]
        }
        if v <= 0xFFFF, let packed = MacJapaneseTable.lookupShiftJIS(forUnicode: UInt16(v)) {
            return [UInt8(packed >> 8), UInt8(packed & 0xFF)]
        }
        return nil
    }

    internal static func encodeScalarWithReplacement(_ scalar: Unicode.Scalar, replacement: UInt8) -> Data {
        if let bytes = encodeScalar(scalar) {
            return Data(bytes)
        }
        return Data([replacement])
    }
}

private func trimASCIIWhitespace(_ s: String) -> String {
    var slice = s[...]
    while let f = slice.first, f.isWhitespace { slice = slice.dropFirst() }
    while let l = slice.last, l.isWhitespace { slice = slice.dropLast() }
    return String(slice)
}
