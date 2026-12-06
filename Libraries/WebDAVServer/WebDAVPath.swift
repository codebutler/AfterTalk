// WebDAVPath.swift
// WebDAVServer
//
// Clean path handling for WebDAV requests, including AppleDouble detection and traversal protection

import Foundation
import Utilities

/// Represents a parsed WebDAV path with AppleDouble handling
struct WebDAVPath {
    /// The original raw path as received
    let raw: String

    /// Path components
    let components: [String]

    /// Whether this path refers to an AppleDouble sidecar file (._filename)
    let isAppleDouble: Bool

    /// The filename (last component, or the real name if AppleDouble)
    let fileName: String

    /// For AppleDouble files, the real filename this sidecar is for
    let appleDoubleTarget: String?

    init(_ path: String) {
        self.raw = path

        let normalized = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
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

    /// Parse and canonicalize a raw HTTP request URI path.
    /// Splits on `/` BEFORE percent-decoding each segment, and rejects `%00`, NUL, `.`, `..`,
    /// or encoded slashes (`%2F`) that could bypass path containment or lock checks.
    static func canonicalizeURI(_ uri: String) throws -> String {
        // Strip query string and fragment
        let withoutQuery = uri.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? uri
        let rawPath = withoutQuery.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? withoutQuery

        // Reject raw NUL or percent-encoded NUL (%00)
        if rawPath.contains("\0") || rawPath.range(of: "%00", options: .caseInsensitive) != nil {
            throw WebDAVError.badRequest
        }

        let rawSegments = rawPath.split(separator: "/", omittingEmptySubsequences: true)
        var decodedSegments: [String] = []
        decodedSegments.reserveCapacity(rawSegments.count)

        for seg in rawSegments {
            let segStr = String(seg)
            guard let decoded = segStr.removingPercentEncoding else {
                throw WebDAVError.badRequest
            }
            // Reject NUL, path traversal segments, or encoded '/' within a segment
            if decoded.contains("\0") || decoded.contains("/") || decoded == "." || decoded == ".." {
                throw WebDAVError.badRequest
            }
            // Also reject AppleDouble targeting "." or ".."
            if decoded == "._." || decoded == "._.." {
                throw WebDAVError.badRequest
            }
            decodedSegments.append(decoded)
        }

        if decodedSegments.isEmpty {
            return "/"
        }
        return "/" + decodedSegments.joined(separator: "/")
    }

    /// Parent directory components (everything except the last component)
    var parentComponents: [String] {
        Array(components.dropLast())
    }

    /// Whether this is the root path
    var isRoot: Bool {
        components.isEmpty
    }

    /// The AFP path string (components joined with /)
    var afpPath: String {
        components.joined(separator: "/")
    }

    /// Components for the real file (without ._ prefix for AppleDouble)
    var realFileComponents: [String] {
        if isAppleDouble, let target = appleDoubleTarget {
            return parentComponents + [target]
        }
        return components
    }

    /// The AFP path for the real file (for AppleDouble, the file without ._ prefix)
    var realFileAFPPath: String {
        realFileComponents.joined(separator: "/")
    }

    /// The full WebDAV path for the real file (with leading slash)
    var realFilePath: String {
        "/" + realFileComponents.joined(separator: "/")
    }
}
