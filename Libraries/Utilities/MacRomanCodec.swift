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

    /// Convert a Unicode string to MacRoman data
    ///
    /// Table-driven on every platform: swift-foundation's `.macOSRoman`
    /// outside Darwin maps high bytes wrongly (é → 0xBC instead of 0x8E,
    /// measured on the Swift 6.4.2 WASI SDK).
    public static func encode(_ string: String) -> Data? {
        var result = Data()
        for scalar in string.unicodeScalars {
            if scalar.value < 0x80 {
                result.append(UInt8(scalar.value))
            } else if let byte = unicodeToMacRoman[scalar.value] {
                result.append(byte)
            } else {
                return nil
            }
        }
        return result
    }

    /// Convert a Unicode string to MacRoman, replacing unencodable characters
    public static func encodeWithReplacement(_ string: String, replacement: UInt8 = 0x3F) -> Data {
        var result = Data()
        for scalar in string.unicodeScalars {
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

    /// Convert MacRoman data to a Unicode string
    public static func decode(_ data: Data) -> String? {
        var scalars = String.UnicodeScalarView()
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
    /// - Truncates to 31 characters (HFS limit) or 255 (HFS+ limit)
    /// - Handles empty strings
    public static func sanitizeFilename(_ name: String, forHFSPlus: Bool = true) -> String {
        guard !name.isEmpty else {
            return "Untitled"
        }

        let maxLength = forHFSPlus ? 255 : 31

        // Characters not allowed in HFS/HFS+ filenames
        // HFS: colon (:) is the path separator
        // Also avoid control characters
        var sanitized = name.unicodeScalars.compactMap { scalar -> Character? in
            // Colons are path separators in classic Mac OS
            if scalar == ":" {
                return "-"
            }
            // Control characters
            if scalar.value < 32 {
                return nil
            }
            // DEL character
            if scalar.value == 127 {
                return nil
            }
            return Character(scalar)
        }

        // Truncate if needed
        if sanitized.count > maxLength {
            sanitized = Array(sanitized.prefix(maxLength))
        }

        let result = String(sanitized)
        return result.isEmpty ? "Untitled" : result
    }

    /// Convert a modern path to Classic Mac OS format
    /// Unix uses /, Classic Mac uses :
    public static func convertPathToMacFormat(_ unixPath: String) -> String {
        // Replace / with :
        // Note: empty path component at start means absolute path
        var components = unixPath.split(separator: "/", omittingEmptySubsequences: false)

        // Handle absolute paths
        if components.first == "" {
            components.removeFirst()
        }

        return components.joined(separator: ":")
    }

    /// Convert a Classic Mac OS path to Unix format
    public static func convertPathToUnixFormat(_ macPath: String) -> String {
        let components = macPath.split(separator: ":", omittingEmptySubsequences: true)
        let path = components.joined(separator: "/")
        // Classic Mac paths starting with : are relative, otherwise absolute
        if macPath.hasPrefix(":") {
            return path
        } else {
            return "/" + path
        }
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
