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
        // Check if path is absolute before trimming
        self.isAbsolute = rawPath.hasPrefix("/")

        // Trim leading/trailing slashes
        let trimmed = String(rawPath.drop { $0 == "/" }.reversed().drop { $0 == "/" }.reversed())

        if trimmed.isEmpty {
            self.components = []
        } else {
            // Split on forward slash (user separator)
            let rawComponents = trimmed.split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            self.components = Self.normalize(rawComponents)
        }
    }

    /// Initialize from components directly (applies normalization, treated as relative)
    public init(components: [String]) {
        self.components = Self.normalize(components)
        self.isAbsolute = false
    }

    /// Initialize from pre-normalized components (no normalization applied)
    private init(normalizedComponents: [String], isAbsolute: Bool = false) {
        self.components = normalizedComponents
        self.isAbsolute = isAbsolute
    }

    /// Normalize path components by removing "." and collapsing "dir/.." where possible
    private static func normalize(_ components: [String]) -> [String] {
        var result: [String] = []

        for component in components {
            if component == "." {
                // Skip current directory markers
                continue
            } else if component == ".." {
                // Go up: pop if we have a real directory, otherwise keep the ".."
                if let last = result.last, last != ".." {
                    result.removeLast()
                } else {
                    // Leading ".." or consecutive ".." - keep it
                    result.append(component)
                }
            } else {
                result.append(component)
            }
        }

        return result
    }

    /// True if this is empty (current directory)
    public var isEmpty: Bool { components.isEmpty }

    /// True if this is a single component (no subdirectories)
    public var isSingleComponent: Bool { components.count == 1 }

    /// The final component (filename), or empty string if empty
    public var filename: String { components.last ?? "" }

    /// Convert to local filesystem name (Mac uses "/" in names, macOS uses ":")
    /// This swaps "/" and ":" for use in local file paths
    public var localName: String {
        string.replacing("/", with: ":")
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
    /// For paths with leading ".." components, this applies them to the base path.
    /// For example, `AFPPath("../../foo").resolved(against: AFPPath("a/b/c"))` returns `AFPPath("a/foo")`
    ///
    /// - Parameter base: The base path (e.g., current directory path)
    /// - Returns: Resolved path with no remaining ".." components
    public func resolved(against base: AFPPath) -> AFPPath {
        var result = base.components

        // Apply each component
        for component in components {
            if component == ".." {
                if !result.isEmpty {
                    result.removeLast()
                }
                // If result is empty, we're at root - just ignore extra ".."
            } else {
                result.append(component)
            }
        }

        return AFPPath(normalizedComponents: result)
    }

    /// The normalized string (components joined by "/", no trailing slash)
    public var string: String {
        components.joined(separator: "/")
    }

    /// String representation (same as string property)
    public var description: String { string }

    /// Append a component
    public func appending(_ component: String) -> AFPPath {
        // Use public init to get normalization (in case component is ".." or ".")
        AFPPath(components: components + [component])
    }

    /// For single-component paths, returns that component.
    /// For multi-component paths, returns the joined string.
    /// This is useful when passing to AFP commands that expect a simple name or path.
    public var asAFPPathString: String {
        if components.isEmpty {
            return ""
        }
        // AFP uses null bytes internally, but for the CLI we pass the normalized string
        return string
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
