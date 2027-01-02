// AppleScriptRawCode.swift
// AppleScriptEngine
//
// The codes that AppleScript writes between « and » where a dictionary has no word for them.

import Foundation
internal import PPCToolbox

/// The meaning of a raw code such as `«class cdis»`.
///
/// AppleScript shows one for a term that is in no dictionary (*AppleScript Language Guide*, "Raw Data and Raw
/// Apple Events").
///
/// The codes are four MacRoman characters and may end in spaces, as in `«class cha »` and `«constant yes »`, so
/// they are read as they are written.
enum AppleScriptRawCode: Equatable {
    /// `«event fndrfupd»`: event class and event ID (*Inside Macintosh: IAC*, Ch. 3, `AEEventClass`, `AEEventID`).
    case event(eventClass: AEFourCC, eventID: AEFourCC)
    /// `«class cdis»` or `«property pnam»`.
    case type(AEFourCC)
    /// `«constant yes »`, or `«constant ****yes »` with the type of the enumeration in front.
    case constant(AEFourCC)
    /// `«data TEXT4869»`: a descriptor type and its bytes as hexadecimal digits.
    case data(type: AEFourCC, bytes: Data)

    /// - Parameter inner: The text between « and ».
    init?(_ inner: String) {
        let text = inner.drop(while: \.isWhitespace)
        guard let tagEnd = text.firstIndex(of: " ") else { return nil }
        let code = text[text.index(after: tagEnd)...]
        switch text[..<tagEnd].lowercased() {
        case "event":
            guard let codes = Self.codes(code, count: 2) else { return nil }
            self = .event(eventClass: codes[0], eventID: codes[1])
        case "class", "property":
            guard let codes = Self.codes(code, count: 1) else { return nil }
            self = .type(codes[0])
        case "constant":
            guard let last = (Self.codes(code, count: 1) ?? Self.codes(code, count: 2))?.last else { return nil }
            self = .constant(last)
        case "data":
            guard let type = Self.codes(code.prefix(4), count: 1)?.first,
                  let bytes = Self.hexBytes(code.dropFirst(4)) else { return nil }
            self = .data(type: type, bytes: bytes)
        default:
            return nil
        }
    }

    /// Splits `text` into `count` four-character codes. Spaces after the last one are ignored.
    private static func codes(_ text: Substring, count: Int) -> [AEFourCC]? {
        let length = count * 4
        guard text.dropFirst(length).allSatisfy({ $0 == " " }) else { return nil }
        var codes: [AEFourCC] = []
        for index in 0..<count {
            guard let code = AEFourCC(macRoman: String(text.dropFirst(index * 4).prefix(4))) else { return nil }
            codes.append(code)
        }
        return codes
    }

    private static func hexBytes(_ digits: Substring) -> Data? {
        let values = digits.filter { !$0.isWhitespace }.map(\.hexDigitValue)
        guard values.count.isMultiple(of: 2) else { return nil }
        var bytes = Data(capacity: values.count / 2)
        for index in stride(from: 0, to: values.count, by: 2) {
            guard let high = values[index], let low = values[index + 1] else { return nil }
            bytes.append(UInt8(high << 4 | low))
        }
        return bytes
    }
}
