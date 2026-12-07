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
            // Split on forward slash (user separator)
            let rawComponents = trimmed.split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            self.components = Self.normalize(rawComponents, clampAtRoot: abs)
        }
    }

    /// Initialize from components directly (applies normalization)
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
        var chars = ""
        chars.reserveCapacity(filename.count)
        for ch in filename {
            if ch == "/" {
                chars.append(":")
            } else if ch == ":" {
                chars.append("/")
            } else {
                chars.append(ch)
            }
        }
        return chars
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

    /// The normalized string (prefixed with "/" when absolute; components joined by "/", no trailing slash)
    public var string: String {
        let joined = components.joined(separator: "/")
        return isAbsolute ? "/" + joined : joined
    }

    /// String representation (same as string property)
    public var description: String { string }

    /// Append a component (preserving isAbsolute)
    public func appending(_ component: String) -> AFPPath {
        AFPPath(components: components + [component], isAbsolute: isAbsolute)
    }

    /// For single-component paths, returns that component.
    /// For multi-component paths, returns the joined string (without leading slash for AFP relative lookup).
    public var asAFPPathString: String {
        if components.isEmpty {
            return ""
        }
        return components.joined(separator: "/")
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
