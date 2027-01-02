// ComputerName.swift
// AppleTalkCore

// Full Foundation would make the embedded web build too big.
#if !os(WASI)
import Foundation
#endif
import Utilities
#if os(macOS)
import SystemConfiguration
#endif

/// The name of this computer, which all its services have on the network unless they are given another.
///
/// One name is enough: an NBP name is an object, a type and a zone, and has to differ from others only as a
/// whole (*Inside AppleTalk, 2nd Ed.*, Ch. 7 pp. 7-5 and 7-6). So a file server and a time server can both be
/// `Studio`, as `Studio:AFPServer@*` and `Studio:TimeLord@*`. Services that would share the type too add a
/// word of their own with ``adding(_:to:)``.
public enum ComputerName {
    /// The longest name in bytes. NBP allows 32, but the computer name of Mac OS is a `Str31`.
    public static let maxBytes = 31

    /// For a computer without a name, and for the browser.
    public static let fallback = "AfterTalk"

    /// The name that the system has for this computer: on a Mac the one in System Settings > General >
    /// Sharing, elsewhere the host name without its domain.
    public static var system: String {
        #if os(macOS)
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty {
            return fitted(name)
        }
        #endif
        #if os(WASI)
        return fallback
        #else
        return name(ofHost: ProcessInfo.processInfo.hostName)
        #endif
    }

    /// A host name as a computer name. Names that say nothing about the computer become ``fallback``:
    /// `localhost`, and the 12 hex digits that Docker gives a container.
    static func name(ofHost host: String) -> String {
        let first = host.split(separator: ".").first.map(String.init) ?? ""
        let isContainerID = first.count == 12 && first.allSatisfy { $0.isHexDigit && !$0.isUppercase }
        return first.lowercased() == "localhost" || isContainerID ? fallback : fitted(first)
    }

    /// `name` without spaces around it and cut to ``maxBytes``, or ``fallback`` if nothing is left.
    public static func fitted(_ name: String) -> String {
        let cut = NBPNameMatcher.fitted(name.trimmingWhitespace(), maxBytes: maxBytes).trimmingWhitespace()
        return cut.isEmpty ? fallback : cut
    }

    /// The AppleTalk zone of a computer that was given no other one. The networks of two linked peers then have a
    /// zone each in the Chooser. A name that lookups take for any zone or their own one becomes ``fallback``
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 7 p. 7-6).
    public static func zone(of name: String) -> String {
        let name = fitted(name)
        return ["*", "=", "≈"].contains(name) ? fallback : name
    }

    /// `name` followed by a space and `word`. Cuts the name, not the word, if both don't fit in `maxBytes`.
    public static func adding(_ word: String, to name: String, maxBytes: Int = Self.maxBytes) -> String {
        let room = max(0, maxBytes - word.utf8.count - 1)
        let cut = NBPNameMatcher.fitted(name, maxBytes: room).trimmingWhitespace()
        return cut.isEmpty ? word : "\(cut) \(word)"
    }
}
