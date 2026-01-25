// AFPPath.swift
// ClassicShareCLI
//
// Represents a normalized AFP file path with proper component handling.

import Foundation

/// Represents a normalized AFP file path for user input.
///
/// AFP internally uses null bytes as path separators, but user-facing paths
/// use forward slashes. This struct normalizes user input by:
/// - Trimming trailing slashes (so "dir/" becomes "dir")
/// - Splitting into components for multi-level paths
/// - Handling relative paths (from current directory)
public struct AFPPath: Hashable, Sendable, CustomStringConvertible {
    /// Path components (each is a filename)
    public let components: [String]

    /// Initialize from raw user path string
    /// - Parameter rawPath: Path as entered by user (may have trailing slashes)
    public init(_ rawPath: String) {
        // Trim leading/trailing slashes
        let trimmed = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        if trimmed.isEmpty {
            self.components = []
        } else {
            // Split on forward slash (user separator)
            self.components = trimmed.split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
        }
    }

    /// Initialize from components directly
    public init(components: [String]) {
        self.components = components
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
        string.replacingOccurrences(of: "/", with: ":")
    }

    /// Parent path (all but last component)
    public var parent: AFPPath {
        AFPPath(components: Array(components.dropLast()))
    }

    /// The normalized string (components joined by "/", no trailing slash)
    public var string: String {
        components.joined(separator: "/")
    }

    /// String representation (same as string property)
    public var description: String { string }

    /// Append a component
    public func appending(_ component: String) -> AFPPath {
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
