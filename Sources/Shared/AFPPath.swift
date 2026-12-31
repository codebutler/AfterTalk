// AFPPath.swift
// Utilities
//
// Represents a normalized AFP file path with proper component handling.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Represents a normalized AFP file path for user input.
///
/// AFP internally uses null bytes as path separators, but user-facing paths
/// use forward slashes. This struct normalizes user input by:
/// - Trimming trailing slashes (so "dir/" becomes "dir")
/// - Splitting into components for multi-level paths
/// - Reading ":" as a "/" inside a name (see ``names(inTyped:)``)
/// - Removing "." components (current directory)
/// - Collapsing "dir/.." sequences where possible
/// - Preserving leading ".." components (need base path context to resolve)
public struct AFPPath: Hashable, Sendable, CustomStringConvertible {
    /// Path components (each is a filename, may include leading ".." components)
    public let components: [String]

    /// Whether this path is absolute (started with "/")
    public let isAbsolute: Bool

    /// Initialize from raw user path string
    /// - Parameter rawPath: Path as entered by user (may have trailing slashes)
    public init(_ rawPath: String) {
        // Strip NUL bytes (AFP wire path separator) to prevent path-separator injection
        let sanitized = String(rawPath.filter { $0 != "\0" })

        // Check if path is absolute before trimming
        let abs = sanitized.hasPrefix("/")
        self.isAbsolute = abs

        // Trim leading/trailing slashes
        let trimmed = String(sanitized.drop { $0 == "/" }.reversed().drop { $0 == "/" }.reversed())

        if trimmed.isEmpty {
            self.components = []
        } else {
            self.components = Self.normalize(Self.names(inTyped: trimmed), clampAtRoot: abs)
        }
    }

    // MARK: - Typed Form

    /// The names in a typed path. "/" separates them and ":" stands for a "/" inside one, so
    /// `Reports/May 1:2` is the item `May 1/2` in the folder `Reports`.
    ///
    /// A Mac name may contain "/" but never ":", the Mac's own separator (*Inside Macintosh: Files*,
    /// Ch. 1, "Names"), so ":" is free to stand for it. macOS shows such names in Terminal the
    /// same way, and downloaded files get them on disk (``localName``).
    public static func names(inTyped path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map { swapSeparators(String($0)) }
    }

    /// The names in a path that is written either way: with "/" as in ``names(inTyped:)``, or as an HFS
    /// path with ":" (`Macintosh HD:System Folder:Finder`). The volume's name may come first.
    ///
    /// A path is an HFS path when it starts with the volume's name and ":", or has a ":" but no "/".
    public static func names(inSlashOrColonPath rawPath: String, volumeName: String? = nil) -> [String] {
        let trimmed = String(rawPath.drop(while: \.isWhitespace).reversed().drop(while: \.isWhitespace).reversed())
        if trimmed.isEmpty || trimmed == "/" || trimmed == ":" || trimmed == "." {
            return []
        }

        let colonParts = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let startsWithVolume = colonParts.count > 1
            && volumeName.map { isSameName(colonParts[0], $0) } ?? false
        var names: [String]
        if startsWithVolume || (!trimmed.contains("/") && colonParts.count > 1) {
            names = colonParts.dropFirst(startsWithVolume ? 1 : 0).filter { !$0.isEmpty }
        } else {
            names = Self.names(inTyped: trimmed)
            if trimmed.hasPrefix("/"), let volumeName, let first = names.first,
               isSameName(first, volumeName) {
                names.removeFirst()
            }
        }
        return names.filter { $0 != "." }
    }

    /// Mac file and volume names ignore case (*Inside Macintosh: Files*, Ch. 1). Written without
    /// `caseInsensitiveCompare`, which the browser build does not have.
    private static func isSameName(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }

    /// `name` as written in a typed path: the inverse of ``names(inTyped:)`` for one name.
    public static func typed(_ name: String) -> String { swapSeparators(name) }

    private static func swapSeparators(_ name: String) -> String {
        String(name.map { $0 == "/" ? ":" : $0 == ":" ? "/" : $0 })
    }

    /// Initialize from the exact names (applies normalization)
    public init(components: [String], isAbsolute: Bool = false) {
        let cleaned = components.map { String($0.filter { $0 != "\0" }) }
        self.isAbsolute = isAbsolute
        self.components = Self.normalize(cleaned, clampAtRoot: isAbsolute)
    }

    /// Initialize from pre-normalized components (no normalization applied)
    private init(normalizedComponents: [String], isAbsolute: Bool = false) {
        self.components = normalizedComponents
        self.isAbsolute = isAbsolute
    }

    /// Normalize path components by removing "." and collapsing "dir/.." where possible
    private static func normalize(_ components: [String], clampAtRoot: Bool = false) -> [String] {
        var result: [String] = []

        for component in components {
            if component.isEmpty || component == "." {
                // Skip empty and current directory markers
                continue
            } else if component == ".." {
                // Go up: pop if we have a real directory, otherwise keep ".." (unless clamped at root)
                if let last = result.last, last != ".." {
                    result.removeLast()
                } else if !clampAtRoot {
                    // Leading ".." or consecutive ".." in a relative path - keep it
                    result.append(component)
                }
            } else {
                result.append(component)
            }
        }

        return result
    }

    /// True if this is empty (current directory or root)
    public var isEmpty: Bool { components.isEmpty }

    /// True if this is a single component (no subdirectories)
    public var isSingleComponent: Bool { components.count == 1 }

    /// The final component (filename), or empty string if empty
    public var filename: String { components.last ?? "" }

    /// Convert final filename component to a safe local filesystem name
    /// Swaps Classic Mac "/" <-> ":" on the filename component only
    public var localName: String {
        Self.swapSeparators(filename)
    }

    /// Parent path (all but last component)
    public var parent: AFPPath {
        AFPPath(normalizedComponents: Array(components.dropLast()), isAbsolute: isAbsolute)
    }

    /// Number of leading ".." components (parent directory references that need context to resolve)
    public var leadingParentCount: Int {
        components.prefix(while: { $0 == ".." }).count
    }

    /// True if this path has leading ".." components that need a base path to resolve
    public var needsBaseToResolve: Bool {
        leadingParentCount > 0
    }

    /// Components after any leading ".." references
    public var componentsAfterParentRefs: [String] {
        Array(components.dropFirst(leadingParentCount))
    }

    /// Resolve this path against a base path.
    ///
    /// - If `self.isAbsolute`, returns `self` unchanged (already clamped at root).
    /// - Otherwise applies `self.components` onto `base`, preserving `base.isAbsolute`
    ///   and not popping leading `".."` from a relative `base`.
    public func resolved(against base: AFPPath) -> AFPPath {
        if self.isAbsolute {
            return self
        }

        var result = base.components

        // Apply each component
        for component in components {
            if component == ".." {
                if let last = result.last, last != ".." {
                    result.removeLast()
                } else if !base.isAbsolute {
                    // Relative base at top - preserve extra ".."
                    // Note: if base represents volume root (empty relative path in CLI), clamp when base is empty & relative?
                    // Wait: for volume-relative bases like AFPPath("a/b"), popping past root stops at volume root (empty).
                }
            } else {
                result.append(component)
            }
        }

        return AFPPath(normalizedComponents: result, isAbsolute: base.isAbsolute)
    }

    /// The normalized path as it would be typed (prefixed with "/" when absolute, no trailing slash)
    public var string: String {
        let joined = components.map(Self.typed).joined(separator: "/")
        return isAbsolute ? "/" + joined : joined
    }

    /// String representation (same as string property)
    public var description: String { string }

    /// Append a component (preserving isAbsolute)
    public func appending(_ component: String) -> AFPPath {
        AFPPath(components: components + [component], isAbsolute: isAbsolute)
    }

    /// Normalize an optional path string.
    /// Returns nil if input is nil, otherwise returns the normalized path.
    public static func normalize(_ path: String?) -> String? {
        path.map { AFPPath($0).string }
    }

    /// Normalize a path string.
    public static func normalize(_ path: String) -> String {
        AFPPath(path).string
    }
}

// MARK: - ExpressibleByStringLiteral

extension AFPPath: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self.init(value)
    }
}
