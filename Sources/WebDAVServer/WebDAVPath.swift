// WebDAVPath.swift
// WebDAVServer
//
// Clean path handling for WebDAV requests, including AppleDouble detection

import Foundation

/// Represents a parsed WebDAV path with AppleDouble handling
struct WebDAVPath {
    /// The original raw path as received
    let raw: String

    /// Path components (excluding base path prefix)
    let components: [String]

    /// Whether this path refers to an AppleDouble sidecar file (._filename)
    let isAppleDouble: Bool

    /// The filename (last component, or the real name if AppleDouble)
    let fileName: String

    /// For AppleDouble files, the real filename this sidecar is for
    let appleDoubleTarget: String?

    init(_ path: String, basePath: String) {
        self.raw = path

        // Strip base path prefix
        var normalized = path
        let cleanBasePath = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
        if normalized.hasPrefix(cleanBasePath) {
            normalized = String(normalized.dropFirst(cleanBasePath.count))
        }

        // Strip leading/trailing slashes
        normalized = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        self.components = normalized.isEmpty ? [] : normalized.split(separator: "/").map(String.init)

        let lastComponent = components.last ?? ""
        if lastComponent.hasPrefix("._") && lastComponent.count > 2 {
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
    /// For AppleDouble paths like "folder/._file", returns "folder/file"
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
}
