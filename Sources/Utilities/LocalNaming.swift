// LocalNaming.swift
// Utilities

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Names for files created on this computer.
public enum LocalNaming {
    /// `name`, or "stem 2.ext", "stem 3.ext", ... when `exists` reports that the name is taken.
    public static func uniqueName(for name: String, exists: (String) -> Bool) -> String {
        guard exists(name) else { return name }
        // A dot at the start hides a file, and one at the end is part of the name.
        let dot = name.lastIndex(of: ".").flatMap { $0 > name.startIndex && name.index(after: $0) < name.endIndex ? $0 : nil }
        let (stem, ending) = (name[..<(dot ?? name.endIndex)], dot.map { name[$0...] } ?? "")
        var n = 2
        while true {
            let candidate = "\(stem) \(n)\(ending)"
            if !exists(candidate) { return candidate }
            n += 1
        }
    }

    /// `uniqueName(for:exists:)` against the contents of `directory`, broken links included.
    ///
    /// Pass `withMetadata` when the caller then stores Mac metadata with the file. Off macOS that
    /// writes an AppleDouble companion (`._<name>`, RFC 1740 Appendix B), so a name whose companion
    /// exists is taken too. A plain copy must not ask for this: a companion copied just before its
    /// main file would push that file to another name.
    public static func uniqueName(for name: String, in directory: URL, withMetadata: Bool = false) -> String {
        func exists(_ url: URL) -> Bool {
            (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
                || FileManager.default.fileExists(atPath: url.path)
        }
        return uniqueName(for: name) { candidate in
            let url = directory.appendingPathComponent(candidate)
            #if os(macOS)
            return exists(url)
            #else
            return exists(url) || (withMetadata && exists(directory.appendingPathComponent("._" + candidate)))
            #endif
        }
    }
}
