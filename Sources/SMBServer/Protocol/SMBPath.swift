import Foundation

/// Represents a normalized SMB file path with proper component handling.
///
/// SMB uses backslash (\) as path separator. Classic Mac filenames can contain
/// forward slashes (/), so we must split only on backslash, never on forward slash.
///
/// Classic Mac uses colon (:) as path separator, but colons are handled separately
/// for stream notation (e.g., `file:AFP_Resource:$DATA`) and sanitized when
/// encoding filenames to MacRoman.
public struct SMBPath: Hashable, Sendable, CustomStringConvertible {
    /// Path components (each is a filename, may contain `/`)
    public let components: [String]

    /// Stream name if this is a stream path (e.g., "AFP_Resource")
    public let streamName: String?

    /// Initialize from raw SMB path string
    /// - Parameter rawPath: Path as received from SMB client (may have backslashes)
    public init(_ rawPath: String) {
        // First, extract stream if present (e.g., "file:AFP_Resource:$DATA")
        let (pathPart, stream) = SMBPath.parseStream(rawPath)
        self.streamName = stream

        // Trim leading/trailing path separators
        let trimmed = pathPart.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))

        // Split ONLY on backslash (SMB separator)
        // Forward slashes are valid in Classic Mac filenames
        if trimmed.isEmpty {
            self.components = []
        } else {
            self.components = trimmed.split(separator: "\\", omittingEmptySubsequences: true)
                .map(String.init)
        }
    }

    /// Initialize from components directly
    public init(components: [String], streamName: String? = nil) {
        self.components = components
        self.streamName = streamName
    }

    /// True if this is the root path (no components)
    public var isRoot: Bool { components.isEmpty }

    /// The final component (filename), or empty string for root
    public var filename: String { components.last ?? "" }

    /// Parent path (all but last component)
    public var parent: SMBPath {
        SMBPath(components: Array(components.dropLast()), streamName: nil)
    }

    /// Path with stream removed
    public var withoutStream: SMBPath {
        SMBPath(components: components, streamName: nil)
    }

    /// String representation using forward slashes (for cache keys, logging)
    public var description: String {
        let path = components.joined(separator: "/")
        if let stream = streamName {
            return "\(path):\(stream)"
        }
        return path
    }

    /// String for cache keys (consistent format)
    public var cacheKey: String {
        components.joined(separator: "/")
    }

    /// Append a component
    public func appending(_ component: String) -> SMBPath {
        SMBPath(components: components + [component], streamName: streamName)
    }

    // MARK: - Private

    /// Parse stream notation: "file:stream:$DATA" -> ("file", "stream")
    private static func parseStream(_ path: String) -> (path: String, stream: String?) {
        guard let colonIndex = path.firstIndex(of: ":") else {
            return (path, nil)
        }

        let basePath = String(path[..<colonIndex])
        var streamPart = String(path[path.index(after: colonIndex)...])

        // Remove :$DATA suffix if present
        if streamPart.hasSuffix(":$DATA") {
            streamPart = String(streamPart.dropLast(6))
        }

        guard !streamPart.isEmpty else {
            return (basePath, nil)
        }

        // Normalize common stream names
        switch streamPart.lowercased() {
        case "afp_resource", "com.apple.resourcefork":
            return (basePath, "AFP_Resource")
        case "afp_afpinfo", "com.apple.finderinfo":
            return (basePath, "AFP_AfpInfo")
        default:
            return (basePath, streamPart)
        }
    }
}

// MARK: - ExpressibleByStringLiteral

extension SMBPath: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self.init(value)
    }
}
