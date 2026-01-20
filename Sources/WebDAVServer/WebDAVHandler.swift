// WebDAVHandler.swift
// WebDAVServer
//
// Handles WebDAV HTTP requests

import Foundation
import NIOCore
import NIOHTTP1
import Logging
import AFPProtocol

/// Response from WebDAV handler
struct WebDAVResponse: Sendable {
    let status: HTTPResponseStatus
    let headers: [(String, String)]
    let body: ByteBuffer?

    init(status: HTTPResponseStatus, headers: [(String, String)] = [], body: ByteBuffer? = nil) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    static func ok(body: ByteBuffer? = nil, contentType: String = "application/octet-stream") -> WebDAVResponse {
        var headers: [(String, String)] = []
        if body != nil {
            headers.append(("Content-Type", contentType))
        }
        return WebDAVResponse(status: .ok, headers: headers, body: body)
    }

    static func created() -> WebDAVResponse {
        WebDAVResponse(status: .created)
    }

    static func noContent() -> WebDAVResponse {
        WebDAVResponse(status: .noContent)
    }

    static func multiStatus(body: ByteBuffer) -> WebDAVResponse {
        WebDAVResponse(
            status: .init(statusCode: 207, reasonPhrase: "Multi-Status"),
            headers: [("Content-Type", "application/xml; charset=utf-8")],
            body: body
        )
    }

    static func notFound() -> WebDAVResponse {
        WebDAVResponse(status: .notFound)
    }

    static func methodNotAllowed() -> WebDAVResponse {
        WebDAVResponse(status: .methodNotAllowed)
    }

    static func conflict() -> WebDAVResponse {
        WebDAVResponse(status: .conflict)
    }

    static func preconditionFailed() -> WebDAVResponse {
        WebDAVResponse(status: .preconditionFailed)
    }

    static func internalServerError() -> WebDAVResponse {
        WebDAVResponse(status: .internalServerError)
    }

    static func unauthorized(realm: String) -> WebDAVResponse {
        WebDAVResponse(
            status: .unauthorized,
            headers: [("WWW-Authenticate", "Basic realm=\"\(realm)\"")]
        )
    }
}

/// Handles WebDAV requests
actor WebDAVHandler {
    private let logger = Logger(label: "com.classicshare.webdav.handler")
    private let backend: WebDAVBackend

    init(backend: WebDAVBackend) {
        self.backend = backend
    }

    func handle(request: HTTPRequestHead, body: ByteBuffer) async -> WebDAVResponse {
        let path = decodePath(request.uri)
        logger.info("\(request.method.rawValue) \(path)")

        // Extract and validate HTTP Basic Auth credentials
        guard let credentials = extractBasicAuth(from: request) else {
            return .unauthorized(realm: "ClassicShare AFP")
        }

        do {
            // Authenticate/connect to backend with credentials
            try await backend.ensureConnected(username: credentials.username, password: credentials.password)

            switch request.method.rawValue {
            case "OPTIONS":
                return handleOptions(path: path)

            case "GET":
                return try await handleGet(path: path)

            case "HEAD":
                return try await handleHead(path: path)

            case "PUT":
                return try await handlePut(path: path, body: body)

            case "DELETE":
                return try await handleDelete(path: path)

            case "MKCOL":
                return try await handleMkcol(path: path)

            case "COPY":
                let destination = request.headers.first(name: "Destination")
                let overwrite = request.headers.first(name: "Overwrite") != "F"
                return try await handleCopy(path: path, destination: destination, overwrite: overwrite)

            case "MOVE":
                let destination = request.headers.first(name: "Destination")
                let overwrite = request.headers.first(name: "Overwrite") != "F"
                return try await handleMove(path: path, destination: destination, overwrite: overwrite)

            case "PROPFIND":
                let depth = parseDepth(request.headers.first(name: "Depth"))
                return try await handlePropfind(path: path, depth: depth, body: body)

            case "PROPPATCH":
                return try await handleProppatch(path: path, body: body)

            case "LOCK":
                return handleLock(path: path, body: body)

            case "UNLOCK":
                return handleUnlock(path: path)

            default:
                return .methodNotAllowed()
            }
        } catch WebDAVError.notFound {
            return .notFound()
        } catch WebDAVError.conflict {
            return .conflict()
        } catch WebDAVError.preconditionFailed {
            return .preconditionFailed()
        } catch WebDAVError.unauthorized {
            return .unauthorized(realm: "ClassicShare AFP")
        } catch let error as AFPError {
            // Convert AFP errors to HTTP status codes
            if case .afpError(let code, _) = error {
                switch code {
                case -5018, -5019:  // Object not found / access denied
                    logger.warning("AFP not found: \(path) (code: \(code))")
                    return .notFound()
                case -5000:  // Access denied
                    return WebDAVResponse(status: .forbidden)
                default:
                    logger.error("AFP error: \(code)")
                    return .internalServerError()
                }
            }
            logger.error("WebDAV error: \(error)")
            return .internalServerError()
        } catch {
            logger.error("WebDAV error: \(error)")
            return .internalServerError()
        }
    }

    // MARK: - Method Handlers

    private func handleOptions(path: String) -> WebDAVResponse {
        WebDAVResponse(
            status: .ok,
            headers: [
                ("Allow", "OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, COPY, MOVE, PROPFIND, PROPPATCH, LOCK, UNLOCK"),
                ("DAV", "1, 2"),
                ("MS-Author-Via", "DAV")
            ]
        )
    }

    private func handleGet(path: String) async throws -> WebDAVResponse {
        let data = try await backend.readFile(path: path)
        var buffer = ByteBuffer()
        buffer.writeBytes(data)

        let contentType = guessContentType(path: path)
        return .ok(body: buffer, contentType: contentType)
    }

    private func handleHead(path: String) async throws -> WebDAVResponse {
        let info = try await backend.getInfo(path: path)
        return WebDAVResponse(
            status: .ok,
            headers: [
                ("Content-Length", "\(info.size)"),
                ("Content-Type", guessContentType(path: path)),
                ("Last-Modified", formatHTTPDate(info.modificationDate)),
                ("ETag", "\"\(info.etag)\"")
            ]
        )
    }

    private func handlePut(path: String, body: ByteBuffer) async throws -> WebDAVResponse {
        let data = Data(body.readableBytesView)
        let created = try await backend.writeFile(path: path, data: data)
        return created ? .created() : .noContent()
    }

    private func handleDelete(path: String) async throws -> WebDAVResponse {
        try await backend.delete(path: path)
        return .noContent()
    }

    private func handleMkcol(path: String) async throws -> WebDAVResponse {
        try await backend.createDirectory(path: path)
        return .created()
    }

    private func handleCopy(path: String, destination: String?, overwrite: Bool) async throws -> WebDAVResponse {
        guard let destPath = parseDestination(destination) else {
            return WebDAVResponse(status: .badRequest)
        }
        let created = try await backend.copy(from: path, to: destPath, overwrite: overwrite)
        return created ? .created() : .noContent()
    }

    private func handleMove(path: String, destination: String?, overwrite: Bool) async throws -> WebDAVResponse {
        guard let destPath = parseDestination(destination) else {
            return WebDAVResponse(status: .badRequest)
        }
        let created = try await backend.move(from: path, to: destPath, overwrite: overwrite)
        return created ? .created() : .noContent()
    }

    private func handlePropfind(path: String, depth: Int, body: ByteBuffer) async throws -> WebDAVResponse {
        let entries = try await backend.listProperties(path: path, depth: depth)
        let xml = buildPropfindResponse(entries: entries)
        var buffer = ByteBuffer()
        buffer.writeString(xml)
        return .multiStatus(body: buffer)
    }

    private func handleProppatch(path: String, body: ByteBuffer) async throws -> WebDAVResponse {
        // For now, acknowledge but don't actually set properties
        // macOS Finder doesn't require this to work
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
            <D:response>
                <D:href>\(escapeXML(path))</D:href>
                <D:propstat>
                    <D:status>HTTP/1.1 200 OK</D:status>
                </D:propstat>
            </D:response>
        </D:multistatus>
        """
        var buffer = ByteBuffer()
        buffer.writeString(xml)
        return .multiStatus(body: buffer)
    }

    private func handleLock(path: String, body: ByteBuffer) -> WebDAVResponse {
        // Fake lock support - return a lock token without actually locking
        let token = "opaquelocktoken:\(UUID().uuidString)"
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:prop xmlns:D="DAV:">
            <D:lockdiscovery>
                <D:activelock>
                    <D:locktype><D:write/></D:locktype>
                    <D:lockscope><D:exclusive/></D:lockscope>
                    <D:depth>infinity</D:depth>
                    <D:timeout>Second-3600</D:timeout>
                    <D:locktoken>
                        <D:href>\(token)</D:href>
                    </D:locktoken>
                </D:activelock>
            </D:lockdiscovery>
        </D:prop>
        """
        var buffer = ByteBuffer()
        buffer.writeString(xml)
        return WebDAVResponse(
            status: .ok,
            headers: [
                ("Content-Type", "application/xml; charset=utf-8"),
                ("Lock-Token", "<\(token)>")
            ],
            body: buffer
        )
    }

    private func handleUnlock(path: String) -> WebDAVResponse {
        .noContent()
    }

    // MARK: - Helpers

    /// HTTP Basic Auth credentials
    private struct BasicAuthCredentials {
        let username: String
        let password: String
    }

    /// Extract HTTP Basic Auth credentials from the Authorization header
    private func extractBasicAuth(from request: HTTPRequestHead) -> BasicAuthCredentials? {
        guard let authHeader = request.headers.first(name: "Authorization") else {
            return nil
        }

        // Authorization: Basic base64(username:password)
        guard authHeader.hasPrefix("Basic ") else {
            return nil
        }

        let base64 = String(authHeader.dropFirst("Basic ".count))
        guard let data = Data(base64Encoded: base64),
              let decoded = String(data: data, encoding: .utf8) else {
            return nil
        }

        // Split on first colon (password may contain colons)
        guard let colonIndex = decoded.firstIndex(of: ":") else {
            return nil
        }

        let username = String(decoded[..<colonIndex])
        let password = String(decoded[decoded.index(after: colonIndex)...])

        return BasicAuthCredentials(username: username, password: password)
    }

    private func decodePath(_ uri: String) -> String {
        // Remove query string
        let path = uri.components(separatedBy: "?").first ?? uri
        // URL decode
        return path.removingPercentEncoding ?? path
    }

    private func parseDepth(_ header: String?) -> Int {
        switch header {
        case "0": return 0
        case "1": return 1
        default: return Int.max // "infinity"
        }
    }

    private func parseDestination(_ header: String?) -> String? {
        guard let dest = header else { return nil }
        // Destination is a full URL, extract path
        if let url = URL(string: dest) {
            return url.path
        }
        return dest
    }

    private func guessContentType(path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html"
        case "txt": return "text/plain"
        case "css": return "text/css"
        case "js": return "application/javascript"
        case "json": return "application/json"
        case "xml": return "application/xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }

    private func formatHTTPDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: date)
    }

    private func escapeXML(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func buildPropfindResponse(entries: [WebDAVFileInfo]) -> String {
        var xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
        """

        for entry in entries {
            let resourceType = entry.isDirectory ? "<D:collection/>" : ""
            let lastModified = formatHTTPDate(entry.modificationDate)
            let creationDate = formatISO8601Date(entry.creationDate)
            let contentType = entry.isDirectory ? "httpd/unix-directory" : guessContentType(path: entry.href)
            // URL-encode the href path components
            let encodedHref = urlEncodePath(entry.href)

            xml += """

            <D:response>
                <D:href>\(escapeXML(encodedHref))</D:href>
                <D:propstat>
                    <D:prop>
                        <D:resourcetype>\(resourceType)</D:resourcetype>
                        <D:getcontentlength>\(entry.size)</D:getcontentlength>
                        <D:getcontenttype>\(contentType)</D:getcontenttype>
                        <D:getlastmodified>\(lastModified)</D:getlastmodified>
                        <D:creationdate>\(creationDate)</D:creationdate>
                        <D:getetag>"\(entry.etag)"</D:getetag>
                        <D:displayname>\(escapeXML(entry.displayName))</D:displayname>
                    </D:prop>
                    <D:status>HTTP/1.1 200 OK</D:status>
                </D:propstat>
            </D:response>
            """
        }

        xml += "\n</D:multistatus>"
        return xml
    }

    private func urlEncodePath(_ path: String) -> String {
        // Encode each path component separately, preserving slashes
        // Use a restrictive character set that only allows safe path characters
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")  // RFC 3986 unreserved characters (minus slash)
        return path.split(separator: "/", omittingEmptySubsequences: false)
            .map { component in
                String(component).addingPercentEncoding(withAllowedCharacters: allowed) ?? String(component)
            }
            .joined(separator: "/")
    }

    private func formatISO8601Date(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
