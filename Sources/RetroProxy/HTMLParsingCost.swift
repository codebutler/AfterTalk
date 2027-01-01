// HTMLParsingCost.swift
// RetroProxy
//
// Estimates what it costs to parse a web page before it is parsed. The HTML standard makes
// parsers repair broken pages, and a few kilobytes can then become gigabytes of elements.

/// An upper estimate of the elements that the HTML parser makes of a page.
///
/// Most tags make one element. But formatting elements that are still open when a paragraph ends, such as `<b>`, are
/// made again for the next one (WHATWG HTML §13.2.4.3, "reconstruct the active formatting elements"), so
/// `<p>` with 400 open `<b>` costs 401 elements each time it is repeated. This reads the page with the tokenizer rules of
/// WHATWG HTML §13.2.5 and keeps count of the formatting elements that may be open. Where only the tree of
/// the page could tell whether an end tag closes one, it counts as open.
enum HTMLParsingCost {
    /// Most elements of one page. Large real pages have a few ten thousand. One element takes about half a kilobyte.
    static let maxElements = 300_000

    /// Shown in place of the rest of a page that is too large.
    static let notice = "<hr><p>AfterTalk left out the rest of this page because it is too large.</p>"

    /// `html`, or as much of its beginning as the parser can turn into at most `maxElements` elements, with a notice.
    static func limited(_ html: String, maxElements: Int = maxElements) -> String {
        var html = html
        let end = html.withUTF8 { bytes in
            var scanner = Scanner(bytes: bytes, maxElements: maxElements)
            return scanner.firstTagTooMany()
        }
        guard let end else { return html }
        // A tag begins with an ASCII character, so this cuts no other character apart.
        return String(decoding: html.utf8.prefix(end), as: UTF8.self) + notice
    }

    /// Whether the text has so many tags that the XML parser, which repairs nothing, would need too much memory.
    static func hasTooManyTags(_ xml: some Sequence<UInt8>) -> Bool {
        var tags = 0
        for byte in xml where byte == UInt8(ascii: "<") {
            tags += 1
            if tags > maxElements { return true }
        }
        return false
    }

    /// Reads the tags of a page from the beginning to the end.
    private struct Scanner {
        /// A formatting element that may be open.
        struct Formatting {
            /// Its start tag. Of equal ones, only the last three are made again (WHATWG HTML §13.2.4.3, "Noah's Ark clause").
            var tag: Range<Int>
            /// What it costs to make it again. Its attributes are copied too.
            var cost: Int
            /// ``Scanner/scope`` when it was opened.
            var scope: Int
        }

        let bytes: UnsafeBufferPointer<UInt8>
        let maxElements: Int
        var position = 0
        /// Elements made so far, at most.
        var elements = 0
        /// Formatting elements that may be open, by tag name.
        var open: [String: [Formatting]] = [:]
        /// What it costs to make all of ``open`` again.
        var openCost = 0
        /// Changes where elements begin inside which an end tag can't close a formatting element outside.
        var scope = 0
        var lastScope = 0
        /// Elements of ``scopeTags`` that may be open, with ``scope`` before and after their start tags.
        var scopes: [(name: String, outer: Int, inner: Int)] = []
        /// How often ``open`` has changed.
        var changes = 0
        /// The pictures (`<svg>`) and formulas that may be open, with ``scope`` before and after their start tags and ``changes``. Inside,
        /// scripts, style sheets and titles have tags instead of text (§13.2.6.5, "the rules for parsing tokens in foreign content").
        var foreign: [(name: String, outer: Int, inner: Int, changes: Int)] = []
        /// Which of `<select>`, `<frameset>` and `<noscript>` may be open. In the first two most tags are ignored (§13.2.6.4.16
        /// and §13.2.6.4.20). In the last, SwiftSoup takes them for text if it is in the head.
        var ignoring: Set<String> = []
        /// Whether the page's head may not have ended.
        var isInHead = true
        var hasTemplate = false
        /// Whether ``foreign`` and ``ignoring`` may stay as they are when their end tags come.
        var isStuck = false
        /// Whether it is no longer clear what is a tag and what is text. Then everything that looks like a tag counts as one.
        /// Only pages that want this get here.
        var isUnclear = false
        /// Where the next `</title` and so on is, from ``find(_:from:)``.
        var found: [String: (from: Int, at: Int)] = [:]

        /// WHATWG HTML §13.2.4.2, "The stack of open elements".
        static let formattingTags: Set<String> = [
            "a", "b", "big", "code", "em", "font", "i", "nobr", "s", "small", "strike", "strong", "tt", "u",
        ]
        /// Elements that end the "scope" of an end tag (§13.2.4.2) or put a marker on the list of formatting
        /// elements (§13.2.4.3).
        static let scopeTags: Set<String> = [
            "applet", "caption", "marquee", "object", "select", "table", "td", "template", "th",
        ]
        /// Elements with only text in them, up to their end tag (§13.2.5.2 to §13.2.5.4).
        static let textTags: Set<String> = ["iframe", "noembed", "noframes", "script", "style", "textarea", "title", "xmp"]
        /// Elements that may be in the head. Any other ends it (§13.2.6.4.4), except inside a `<template>`.
        static let headTags: Set<String> = [
            "base", "basefont", "bgsound", "command", "frameset", "head", "html", "link", "meta", "noframes", "noscript", "script", "style",
            "template", "title",
        ]
        /// Elements in a picture or formula that have HTML in them (§13.2.6.5, "integration points").
        static let integrationTags: Set<String> = [
            "annotation-xml", "desc", "foreignobject", "mi", "mn", "mo", "ms", "mtext", "title",
        ]

        init(bytes: UnsafeBufferPointer<UInt8>, maxElements: Int) {
            self.bytes = bytes
            self.maxElements = maxElements
        }

        /// Where the tag begins that makes the page too large, or `nil` if none does.
        mutating func firstTagTooMany() -> Int? {
            while let start = next(UInt8(ascii: "<"), from: position) {
                if elements > maxElements { return start }
                let after = start + 1
                guard after < bytes.count else { return nil }
                if isUnclear {
                    unclearTag(at: start)
                    continue
                }
                switch bytes[after] {
                case UInt8(ascii: "!") where hasPrefix("!--", at: after):
                    elements += 1
                    position = endOfComment(from: after + 3)
                case UInt8(ascii: "!") where !foreign.isEmpty && hasPrefix("![cdata[", at: after):
                    // Text in a picture, and a comment up to the next `>` elsewhere (§13.2.5.42)
                    let end = find("]]>", from: after) ?? bytes.count
                    isUnclear = bytes[after..<end].contains { "<>".utf8.contains($0) }
                    position = isUnclear ? after : end
                case UInt8(ascii: "!"), UInt8(ascii: "?"):
                    elements += 1
                    position = next(UInt8(ascii: ">"), from: after).map { $0 + 1 } ?? bytes.count
                case UInt8(ascii: "/"):
                    guard after + 1 < bytes.count else { return nil }
                    if isLetter(bytes[after + 1]) {
                        endTag(at: start)
                    } else {
                        elements += 1
                        position = next(UInt8(ascii: ">"), from: after).map { $0 + 1 } ?? bytes.count
                    }
                case let byte where isLetter(byte):
                    startTag(at: start)
                default:
                    position = after // Only text
                }
            }
            return nil
        }

        private mutating func startTag(at start: Int) {
            let (name, end, isSelfClosing) = tag(from: start + 1)
            position = end
            elements += 1 + openCost
            if isInHead, !hasTemplate, ignoring.isEmpty, !Self.headTags.contains(name) { isInHead = false }
            if Self.integrationTags.contains(name), !foreign.isEmpty {
                // Mostly `<title>Name</title>`, which is the same either way.
                let textEnd = find("</" + name, from: end) ?? bytes.count
                if bytes[end..<textEnd].contains(UInt8(ascii: "<")) { isStuck = true }
            }
            if Self.formattingTags.contains(name) {
                opened(name, Formatting(tag: start..<end, cost: 1 + (end - start) / 64, scope: scope))
            } else if Self.textTags.contains(name) {
                textElement(name, from: end)
            } else if name == "svg" || name == "math" {
                guard !isSelfClosing else { return }
                let outer = scope
                newScope()
                foreign.append((name, outer, scope, changes))
            } else if name == "frameset" {
                ignoring.insert(name)
            } else if name == "noscript" {
                if isInHead { ignoring.insert(name) }
            } else if Self.scopeTags.contains(name) {
                if name == "select" { ignoring.insert(name) }
                if name == "template" { hasTemplate = true }
                if name == "template", !ignoring.isEmpty || !foreign.isEmpty { isStuck = true }
                let outer = scope
                newScope()
                scopes.append((name, outer, scope))
            }
        }

        /// Skips the text after the start tag of one of ``textTags``.
        private mutating func textElement(_ name: String, from start: Int) {
            var textEnd = name == "script" ? endOfScript(from: start) : find("</" + name, from: start)
            if name == "title" || name == "textarea" {
                // The parser looks for the end tag each time. Without one the text ends at the next start tag.
                elements += ((textEnd ?? bytes.count) - start) / 2_048
                if textEnd == nil { textEnd = nextStartTag(from: start) }
            }
            let end = textEnd ?? bytes.count
            if isUnclear { return }
            if !ignoring.isEmpty || !foreign.isEmpty, bytes[start..<end].contains(UInt8(ascii: "<")) {
                isUnclear = true
            } else {
                position = end
            }
        }

        private func nextStartTag(from start: Int) -> Int? {
            var index = start
            while let candidate = next(UInt8(ascii: "<"), from: index) {
                if candidate + 1 < bytes.count, isLetter(bytes[candidate + 1]) { return candidate }
                index = candidate + 1
            }
            return nil
        }

        private mutating func endTag(at start: Int) {
            let (name, end, _) = tag(from: start + 2)
            position = end
            // These two make an element if there is none to close (§13.2.6.4.7).
            elements += openCost + (name == "p" || name == "br" ? 1 : 0)
            if Self.formattingTags.contains(name) {
                // Inside a table cell, for example, `</b>` does not close a `<b>` outside (§13.2.6.4.7, "adoption agency").
                if let last = open[name]?.last, last.scope == scope { change(name) { $0.removeLast() } }
            } else if name == "noscript" {
                if !isStuck { ignoring.remove(name) }
            } else if Self.scopeTags.contains(name) {
                if name == "select", !isStuck { ignoring.remove(name) }
                // `<b><table>...</table></b>` closes the `<b>`. Where tags are not properly nested, it counts as open.
                if name != "template", foreign.isEmpty, !isStuck, let last = scopes.last, last.name == name, last.inner == scope {
                    scopes.removeLast()
                    scope = last.outer
                }
            } else if let last = foreign.last, last.name == name, !isStuck {
                foreign.removeLast()
                // A picture without formatting inside leaves everything as it was.
                if last.changes == changes, last.inner == scope { scope = last.outer } else { newScope() }
            }
        }

        /// Counts a possible tag. It may also be text, or what looks like an attribute may be tags.
        private mutating func unclearTag(at start: Int) {
            position = start + 1
            let isEnd = bytes[position] == UInt8(ascii: "/")
            guard !isEnd else { return elements += 1 + openCost }
            elements += 1
            guard isLetter(bytes[position]) else { return }
            elements += openCost
            let limit = min(bytes.count, start + 4_096)
            let (name, end, _) = tag(from: position, limit: limit)
            if Self.formattingTags.contains(name) {
                openCost += 1 + ((end == limit ? bytes.count : end) - start) / 64
            } else if name == "title" || name == "textarea" {
                elements += ((find("</" + name, from: position) ?? bytes.count) - position) / 2_048
            }
        }

        private mutating func newScope() {
            lastScope += 1
            scope = lastScope
        }

        private mutating func opened(_ name: String, _ element: Formatting) {
            let bytes = self.bytes
            change(name) { elements in
                let equal = elements.indices.filter { index in
                    let tag = elements[index].tag
                    return tag.count == element.tag.count && zip(tag, element.tag).allSatisfy { bytes[$0] == bytes[$1] }
                }
                if equal.count >= 3 { elements.remove(at: equal[0]) }
                elements.append(element)
            }
        }

        /// Changes the open elements called `name`, and ``openCost`` with them.
        private mutating func change(_ name: String, _ body: (inout [Formatting]) -> Void) {
            func cost(_ elements: [Formatting]) -> Int {
                // A new `<a>` closes the one before (§13.2.6.4.7), so at most one is made again.
                name == "a" ? elements.map(\.cost).max() ?? 0 : elements.reduce(0) { $0 + $1.cost }
            }
            changes += 1
            var elements = open[name] ?? []
            openCost -= cost(elements)
            body(&elements)
            // Only the largest links matter.
            if name == "a", elements.count > 64 {
                elements.remove(at: elements.indices.min { elements[$0].cost < elements[$1].cost } ?? 0)
            }
            openCost += cost(elements)
            open[name] = elements
        }

        /// The lower-case name of the tag whose name begins at `start`, where the tag ends, and whether with `/>` (§13.2.5.8 and
        /// §13.2.5.32 to §13.2.5.40).
        private func tag(from start: Int, limit: Int? = nil) -> (name: String, end: Int, isSelfClosing: Bool) {
            let count = limit ?? bytes.count
            var index = start
            while index < count, !isSpace(bytes[index]), bytes[index] != UInt8(ascii: "/"), bytes[index] != UInt8(ascii: ">") {
                index += 1
            }
            // No name that matters here is longer.
            let name = index - start > 14 ? "" : String(decoding: bytes[start..<index].map(lowercased), as: UTF8.self)
            while index < count {
                // Before an attribute's name, where `=` is a part of it
                while index < count, isSpace(bytes[index]) || bytes[index] == UInt8(ascii: "/") { index += 1 }
                guard index < count else { break }
                if bytes[index] == UInt8(ascii: ">") { return (name, index + 1, bytes[index - 1] == UInt8(ascii: "/")) }
                index += 1
                while index < count, !isSpace(bytes[index]), !"/>=".utf8.contains(bytes[index]) { index += 1 }
                while index < count, isSpace(bytes[index]) { index += 1 }
                guard index < count, bytes[index] == UInt8(ascii: "=") else { continue }
                index += 1
                while index < count, isSpace(bytes[index]) { index += 1 }
                guard index < count else { break }
                let quote = bytes[index]
                if quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
                    index = bytes[index..<count].dropFirst().firstIndex(of: quote).map { $0 + 1 } ?? count
                } else {
                    while index < count, !isSpace(bytes[index]), bytes[index] != UInt8(ascii: ">") { index += 1 }
                    // `<b x=/>` has the value `/`.
                    if index < count, bytes[index] == UInt8(ascii: ">") { return (name, index + 1, false) }
                }
            }
            return (name, count, false)
        }

        /// §13.2.5.43 to §13.2.5.51: `<!-->` and `<!--->` are whole comments. `--!>` should end one like `-->`, but SwiftSoup
        /// does not always agree.
        private mutating func endOfComment(from start: Int) -> Int {
            if start < bytes.count, bytes[start] == UInt8(ascii: ">") { return start + 1 }
            if hasPrefix("->", at: start) { return start + 2 }
            var index = start
            while let end = next(UInt8(ascii: ">"), from: index) {
                if end >= start + 2, bytes[end - 1] == UInt8(ascii: "-"), bytes[end - 2] == UInt8(ascii: "-") { return end + 1 }
                if end >= start + 3, bytes[end - 1] == UInt8(ascii: "!"), bytes[end - 2] == UInt8(ascii: "-"),
                   bytes[end - 3] == UInt8(ascii: "-") {
                    isUnclear = true
                    return end + 1
                }
                index = end + 1
            }
            return bytes.count
        }

        /// Where the end tag of a script is, or `nil` if it has none. Between `<!-- <script` and `-->` it may not be one
        /// (§13.2.5.20 to §13.2.5.31).
        private mutating func endOfScript(from start: Int) -> Int? {
            guard let end = find("</script", from: start) else { return nil }
            if let comment = find("<!--", from: start), comment < end,
               let inner = find("<script", from: comment), inner < end,
               (find("-->", from: comment) ?? bytes.count) > end {
                isUnclear = true
            }
            return end
        }

        /// Where `text`, in lower case, is next. After the name of a tag, the name has to end. The last result is
        /// kept, so that searching for a text that is far away, or nowhere, reads the page only once.
        private mutating func find(_ text: String, from start: Int) -> Int? {
            if let known = found[text], known.from <= start, known.at >= start { return known.at == bytes.count ? nil : known.at }
            var index = start
            while let candidate = next(text.utf8.first!, from: index) {
                let end = candidate + text.utf8.count
                if hasPrefix(text, at: candidate), !text.hasPrefix("<") || text == "<!--" || end == bytes.count
                    || isSpace(bytes[end]) || "/>".utf8.contains(bytes[end]) {
                    found[text] = (start, candidate)
                    return candidate
                }
                index = candidate + 1
            }
            found[text] = (start, bytes.count)
            return nil
        }

        private func next(_ byte: UInt8, from start: Int) -> Int? {
            guard start < bytes.count else { return nil }
            return bytes[start...].firstIndex(of: byte)
        }

        private func hasPrefix(_ text: String, at start: Int) -> Bool {
            guard bytes.count - start >= text.utf8.count else { return false }
            return zip(text.utf8, bytes[start...]).allSatisfy { $0 == lowercased($1) }
        }

        private func isLetter(_ byte: UInt8) -> Bool {
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(lowercased(byte))
        }

        private func lowercased(_ byte: UInt8) -> UInt8 {
            (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte | 0x20 : byte
        }

        /// §13.2.5 takes these for spaces between attributes.
        private func isSpace(_ byte: UInt8) -> Bool {
            [0x09, 0x0A, 0x0C, 0x0D, 0x20].contains(byte)
        }
    }
}
