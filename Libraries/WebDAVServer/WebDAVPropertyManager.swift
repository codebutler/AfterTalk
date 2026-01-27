// WebDAVPropertyManager.swift
// WebDAVServer
//
// RFC 4918 compliant dead property storage

import Foundation

/// A WebDAV property name (namespace + local name)
struct WebDAVPropertyName: Hashable, Sendable {
    let namespace: String
    let localName: String

    /// DAV: namespace properties
    static let davNamespace = "DAV:"

    /// Apple WebDAV filesystem namespace for extended attributes
    static let appleNamespace = "http://www.apple.com/webdav_fs/props/"

    // Apple-specific properties for extended attributes
    static let appleDoubleHeader = WebDAVPropertyName(namespace: appleNamespace, localName: "appledoubleheader")
    static let appleFinderInfo = WebDAVPropertyName(namespace: appleNamespace, localName: "com.apple.FinderInfo")
    static let appleResourceFork = WebDAVPropertyName(namespace: appleNamespace, localName: "com.apple.ResourceFork")

    /// Check if this is an Apple extended attribute property
    var isAppleExtendedAttribute: Bool {
        namespace == Self.appleNamespace
    }

    // Standard DAV properties
    static let resourcetype = WebDAVPropertyName(namespace: davNamespace, localName: "resourcetype")
    static let getcontentlength = WebDAVPropertyName(namespace: davNamespace, localName: "getcontentlength")
    static let getcontenttype = WebDAVPropertyName(namespace: davNamespace, localName: "getcontenttype")
    static let getlastmodified = WebDAVPropertyName(namespace: davNamespace, localName: "getlastmodified")
    static let creationdate = WebDAVPropertyName(namespace: davNamespace, localName: "creationdate")
    static let displayname = WebDAVPropertyName(namespace: davNamespace, localName: "displayname")
    static let getetag = WebDAVPropertyName(namespace: davNamespace, localName: "getetag")
    static let lockdiscovery = WebDAVPropertyName(namespace: davNamespace, localName: "lockdiscovery")
    static let supportedlock = WebDAVPropertyName(namespace: davNamespace, localName: "supportedlock")

    /// All live properties that we compute (not stored)
    static let liveProperties: Set<WebDAVPropertyName> = [
        .resourcetype, .getcontentlength, .getcontenttype,
        .getlastmodified, .creationdate, .displayname, .getetag,
        .lockdiscovery, .supportedlock
    ]

    /// Protected properties that cannot be modified via PROPPATCH
    static let protectedProperties: Set<WebDAVPropertyName> = [
        .resourcetype, .getcontentlength, .getcontenttype,
        .getlastmodified, .getetag, .lockdiscovery, .supportedlock
    ]

    var isLive: Bool {
        Self.liveProperties.contains(self)
    }

    var isProtected: Bool {
        Self.protectedProperties.contains(self)
    }

    var qualifiedName: String {
        "\(namespace)\(localName)"
    }
}

/// Stores dead properties for WebDAV resources
actor WebDAVPropertyManager {
    /// Storage: path -> property name -> XML value
    private var properties: [String: [WebDAVPropertyName: String]] = [:]

    // MARK: - Property Operations

    /// Set a dead property value
    func setProperty(path: String, name: WebDAVPropertyName, value: String) throws {
        // Check if property is protected
        if name.isProtected {
            throw PropertyError.protectedProperty(name)
        }

        let normalizedPath = normalizePath(path)
        properties[normalizedPath, default: [:]][name] = value
    }

    /// Remove a dead property
    func removeProperty(path: String, name: WebDAVPropertyName) throws {
        // Check if property is protected
        if name.isProtected {
            throw PropertyError.protectedProperty(name)
        }

        let normalizedPath = normalizePath(path)

        // Check if property exists
        guard properties[normalizedPath]?[name] != nil else {
            // RFC 4918: removing non-existent property is not an error
            return
        }

        properties[normalizedPath]?.removeValue(forKey: name)
    }

    /// Get a specific dead property
    func getProperty(path: String, name: WebDAVPropertyName) -> String? {
        let normalizedPath = normalizePath(path)
        return properties[normalizedPath]?[name]
    }

    /// Get all dead properties for a path
    func getAllProperties(path: String) -> [WebDAVPropertyName: String] {
        let normalizedPath = normalizePath(path)
        return properties[normalizedPath] ?? [:]
    }

    /// Get all dead property names for a path
    func getPropertyNames(path: String) -> [WebDAVPropertyName] {
        let normalizedPath = normalizePath(path)
        guard let pathProps = properties[normalizedPath] else {
            return []
        }
        return Array(pathProps.keys)
    }

    /// Remove all properties for a path (called on DELETE)
    func removeAllProperties(path: String) {
        let normalizedPath = normalizePath(path)
        properties.removeValue(forKey: normalizedPath)
    }

    /// Copy properties from one path to another
    func copyProperties(from sourcePath: String, to destPath: String) {
        let normalizedSource = normalizePath(sourcePath)
        let normalizedDest = normalizePath(destPath)

        if let sourceProps = properties[normalizedSource] {
            properties[normalizedDest] = sourceProps
        }
    }

    /// Move properties from one path to another
    func moveProperties(from sourcePath: String, to destPath: String) {
        let normalizedSource = normalizePath(sourcePath)
        let normalizedDest = normalizePath(destPath)

        if let sourceProps = properties[normalizedSource] {
            properties[normalizedDest] = sourceProps
            properties.removeValue(forKey: normalizedSource)
        }
    }

    // MARK: - Helpers

    private func normalizePath(_ path: String) -> String {
        var normalized = path
        if !normalized.hasPrefix("/") {
            normalized = "/" + normalized
        }
        if normalized.count > 1 && normalized.hasSuffix("/") {
            normalized = String(normalized.dropLast())
        }
        return normalized
    }

    enum PropertyError: Error {
        case protectedProperty(WebDAVPropertyName)
        case notFound(WebDAVPropertyName)
    }
}

// MARK: - PROPFIND Request Parsing

/// Represents a parsed PROPFIND request
enum PropfindRequest {
    case allprop(include: [WebDAVPropertyName])
    case propname
    case prop([WebDAVPropertyName])
}

/// Simple XML parser for PROPFIND requests
struct PropfindRequestParser {
    /// Parse a PROPFIND request body
    static func parse(_ data: Data) -> PropfindRequest? {
        guard !data.isEmpty else {
            // Empty body = allprop per RFC 4918
            return .allprop(include: [])
        }

        guard let xml = String(data: data, encoding: .utf8) else {
            return nil
        }

        // Extract namespace declarations for proper prefix resolution
        let namespaces = extractNamespaceDeclarations(xml)

        // Simple pattern matching (not a full XML parser, but sufficient for WebDAV)
        let trimmed = xml.trimmingCharacters(in: .whitespacesAndNewlines)

        // Check for propname
        if trimmed.contains("<propname") || trimmed.contains(":propname") {
            return .propname
        }

        // Check for allprop
        if trimmed.contains("<allprop") || trimmed.contains(":allprop") {
            // Look for include element
            let included = parseIncludedProperties(xml, namespaces: namespaces)
            return .allprop(include: included)
        }

        // Check for prop with specific properties
        if let propContent = extractPropContent(xml) {
            let properties = parsePropertyNames(propContent, namespaces: namespaces)
            if !properties.isEmpty {
                return .prop(properties)
            }
        }

        // Default to allprop
        return .allprop(include: [])
    }

    /// Extract xmlns namespace declarations from XML
    /// Returns a dictionary mapping prefix -> namespace URI
    private static func extractNamespaceDeclarations(_ xml: String) -> [String: String] {
        var namespaces: [String: String] = [:]

        // Match xmlns:prefix="uri" declarations
        let pattern = "xmlns:([a-zA-Z_][a-zA-Z0-9_]*)\\s*=\\s*[\"']([^\"']+)[\"']"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return namespaces
        }

        let matches = regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml))
        for match in matches {
            if let prefixRange = Range(match.range(at: 1), in: xml),
               let uriRange = Range(match.range(at: 2), in: xml) {
                let prefix = String(xml[prefixRange])
                let uri = String(xml[uriRange])
                namespaces[prefix] = uri
            }
        }

        return namespaces
    }

    private static func extractPropContent(_ xml: String) -> String? {
        // Look for <prop> or <D:prop> element (not inside propname/allprop context)
        // This is simplified - a real implementation would use XMLParser

        // First, check this is a propfind with a prop element (not allprop/propname)
        if xml.contains("<allprop") || xml.contains(":allprop") ||
           xml.contains("<propname") || xml.contains(":propname") {
            return nil
        }

        // Find prop element content
        let patterns = [
            "<prop>([\\s\\S]*?)</prop>",
            "<prop [^>]*>([\\s\\S]*?)</prop>",
            "<[a-zA-Z]+:prop>([\\s\\S]*?)</[a-zA-Z]+:prop>",
            "<[a-zA-Z]+:prop [^>]*>([\\s\\S]*?)</[a-zA-Z]+:prop>"
        ]

        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
               let range = Range(match.range(at: 1), in: xml) {
                return String(xml[range])
            }
        }

        return nil
    }

    private static func parseIncludedProperties(_ xml: String, namespaces: [String: String]) -> [WebDAVPropertyName] {
        // Look for include element
        let patterns = [
            "<include>([\\s\\S]*?)</include>",
            "<[a-zA-Z]+:include>([\\s\\S]*?)</[a-zA-Z]+:include>"
        ]

        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
               let range = Range(match.range(at: 1), in: xml) {
                return parsePropertyNames(String(xml[range]), namespaces: namespaces)
            }
        }

        return []
    }

    private static func parsePropertyNames(_ content: String, namespaces: [String: String]) -> [WebDAVPropertyName] {
        var properties: [WebDAVPropertyName] = []

        // Match element tags like <getcontenttype/>, <D:getcontenttype/>, <ns:custom/>
        let pattern = "<([a-zA-Z_][a-zA-Z0-9_]*:)?([a-zA-Z_][a-zA-Z0-9_-]*)\\s*/?>|<([a-zA-Z_][a-zA-Z0-9_]*:)?([a-zA-Z_][a-zA-Z0-9_-]*)\\s*>"

        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return properties
        }

        let matches = regex.matches(in: content, range: NSRange(content.startIndex..., in: content))

        for match in matches {
            // Try to get local name from groups 2 or 4
            var localName: String?
            var prefix: String?

            if let range = Range(match.range(at: 2), in: content), !content[range].isEmpty {
                localName = String(content[range])
                if let prefixRange = Range(match.range(at: 1), in: content) {
                    prefix = String(content[prefixRange]).dropLast().description // Remove ":"
                }
            } else if let range = Range(match.range(at: 4), in: content), !content[range].isEmpty {
                localName = String(content[range])
                if let prefixRange = Range(match.range(at: 3), in: content) {
                    prefix = String(content[prefixRange]).dropLast().description
                }
            }

            if let name = localName {
                // Resolve namespace using declarations from the XML
                let namespace = resolveNamespace(prefix: prefix, localName: name, namespaces: namespaces)
                properties.append(WebDAVPropertyName(namespace: namespace, localName: name))
            }
        }

        return properties
    }

    /// Resolve a namespace prefix to its URI
    private static func resolveNamespace(prefix: String?, localName: String, namespaces: [String: String]) -> String {
        // DAV: namespace for common prefixes
        if prefix == nil || prefix == "D" || prefix == "d" {
            return "DAV:"
        }

        // Check if we have a declaration for this prefix
        if let p = prefix, let uri = namespaces[p] {
            return uri
        }

        // Apple extended attributes use the webdav_fs/props namespace
        if localName.hasPrefix("com.apple.") {
            return WebDAVPropertyName.appleNamespace
        }

        // Fallback to custom namespace
        return "custom:"
    }
}

// MARK: - PROPPATCH Request Parsing

/// Represents a PROPPATCH instruction
enum ProppatchInstruction {
    case set(name: WebDAVPropertyName, value: String)
    case remove(name: WebDAVPropertyName)
}

/// Simple XML parser for PROPPATCH requests
struct ProppatchRequestParser {
    /// Parse a PROPPATCH request body
    static func parse(_ data: Data) -> [ProppatchInstruction]? {
        guard !data.isEmpty,
              let xml = String(data: data, encoding: .utf8) else {
            return nil
        }

        // Extract namespace declarations from the full XML
        let namespaces = extractNamespaceDeclarations(xml)

        var instructions: [ProppatchInstruction] = []

        // Parse set instructions
        let setPattern = "<set[^>]*>[\\s\\S]*?<prop[^>]*>([\\s\\S]*?)</prop>[\\s\\S]*?</set>|<[a-zA-Z]+:set[^>]*>[\\s\\S]*?<[a-zA-Z]+:prop[^>]*>([\\s\\S]*?)</[a-zA-Z]+:prop>[\\s\\S]*?</[a-zA-Z]+:set>"
        if let regex = try? NSRegularExpression(pattern: setPattern, options: .caseInsensitive) {
            let matches = regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml))
            for match in matches {
                var propContent: String?
                if let range = Range(match.range(at: 1), in: xml), !xml[range].isEmpty {
                    propContent = String(xml[range])
                } else if let range = Range(match.range(at: 2), in: xml), !xml[range].isEmpty {
                    propContent = String(xml[range])
                }

                if let content = propContent {
                    let props = parsePropertiesWithValues(content, namespaces: namespaces)
                    for (name, value) in props {
                        instructions.append(.set(name: name, value: value))
                    }
                }
            }
        }

        // Parse remove instructions
        let removePattern = "<remove[^>]*>[\\s\\S]*?<prop[^>]*>([\\s\\S]*?)</prop>[\\s\\S]*?</remove>|<[a-zA-Z]+:remove[^>]*>[\\s\\S]*?<[a-zA-Z]+:prop[^>]*>([\\s\\S]*?)</[a-zA-Z]+:prop>[\\s\\S]*?</[a-zA-Z]+:remove>"
        if let regex = try? NSRegularExpression(pattern: removePattern, options: .caseInsensitive) {
            let matches = regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml))
            for match in matches {
                var propContent: String?
                if let range = Range(match.range(at: 1), in: xml), !xml[range].isEmpty {
                    propContent = String(xml[range])
                } else if let range = Range(match.range(at: 2), in: xml), !xml[range].isEmpty {
                    propContent = String(xml[range])
                }

                if let content = propContent {
                    let names = parsePropertyNamesOnly(content, namespaces: namespaces)
                    for name in names {
                        instructions.append(.remove(name: name))
                    }
                }
            }
        }

        return instructions.isEmpty ? nil : instructions
    }

    /// Extract xmlns namespace declarations from XML
    /// Returns a dictionary mapping prefix -> namespace URI
    private static func extractNamespaceDeclarations(_ xml: String) -> [String: String] {
        var namespaces: [String: String] = [:]

        // Match xmlns:prefix="uri" declarations
        let pattern = "xmlns:([a-zA-Z_][a-zA-Z0-9_]*)\\s*=\\s*[\"']([^\"']+)[\"']"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return namespaces
        }

        let matches = regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml))
        for match in matches {
            if let prefixRange = Range(match.range(at: 1), in: xml),
               let uriRange = Range(match.range(at: 2), in: xml) {
                let prefix = String(xml[prefixRange])
                let uri = String(xml[uriRange])
                namespaces[prefix] = uri
            }
        }

        return namespaces
    }

    private static func parsePropertiesWithValues(_ content: String, namespaces: [String: String]) -> [(WebDAVPropertyName, String)] {
        var result: [(WebDAVPropertyName, String)] = []

        // Match elements with content or self-closing
        // Note: Allow dots in local names for Apple extended attributes (e.g., com.apple.FinderInfo)
        let pattern = "<([a-zA-Z_][a-zA-Z0-9_]*:)?([a-zA-Z_][a-zA-Z0-9_.-]*)\\s*>([\\s\\S]*?)</\\1?\\2>|<([a-zA-Z_][a-zA-Z0-9_]*:)?([a-zA-Z_][a-zA-Z0-9_.-]*)\\s*/>"

        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return result
        }

        let matches = regex.matches(in: content, range: NSRange(content.startIndex..., in: content))

        for match in matches {
            var localName: String?
            var prefix: String?
            var value = ""

            // Non-self-closing with content
            if let range = Range(match.range(at: 2), in: content), !content[range].isEmpty {
                localName = String(content[range])
                if let prefixRange = Range(match.range(at: 1), in: content), !content[prefixRange].isEmpty {
                    prefix = String(content[prefixRange].dropLast())
                }
                if let valueRange = Range(match.range(at: 3), in: content) {
                    value = String(content[valueRange])
                }
            }
            // Self-closing
            else if let range = Range(match.range(at: 5), in: content), !content[range].isEmpty {
                localName = String(content[range])
                if let prefixRange = Range(match.range(at: 4), in: content), !content[prefixRange].isEmpty {
                    prefix = String(content[prefixRange].dropLast())
                }
                value = ""
            }

            if let name = localName {
                let namespace = resolveNamespace(prefix: prefix, localName: name, namespaces: namespaces)
                result.append((WebDAVPropertyName(namespace: namespace, localName: name), value))
            }
        }

        return result
    }

    private static func parsePropertyNamesOnly(_ content: String, namespaces: [String: String]) -> [WebDAVPropertyName] {
        var result: [WebDAVPropertyName] = []

        // Allow dots in local names for Apple extended attributes
        let pattern = "<([a-zA-Z_][a-zA-Z0-9_]*:)?([a-zA-Z_][a-zA-Z0-9_.-]*)"

        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return result
        }

        let matches = regex.matches(in: content, range: NSRange(content.startIndex..., in: content))

        for match in matches {
            if let range = Range(match.range(at: 2), in: content) {
                let localName = String(content[range])
                var prefix: String?
                if let prefixRange = Range(match.range(at: 1), in: content), !content[prefixRange].isEmpty {
                    prefix = String(content[prefixRange].dropLast())
                }
                let namespace = resolveNamespace(prefix: prefix, localName: localName, namespaces: namespaces)
                result.append(WebDAVPropertyName(namespace: namespace, localName: localName))
            }
        }

        return result
    }

    /// Resolve a namespace prefix to its URI
    private static func resolveNamespace(prefix: String?, localName: String, namespaces: [String: String]) -> String {
        // DAV: namespace for common prefixes
        if prefix == nil || prefix == "D" || prefix == "d" {
            return "DAV:"
        }

        // Check if we have a declaration for this prefix
        if let p = prefix, let uri = namespaces[p] {
            return uri
        }

        // Apple extended attributes use the webdav_fs/props namespace
        if localName.hasPrefix("com.apple.") {
            return WebDAVPropertyName.appleNamespace
        }

        // Fallback to custom namespace
        return "custom:"
    }
}

// MARK: - LOCK Request Parsing

/// Parsed LOCK request info
struct LockRequestInfo {
    let scope: WebDAVLock.LockScope
    let type: WebDAVLock.LockType
    let owner: String?
}

/// Simple XML parser for LOCK requests
struct LockRequestParser {
    static func parse(_ data: Data) -> LockRequestInfo? {
        guard !data.isEmpty,
              let xml = String(data: data, encoding: .utf8) else {
            return nil
        }

        // Default values
        var scope: WebDAVLock.LockScope = .exclusive
        var owner: String?

        // Check for shared scope
        if xml.contains("<shared") || xml.contains(":shared") {
            scope = .shared
        }

        // Extract owner
        let ownerPatterns = [
            "<owner>([\\s\\S]*?)</owner>",
            "<[a-zA-Z]+:owner>([\\s\\S]*?)</[a-zA-Z]+:owner>"
        ]

        for pattern in ownerPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
               let range = Range(match.range(at: 1), in: xml) {
                owner = String(xml[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        return LockRequestInfo(scope: scope, type: .write, owner: owner)
    }
}
