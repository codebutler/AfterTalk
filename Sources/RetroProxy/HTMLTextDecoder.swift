// HTMLTextDecoder.swift
// RetroProxy
//
// Turns the bytes of a web page or stylesheet into text, whatever character set it was written in.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Decodes HTML and CSS documents.
///
/// The character set is chosen as the HTML standard's encoding sniffing algorithm does (WHATWG HTML
/// section 13.2.3.2): a byte order mark, then `charset` in the `Content-Type` header (RFC 9110
/// section 8.3.1), then the document's own `<meta>` or `@charset`. Names are those of the WHATWG
/// Encoding Standard (section 4.2). Bytes that mean nothing in the character set become U+FFFD, and
/// spoil nothing else.
///
/// A document that declares nothing usable is read as UTF-8 if it is valid UTF-8, and otherwise as
/// windows-1252, which is what browsers do with pages of the 1990s.
public enum HTMLTextDecoder {
    /// The text of `data`, which was served as `contentType`.
    public static func decode(_ data: Data, contentType: String) -> String {
        decodeDocument(data, contentType: contentType).text
    }

    /// The text of `data`, and the name of the character set in which the site expects the page's
    /// forms. That is the page's own, but UTF-8 for UTF-16 (WHATWG Encoding Standard section 4.3,
    /// "get an output encoding").
    static func decodeDocument(_ data: Data, contentType: String) -> (text: String, formCharset: String) {
        let bytes = [UInt8](data)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            return (String(decoding: bytes.dropFirst(3), as: UTF8.self), "utf-8")
        }
        if bytes.starts(with: [0xFE, 0xFF]) { return (decodeUTF16(bytes.dropFirst(2), isBigEndian: true), "utf-8") }
        if bytes.starts(with: [0xFF, 0xFE]) { return (decodeUTF16(bytes.dropFirst(2), isBigEndian: false), "utf-8") }

        if let name = charsetParameter(of: contentType), let charset = Charset(name: name),
           let text = decode(bytes, charset) {
            if case .utf16 = charset { return (text, "utf-8") }
            return (text, asciiTrimmed(name).lowercased())
        }
        let isCSS = contentType.lowercased().contains("text/css")
        if var name = isCSS ? cssCharset(in: bytes) : metaCharset(in: bytes) {
            // A document whose ASCII declaration could be read is not UTF-16 (section 13.2.3.2, prescan).
            if name.lowercased().hasPrefix("utf-16") { name = "utf-8" }
            if let charset = Charset(name: name), let text = decode(bytes, charset) {
                if case .utf16 = charset { return (text, "utf-8") }
                return (text, asciiTrimmed(name).lowercased())
            }
        }
        // Browsers take a page that is silent about it for windows-1252, so its forms come in that unless
        // the page shows that it is something else.
        if let text = String(validating: bytes, as: UTF8.self) {
            return (text, bytes.contains { $0 > 0x7F } ? "utf-8" : "windows-1252")
        }
        return (decodeSingleByte(bytes, SingleByteCharsets.windows1252), "windows-1252")
    }

    // MARK: - Character sets

    /// A character set of the WHATWG Encoding Standard (section 4.2).
    enum Charset {
        case utf8
        case utf16(isBigEndian: Bool)
        /// The characters of the bytes from 0x80.
        case singleByte([UInt16])
        case macRoman
        case multiByte(MultiByteCharset)
        case eucJP
        case iso2022JP

        /// - Parameter name: One of the names a page can use, in any case. `nil` for an unknown one.
        init?(name: String) {
            switch asciiTrimmed(name).lowercased() {
            case "utf-8", "utf8", "unicode-1-1-utf-8", "x-unicode20utf8":
                self = .utf8
            case "utf-16", "utf-16le", "ucs-2", "unicode", "iso-10646-ucs-2":
                self = .utf16(isBigEndian: false)
            case "utf-16be":
                self = .utf16(isBigEndian: true)

            // Browsers read Latin-1 and ASCII as windows-1252, which only adds characters to them.
            case "windows-1252", "cp1252", "x-cp1252", "iso-8859-1", "iso8859-1", "iso88591", "iso_8859-1", "latin1",
                 "latin-1", "l1", "us-ascii", "ascii", "ansi_x3.4-1968":
                self = .singleByte(SingleByteCharsets.windows1252)
            case "macintosh", "mac", "x-mac-roman", "macroman", "csmacintosh":
                self = .macRoman
            case "x-mac-cyrillic", "x-mac-ukrainian":
                self = .singleByte(SingleByteCharsets.macCyrillic)
            case "ibm866", "cp866", "866", "csibm866":
                self = .singleByte(SingleByteCharsets.ibm866)
            case "iso-8859-2", "iso8859-2", "iso_8859-2", "latin2", "l2":
                self = .singleByte(SingleByteCharsets.iso8859_2)
            case "iso-8859-3", "iso8859-3", "iso_8859-3", "latin3", "l3":
                self = .singleByte(SingleByteCharsets.iso8859_3)
            case "iso-8859-4", "iso8859-4", "iso_8859-4", "latin4", "l4":
                self = .singleByte(SingleByteCharsets.iso8859_4)
            case "iso-8859-5", "iso8859-5", "iso_8859-5", "cyrillic":
                self = .singleByte(SingleByteCharsets.iso8859_5)
            case "iso-8859-6", "iso8859-6", "iso_8859-6", "arabic":
                self = .singleByte(SingleByteCharsets.iso8859_6)
            case "iso-8859-7", "iso8859-7", "iso_8859-7", "greek", "greek8":
                self = .singleByte(SingleByteCharsets.iso8859_7)
            case "iso-8859-8", "iso8859-8", "iso_8859-8", "iso-8859-8-i", "iso-8859-8-e", "hebrew", "visual", "logical":
                self = .singleByte(SingleByteCharsets.iso8859_8)
            case "iso-8859-10", "iso8859-10", "latin6", "l6":
                self = .singleByte(SingleByteCharsets.iso8859_10)
            case "iso-8859-13", "iso8859-13":
                self = .singleByte(SingleByteCharsets.iso8859_13)
            case "iso-8859-14", "iso8859-14":
                self = .singleByte(SingleByteCharsets.iso8859_14)
            case "iso-8859-15", "iso8859-15", "iso_8859-15", "latin9", "l9":
                self = .singleByte(SingleByteCharsets.iso8859_15)
            case "iso-8859-16", "iso8859-16":
                self = .singleByte(SingleByteCharsets.iso8859_16)
            case "koi8-r", "koi8_r", "koi8", "koi", "cskoi8r":
                self = .singleByte(SingleByteCharsets.koi8R)
            case "koi8-u", "koi8-ru":
                self = .singleByte(SingleByteCharsets.koi8U)
            case "windows-874", "tis-620", "iso-8859-11", "iso8859-11", "dos-874":
                self = .singleByte(SingleByteCharsets.windows874)
            case "windows-1250", "cp1250", "x-cp1250":
                self = .singleByte(SingleByteCharsets.windows1250)
            case "windows-1251", "cp1251", "x-cp1251":
                self = .singleByte(SingleByteCharsets.windows1251)
            case "windows-1253", "cp1253", "x-cp1253":
                self = .singleByte(SingleByteCharsets.windows1253)
            case "windows-1254", "cp1254", "x-cp1254", "iso-8859-9", "iso8859-9", "iso_8859-9", "latin5", "l5":
                self = .singleByte(SingleByteCharsets.windows1254)
            case "windows-1255", "cp1255", "x-cp1255":
                self = .singleByte(SingleByteCharsets.windows1255)
            case "windows-1256", "cp1256", "x-cp1256":
                self = .singleByte(SingleByteCharsets.windows1256)
            case "windows-1257", "cp1257", "x-cp1257":
                self = .singleByte(SingleByteCharsets.windows1257)
            case "windows-1258", "cp1258", "x-cp1258":
                self = .singleByte(SingleByteCharsets.windows1258)

            case "shift_jis", "shift-jis", "sjis", "x-sjis", "windows-31j", "ms_kanji", "ms932", "csshiftjis":
                self = .multiByte(.shiftJIS)
            case "euc-jp", "x-euc-jp", "eucjp", "cseucpkdfmtjapanese":
                self = .eucJP
            case "iso-2022-jp", "csiso2022jp":
                self = .iso2022JP
            case "gb2312", "gbk", "x-gbk", "gb_2312-80", "gb_2312", "chinese", "csgb2312", "cp936":
                self = .multiByte(.gbk)
            case "gb18030":
                self = .multiByte(.gb18030)
            case "big5", "big5-hkscs", "x-x-big5", "cn-big5", "csbig5", "cp950":
                self = .multiByte(.big5)
            case "euc-kr", "ks_c_5601-1987", "ks_c_5601-1989", "ksc5601", "ksc_5601", "korean", "windows-949", "cseuckr":
                self = .multiByte(.korean)
            default:
                return nil
            }
        }
    }

    /// `nil` if this platform does not know the character set.
    static func decode(_ bytes: [UInt8], _ charset: Charset) -> String? {
        switch charset {
        case .utf8: String(decoding: bytes, as: UTF8.self)
        case .utf16(let isBigEndian): decodeUTF16(bytes[...], isBigEndian: isBigEndian)
        case .singleByte(let upperHalf): decodeSingleByte(bytes, upperHalf)
        case .macRoman: MacRomanCodec.decode(bytes)
        case .multiByte(let charset): decodeMultiByte(bytes, charset)
        case .eucJP: decodeMultiByte(shiftJIS(fromEUC: bytes), .shiftJIS)
        case .iso2022JP: decodeMultiByte(shiftJIS(fromISO2022: bytes), .shiftJIS)
        }
    }

    /// `text` in `charset`, as a browser sends it in a form: a character that `charset` does not have
    /// becomes a reference such as `&#8364;` (WHATWG Encoding Standard section 4.3, "encode or fail"
    /// with error mode "html").
    static func encode(_ text: String, _ charset: Charset) -> [UInt8] {
        if case .utf8 = charset { return Array(text.utf8) }
        var result: [UInt8] = []
        var isInKanji = false // Only ISO-2022-JP (RFC 1468) has such a state.
        for scalar in text.unicodeScalars {
            var bytes: [UInt8]? = scalar.isASCII ? [UInt8(scalar.value)] : nil
            if bytes == nil {
                switch charset {
                case .utf8, .utf16:
                    break
                case .singleByte(let upperHalf):
                    if scalar.value != 0xFFFD, let index = upperHalf.firstIndex(where: { UInt32($0) == scalar.value }) {
                        bytes = [UInt8(0x80 + index)]
                    }
                case .macRoman:
                    bytes = MacRomanCodec.encode(String(scalar)).map { [UInt8]($0) }
                case .multiByte(let charset):
                    bytes = charset.encode(scalar)
                case .eucJP:
                    bytes = MultiByteCharset.shiftJIS.encode(scalar).flatMap(jisX0208(fromShiftJIS:))
                case .iso2022JP:
                    // It has no half-width katakana, so they become full-width ones (section 12.2.2).
                    var character = scalar
                    if (0xFF61...0xFF9F).contains(scalar.value) { character = fullWidthKatakana[Int(scalar.value) - 0xFF61] }
                    bytes = MultiByteCharset.shiftJIS.encode(character).flatMap(jisX0208(fromShiftJIS:))
                }
            }
            var encoded = bytes ?? Array("&#\(scalar.value);".utf8)
            let isKanji = encoded.count == 2 && !scalar.isASCII
            if case .eucJP = charset, bytes != nil, !scalar.isASCII {
                // Half-width katakana are one byte after 0x8E (JIS X 0201).
                encoded = isKanji ? encoded.map { $0 | 0x80 } : [0x8E] + encoded
            } else if case .iso2022JP = charset {
                if isKanji != isInKanji { result += isKanji ? [0x1B, 0x24, 0x42] : [0x1B, 0x28, 0x42] }
                isInKanji = isKanji
            }
            result += encoded
        }
        if isInKanji { result += [0x1B, 0x28, 0x42] }
        return result
    }

    private static func decodeUTF16(_ bytes: ArraySlice<UInt8>, isBigEndian: Bool) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(bytes.count / 2)
        var index = bytes.startIndex
        while index + 1 < bytes.endIndex {
            let (first, second) = (UInt16(bytes[index]), UInt16(bytes[index + 1]))
            units.append(isBigEndian ? first << 8 | second : second << 8 | first)
            index += 2
        }
        return String(decoding: units, as: UTF16.self)
    }

    private static func decodeSingleByte(_ bytes: [UInt8], _ upperHalf: [UInt16]) -> String {
        String(decoding: bytes.lazy.map { $0 < 0x80 ? UInt16($0) : upperHalf[Int($0) - 0x80] }, as: UTF16.self)
    }

    // MARK: - East Asian character sets

    enum MultiByteCharset {
        /// GBK is GB18030 without the characters of four bytes. Browsers read both alike, but write only
        /// what the site can read (WHATWG Encoding Standard section 10).
        case shiftJIS, gbk, gb18030, big5, korean

        /// How many bytes the character that starts `bytes` has.
        func characterLength(_ bytes: ArraySlice<UInt8>) -> Int {
            guard let lead = bytes.first, lead >= 0x80 else { return 1 }
            switch self {
            case .shiftJIS:
                return (0x81...0x9F).contains(lead) || (0xE0...0xFC).contains(lead) ? 2 : 1
            case .gbk, .gb18030:
                guard (0x81...0xFE).contains(lead) else { return 1 }
                return bytes.dropFirst().first.map { (0x30...0x39).contains($0) } == true ? 4 : 2
            case .big5, .korean:
                return (0x81...0xFE).contains(lead) ? 2 : 1
            }
        }

        #if os(WASI)
        /// Only Shift_JIS, which file names need too, comes without Foundation's tables.
        func decode(_ bytes: some Collection<UInt8>) -> String? {
            self == .shiftJIS ? ShiftJISCodec.decode(bytes) : nil
        }

        func encode(_ character: Unicode.Scalar) -> [UInt8]? {
            self == .shiftJIS ? ShiftJISCodec.encode(String(character)).map { [UInt8]($0) } : nil
        }
        #else
        /// Foundation's encoding: 0x80000000 with the number from Core Foundation's
        /// `CFStringEncodingExt.h`. These are Microsoft's supersets, as browsers use them.
        private var encoding: String.Encoding {
            switch self {
            case .shiftJIS: String.Encoding(rawValue: 0x8000_0000 | 0x0420) // kCFStringEncodingDOSJapanese
            case .gbk, .gb18030: String.Encoding(rawValue: 0x8000_0000 | 0x0632) // kCFStringEncodingGB_18030_2000
            case .big5: String.Encoding(rawValue: 0x8000_0000 | 0x0423) // kCFStringEncodingDOSChineseTrad
            case .korean: String.Encoding(rawValue: 0x8000_0000 | 0x0422) // kCFStringEncodingDOSKorean
            }
        }

        func decode(_ bytes: some Collection<UInt8>) -> String? {
            String(data: Data(bytes), encoding: encoding)
        }

        /// `nil` if the character set does not have `character`.
        func encode(_ character: Unicode.Scalar) -> [UInt8]? {
            if self == .gbk, character == "€" { return [0x80] }
            guard let bytes = String(character).data(using: encoding) else { return nil }
            return self == .gbk && bytes.count > 2 ? nil : [UInt8](bytes)
        }
        #endif
    }

    /// `nil` if this platform does not know the character set.
    private static func decodeMultiByte(_ bytes: [UInt8], _ charset: MultiByteCharset) -> String? {
        // 0xFF is a character in none of them, but some of Foundation's converters let it pass.
        if !bytes.contains(0xFF), let text = charset.decode(bytes) { return text }
        #if os(WASI)
        guard charset == .shiftJIS else { return nil }
        #endif

        // One bad byte makes the whole text fail, so go by character. The same few thousand
        // characters come again and again, so each is looked up once.
        var known: [ArraySlice<UInt8>: String] = [:]
        var text = ""
        text.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if bytes[index] < 0x80 {
                text.unicodeScalars.append(Unicode.Scalar(bytes[index]))
                index += 1
                continue
            }
            let length = min(charset.characterLength(bytes[index...]), bytes.count - index)
            let character = bytes[index..<(index + length)]
            if let decoded = known[character] {
                text += decoded
                index += length
            } else if bytes[index] != 0xFF, let decoded = charset.decode(character), !decoded.isEmpty {
                known[character] = decoded
                text += decoded
                index += length
            } else {
                // The next byte may be the start of markup, so it is read again (Encoding Standard,
                // "prepend byte to ioQueue").
                text += "\u{FFFD}"
                index += 1
            }
        }
        return text
    }

    /// EUC-JP holds the same characters as Shift_JIS in another arrangement (JIS X 0208 rows and
    /// cells), and Foundation on Linux does not know it.
    private static func shiftJIS(fromEUC bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            let next = index + 1 < bytes.count ? bytes[index + 1] : 0
            if byte == 0x8E, (0xA1...0xDF).contains(next) {
                result.append(next) // Half-width katakana, one byte in Shift_JIS.
                index += 2
            } else if byte == 0x8F, next >= 0xA1, index + 2 < bytes.count {
                result.append(0xFF) // JIS X 0212 does not exist in Shift_JIS; decoded as U+FFFD.
                index += 3
            } else if (0xA1...0xFE).contains(byte), (0xA1...0xFE).contains(next) {
                result += shiftJIS(row: byte - 0x80, cell: next - 0x80)
                index += 2
            } else {
                result.append(byte < 0x80 ? byte : 0xFF)
                index += 1
            }
        }
        return result
    }

    /// ISO-2022-JP switches between ASCII, JIS X 0201 Roman and JIS X 0208 with escape sequences
    /// (RFC 1468).
    private static func shiftJIS(fromISO2022 bytes: [UInt8]) -> [UInt8] {
        enum Mode { case ascii, roman, katakana, kanji }
        var mode = Mode.ascii
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x1B, index + 2 < bytes.count {
                switch (bytes[index + 1], bytes[index + 2]) {
                case (0x28, 0x42): mode = .ascii // ESC ( B
                case (0x28, 0x4A): mode = .roman // ESC ( J
                case (0x28, 0x49): mode = .katakana // ESC ( I
                case (0x24, 0x40), (0x24, 0x42): mode = .kanji // ESC $ @, ESC $ B
                default:
                    index += 1
                    continue
                }
                index += 3
            } else if mode == .kanji, (0x21...0x7E).contains(byte), index + 1 < bytes.count,
                      (0x21...0x7E).contains(bytes[index + 1]) {
                result += shiftJIS(row: byte, cell: bytes[index + 1])
                index += 2
            } else if mode == .katakana, (0x21...0x5F).contains(byte) {
                result.append(byte + 0x80)
                index += 1
            } else {
                // Roman has a yen sign and an overline where ASCII has a backslash and a tilde.
                // Shift_JIS only has them full-width.
                switch (mode, byte) {
                case (.roman, 0x5C): result += [0x81, 0x8F]
                case (.roman, 0x7E): result += [0x81, 0x50]
                default: result.append(byte)
                }
                index += 1
            }
        }
        return result
    }

    /// The Shift_JIS form of a JIS X 0208 character; `row` and `cell` are 0x21 to 0x7E.
    private static func shiftJIS(row: UInt8, cell: UInt8) -> [UInt8] {
        let lead = (row - 0x21) / 2 + (row < 0x5F ? 0x81 : 0xC1)
        let trail = row % 2 == 1 ? cell + (cell < 0x60 ? 0x1F : 0x20) : cell + 0x7E
        return [lead, trail]
    }

    /// The full-width forms of U+FF61 to U+FF9F (WHATWG Encoding Standard, "index ISO-2022-JP katakana").
    private static let fullWidthKatakana = Array(
        "。「」、・ヲァィゥェォャュョッーアイウエオカキクケコサシスセソタチツテトナニヌネノハヒフヘホマミムメモヤユヨラリルレロワン゛゜".unicodeScalars
    )

    /// The row and cell, 0x21 to 0x7E each, of a Shift_JIS character, or the one byte of a half-width
    /// katakana. `nil` for Microsoft's additions beyond row 94, which the other arrangements do not have.
    private static func jisX0208(fromShiftJIS bytes: [UInt8]) -> [UInt8]? {
        guard bytes.count == 2 else { return bytes }
        let (lead, trail) = (bytes[0], bytes[1])
        guard (0x81...0x9F).contains(lead) || (0xE0...0xEF).contains(lead) else { return nil }
        let row = (lead - (lead < 0xA0 ? 0x81 : 0xC1)) * 2 + 0x21
        return trail < 0x9F ? [row, trail - (trail < 0x80 ? 0x1F : 0x20)] : [row + 1, trail - 0x7E]
    }

    // MARK: - Finding the declaration

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (0x09...0x0D).contains(byte) && byte != 0x0B
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (0x61...0x7A).contains(byte | 0x20)
    }

    private static func asciiTrimmed(_ text: String) -> String {
        String(decoding: Array(text.utf8).drop(while: isSpace).reversed().drop(while: isSpace).reversed(), as: UTF8.self)
    }

    /// The `charset` parameter of a `Content-Type` value (RFC 9110 section 8.3.1).
    static func charsetParameter(of contentType: String) -> String? {
        for parameter in contentType.split(separator: ";").dropFirst() {
            let parts = parameter.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, asciiTrimmed(String(parts[0])).lowercased() == "charset" else { continue }
            let value = asciiTrimmed(String(parts[1])).filter { $0 != "\"" && $0 != "'" }
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// The name in a leading `@charset "...";` (CSS Syntax Level 3, section 3.2).
    private static func cssCharset(in bytes: [UInt8]) -> String? {
        let start = Array("@charset \"".utf8)
        guard bytes.starts(with: start),
              let end = bytes.prefix(1024).dropFirst(start.count).firstIndex(of: 0x22) else { return nil }
        return String(decoding: bytes[start.count..<end], as: UTF8.self)
    }

    /// Looks for the character set in a page's `<meta>` elements, with the HTML standard's "prescan
    /// a byte stream to determine its encoding" (section 13.2.3.2).
    ///
    /// The standard looks at 1024 bytes. Old pages often have a long title or comment first, so this
    /// looks a little further.
    static func metaCharset(in bytes: [UInt8]) -> String? {
        var scanner = Prescan(bytes: Array(bytes.prefix(8192)))
        return scanner.findCharset()
    }

    /// The prescan's position in the page.
    private struct Prescan {
        let bytes: [UInt8]
        var position = 0

        mutating func findCharset() -> String? {
            while position < bytes.count {
                guard bytes[position] == 0x3C else { // <
                    position += 1
                    continue
                }
                let rest = bytes[(position + 1)...]
                if rest.starts(with: Array("!--".utf8)) {
                    skipComment()
                } else if rest.prefix(4).map({ $0 | 0x20 }) == Array("meta".utf8),
                          let after = rest.dropFirst(4).first, isSpace(after) || after == 0x2F {
                    position += 5
                    if let charset = charsetOfMeta() { return charset }
                } else if let first = rest.first, isLetter(first) || first == 0x2F && rest.dropFirst().first.map(isLetter) == true {
                    position += 2
                    while position < bytes.count, !isSpace(bytes[position]), bytes[position] != 0x3E { position += 1 }
                    while nextAttribute() != nil {}
                } else if let first = rest.first, first == 0x21 || first == 0x2F || first == 0x3F { // ! / ?
                    while position < bytes.count, bytes[position] != 0x3E { position += 1 }
                } else {
                    position += 1
                }
            }
            return nil
        }

        /// Moves past `<!-- ... -->`, where `<!-->` is a whole comment.
        private mutating func skipComment() {
            position += 4
            var index = position - 2
            while index + 2 < bytes.count {
                if bytes[index] == 0x2D, bytes[index + 1] == 0x2D, bytes[index + 2] == 0x3E {
                    position = index + 3
                    return
                }
                index += 1
            }
            position = bytes.count
        }

        private mutating func charsetOfMeta() -> String? {
            var isContentType = false
            var charset: String?
            var contentCharset: String?
            while let (name, value) = nextAttribute() {
                switch name {
                case "charset":
                    if charset == nil { charset = value }
                case "http-equiv":
                    isContentType = value.lowercased() == "content-type"
                case "content":
                    if contentCharset == nil { contentCharset = HTMLTextDecoder.charsetInMetaContent(value) }
                default:
                    break
                }
            }
            return charset ?? (isContentType ? contentCharset : nil)
        }

        /// The next attribute of the tag at the current position, or `nil` at its end.
        private mutating func nextAttribute() -> (name: String, value: String)? {
            while position < bytes.count, isSpace(bytes[position]) || bytes[position] == 0x2F { position += 1 }
            guard position < bytes.count, bytes[position] != 0x3E else { return nil }

            let nameStart = position
            repeat { position += 1 } while position < bytes.count
                && !isSpace(bytes[position]) && ![0x2F, 0x3D, 0x3E].contains(bytes[position])
            let name = String(decoding: bytes[nameStart..<position], as: UTF8.self).lowercased()

            while position < bytes.count, isSpace(bytes[position]) { position += 1 }
            guard position < bytes.count, bytes[position] == 0x3D else { return (name, "") }
            position += 1
            while position < bytes.count, isSpace(bytes[position]) { position += 1 }
            guard position < bytes.count else { return (name, "") }

            let quote = bytes[position]
            let value: ArraySlice<UInt8>
            if quote == 0x22 || quote == 0x27 {
                position += 1
                value = bytes[position...].prefix { $0 != quote }
                position = min(value.endIndex + 1, bytes.count)
            } else {
                value = bytes[position...].prefix { !isSpace($0) && $0 != 0x3E }
                position = value.endIndex
            }
            return (name, String(decoding: value, as: UTF8.self))
        }
    }

    /// The character set in a `content` attribute such as `text/html; charset=Shift_JIS` ("extracting
    /// a character encoding from a meta element", section 2.6.5).
    private static func charsetInMetaContent(_ content: String) -> String? {
        let bytes = Array(content.lowercased().utf8)
        let word = Array("charset".utf8)
        var index = 0
        while index + word.count < bytes.count {
            guard bytes[index...].starts(with: word) else {
                index += 1
                continue
            }
            index += word.count
            while index < bytes.count, isSpace(bytes[index]) { index += 1 }
            guard index < bytes.count, bytes[index] == 0x3D else { continue }
            let value = bytes[(index + 1)...].drop(while: isSpace)
            if let quote = value.first, quote == 0x22 || quote == 0x27 {
                return String(decoding: value.dropFirst().prefix { $0 != quote }, as: UTF8.self)
            }
            return String(decoding: value.prefix { !isSpace($0) && $0 != 0x3B }, as: UTF8.self)
        }
        return nil
    }
}
