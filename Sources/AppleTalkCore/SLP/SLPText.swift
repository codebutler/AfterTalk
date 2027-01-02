// SLPText.swift
// AppleTalkCore

// MARK: - WASI-Safe Pure Swift String Helpers

/// Find the first range of `needle` inside `haystack` using pure Swift standard library indexing.
func slpFindSubstring(in haystack: String, of needle: String) -> Range<String.Index>? {
    guard !needle.isEmpty else { return haystack.startIndex..<haystack.startIndex }
    var searchStart = haystack.startIndex
    while searchStart < haystack.endIndex {
        if haystack[searchStart...].hasPrefix(needle) {
            let end = haystack.index(searchStart, offsetBy: needle.count)
            return searchStart..<end
        }
        searchStart = haystack.index(after: searchStart)
    }
    return nil
}

/// Strictly decode UTF-8 bytes using only Swift stdlib (macOS 14+, Linux, and WASI compatible).
func slpDecodeStrictUTF8(_ bytes: [UInt8]) -> String? {
    var decoder = UTF8()
    var iterator = bytes.makeIterator()
    var scalars = String.UnicodeScalarView()
    while true {
        switch decoder.decode(&iterator) {
        case .scalarValue(let scalar):
            scalars.append(scalar)
        case .emptyInput:
            return String(scalars)
        case .error:
            return nil
        }
    }
}
