// SymbolicLinks.swift
// Utilities
//
// The real location of a path of which the end may not exist yet, for checks that keep file access
// inside a set of folders.

#if !os(WASI)

public import Foundation

/// Compares paths whose symbolic links are resolved.
public enum HostPath {
    /// Whether `path` is the file or folder `root`, or lies below it. For checks that keep something
    /// out of reach: where the default file system ignores case, so does this.
    public static func isPath(_ path: String, in root: String) -> Bool {
        #if os(macOS)
        isPath(path, in: root, ignoringCase: true)
        #else
        isPath(path, in: root, ignoringCase: false)
        #endif
    }

    /// The same with or without regard to upper and lower case.
    public static func isPath(_ path: String, in root: String, ignoringCase: Bool) -> Bool {
        let root = ignoringCase ? root.lowercased() : root, path = ignoringCase ? path.lowercased() : path
        return path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}

public extension URL {
    /// The path with the symbolic links in its longest existing part resolved, so that a file yet to
    /// be created is judged by the real location of its folder. Foundation alone resolves nothing on
    /// Linux when the end of the path does not exist.
    ///
    /// A link whose target does not exist is returned itself, without what follows it in the path.
    /// Refuse it (``isSymbolicLinkItself``): writing to it would create the target, wherever that is.
    var resolvingExistingSymlinks: URL {
        var existing = standardizedFileURL
        var missing: [String] = []
        // `attributesOfItem` does not follow a final link, so a dangling link counts as existing.
        while existing.path != "/", (try? FileManager.default.attributesOfItem(atPath: existing.path)) == nil {
            missing.append(existing.lastPathComponent)
            existing.deleteLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath()
        if resolved.isSymbolicLinkItself { return resolved }
        for name in missing.reversed() { resolved.appendPathComponent(name) }
        return resolved.standardizedFileURL
    }

    /// Whether the last component of the path is a symbolic link.
    var isSymbolicLinkItself: Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }
}

#endif
