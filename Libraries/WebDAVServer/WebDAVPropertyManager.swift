// WebDAVPropertyManager.swift
// WebDAVServer
//
// RFC 4918 compliant dead property storage and safe XMLParser-based request parsing (XXE-disabled)

import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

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

/// Stores dead properties for WebDAV resources with bounded capacity and snapshot rollback
actor WebDAVPropertyManager {
    private var properties: [String: [WebDAVPropertyName: String]] = [:]
    private let maxResources: Int
    private let maxPropertiesPerResource: Int

    init(maxResources: Int = 10_000, maxPropertiesPerResource: Int = 128) {
        self.maxResources = max(1, maxResources)
        self.maxPropertiesPerResource = max(1, maxPropertiesPerResource)
    }

    // MARK: - Property Operations

    func setProperty(path: String, name: WebDAVPropertyName, value: String) throws {
        if name.isProtected {
            throw PropertyError.protectedProperty(name)
        }

        let normalizedPath = normalizePath(path)
        if properties[normalizedPath] == nil && properties.count >= maxResources {
            throw PropertyError.capacityExceeded
        }
        var resourceProps = properties[normalizedPath] ?? [:]
        if resourceProps[name] == nil && resourceProps.count >= maxPropertiesPerResource {
            throw PropertyError.capacityExceeded
        }
        resourceProps[name] = value
        properties[normalizedPath] = resourceProps
    }

    func removeProperty(path: String, name: WebDAVPropertyName) throws {
        if name.isProtected {
            throw PropertyError.protectedProperty(name)
        }

        let normalizedPath = normalizePath(path)
        guard properties[normalizedPath]?[name] != nil else {
            return
        }
        properties[normalizedPath]?.removeValue(forKey: name)
        if properties[normalizedPath]?.isEmpty == true {
            properties.removeValue(forKey: normalizedPath)
        }
    }

    func getProperty(path: String, name: WebDAVPropertyName) -> String? {
        let normalizedPath = normalizePath(path)
        return properties[normalizedPath]?[name]
    }

    func getAllProperties(path: String) -> [WebDAVPropertyName: String] {
        let normalizedPath = normalizePath(path)
        return properties[normalizedPath] ?? [:]
    }

    func getPropertyNames(path: String) -> [WebDAVPropertyName] {
        let normalizedPath = normalizePath(path)
        guard let pathProps = properties[normalizedPath] else {
            return []
        }
        return Array(pathProps.keys)
    }

    /// Snapshot properties for atomic PROPPATCH rollback
    func snapshot(path: String) -> [WebDAVPropertyName: String]? {
        properties[normalizePath(path)]
    }

    /// Restore a previous property snapshot (atomic PROPPATCH rollback)
    func restore(path: String, snapshot: [WebDAVPropertyName: String]?) {
        let normalizedPath = normalizePath(path)
        if let snapshot, !snapshot.isEmpty {
            properties[normalizedPath] = snapshot
        } else {
            properties.removeValue(forKey: normalizedPath)
        }
    }

    func removeAllProperties(path: String) {
        let normalizedPath = normalizePath(path)
        let prefix = normalizedPath == "/" ? "/" : normalizedPath + "/"
        let keysToRemove = properties.keys.filter { $0 == normalizedPath || $0.hasPrefix(prefix) }
        for key in keysToRemove {
            properties.removeValue(forKey: key)
        }
    }

    func copyProperties(from sourcePath: String, to destPath: String) {
        let normalizedSource = normalizePath(sourcePath)
        let normalizedDest = normalizePath(destPath)

        if let sourceProps = properties[normalizedSource] {
            properties[normalizedDest] = sourceProps
        }
    }

    func moveProperties(from sourcePath: String, to destPath: String) {
        let normalizedSource = normalizePath(sourcePath)
        let normalizedDest = normalizePath(destPath)
        guard normalizedSource != normalizedDest else { return }

        let sourcePrefix = normalizedSource == "/" ? "/" : normalizedSource + "/"
        let matchingKeys = properties.keys.filter { $0 == normalizedSource || $0.hasPrefix(sourcePrefix) }

        for key in matchingKeys {
            guard let props = properties.removeValue(forKey: key) else { continue }
            if key == normalizedSource {
                properties[normalizedDest] = props
            } else {
                let suffix = String(key.dropFirst(normalizedSource.count))
                properties[normalizedDest + suffix] = props
            }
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
        case capacityExceeded
    }
}

// MARK: - Safe XML Parser Helper (XXE disabled)

private func makeSafeXMLParser(data: Data) -> XMLParser {
    let parser = XMLParser(data: data)
    parser.shouldProcessNamespaces = true
    parser.shouldReportNamespacePrefixes = false
    parser.shouldResolveExternalEntities = false
    return parser
}

private func resolvedDAVNamespace(_ namespaceURI: String?, localName: String) -> String {
    if let uri = namespaceURI, !uri.isEmpty {
        return uri
    }
    if localName.hasPrefix("com.apple.") {
        return WebDAVPropertyName.appleNamespace
    }
    return WebDAVPropertyName.davNamespace
}

// MARK: - PROPFIND Request Parsing

/// Represents a parsed PROPFIND request
enum PropfindRequest {
    case allprop(include: [WebDAVPropertyName])
    case propname
    case prop([WebDAVPropertyName])
}

/// Safe XMLParser-based parser for PROPFIND requests (immune to XXE and regex backtracking)
struct PropfindRequestParser {
    static func parse(_ data: Data) -> PropfindRequest? {
        guard !data.isEmpty else {
            return .allprop(include: [])
        }

        let delegate = PropfindDelegate()
        let parser = makeSafeXMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), !delegate.failed else {
            return nil
        }

        if delegate.isPropname {
            return .propname
        }
        if delegate.isAllprop {
            return .allprop(include: delegate.includedProps)
        }
        if delegate.sawProp {
            return .prop(delegate.requestedProps)
        }
        return .allprop(include: [])
    }

    private final class PropfindDelegate: NSObject, XMLParserDelegate {
        var isPropname = false
        var isAllprop = false
        var sawProp = false
        var requestedProps: [WebDAVPropertyName] = []
        var includedProps: [WebDAVPropertyName] = []
        var failed = false

        private var elementStack: [(namespace: String, localName: String)] = []

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let ns = resolvedDAVNamespace(namespaceURI, localName: elementName)
            let parent = elementStack.last

            if elementStack.isEmpty {
                // Root must be propfind
                if elementName != "propfind" {
                    failed = true
                    parser.abortParsing()
                    return
                }
            } else if elementStack.count == 1 && parent?.localName == "propfind" {
                switch elementName {
                case "propname":
                    isPropname = true
                case "allprop":
                    isAllprop = true
                case "prop":
                    sawProp = true
                case "include":
                    break
                default:
                    break
                }
            } else if elementStack.count == 2 && parent?.localName == "prop" {
                requestedProps.append(WebDAVPropertyName(namespace: ns, localName: elementName))
            } else if elementStack.count == 2 && parent?.localName == "include" {
                includedProps.append(WebDAVPropertyName(namespace: ns, localName: elementName))
            }

            elementStack.append((ns, elementName))
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            _ = elementStack.popLast()
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }
    }
}

// MARK: - PROPPATCH Request Parsing

/// Represents a PROPPATCH instruction
enum ProppatchInstruction {
    case set(name: WebDAVPropertyName, value: String)
    case remove(name: WebDAVPropertyName)
}

/// Safe XMLParser-based parser for PROPPATCH requests (preserves document order of set/remove)
struct ProppatchRequestParser {
    static func parse(_ data: Data) -> [ProppatchInstruction]? {
        guard !data.isEmpty else { return nil }

        let delegate = ProppatchDelegate()
        let parser = makeSafeXMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), !delegate.failed, !delegate.instructions.isEmpty else {
            return nil
        }
        return delegate.instructions
    }

    private final class ProppatchDelegate: NSObject, XMLParserDelegate {
        var instructions: [ProppatchInstruction] = []
        var failed = false

        private enum Mode { case none, set, remove }
        private var mode: Mode = .none
        private var elementStack: [String] = []
        private var currentPropName: WebDAVPropertyName?
        private var currentValueBuffer = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if elementStack.isEmpty {
                if elementName != "propertyupdate" {
                    failed = true
                    parser.abortParsing()
                    return
                }
            } else if elementStack.count == 1 {
                if elementName == "set" {
                    mode = .set
                } else if elementName == "remove" {
                    mode = .remove
                }
            } else if elementStack.count == 3 && elementStack[2] == "prop" {
                let ns = resolvedDAVNamespace(namespaceURI, localName: elementName)
                let prop = WebDAVPropertyName(namespace: ns, localName: elementName)
                if mode == .set {
                    currentPropName = prop
                    currentValueBuffer = ""
                } else if mode == .remove {
                    instructions.append(.remove(name: prop))
                }
            } else if elementStack.count >= 4, currentPropName != nil {
                // Preserve nested XML fragments inside dead property values
                var attrs = ""
                for (k, v) in attributeDict.sorted(by: { $0.key < $1.key }) {
                    attrs += " \(k)=\"\(escapeAttr(v))\""
                }
                currentValueBuffer += "<\(elementName)\(attrs)>"
            }

            elementStack.append(elementName)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if currentPropName != nil && elementStack.count >= 4 {
                currentValueBuffer += string
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let depth = elementStack.count
            _ = elementStack.popLast()

            if depth == 4, let prop = currentPropName {
                instructions.append(.set(name: prop, value: currentValueBuffer))
                currentPropName = nil
                currentValueBuffer = ""
            } else if depth > 4, currentPropName != nil {
                currentValueBuffer += "</\(elementName)>"
            } else if depth == 2 {
                mode = .none
            }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }

        private func escapeAttr(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
    }
}

// MARK: - LOCK Request Parsing

/// Parsed LOCK request info
struct LockRequestInfo {
    let scope: WebDAVLock.LockScope
    let type: WebDAVLock.LockType
    let owner: String?
}

/// Safe XMLParser-based parser for LOCK requests
struct LockRequestParser {
    static func parse(_ data: Data) -> LockRequestInfo? {
        guard !data.isEmpty else { return nil }

        let delegate = LockDelegate()
        let parser = makeSafeXMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), !delegate.failed else {
            return nil
        }

        return LockRequestInfo(
            scope: delegate.scope,
            type: .write,
            owner: delegate.owner
        )
    }

    private final class LockDelegate: NSObject, XMLParserDelegate {
        var scope: WebDAVLock.LockScope = .exclusive
        var owner: String?
        var failed = false

        private var elementStack: [String] = []
        private var capturingOwner = false
        private var ownerBuffer = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if elementStack.isEmpty && elementName != "lockinfo" {
                failed = true
                parser.abortParsing()
                return
            }

            let parent = elementStack.last
            if capturingOwner {
                var tag = "<\(elementName)"
                for (k, v) in attributeDict.sorted(by: { $0.key < $1.key }) {
                    let escaped = v.replacingOccurrences(of: "&", with: "&amp;")
                        .replacingOccurrences(of: "\"", with: "&quot;")
                        .replacingOccurrences(of: "<", with: "&lt;")
                        .replacingOccurrences(of: ">", with: "&gt;")
                    tag += " \(k)=\"\(escaped)\""
                }
                tag += ">"
                ownerBuffer += tag
            } else if parent == "lockscope" {
                if elementName == "shared" {
                    scope = .shared
                } else if elementName == "exclusive" {
                    scope = .exclusive
                }
            } else if elementName == "owner" && parent == "lockinfo" {
                capturingOwner = true
                ownerBuffer = ""
            }

            elementStack.append(elementName)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if capturingOwner {
                ownerBuffer += string
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let depth = elementStack.count
            _ = elementStack.popLast()
            if capturingOwner {
                if depth == 2 && elementName == "owner" {
                    capturingOwner = false
                    let trimmed = ownerBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        owner = trimmed
                    }
                } else if depth > 2 {
                    ownerBuffer += "</\(elementName)>"
                }
            }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }
    }
}
