// AFPBrowserFolderName.swift
// AFPServer

import Utilities
import AFPProtocol

/// How a Mac file name is written in a folder of this computer that is shared from a browser, and back.
///
/// Chromium's File System Access API refuses names with `"*/:<>?\|` or control characters (the custom icon of a
/// Mac folder is a file called `Icon` and a return), a space or `~` at the start or end, and a period at the
/// end, on every system (tried with Chromium 159). So `:2e` of ``AFPHostName`` can't be used. Each
/// such character is kept as `%` and its two-digit code: `.Notes` is `%2eNotes`, and `Notes 1/2` is `Notes 1%2f2`.
///
/// A `%` that would read as such a code is kept as `%25`. Others stay, so `100%` and `Save%20As` keep their names.
/// Codes are in lower case. Programs write `Part%2FSerial` in upper case, and such a file keeps its name too, but a
/// Mac's `%2F` is kept as `%252F`, because a disk may not tell it from `%2f`.
/// Names with a period at the start would be accepted, but those are the computer's hidden files.
public enum AFPBrowserFolderName {
    /// The host name for a name from a client, checked like ``AFPHostName/element(_:normalize:)``.
    public static func element(_ macName: String) throws(AFPVolumeError) -> String {
        try AFPHostName.check(macName)
        return hostName(macName)
    }

    /// Mac name → host file name.
    public static func hostName(_ macName: String) -> String {
        let name = Array(macName.utf8)
        var result: [UInt8] = []
        for (index, byte) in name.enumerated() {
            if byte == percent ? codeLength(in: name, at: index) != nil
                : isRefused(byte, atStart: index == 0, atEnd: index == name.count - 1) {
                result += [percent, hexDigit(byte >> 4), hexDigit(byte & 15)]
            } else {
                result.append(byte)
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// Host file name → Mac name, the reverse of ``hostName(_:)``. A `:` of another program is a `/`, as on a Mac.
    public static func macName(_ hostName: String) -> String {
        let name = Array(hostName.utf8)
        var result: [UInt8] = []
        var index = 0
        while index < name.count {
            if name[index] == percent, let length = codeLength(in: name, at: index),
               let byte = hexByte(in: name, at: index + 1), name[index + 2] == hexDigit(byte & 15) {
                result.append(byte)
                // After `%25`, the rest of the code is text.
                if byte == percent { result += name[(index + 3)..<(index + length)] }
                index += length
            } else {
                result.append(name[index] == UInt8(ascii: ":") ? UInt8(ascii: "/") : name[index])
                index += 1
            }
        }
        let macName = String(decoding: result, as: UTF8.self)
        // `.` and `..` are no names.
        return macName == "." || macName == ".." ? hostName : macName
    }

    private static let percent = UInt8(ascii: "%")

    /// The length of the code at a `%`: `%`, any number of `25`, and a character that is refused at this place.
    private static func codeLength(in name: [UInt8], at start: Int) -> Int? {
        var index = start + 1
        while let byte = hexByte(in: name, at: index) {
            index += 2
            if byte != percent {
                return isRefused(byte, atStart: start == 0, atEnd: index == name.count) ? index - start : nil
            }
        }
        return nil
    }

    private static func isRefused(_ byte: UInt8, atStart: Bool, atEnd: Bool) -> Bool {
        switch byte {
        // NUL is in no Mac name.
        case 0x01..<0x20, 0x7F: true
        case UInt8(ascii: "\""), UInt8(ascii: "*"), UInt8(ascii: "/"), UInt8(ascii: "<"), UInt8(ascii: ">"),
             UInt8(ascii: "?"), UInt8(ascii: "\\"), UInt8(ascii: "|"): true
        case UInt8(ascii: " "), UInt8(ascii: "."), UInt8(ascii: "~"): atStart || atEnd
        default: false
        }
    }

    private static func hexDigit(_ value: UInt8) -> UInt8 {
        value < 10 ? UInt8(ascii: "0") + value : UInt8(ascii: "a") + value - 10
    }

    private static func hexByte(in name: [UInt8], at index: Int) -> UInt8? {
        guard index + 1 < name.count, let high = hexValue(name[index]), let low = hexValue(name[index + 1]) else {
            return nil
        }
        return high << 4 | low
    }

    private static func hexValue(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
