// ClassicMacPath.swift
// Utilities
//
// Path utilities for Classic Mac file handling, including AppleDouble detection

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Utilities for handling Classic Mac file paths and AppleDouble sidecar files
public enum ClassicMacPath {
    /// Check if a filename represents an AppleDouble sidecar file (._*)
    /// Rejects bare "._", "._.", and "._.."
    /// - Parameter path: The filename to check (can include path separators)
    /// - Returns: true if the filename is a valid AppleDouble sidecar name
    public static func isAppleDouble(_ path: String) -> Bool {
        let filename = extractFilename(from: path)
        guard filename.hasPrefix("._") && filename.count > 2 else { return false }
        let target = filename.dropFirst(2)
        return target != "." && target != ".."
    }

    /// Extract the base filename from an AppleDouble path
    /// e.g., "folder/._file.txt" -> "folder/file.txt"
    /// - Parameter path: The AppleDouble path
    /// - Returns: The corresponding base file path
    public static func basePathFromAppleDouble(_ path: String) -> String {
        let hasLeadingSlash = path.hasPrefix("/")
        let trimmedTrailing = String(path.drop(while: { $0 == "/" }).reversed().drop(while: { $0 == "/" }).reversed())
        guard !trimmedTrailing.isEmpty else { return path }

        let components = trimmedTrailing.split(separator: "/").map(String.init)
        guard let lastComponent = components.last,
              isAppleDouble(lastComponent) else {
            return path
        }
        let baseName = String(lastComponent.dropFirst(2))  // Remove "._" prefix
        let prefix = hasLeadingSlash ? "/" : ""
        if components.count == 1 {
            return prefix + baseName
        }
        return prefix + components.dropLast().joined(separator: "/") + "/" + baseName
    }

    /// Get the AppleDouble filename for a base filename
    /// e.g., "file.txt" -> "._file.txt"
    /// - Parameter filename: The base filename
    /// - Returns: The corresponding AppleDouble filename
    public static func appleDoubleFilename(for filename: String) -> String {
        return "._" + filename
    }

    /// Extract just the filename from a path
    /// - Parameter path: The full path
    /// - Returns: The last component (filename)
    public static func extractFilename(from path: String) -> String {
        return path.split(separator: "/").last.map(String.init) ?? path
    }

    /// Check if a file has Classic Mac metadata worth synthesizing
    /// - Parameters:
    ///   - finderInfo: The FinderInfo data (32 bytes), or nil
    ///   - resourceForkLength: The length of the resource fork
    /// - Returns: true if there is non-empty FinderInfo or a resource fork
    public static func hasMetadata(finderInfo: Data?, resourceForkLength: Int64) -> Bool {
        let hasFinderInfo = finderInfo != nil && !finderInfo!.allSatisfy { $0 == 0 }
        let hasResourceFork = resourceForkLength > 0
        return hasFinderInfo || hasResourceFork
    }

    /// Sanitize filename by removing control characters (0x00-0x1F, 0x7F)
    /// HFS sometimes embeds invisible sort-order characters
    /// - Parameter name: The filename to sanitize
    /// - Returns: The filename with control characters removed
    public static func sanitizeFilename(_ name: String) -> String {
        name.filter { char in
            guard let scalar = char.unicodeScalars.first else { return true }
            let value = scalar.value
            return value >= 0x20 && value != 0x7F
        }
    }
}

/// Represents a parsed path with AppleDouble detection
public struct ParsedClassicPath: Sendable {
    /// The original path
    public let rawPath: String

    /// Path components
    public let components: [String]

    /// Whether this path refers to an AppleDouble sidecar file (._filename)
    public let isAppleDouble: Bool

    /// For AppleDouble files, the target filename (without ._ prefix)
    public let appleDoubleTarget: String?

    /// The filename (last component)
    public let fileName: String

    public init(_ path: String) {
        self.rawPath = path

        // Normalize path - strip NULs and leading/trailing slashes
        let cleaned = String(path.filter { $0 != "\0" })
        let normalized = String(cleaned.drop(while: { $0 == "/" }).reversed().drop(while: { $0 == "/" }).reversed())
        self.components = normalized.isEmpty ? [] : normalized.split(separator: "/").map(String.init)

        let lastComponent = components.last ?? ""
        if ClassicMacPath.isAppleDouble(lastComponent) {
            self.isAppleDouble = true
            let target = String(lastComponent.dropFirst(2))
            self.appleDoubleTarget = target
            self.fileName = target
        } else {
            self.isAppleDouble = false
            self.appleDoubleTarget = nil
            self.fileName = lastComponent
        }
    }

    /// Failable initializer that rejects path traversal (".", ".."), NUL bytes, and Classic Mac "::" traversal
    public init?(validating path: String) {
        guard !path.contains("\0") else { return nil }
        let parsed = ParsedClassicPath(path)
        for comp in parsed.components {
            if comp == "." || comp == ".." || comp.contains(":") {
                return nil
            }
        }
        self = parsed
    }

    /// Parent directory components (everything except the last component)
    public var parentComponents: [String] {
        Array(components.dropLast())
    }

    /// Whether this is the root path
    public var isRoot: Bool {
        components.isEmpty
    }

    /// Path string with forward slash separator
    public var normalizedPath: String {
        components.joined(separator: "/")
    }

    /// Components for the real file (without ._ prefix for AppleDouble)
    /// For AppleDouble paths like "folder/._file", returns ["folder", "file"]
    public var realFileComponents: [String] {
        if isAppleDouble, let target = appleDoubleTarget {
            return parentComponents + [target]
        }
        return components
    }

    /// The path for the real file (for AppleDouble, the file without ._ prefix)
    public var realFilePath: String {
        realFileComponents.joined(separator: "/")
    }
}
