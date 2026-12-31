// SymbolicLinks.swift
// Utilities
//
// The real location of a path of which the end may not exist yet, for checks that keep file access
// inside a set of folders.

#if !os(WASI)

public import Foundation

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
