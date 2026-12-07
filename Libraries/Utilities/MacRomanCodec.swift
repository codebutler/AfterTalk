// MacRomanCodec.swift
// AfterTalkFS
//
// MacRoman (Mac OS Roman) character encoding support for Classic Mac OS filenames

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Codec for converting between MacRoman encoding and Unicode/UTF-8
/// MacRoman was the standard text encoding for Classic Mac OS (System 1-9)
public enum MacRomanCodec {

    // MARK: - Encoding

    private static func normalizeNFC(_ string: String) -> String {
        #if os(WASI)
        return string
        #else
        return string.precomposedStringWithCanonicalMapping
        #endif
    }

    /// Convert a Unicode string to MacRoman data
    ///
    /// Table-driven on every platform: swift-foundation's `.macOSRoman`
    /// outside Darwin maps high bytes wrongly (é → 0xBC instead of 0x8E,
    /// measured on the Swift 6.4.2 WASI SDK).
    public static func encode(_ string: String) -> Data? {
        let normalized = normalizeNFC(string)
        var result = Data(capacity: normalized.unicodeScalars.count)
        for scalar in normalized.unicodeScalars {
            if scalar.value < 0x80 {
                result.append(UInt8(scalar.value))
            } else if let macRoman = unicodeToMacRoman[scalar.value] {
                result.append(macRoman)
            } else {
                return nil
            }
        }
        return result
    }

    /// Convert a Unicode string to MacRoman, replacing unencodable characters
    public static func encodeWithReplacement(_ string: String, replacement: UInt8 = 0x3F) -> Data {
        let normalized = normalizeNFC(string)
        var result = Data(capacity: normalized.unicodeScalars.count)
        for scalar in normalized.unicodeScalars {
            if let macRoman = unicodeToMacRoman[scalar.value] {
                result.append(macRoman)
            } else if scalar.value < 128 {
                // ASCII range
                result.append(UInt8(scalar.value))
            } else {
                // Unencodable character - use replacement (default: '?')
                result.append(replacement)
            }
        }
        return result
    }

    // MARK: - Decoding

    /// Convert MacRoman data to a Unicode string (cross-platform)
    public static func decode(_ data: Data) -> String? {
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(data.count)
        for byte in data {
            let value = byte < 0x80 ? UInt32(byte) : macRomanHighBytes[Int(byte) - 0x80]
            guard let scalar = Unicode.Scalar(value) else { return nil }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    /// Convert MacRoman bytes to a Unicode string
    public static func decode(_ bytes: [UInt8]) -> String? {
        return decode(Data(bytes))
    }

    // MARK: - Filename Handling

    /// Sanitize a filename for use on Classic Mac OS
    /// - Removes characters not valid in HFS filenames
    /// - Truncates to 31 MacRoman bytes (HFS limit) or 255 UTF-16 code units (HFS+ limit)
    /// - Handles empty strings and reserved dot names
    public static func sanitizeFilename(_ name: String, forHFSPlus: Bool = true) -> String {
        guard !name.isEmpty else {
            return "Untitled"
        }

        let normalized = normalizeNFC(name)
        let maxLimit = forHFSPlus ? 255 : 31

        var result = ""
        var currentUnits = 0

        for char in normalized {
            // Skip characters composed solely of control characters / DEL
            let filteredScalars = char.unicodeScalars.compactMap { scalar -> UnicodeScalar? in
                if scalar == ":" { return "-" }
                if scalar == "/" { return "-" }
                if scalar.value < 32 || scalar.value == 127 { return nil }
                return scalar
            }
            guard !filteredScalars.isEmpty else { continue }
            let cleanChar = Character(String(String.UnicodeScalarView(filteredScalars)))
            let charUnits = forHFSPlus
                ? cleanChar.utf16.count
                : encodeWithReplacement(String(cleanChar)).count
            if currentUnits + charUnits > maxLimit {
                break
            }
            result.append(cleanChar)
            currentUnits += charUnits
        }

        if result.isEmpty || result == "." || result == ".." {
            return "Untitled"
        }
        return result
    }

    /// Convert a modern path to Classic Mac OS format
    /// Unix uses /, Classic Mac uses :
    public static func convertPathToMacFormat(_ unixPath: String) -> String {
        let cleaned = String(unixPath.filter { $0 != "\0" })
        guard !cleaned.isEmpty else { return "" }

        let isAbsolute = cleaned.hasPrefix("/")
        // Split collapsing repeated slashes so "//" never turns into Classic Mac "::" parent traversal
        let rawComponents = cleaned.split(separator: "/", omittingEmptySubsequences: true)
        if rawComponents.isEmpty {
            return ""
        }

        var macComponents: [String] = []
        for comp in rawComponents {
            let s = String(comp)
            if s == "." {
                continue
            } else if s == ".." {
                // Classic Mac parent directory marker is an empty component (producing "::")
                macComponents.append("")
            } else {
                // Escape literal ':' within a Unix filename component as '/'
                macComponents.append(String(s.map { $0 == ":" ? "/" : $0 }))
            }
        }

        let joined = macComponents.joined(separator: ":")
        if isAbsolute {
            return joined
        }
        // Multi-component relative paths (or leading "..") require a leading ":" in Classic Mac OS
        if macComponents.count > 1 || macComponents.first == "" {
            return ":" + joined
        }
        return joined
    }

    /// Convert a Classic Mac OS path to Unix format
    public static func convertPathToUnixFormat(_ macPath: String) -> String {
        let cleaned = String(macPath.filter { $0 != "\0" })
        guard !cleaned.isEmpty else { return "/" }

        let isRelative = cleaned.hasPrefix(":")
        let body = isRelative ? String(cleaned.dropFirst()) : cleaned
        let rawParts = body.split(separator: ":", omittingEmptySubsequences: false)

        var unixComponents: [String] = []
        for (idx, part) in rawParts.enumerated() {
            if part.isEmpty {
                // Trailing colon on a folder path is ignored; consecutive colons mean ".."
                if idx == rawParts.count - 1 {
                    continue
                }
                if isRelative {
                    unixComponents.append("..")
                } else if !unixComponents.isEmpty {
                    unixComponents.removeLast()
                }
            } else {
                // Swap Classic Mac literal '/' inside a filename component to ':'
                unixComponents.append(String(part.map { $0 == "/" ? ":" : $0 }))
            }
        }

        let path = unixComponents.joined(separator: "/")
        return isRelative ? path : "/" + path
    }

    // MARK: - Character Mapping

    /// Mapping from Unicode code points to MacRoman bytes (for high bytes 0x80-0xFF)
    private static let unicodeToMacRoman: [UInt32: UInt8] = {
        var map: [UInt32: UInt8] = [:]
        for (index, unicode) in macRomanHighBytes.enumerated() {
            map[unicode] = UInt8(0x80 + index)
        }
        return map
    }()

    /// Unicode code points for MacRoman bytes 0x80-0xFF
    private static let macRomanHighBytes: [UInt32] = [
        0x00C4, 0x00C5, 0x00C7, 0x00C9, 0x00D1, 0x00D6, 0x00DC, 0x00E1, // 80-87
        0x00E0, 0x00E2, 0x00E4, 0x00E3, 0x00E5, 0x00E7, 0x00E9, 0x00E8, // 88-8F
        0x00EA, 0x00EB, 0x00ED, 0x00EC, 0x00EE, 0x00EF, 0x00F1, 0x00F3, // 90-97
        0x00F2, 0x00F4, 0x00F6, 0x00F5, 0x00FA, 0x00F9, 0x00FB, 0x00FC, // 98-9F
        0x2020, 0x00B0, 0x00A2, 0x00A3, 0x00A7, 0x2022, 0x00B6, 0x00DF, // A0-A7
        0x00AE, 0x00A9, 0x2122, 0x00B4, 0x00A8, 0x2260, 0x00C6, 0x00D8, // A8-AF
        0x221E, 0x00B1, 0x2264, 0x2265, 0x00A5, 0x00B5, 0x2202, 0x2211, // B0-B7
        0x220F, 0x03C0, 0x222B, 0x00AA, 0x00BA, 0x03A9, 0x00E6, 0x00F8, // B8-BF
        0x00BF, 0x00A1, 0x00AC, 0x221A, 0x0192, 0x2248, 0x2206, 0x00AB, // C0-C7
        0x00BB, 0x2026, 0x00A0, 0x00C0, 0x00C3, 0x00D5, 0x0152, 0x0153, // C8-CF
        0x2013, 0x2014, 0x201C, 0x201D, 0x2018, 0x2019, 0x00F7, 0x25CA, // D0-D7
        0x00FF, 0x0178, 0x2044, 0x20AC, 0x2039, 0x203A, 0xFB01, 0xFB02, // D8-DF
        0x2021, 0x00B7, 0x201A, 0x201E, 0x2030, 0x00C2, 0x00CA, 0x00C1, // E0-E7
        0x00CB, 0x00C8, 0x00CD, 0x00CE, 0x00CF, 0x00CC, 0x00D3, 0x00D4, // E8-EF
        0xF8FF, 0x00D2, 0x00DA, 0x00DB, 0x00D9, 0x0131, 0x02C6, 0x02DC, // F0-F7
        0x00AF, 0x02D8, 0x02D9, 0x02DA, 0x00B8, 0x02DD, 0x02DB, 0x02C7  // F8-FF
    ]
}

// MARK: - String Extension for MacRoman

public extension String {
    /// Create a string from MacRoman-encoded data
    init?(macRoman data: Data) {
        guard let string = MacRomanCodec.decode(data) else {
            return nil
        }
        self = string
    }

    /// Convert this string to MacRoman data
    var macRomanData: Data? {
        return MacRomanCodec.encode(self)
    }

    /// Convert this string to a valid Classic Mac OS filename
    func asMacFilename(forHFSPlus: Bool = true) -> String {
        return MacRomanCodec.sanitizeFilename(self, forHFSPlus: forHFSPlus)
    }
}
