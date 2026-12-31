// MacFileName.swift
// Utilities
//
// Names for files that are sent to a classic Mac.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// File names that fit in the 31 bytes HFS has for them (*Inside Macintosh: Files*, Ch. 2, "HFS Names").
///
/// The file server has its own rule for long names, which holds the file's ID so that it can find the file again
/// (`AFPLongNameMangler`). This one is for files that are copied and don't come back.
package enum MacFileName {
    private static let maxBytes = 31
    /// Longer "extensions" are more likely the rest of a sentence.
    private static let maxExtensionBytes = 8

    /// The names a classic Mac gets for files of one folder, in the same order.
    ///
    /// - Names of up to 31 MacRoman characters stay as they are, except for ":", which separates folders on a Mac.
    ///   It becomes "/", as in the macOS Finder.
    /// - Longer names lose their middle, not their extension, and get a short code made from the whole name:
    ///   "Quarterly report for the board 2024.txt" becomes "Quarterly report for th#1A2B.txt". A file gets the same
    ///   name whenever it is copied, and files that differ only at the end stay different.
    package static func names(for hostNames: [String]) -> [String] {
        // The Mac's file system does not tell upper and lower case apart.
        var used: Set<String> = []
        var result = [String?](repeating: nil, count: hostNames.count)
        for (index, name) in hostNames.enumerated() {
            let bytes = encoded(name)
            guard bytes.count <= maxBytes, used.insert(key(bytes)).inserted else { continue }
            result[index] = decoded(bytes)
        }
        for (index, name) in hostNames.enumerated() where result[index] == nil {
            var code = checksum(name)
            var bytes = shortened(name, code: code)
            while !used.insert(key(bytes)).inserted {
                code &+= 1
                bytes = shortened(name, code: code)
            }
            result[index] = decoded(bytes)
        }
        return result.map { $0 ?? "" }
    }

    /// The name of a single file, by the rules of ``names(for:)``.
    package static func name(for hostName: String) -> String {
        names(for: [hostName])[0]
    }

    private static func encoded(_ name: String) -> [UInt8] {
        MacRomanCodec.encodeWithReplacement(name).map { $0 == UInt8(ascii: ":") ? UInt8(ascii: "/") : $0 }
    }

    private static func decoded(_ bytes: [UInt8]) -> String {
        MacRomanCodec.decode(Data(bytes)) ?? ""
    }

    private static func key(_ bytes: [UInt8]) -> String {
        decoded(bytes).lowercased()
    }

    private static func shortened(_ name: String, code: UInt16) -> [UInt8] {
        let bytes = encoded(name)
        var stem = bytes[...]
        var fileExtension: ArraySlice<UInt8> = []
        if let dot = bytes.lastIndex(of: UInt8(ascii: ".")), dot > 0, bytes.count - dot <= maxExtensionBytes {
            stem = bytes[..<dot]
            fileExtension = bytes[dot...]
        }
        let digits = String(code, radix: 16, uppercase: true)
        let suffix = Array(("#" + String(repeating: "0", count: 4 - digits.count) + digits).utf8) + fileExtension
        return stem.prefix(maxBytes - suffix.count) + suffix
    }

    /// FNV-1a, folded to 16 bits.
    private static func checksum(_ name: String) -> UInt16 {
        let hash = name.utf8.reduce(UInt32(0x811C_9DC5)) { ($0 ^ UInt32($1)) &* 0x0100_0193 }
        return UInt16(truncatingIfNeeded: hash ^ (hash >> 16))
    }
}
