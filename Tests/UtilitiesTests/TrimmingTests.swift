// TrimmingTests.swift
// UtilitiesTests

import Testing
import Utilities

@Suite struct TrimmingTests {
    @Test(arguments: [
        ("", "", "", ""),
        (" \t\r\n ", "", "", "\r\n"),
        ("no edges", "no edges", "no edges", "no edges"),
        (" \ta  b\t ", "a  b", "a  b", "a  b"),
        ("\r\n name\r\n", "name", "name", "\r\n name\r\n"),
        // Only the first one knows the no-break, the ideographic and the line separator space.
        ("\u{A0}\u{3000}é\u{2028}", "é", "\u{A0}\u{3000}é\u{2028}", "\u{A0}\u{3000}é\u{2028}"),
        // A combining mark makes one character with the space before it.
        (" \u{301}a", "\u{301}a", "\u{301}a", "\u{301}a"),
    ])
    func trims(text: String, any: String, ascii: String, spacesAndTabs: String) {
        // Scalars are compared because Strings are equal when they only look the same.
        #expect(Array(text.trimmingWhitespace().unicodeScalars) == Array(any.unicodeScalars))
        #expect(Array(text.trimmingASCIIWhitespace().unicodeScalars) == Array(ascii.unicodeScalars))
        #expect(Array(text.trimmingSpacesAndTabs().unicodeScalars) == Array(spacesAndTabs.unicodeScalars))
    }

    @Test func partOfAString() {
        let line = "key = value "
        #expect(line[line.index(line.startIndex, offsetBy: 5)...].trimmingWhitespace() == "value")
    }
}
