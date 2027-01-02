// RetroPageSimplifier.swift
// RetroProxy
//
// HTML clean-up for the web demo's Retro Proxy, where the DOM-based `HTMLRewriter` (SwiftSoup) is
// not available. It has no dependencies, so it is also built and tested on macOS and Linux.

public import Foundation

/// Prepares a web page for a browser of the 1990s.
///
/// It follows the HTML standard's tokenizer (WHATWG HTML §13.2.5) as far as it is needed to find where tags,
/// comments and scripts end.
///
/// It works on bytes, and copies everything it keeps unchanged. A page therefore stays in its own
/// character set, and the label in its `Content-Type` or `<meta>` stays true. That is safe for
/// every ASCII-based character set of the web: no multi-byte character in UTF-8, Shift_JIS, EUC or
/// Big5 contains the bytes of `<` or `>`. ISO-2022-JP does, and is handled by ``simplify(_:stripModernMarkup:)``.
public enum RetroPageSimplifier {
    /// Elements whose content is only text up to their own end tag ("raw text" and "script data",
    /// WHATWG HTML §13.2.5.3 and §13.2.5.4). A `<` in there does not begin a tag.
    private static let rawTextElements: Set<String> = ["script", "style", "iframe", "noscript"]
    /// Elements that contain markup and can be nested in themselves.
    private static let nestedElements: Set<String> = ["svg", "template"]

    /// Changes `https://` to `http://`, so that links lead back through the proxy.
    /// - Parameter stripModernMarkup: Also remove scripts, styles, comments and other elements that
    ///   old browsers show as text or fail on, and declare the page as HTML 4.01.
    /// - Parameter isXHTML: The page was served as XHTML, where `<script src="..." />` is complete (XML 1.0 §3.1).
    public static func simplify(_ page: Data, stripModernMarkup: Bool, isXHTML: Bool = false) -> Data {
        let bytes = [UInt8](page)
        // UTF-16 (byte order mark, WHATWG Encoding §6) is not ASCII-based. No browser of the time
        // gets one of these pages by accident, so leave it alone.
        if bytes.starts(with: [0xFE, 0xFF]) || bytes.starts(with: [0xFF, 0xFE]) { return page }
        let downgraded = downgradeLinks(bytes)
        guard stripModernMarkup else { return Data(downgraded) }
        var scanner = Scanner(bytes: downgraded, isXHTML: isXHTML)
        scanner.run()
        return Data(Array("<!DOCTYPE HTML PUBLIC \"-//W3C//DTD HTML 4.01 Transitional//EN\">\r\n".utf8) + scanner.output)
    }

    private static func downgradeLinks(_ bytes: [UInt8]) -> [UInt8] {
        let https = Array("https://".utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if bytes[index] | 0x20 == 0x68, matches(https, in: bytes, at: index) {
                output.append(contentsOf: Array("http://".utf8))
                index += https.count
            } else {
                output.append(bytes[index])
                index += 1
            }
        }
        return output
    }

    /// Compares without regard to ASCII case. `text` must be lowercase.
    private static func matches(_ text: [UInt8], in bytes: [UInt8], at index: Int) -> Bool {
        guard index + text.count <= bytes.count else { return false }
        for offset in text.indices where lowercased(bytes[index + offset]) != text[offset] { return false }
        return true
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (0x61...0x7A).contains(lowercased(byte))
    }

    /// Tab, line feed, form feed, carriage return and space (WHATWG HTML §13.2.5.6).
    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
    }

    private struct Tag {
        var name: String
        var isEnd: Bool
        var isSelfClosing: Bool
        /// Index after the closing `>`.
        var end: Int
    }

    private struct Scanner {
        let bytes: [UInt8]
        let isXHTML: Bool
        var output: [UInt8] = []
        /// Elements that have no end tag in the rest of the page, so that it is searched only once.
        private var neverClosed: Set<String> = []

        init(bytes: [UInt8], isXHTML: Bool) {
            self.isXHTML = isXHTML
            self.bytes = bytes
            output.reserveCapacity(bytes.count)
        }

        mutating func run() {
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                // ISO-2022-JP: between ESC $ and ESC ( each character is two bytes in the ASCII
                // range (RFC 1468), so a `<` there is half a character.
                if byte == 0x1B, index + 1 < bytes.count, bytes[index + 1] == 0x24 {
                    var end = index + 2
                    while end < bytes.count, !(bytes[end] == 0x1B && end + 1 < bytes.count && bytes[end + 1] == 0x28) {
                        end += 1
                    }
                    output.append(contentsOf: bytes[index..<end])
                    index = end
                    continue
                }
                guard byte == 0x3C, let next = markupEnd(at: index) else {
                    output.append(byte)
                    index += 1
                    continue
                }
                index = next
            }
        }

        /// Handles the markup that begins at `start`, and returns the index after what it used up.
        /// `nil` when the `<` there is only text.
        private mutating func markupEnd(at start: Int) -> Int? {
            guard start + 1 < bytes.count else { return nil }
            let next = bytes[start + 1]
            if let end = commentEnd(at: start) { return end }
            // Doctype (replaced by our own), `<?xml ?>` and other "bogus comments" (§13.2.5.41).
            if next == 0x21 || next == 0x3F { return index(after: 0x3E, from: start) }
            guard let tag = tag(at: start) else { return nil }

            if rawTextElements.contains(tag.name) {
                guard !tag.isEnd, !(isXHTML && tag.isSelfClosing) else { return tag.end }
                if !neverClosed.contains(tag.name) {
                    if let end = rawTextEnd(tag.name, from: tag.end) { return end }
                    neverClosed.insert(tag.name)
                }
                // XHTML pages served as HTML write `<script src="..." />`. HTML ignores that slash, but with no end
                // tag at all it is what the page meant.
                return tag.isSelfClosing ? tag.end : bytes.count
            }
            if nestedElements.contains(tag.name) {
                guard !tag.isEnd, !tag.isSelfClosing else { return tag.end }
                return nestedEnd(tag.name, from: tag.end)
            }
            output.append(contentsOf: bytes[start..<tag.end])
            return tag.end
        }

        /// The end of a comment (§13.2.5.43 to §13.2.5.52), or `nil` if none begins at `start`.
        private func commentEnd(at start: Int) -> Int? {
            guard matches([0x3C, 0x21, 0x2D, 0x2D], in: bytes, at: start) else { return nil }
            // `<!-->` and `<!--->` are complete, empty comments.
            var index = start + 2
            while index + 2 < bytes.count {
                if bytes[index] == 0x2D, bytes[index + 1] == 0x2D {
                    if bytes[index + 2] == 0x3E { return index + 3 }
                    if index > start + 2, bytes[index + 2] == 0x21, index + 3 < bytes.count, bytes[index + 3] == 0x3E {
                        return index + 4
                    }
                }
                index += 1
            }
            return bytes.count
        }

        private func index(after byte: UInt8, from start: Int) -> Int {
            var index = start
            while index < bytes.count {
                if bytes[index] == byte { return index + 1 }
                index += 1
            }
            return bytes.count
        }

        /// Reads the tag at `start`. A `>` inside a quoted attribute value does not end it.
        private func tag(at start: Int) -> Tag? {
            var index = start + 1
            let isEnd = index < bytes.count && bytes[index] == 0x2F
            if isEnd { index += 1 }
            guard index < bytes.count, isLetter(bytes[index]) else { return nil }
            var name: [UInt8] = []
            while index < bytes.count, !isSpace(bytes[index]), bytes[index] != 0x2F, bytes[index] != 0x3E {
                name.append(lowercased(bytes[index]))
                index += 1
            }
            var previous: UInt8 = 0
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x3E {
                    return Tag(
                        name: String(decoding: name, as: UTF8.self), isEnd: isEnd,
                        isSelfClosing: previous == 0x2F, end: index + 1
                    )
                }
                if byte == 0x22 || byte == 0x27, previous == 0x3D {
                    // A quoted value (§13.2.5.36 and §13.2.5.37). Without a second quote mark, take the
                    // first one as an ordinary character instead of losing the rest of the page.
                    let end = self.index(after: byte, from: index + 1)
                    if end < bytes.count || bytes[bytes.count - 1] == byte { index = end - 1 }
                }
                if !isSpace(byte) { previous = bytes[index] }
                index += 1
            }
            // The page ends inside the tag: it is dropped (§13.2.5.6, eof-in-tag).
            return Tag(name: String(decoding: name, as: UTF8.self), isEnd: isEnd, isSelfClosing: false, end: bytes.count)
        }

        /// The index after the end tag of a raw text element, the only thing that ends its content.
        private func rawTextEnd(_ name: String, from start: Int) -> Int? {
            let endTag = Array("</\(name)".utf8)
            var index = start
            while index + endTag.count <= bytes.count {
                if bytes[index] == 0x3C, matches(endTag, in: bytes, at: index) {
                    let after = index + endTag.count
                    if after == bytes.count || isSpace(bytes[after]) || bytes[after] == 0x2F || bytes[after] == 0x3E {
                        return self.index(after: 0x3E, from: after)
                    }
                }
                index += 1
            }
            return nil
        }

        private mutating func nestedEnd(_ name: String, from start: Int) -> Int {
            if neverClosed.contains(name) { return start }
            var depth = 1
            var sawEndTag = false
            var index = start
            while index < bytes.count {
                guard bytes[index] == 0x3C else { index += 1; continue }
                if let end = commentEnd(at: index) { index = end; continue }
                guard let tag = tag(at: index) else { index += 1; continue }
                index = tag.end
                if !tag.isEnd, tag.name == "script" || tag.name == "style" {
                    guard !neverClosed.contains(tag.name) else { continue }
                    if let end = rawTextEnd(tag.name, from: tag.end) {
                        index = end
                    } else {
                        neverClosed.insert(tag.name)
                    }
                } else if tag.name == name {
                    if tag.isEnd {
                        sawEndTag = true
                        depth -= 1
                        if depth == 0 { return tag.end }
                    } else if !tag.isSelfClosing {
                        depth += 1
                    }
                }
            }
            guard !sawEndTag else { return bytes.count }
            neverClosed.insert(name)
            return start
        }
    }
}
