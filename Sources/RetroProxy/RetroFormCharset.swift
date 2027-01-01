// RetroFormCharset.swift
// RetroProxy
//
// Sends what the user types on a simplified page to the site in the site's own character set.

#if !os(WASI)
import Foundation
import SwiftSoup
import Utilities

/// Keeps the letters of forms right in pages whose character set the proxy changes.
///
/// A browser sends a form in the character set of its page (WHATWG HTML section 4.10.21.5, "picking an
/// encoding for the form"; HTML 4.01 section 17.3). In ``RetroTransformMode/retro`` the proxy turns every
/// page into Latin-1, so the browser sends "é" as `%E9`, where a UTF-8 site expects `%C3%A9`. In the other
/// modes pages become UTF-8, so a Latin-1 site gets the opposite. The proxy does not remember pages.
/// It therefore adds a hidden field with the site's character set to each such form, and when the form
/// comes back takes the field out and converts the others.
enum RetroFormCharset {
    /// The hidden field's name.
    static let fieldName = "aftertalk-charset"
    /// The hidden field of a site that browsers fill with the character set they send the form in (WHATWG
    /// HTML section 4.10.21.4, RFC 7578 section 4.6). The browser would name its own, so the proxy's field
    /// takes the place of this one. Its value then has this name after the character set and a space.
    private static let charsetFieldName = "_charset_"

    /// The word in the hidden field that says that the browser got the page in UTF-8, not in Latin-1.
    private static let fromUTF8 = "from-utf8"

    /// The character set of the page that the browser gets, and so of what it sends.
    enum SentCharset {
        case latin1
        case utf8

        fileprivate func isSame(as charset: HTMLTextDecoder.Charset) -> Bool {
            switch (self, charset) {
            case (.latin1, .singleByte(SingleByteCharsets.windows1252)), (.utf8, .utf8): true
            default: false
            }
        }
    }

    /// What the hidden field says.
    private struct Marker {
        /// The site's character set.
        var charset: HTMLTextDecoder.Charset
        var source: SentCharset
        /// The value of the site's own field for the character set, if it has one.
        var charsetFieldValue: String?
    }

    // MARK: - The page

    /// Adds the hidden field to the forms in `root` that the browser would send in another character set than the
    /// site expects.
    /// - Parameter pageCharset: The page's original character set, which a form can override with
    ///   `accept-charset` (WHATWG HTML section 4.10.15.3).
    /// - Parameter source: The character set in which the browser gets the page.
    static func markForms(in root: Element, pageCharset: String, sentAs source: SentCharset = .latin1) throws {
        var forms: [Element] = []
        /// The first hidden `_charset_` field of each form.
        var charsetFields: [ObjectIdentifier: Element] = [:]
        // One walk for all forms, because a page can have thousands of them inside each other.
        try HTMLRewriter.walk(root, context: (form: nil as Element?, isDisabled: false)) { element, context in
            switch element.tagName().lowercased() {
            case "form":
                forms.append(element)
                context.form = element
            case "fieldset":
                if element.hasAttr("disabled") { context.isDisabled = true }
            case "input":
                // A disabled field is not sent. Browsers of the time do not know the `form` attribute, so a field
                // belongs to the form around it.
                guard let form = context.form, !context.isDisabled, charsetFields[ObjectIdentifier(form)] == nil,
                      try element.attr("name") == charsetFieldName, try element.attr("type").lowercased() == "hidden",
                      !element.hasAttr("disabled") else { break }
                charsetFields[ObjectIdentifier(form)] = element
            default:
                break
            }
        }
        for form in forms {
            try WorkLimit.check()
            let accepted = try form.attr("accept-charset")
                .split { $0 == " " || $0 == "," || $0 == "\t" || $0 == "\n" || $0 == "\r" }
                .map { $0.lowercased() }.first { HTMLTextDecoder.Charset(name: $0) != nil }
            // A later browser would follow it, and the form would be converted twice.
            try form.removeAttr("accept-charset")
            var name = accepted ?? pageCharset
            if case .utf16 = HTMLTextDecoder.Charset(name: name) { name = "utf-8" }
            guard let charset = HTMLTextDecoder.Charset(name: name), !source.isSame(as: charset) else { continue }
            // These are sent as plain text, where the field could not be told from the user's text.
            guard try form.attr("enctype").lowercased() != "text/plain",
                  try !form.attr("action").lowercased().hasPrefix("mailto:") else { continue }
            let field = Element(try Tag.valueOf("input"), "")
            try field.attr("type", "hidden").attr("name", fieldName)
            var value = encodingName(of: charset) ?? name
            if source == .utf8 { value += " \(fromUTF8)" }
            if let charsetField = charsetFields[ObjectIdentifier(form)] {
                // In its place, because the order of the fields can matter to the site (RFC 7578 section 5.2).
                value += " \(charsetFieldName)"
                try charsetField.replaceWith(field)
            } else {
                // First in the form, where no disabled `<fieldset>` is around it
                try form.prependChild(field)
            }
            try field.attr("value", value)
        }
    }

    /// The character set that a browser uses for what it sends from a page in `name`: UTF-8 for UTF-16 and for unknown
    /// ones (WHATWG Encoding Standard section 4.3, "get an output encoding").
    static func outputCharset(named name: String) -> HTMLTextDecoder.Charset {
        guard let charset = HTMLTextDecoder.Charset(name: name) else { return .utf8 }
        if case .utf16 = charset { return .utf8 }
        return charset
    }

    /// The name of a character set that pages also call by the name of a smaller one (WHATWG Encoding
    /// Standard section 4.2). A site that reads the name must be told the one that is really used.
    private static func encodingName(of charset: HTMLTextDecoder.Charset) -> String? {
        switch charset {
        case .multiByte(.gbk): "gbk"
        case .multiByte(.korean): "euc-kr"
        case .singleByte(SingleByteCharsets.windows1254): "windows-1254"
        case .singleByte(SingleByteCharsets.windows874): "windows-874"
        default: nil
        }
    }

    // MARK: - The request

    /// `request` as the browser would have sent it from the original page. Without the hidden field it
    /// stays as it is.
    static func restoreForm(in request: HTTPRequest) -> HTTPRequest {
        var request = request
        request.target = restoreQuery(of: request.target)
        // The page that a search led to is the address the next request comes from.
        request.headers = request.headers.map { name, value in
            (name, name.lowercased() == "referer" ? restoreQuery(of: value) : value)
        }
        guard !request.body.isEmpty, let type = request.headerValue(named: "Content-Type") else { return request }
        let body: [UInt8]?
        if type.lowercased().hasPrefix("application/x-www-form-urlencoded") {
            body = restore(urlencoded: [UInt8](request.body))
        } else if type.lowercased().hasPrefix("multipart/form-data"), let boundary = boundary(of: type) {
            body = restore(multipart: request.body, boundary: boundary)
        } else {
            body = nil
        }
        if let body {
            request.body = Data(body)
            request.headers = request.headers.map { name, value in
                (name, name.lowercased() == "content-length" ? String(body.count) : value)
            }
        }
        return request
    }

    private static func restoreQuery(of address: String) -> String {
        guard let mark = address.firstIndex(of: "?") else { return address }
        let start = address.index(after: mark)
        let end = address[start...].firstIndex(of: "#") ?? address.endIndex
        guard let query = restore(urlencoded: HTTPHeaderText.bytes(of: address[start..<end])) else { return address }
        return address[..<(query.isEmpty ? mark : start)] + HTTPHeaderText.text(of: query) + address[end...]
    }

    /// Converts a form in `application/x-www-form-urlencoded` (WHATWG URL section 5). `nil` without the
    /// hidden field.
    private static func restore(urlencoded form: [UInt8]) -> [UInt8]? {
        let prefix = Array("\(fieldName)=".utf8)
        // A large form can have millions of fields, so they are not collected first.
        func nextField(from start: Int) -> ArraySlice<UInt8> {
            form[start..<(form[start...].firstIndex(of: UInt8(ascii: "&")) ?? form.endIndex)]
        }
        var start = form.startIndex
        var marker = nextField(from: start)
        while !marker.starts(with: prefix) {
            guard marker.endIndex < form.endIndex else { return nil }
            start = marker.endIndex + 1
            marker = nextField(from: start)
        }
        guard let marked = parse(percentDecoded(marker.dropFirst(prefix.count))) else { return nil }

        var result: [UInt8] = []
        result.reserveCapacity(form.count)
        func appendConverted(_ text: ArraySlice<UInt8>) {
            let bytes = percentDecoded(text)
            let converted = convert(bytes, marked)
            if converted == bytes { result += text } else { result += percentEncoded(converted) }
        }
        var isFirst = true
        start = form.startIndex
        while start <= form.endIndex {
            let field = nextField(from: start)
            start = field.endIndex + 1
            let isMarker = field.startIndex == marker.startIndex
            if isMarker, marked.charsetFieldValue == nil { continue }
            if !isFirst { result.append(UInt8(ascii: "&")) }
            isFirst = false
            if isMarker, let replacement = marked.charsetFieldValue {
                result += Array("\(charsetFieldName)=\(replacement)".utf8)
                continue
            }
            // Only the first "=" ends the name.
            let nameEnd = field.firstIndex(of: UInt8(ascii: "=")) ?? field.endIndex
            appendConverted(field[..<nameEnd])
            guard nameEnd < field.endIndex else { continue }
            result.append(UInt8(ascii: "="))
            appendConverted(field[(nameEnd + 1)...])
        }
        return result
    }

    /// Reads the value of the hidden field: the character set, and its name if the site has a field for it.
    private static func parse(_ value: [UInt8]) -> Marker? {
        guard value.count < 100 else { return nil }
        let words = String(decoding: value, as: UTF8.self).split(separator: " ").map(String.init)
        guard let name = words.first, let charset = HTMLTextDecoder.Charset(name: name) else { return nil }
        return Marker(
            charset: charset, source: words.contains(fromUTF8) ? .utf8 : .latin1,
            charsetFieldValue: words.contains(charsetFieldName) ? name : nil
        )
    }

    /// Converts a form in `multipart/form-data` (RFC 7578). Files stay as they are, except for their
    /// names. `nil` without the hidden field.
    private static func restore(multipart body: Data, boundary: String) -> [UInt8]? {
        // Each part is preceded by a line with the boundary (RFC 2046 section 5.1.1). Only the first
        // can be at the very start, without a line break before it.
        let maxParts = 10_000
        let lineBreak = Data("\r\n".utf8)
        let separator = lineBreak + Data("--\(boundary)".utf8)
        var parts: [Data] = []
        var rest = lineBreak + body
        while let found = rest.range(of: separator) {
            parts.append(rest[rest.startIndex..<found.lowerBound])
            guard parts.count < maxParts else { return nil }
            rest = rest[found.upperBound...]
        }
        parts.append(rest)
        // Before the first boundary and after the last there is no field. No browser's form has this many.
        guard (3...maxParts).contains(parts.count) else { return nil }

        /// A part's header, from its line break to the empty line, and its content.
        func split(_ part: Data) -> (header: [UInt8], content: Data)? {
            guard let end = part.range(of: lineBreak + lineBreak) else { return nil }
            return ([UInt8](part[part.startIndex..<end.upperBound]), part[end.upperBound...])
        }
        // With the space, so that a file called like it is not taken for it.
        let markerName = Data(" name=\"\(fieldName)\"".utf8)
        guard let index = parts.indices.dropFirst().dropLast().first(where: { index in
            split(parts[index]).map { Data($0.header).range(of: markerName) != nil } ?? false
        }), let field = split(parts[index]), let marker = parse([UInt8](field.content)) else { return nil }
        if let replacement = marker.charsetFieldValue {
            parts[index] = Data("\r\nContent-Disposition: form-data; name=\"\(charsetFieldName)\"\r\n\r\n\(replacement)".utf8)
        } else {
            parts.remove(at: index)
        }

        for index in parts.indices.dropFirst().dropLast() {
            guard let (header, content) = split(parts[index]) else { continue }
            let isFile = String(decoding: header, as: UTF8.self).lowercased().contains("filename=")
            parts[index] = Data(convert(header, marker)) + (isFile ? content : Data(convert([UInt8](content), marker)))
        }
        return [UInt8](Data(parts.joined(separator: separator)).dropFirst(lineBreak.count))
    }

    /// The `boundary` parameter of a `Content-Type` (RFC 2046 section 5.1.1).
    private static func boundary(of contentType: String) -> String? {
        for parameter in contentType.split(separator: ";").dropFirst() {
            let parts = parameter.split(separator: "=", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "boundary" else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: ["\""])
            return value.isEmpty ? nil : value
        }
        return nil
    }

    // MARK: - Characters

    /// What a browser sent, in the character set of the site.
    private static func convert(_ bytes: [UInt8], _ marker: Marker) -> [UInt8] {
        switch marker.source {
        case .latin1:
            guard bytes.contains(where: { $0 > 0x7F || $0 == UInt8(ascii: "&") }),
                  let text = HTMLTextDecoder.decode(bytes, .singleByte(SingleByteCharsets.windows1252))
            else { return bytes }
            return HTMLTextDecoder.encode(resolvingReferences(in: text), marker.charset)
        case .utf8:
            // UTF-8 has every character, so a reference is what the user typed. A browser that doesn't know UTF-8
            // sends something else, which stays as it is.
            guard bytes.contains(where: { $0 > 0x7F }), let text = String(validating: bytes, as: UTF8.self)
            else { return bytes }
            return HTMLTextDecoder.encode(text, marker.charset)
        }
    }

    /// Browsers send a character that Latin-1 does not have as a reference, such as `&#1044;` (WHATWG
    /// Encoding Standard section 4.3). Any other reference is what the user typed.
    ///
    /// When the user types exactly such a reference, the browser sends the same bytes as for the
    /// character, so the site then gets the character. Taking all of them for typed text instead would
    /// break every form in Russian or Japanese.
    private static func resolvingReferences(in text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            if scalars[index] == "&", index + 1 < scalars.count, scalars[index + 1] == "#" {
                let digits = scalars[(index + 2)...].prefix(8).prefix { ("0"..."9").contains($0) }
                if digits.endIndex < scalars.count, scalars[digits.endIndex] == ";",
                   let value = UInt32(String(String.UnicodeScalarView(digits))), value > 0xFF,
                   !SingleByteCharsets.windows1252.contains(where: { UInt32($0) == value }),
                   let scalar = Unicode.Scalar(value) {
                    result.append(scalar)
                    index = digits.endIndex + 1
                    continue
                }
            }
            result.append(scalars[index])
            index += 1
        }
        return String(result)
    }

    private static func percentDecoded(_ text: ArraySlice<UInt8>) -> [UInt8] {
        func digit(_ index: Int) -> UInt8? {
            index < text.endIndex ? Character(Unicode.Scalar(text[index])).hexDigitValue.map { UInt8($0) } : nil
        }
        var result: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == UInt8(ascii: "%"), let high = digit(index + 1), let low = digit(index + 2) {
                result.append(high << 4 | low)
                index += 3
            } else {
                result.append(text[index] == UInt8(ascii: "+") ? 0x20 : text[index])
                index += 1
            }
        }
        return result
    }

    /// WHATWG URL section 1.3, "application/x-www-form-urlencoded percent-encode set".
    static func percentEncoded(_ bytes: [UInt8]) -> [UInt8] {
        let hex = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "*"), UInt8(ascii: "-"),
                 UInt8(ascii: "."), UInt8(ascii: "_"):
                result.append(byte)
            case 0x20:
                result.append(UInt8(ascii: "+"))
            default:
                result += [UInt8(ascii: "%"), hex[Int(byte >> 4)], hex[Int(byte & 15)]]
            }
        }
        return result
    }
}
#endif
