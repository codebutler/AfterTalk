// RetroFormCharset.swift
// RetroProxy
//
// Sends what the user types on a simplified page to the site in the site's own character set.

#if !os(WASI)
import Foundation
import SwiftSoup

/// Keeps the letters of forms right in ``RetroTransformMode/retro``.
///
/// A browser sends a form in the character set of its page (WHATWG HTML section 4.10.21.5, "picking an
/// encoding for the form"; HTML 4.01 section 17.3). The proxy turns every page into Latin-1, so the
/// browser sends "é" as `%E9`, where a UTF-8 site expects `%C3%A9`. The proxy does not remember pages.
/// It therefore adds a hidden field with the site's character set to each such form, and when the form
/// comes back takes the field out and converts the others.
enum RetroFormCharset {
    /// The hidden field's name.
    static let fieldName = "aftertalk-charset"

    // MARK: - The page

    /// Adds the hidden field to the forms in `root` that the site does not expect in Latin-1.
    /// - Parameter pageCharset: The page's original character set, which a form can override with
    ///   `accept-charset` (WHATWG HTML section 4.10.15.3).
    static func markForms(in root: Element, pageCharset: String) throws {
        for form in try root.select("form").array() {
            let accepted = try form.attr("accept-charset")
                .split { $0 == " " || $0 == "," || $0 == "\t" || $0 == "\n" || $0 == "\r" }
                .map { $0.lowercased() }.first { HTMLTextDecoder.Charset(name: $0) != nil }
            // A later browser would follow it, and the form would be converted twice.
            try form.removeAttr("accept-charset")
            var name = accepted ?? pageCharset
            if case .utf16 = HTMLTextDecoder.Charset(name: name) { name = "utf-8" }
            guard let charset = HTMLTextDecoder.Charset(name: name), !isLatin1(charset) else { continue }
            // These are sent as plain text, where the field could not be told from the user's text.
            guard try form.attr("enctype").lowercased() != "text/plain",
                  try !form.attr("action").lowercased().hasPrefix("mailto:") else { continue }
            let field = Element(try Tag.valueOf("input"), "")
            try field.attr("type", "hidden").attr("name", fieldName).attr("value", name)
            try form.prependChild(field)
        }
    }

    private static func isLatin1(_ charset: HTMLTextDecoder.Charset) -> Bool {
        if case .singleByte(SingleByteCharsets.windows1252) = charset { return true }
        return false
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
        guard let query = restore(urlencoded: Array(address[start..<end].utf8)) else { return address }
        return address[..<(query.isEmpty ? mark : start)] + String(decoding: query, as: UTF8.self) + address[end...]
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
        let name = percentDecoded(marker.dropFirst(prefix.count))
        guard let charset = charset(named: name) else { return nil }

        var result: [UInt8] = []
        result.reserveCapacity(form.count)
        func appendConverted(_ text: ArraySlice<UInt8>, as converted: [UInt8]? = nil) {
            let bytes = percentDecoded(text)
            let converted = converted ?? convert(bytes, to: charset)
            if converted == bytes { result += text } else { result += percentEncoded(converted) }
        }
        var isFirst = true
        start = form.startIndex
        while start <= form.endIndex {
            let field = nextField(from: start)
            start = field.endIndex + 1
            if field.startIndex == marker.startIndex { continue }
            if !isFirst { result.append(UInt8(ascii: "&")) }
            isFirst = false
            // Only the first "=" ends the name.
            let nameEnd = field.firstIndex(of: UInt8(ascii: "=")) ?? field.endIndex
            appendConverted(field[..<nameEnd])
            guard nameEnd < field.endIndex else { continue }
            result.append(UInt8(ascii: "="))
            let value = field[(nameEnd + 1)...]
            let isCharset = field[..<nameEnd].elementsEqual(charsetFieldName) && isLatin1Name(percentDecoded(value))
            appendConverted(value, as: isCharset ? name : nil)
        }
        return result
    }

    /// The hidden field that a browser fills with the character set it sends the form in (WHATWG HTML
    /// section 4.10.21.4, RFC 7578 section 4.6).
    private static let charsetFieldName = Array("_charset_".utf8)

    /// Whether a browser put `value` into that field, or did not know the field and left it empty.
    private static func isLatin1Name(_ value: [UInt8]) -> Bool {
        value.isEmpty || charset(named: value).map(isLatin1) == true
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
        let marker = Array("name=\"\(fieldName)\"".utf8)
        guard let index = parts.indices.dropFirst().dropLast().first(where: { index in
            split(parts[index]).map { Data($0.header).range(of: Data(marker)) != nil } ?? false
        }), let field = split(parts[index]), let charset = charset(named: [UInt8](field.content)) else { return nil }
        parts.remove(at: index)
        let charsetField = Data("name=\"".utf8 + charsetFieldName + "\"".utf8)

        for index in parts.indices.dropFirst().dropLast() {
            guard let (header, content) = split(parts[index]) else { continue }
            if Data(header).range(of: charsetField) != nil, isLatin1Name([UInt8](content)) {
                parts[index] = Data(header) + field.content
                continue
            }
            let isFile = String(decoding: header, as: UTF8.self).lowercased().contains("filename=")
            parts[index] = Data(convert(header, to: charset)) + (isFile ? content : Data(convert([UInt8](content), to: charset)))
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

    private static func charset(named name: [UInt8]) -> HTMLTextDecoder.Charset? {
        HTMLTextDecoder.Charset(name: String(decoding: name, as: UTF8.self))
    }

    // MARK: - Characters

    /// What a browser sent from a Latin-1 page, in the character set of the site.
    private static func convert(_ bytes: [UInt8], to charset: HTMLTextDecoder.Charset) -> [UInt8] {
        guard bytes.contains(where: { $0 > 0x7F || $0 == UInt8(ascii: "&") }),
              let text = HTMLTextDecoder.decode(bytes, .singleByte(SingleByteCharsets.windows1252)) else { return bytes }
        return HTMLTextDecoder.encode(resolvingReferences(in: text), charset)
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
    private static func percentEncoded(_ bytes: [UInt8]) -> [UInt8] {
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
