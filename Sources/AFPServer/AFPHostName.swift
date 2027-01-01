// AFPHostName.swift
// AFPServer

import Utilities
import AFPProtocol

/// How a Mac file name is written on the host's disk, or on the browser's own, and back. A folder that is
/// picked in a browser takes fewer names, see ``AFPBrowserFolderName``.
///
/// A Mac name may contain `/` but not `:` (*Inside AppleTalk, 2nd Ed.*, Ch. 13, "Pathnames"), a host name the
/// reverse, so the two are swapped at this boundary, as Mac file systems on POSIX conventionally do (a Mac
/// `Notes 1/2` is the host file `Notes 1:2`, and a host `Q3: report` is listed as `Q3/ report`). So a client's
/// name can never become a host path separator.
///
/// Host files whose names start with a period are hidden from clients, as they are on the host. A client's own
/// name that starts with one, such as `.Notes`, is therefore kept as `:2eNotes` and listed as `.Notes` again
/// (Netatalk 2 wrote such names the same way). So no name that a client sends means a hidden host file, or the
/// AppleDouble file of another one.
public enum AFPHostName {
    /// The host name for a name from a client.
    ///
    /// A name with `:` (which no AFP long name has), NUL, or that is `.` or `..` (POSIX path syntax here, and
    /// refused rather than given a meaning) is ParamErr.
    public static func element(
        _ macName: String, normalize: (String) -> String = { $0 }
    ) throws(AFPVolumeError) -> String {
        try check(macName)
        return hostName(normalize(macName))
    }

    static func check(_ macName: String) throws(AFPVolumeError) {
        guard !macName.isEmpty, macName != ".", macName != "..", !macName.containsASCII(anyOf: ":\0") else {
            throw AFPVolumeError(.paramErr, "bad name")
        }
    }

    /// Mac name → host file name (`/` → `:`, and a period at the start → `:2e`).
    public static func hostName(_ macName: String) -> String {
        let name = swapSeparators(macName)
        if isHidden(name) { return ":2e" + String(Substring(name.utf8.dropFirst())) }
        // A Mac name that looks like one of these two gets its own "/" written out, so that it can be told apart.
        return escapeCode(name) == nil ? name : ":2f" + String(Substring(name.utf8.dropFirst()))
    }

    /// Host file name → Mac name, the reverse of ``hostName(_:)``.
    public static func macName(_ hostName: String) -> String {
        let rest = String(Substring(hostName.utf8.dropFirst(3)))
        switch escapeCode(hostName) {
        // Not `.` and `..`, which are no names.
        case UInt8(ascii: "e") where !rest.isEmpty && rest != ".":
            return "." + swapSeparators(rest)
        // Any other name was not written here, such as `:2fNotes` from a host program.
        case UInt8(ascii: "f") where escapeCode(":" + rest) != nil:
            return "/" + swapSeparators(rest)
        default:
            return swapSeparators(hostName)
        }
    }

    /// Whether the host hides the name. Looks at bytes, because a period with an accent after it is another `Character`.
    public static func isHidden(_ hostName: String) -> Bool { hostName.utf8.first == UInt8(ascii: ".") }

    /// The host names in a folder that clients see: not the hidden ones, and of several that give one Mac name only
    /// the one that is opened by it. Two such names come from programs on the host, as `:2fNotes` and `:2f2fNotes`.
    public static func listed(
        _ hostNames: [String], macName: (String) -> String = macName, hostName: (String) -> String = hostName
    ) -> [String] {
        // As bytes, because Swift takes two spellings of an accent for equal.
        let all = Set(hostNames.map { Array($0.utf8) })
        var seen: Set<[UInt8]> = []
        return hostNames.filter { name in
            guard !isHidden(name) else { return false }
            let mac = macName(name)
            let opened = Array(hostName(mac).utf8)
            guard opened == Array(name.utf8) || !all.contains(opened) else { return false }
            return seen.insert(Array(mac.utf8)).inserted
        }
    }

    /// The last letter of `:2e` or `:2f`, in lower case, if the host name starts with one. In any case,
    /// because a disk may not tell `:2E` from `:2e`.
    static func escapeCode(_ hostName: String) -> UInt8? {
        let start = Array(hostName.utf8.prefix(3))
        guard start.count == 3, start[0] == UInt8(ascii: ":"), start[1] == UInt8(ascii: "2") else { return nil }
        let letter = start[2] | 0x20
        return letter == UInt8(ascii: "e") || letter == UInt8(ascii: "f") ? letter : nil
    }

    private static func swapSeparators(_ name: String) -> String {
        name.replacingScalars { $0 == "/" ? ":" : $0 == ":" ? "/" : $0 }
    }
}
