// HTTPMessage.swift
// RetroProxy
//
// Tolerant HTTP/1.0 and HTTP/1.1 request/response parser, chunked decoder,
// and vintage-browser-friendly serializer for Classic Mac browsers
// (Netscape Navigator, IE, MacWeb, Classilla, iCab).

import Foundation

// MARK: - HTTP Errors

public enum HTTPParseError: Error, LocalizedError, Equatable, Sendable {
    case incomplete
    case invalidRequestLine(String)
    case invalidStatusLine(String)
    case invalidHeader(String)
    case invalidChunkedEncoding
    case headerTooLarge
    case bodyTooLarge
    case missingHost

    public var errorDescription: String? {
        switch self {
        case .incomplete: return "Incomplete HTTP message"
        case .invalidRequestLine(let line): return "Invalid HTTP request line: \(line)"
        case .invalidStatusLine(let line): return "Invalid HTTP status line: \(line)"
        case .invalidHeader(let line): return "Invalid HTTP header: \(line)"
        case .invalidChunkedEncoding: return "Invalid chunked transfer encoding"
        case .headerTooLarge: return "HTTP header block exceeds maximum size"
        case .bodyTooLarge: return "HTTP body exceeds maximum size"
        case .missingHost: return "HTTP request is missing target host"
        }
    }
}

// MARK: - Parsed Target URL

public struct HTTPTargetEndpoint: Sendable, Equatable {
    public let scheme: String
    public let host: String
    public let port: UInt16
    public let pathAndQuery: String

    public init(scheme: String, host: String, port: UInt16, pathAndQuery: String) {
        self.scheme = scheme.lowercased()
        self.host = host
        self.port = port
        self.pathAndQuery = pathAndQuery.isEmpty ? "/" : pathAndQuery
    }

    public var defaultPort: UInt16 {
        scheme == "https" ? 443 : 80
    }

    public var hostHeaderValue: String {
        port == defaultPort ? host : "\(host):\(port)"
    }

    public var absoluteURLString: String {
        "\(scheme)://\(hostHeaderValue)\(pathAndQuery)"
    }

    public func withScheme(_ newScheme: String, port newPort: UInt16? = nil) -> HTTPTargetEndpoint {
        let lower = newScheme.lowercased()
        let resolvedPort: UInt16
        if let newPort {
            resolvedPort = newPort
        } else if (scheme == "http" && port == 80 && lower == "https") {
            resolvedPort = 443
        } else if (scheme == "https" && port == 443 && lower == "http") {
            resolvedPort = 80
        } else {
            resolvedPort = port
        }
        return HTTPTargetEndpoint(scheme: lower, host: host, port: resolvedPort, pathAndQuery: pathAndQuery)
    }

    /// Parses an absolute HTTP(S) URL string such as "http://example.com:8080/foo?bar=1".
    public static func parse(absoluteURL raw: String) -> HTTPTargetEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeRange = trimmed.range(of: "://") else { return nil }
        let scheme = String(trimmed[..<schemeRange.lowerBound]).lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }

        let afterScheme = trimmed[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        var authority = String(afterScheme[..<authorityEnd])
        var pathPart = authorityEnd < afterScheme.endIndex ? String(afterScheme[authorityEnd...]) : "/"

        // Strip fragment (#...) from wire path
        if let hashIdx = pathPart.firstIndex(of: "#") {
            pathPart = String(pathPart[..<hashIdx])
        }
        if pathPart.isEmpty {
            pathPart = "/"
        } else if pathPart.hasPrefix("?") {
            pathPart = "/" + pathPart
        }

        // Strip optional userinfo@
        if let atIdx = authority.lastIndex(of: "@") {
            authority = String(authority[authority.index(after: atIdx)...])
        }
        guard !authority.isEmpty else { return nil }

        let (host, parsedPort) = parseHostPort(authority)
        guard !host.isEmpty else { return nil }
        let port = parsedPort ?? (scheme == "https" ? 443 : 80)
        return HTTPTargetEndpoint(scheme: scheme, host: host, port: port, pathAndQuery: pathPart)
    }

    /// Parses `host` or `host:port` (including bracketed IPv6 `[::1]:8080`).
    public static func parseHostPort(_ raw: String) -> (host: String, port: UInt16?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") {
            guard let closeBracket = trimmed.firstIndex(of: "]") else {
                return (trimmed, nil)
            }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBracket])
            let remainder = trimmed[trimmed.index(after: closeBracket)...]
            if remainder.hasPrefix(":"), let port = UInt16(remainder.dropFirst()) {
                return (host, port)
            }
            return (host, nil)
        }
        if let colon = trimmed.lastIndex(of: ":"),
           let port = UInt16(trimmed[trimmed.index(after: colon)...]) {
            let host = String(trimmed[..<colon])
            return (host, port)
        }
        return (trimmed, nil)
    }
}

// MARK: - HTTP Request

public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    public var target: String
    public var version: String
    public var headers: [(name: String, value: String)]
    public var body: Data

    public init(
        method: String,
        target: String,
        version: String = "HTTP/1.1",
        headers: [(name: String, value: String)] = [],
        body: Data = Data()
    ) {
        self.method = method
        self.target = target
        self.version = version
        self.headers = headers
        self.body = body
    }

    public static func == (lhs: HTTPRequest, rhs: HTTPRequest) -> Bool {
        guard lhs.method == rhs.method,
              lhs.target == rhs.target,
              lhs.version == rhs.version,
              lhs.body == rhs.body,
              lhs.headers.count == rhs.headers.count else {
            return false
        }
        for (a, b) in zip(lhs.headers, rhs.headers) {
            if a.name != b.name || a.value != b.value { return false }
        }
        return true
    }

    public func headerValue(named name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.name.lowercased() == lower }?.value
    }

    public var isHTTP10: Bool {
        version.uppercased() == "HTTP/1.0"
    }

    /// Resolves the target endpoint from either absolute-URI proxy syntax (`GET http://host/path HTTP/1.0`)
    /// or origin-form + `Host:` header (`GET /path HTTP/1.1`).
    public func resolvedEndpoint() throws -> HTTPTargetEndpoint {
        if let parsed = HTTPTargetEndpoint.parse(absoluteURL: target) {
            return parsed
        }
        if method.uppercased() == "CONNECT" {
            let (host, port) = HTTPTargetEndpoint.parseHostPort(target)
            guard !host.isEmpty else { throw HTTPParseError.missingHost }
            return HTTPTargetEndpoint(scheme: "https", host: host, port: port ?? 443, pathAndQuery: "/")
        }
        guard let hostHeader = headerValue(named: "Host"), !hostHeader.isEmpty else {
            throw HTTPParseError.missingHost
        }
        let (host, port) = HTTPTargetEndpoint.parseHostPort(hostHeader)
        guard !host.isEmpty else { throw HTTPParseError.missingHost }
        let path = target.hasPrefix("/") ? target : "/\(target)"
        return HTTPTargetEndpoint(scheme: "http", host: host, port: port ?? 80, pathAndQuery: path)
    }

    /// Serializes an HTTP/1.1 origin-form request suitable for sending to an upstream server.
    public func serializeUpstreamRequest(
        endpoint: HTTPTargetEndpoint,
        acceptEncoding: String = "gzip, deflate"
    ) -> Data {
        var lines: [String] = []
        lines.append("\(method) \(endpoint.pathAndQuery) HTTP/1.1")
        lines.append("Host: \(endpoint.hostHeaderValue)")

        let strippedHeaders: Set<String> = [
            "host",
            "proxy-connection",
            "proxy-authorization",
            "connection",
            "keep-alive",
            "te",
            "trailer",
            "transfer-encoding",
            "upgrade",
            "accept-encoding",
            "content-length",
        ]

        var hasUserAgent = false
        for (name, value) in headers {
            let lower = name.lowercased()
            if strippedHeaders.contains(lower) { continue }
            if lower == "user-agent" { hasUserAgent = true }
            lines.append("\(name): \(value)")
        }
        if !hasUserAgent {
            lines.append("User-Agent: Mozilla/4.0 (compatible; AfterTalk RetroProxy)")
        }
        if !acceptEncoding.isEmpty {
            lines.append("Accept-Encoding: \(acceptEncoding)")
        }
        lines.append("Connection: close")
        if !body.isEmpty || method.uppercased() == "POST" || method.uppercased() == "PUT" {
            lines.append("Content-Length: \(body.count)")
        }

        let headString = lines.joined(separator: "\r\n") + "\r\n\r\n"
        var result = Data(headString.utf8)
        result.append(body)
        return result
    }
}

// MARK: - HTTP Response

public struct HTTPResponse: Sendable, Equatable {
    public var version: String
    public var statusCode: Int
    public var reasonPhrase: String
    public var headers: [(name: String, value: String)]
    public var body: Data

    public init(
        version: String = "HTTP/1.0",
        statusCode: Int,
        reasonPhrase: String? = nil,
        headers: [(name: String, value: String)] = [],
        body: Data = Data()
    ) {
        self.version = version
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase ?? HTTPResponse.defaultReasonPhrase(for: statusCode)
        self.headers = headers
        self.body = body
    }

    public static func == (lhs: HTTPResponse, rhs: HTTPResponse) -> Bool {
        guard lhs.version == rhs.version,
              lhs.statusCode == rhs.statusCode,
              lhs.reasonPhrase == rhs.reasonPhrase,
              lhs.body == rhs.body,
              lhs.headers.count == rhs.headers.count else {
            return false
        }
        for (a, b) in zip(lhs.headers, rhs.headers) {
            if a.name != b.name || a.value != b.value { return false }
        }
        return true
    }

    public func headerValue(named name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.name.lowercased() == lower }?.value
    }

    public func headerValues(named name: String) -> [String] {
        let lower = name.lowercased()
        return headers.filter { $0.name.lowercased() == lower }.map(\.value)
    }

    public mutating func setHeader(_ name: String, value: String) {
        let lower = name.lowercased()
        headers.removeAll { $0.name.lowercased() == lower }
        headers.append((name, value))
    }

    public mutating func removeHeader(_ name: String) {
        let lower = name.lowercased()
        headers.removeAll { $0.name.lowercased() == lower }
    }

    /// Serializes a clean HTTP/1.0 or HTTP/1.1 response for vintage browsers:
    /// never uses chunked encoding, always emits exact `Content-Length`, strips modern
    /// hop-by-hop/HSTS/CSP headers, and closes cleanly.
    public func serializeForClassicClient(
        clientHTTPVersion: String = "HTTP/1.0",
        omitBody: Bool = false
    ) -> Data {
        let outVersion = clientHTTPVersion.uppercased() == "HTTP/1.1" ? "HTTP/1.1" : "HTTP/1.0"
        var lines: [String] = []
        lines.append("\(outVersion) \(statusCode) \(reasonPhrase)")

        let strippedHeaders: Set<String> = [
            "transfer-encoding",
            "content-encoding",
            "content-length",
            "connection",
            "proxy-connection",
            "keep-alive",
            "upgrade",
            "strict-transport-security",
            "content-security-policy",
            "content-security-policy-report-only",
            "alt-svc",
            "permissions-policy",
            "cross-origin-opener-policy",
            "cross-origin-embedder-policy",
            "cross-origin-resource-policy",
        ]

        for (name, value) in headers {
            if strippedHeaders.contains(name.lowercased()) { continue }
            lines.append("\(name): \(value)")
        }

        lines.append("Content-Length: \(body.count)")
        lines.append("Connection: close")

        let headString = lines.joined(separator: "\r\n") + "\r\n\r\n"
        var out = Data(headString.utf8)
        if !omitBody {
            out.append(body)
        }
        return out
    }

    public static func plainError(
        statusCode: Int,
        title: String,
        message: String,
        clientHTTPVersion: String = "HTTP/1.0"
    ) -> HTTPResponse {
        let escapedTitle = HTMLRewriter.escapeHTML(title)
        let escapedMsg = HTMLRewriter.escapeHTML(message)
        let html = """
        <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.01 Transitional//EN">
        <html>
        <head><title>\(statusCode) \(escapedTitle)</title></head>
        <body bgcolor="#FFFFFF" text="#000000">
        <h2>\(statusCode) \(escapedTitle)</h2>
        <p>\(escapedMsg)</p>
        <hr>
        <p><small>AfterTalk Retro HTTP Proxy</small></p>
        </body>
        </html>
        """
        return HTTPResponse(
            version: clientHTTPVersion,
            statusCode: statusCode,
            reasonPhrase: title,
            headers: [("Content-Type", "text/html; charset=iso-8859-1")],
            body: Data(html.utf8)
        )
    }

    public static func defaultReasonPhrase(for code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 303: return "See Other"
        case 304: return "Not Modified"
        case 307: return "Temporary Redirect"
        case 308: return "Permanent Redirect"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return "Status"
        }
    }
}

// MARK: - HTTP Wire Parser

public enum HTTPWireParser {
    public static let maxHeaderBytes = 64 * 1024

    /// Attempts to parse a complete HTTP request from `buffer`.
    /// Returns `(request, consumedByteCount)` or `nil` if more bytes are needed.
    public static func parseRequest(
        from buffer: Data,
        maxBodyBytes: Int = 32 * 1024 * 1024
    ) throws -> (request: HTTPRequest, bytesConsumed: Int)? {
        guard let (headRange, bodyStart) = findHeaderEnd(in: buffer) else {
            if buffer.count > maxHeaderBytes {
                throw HTTPParseError.headerTooLarge
            }
            return nil
        }

        let headData = buffer[headRange]
        let lines = splitHeaderLines(headData)
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw HTTPParseError.invalidRequestLine("")
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            throw HTTPParseError.invalidRequestLine(requestLine)
        }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        let version = parts.count >= 3 ? String(parts[2]).uppercased() : "HTTP/1.0"
        guard version.hasPrefix("HTTP/") else {
            throw HTTPParseError.invalidRequestLine(requestLine)
        }

        let headers = try parseHeaders(Array(lines.dropFirst()))
        let remaining = Data(buffer[bodyStart...])

        if isChunked(headers: headers) {
            guard let decoded = try HTTPChunkedDecoder.decode(from: remaining, maxBytes: maxBodyBytes) else {
                return nil
            }
            let req = HTTPRequest(method: method, target: target, version: version, headers: headers, body: decoded.body)
            return (req, bodyStart + decoded.bytesConsumed)
        }

        let contentLength = parseContentLength(headers: headers) ?? 0
        if contentLength > maxBodyBytes {
            throw HTTPParseError.bodyTooLarge
        }
        if remaining.count < contentLength {
            return nil
        }
        let body = contentLength > 0 ? Data(remaining.prefix(contentLength)) : Data()
        let req = HTTPRequest(method: method, target: target, version: version, headers: headers, body: body)
        return (req, bodyStart + contentLength)
    }

    /// Parses an HTTP response from `buffer`.
    /// If `eofReached` is true, HTTP/1.0 responses without `Content-Length` consume until EOF.
    /// If `isHeadResponse` is true, no response body is expected.
    public static func parseResponse(
        from buffer: Data,
        eofReached: Bool,
        isHeadResponse: Bool = false,
        maxBodyBytes: Int = 32 * 1024 * 1024
    ) throws -> HTTPResponse? {
        guard let (headRange, bodyStart) = findHeaderEnd(in: buffer) else {
            if buffer.count > maxHeaderBytes {
                throw HTTPParseError.headerTooLarge
            }
            if eofReached && !buffer.isEmpty {
                throw HTTPParseError.invalidStatusLine("Truncated response headers")
            }
            return nil
        }

        let headData = buffer[headRange]
        let lines = splitHeaderLines(headData)
        guard let statusLine = lines.first, !statusLine.isEmpty else {
            throw HTTPParseError.invalidStatusLine("")
        }

        // Parse: HTTP/1.1 200 OK
        let firstSpace = statusLine.firstIndex(of: " ")
        guard let sp1 = firstSpace else {
            throw HTTPParseError.invalidStatusLine(statusLine)
        }
        let version = String(statusLine[..<sp1]).uppercased()
        guard version.hasPrefix("HTTP/") else {
            throw HTTPParseError.invalidStatusLine(statusLine)
        }
        let afterVersion = statusLine[statusLine.index(after: sp1)...].drop(while: { $0 == " " })
        let codeEnd = afterVersion.firstIndex(of: " ") ?? afterVersion.endIndex
        guard let statusCode = Int(afterVersion[..<codeEnd]), statusCode >= 100, statusCode <= 599 else {
            throw HTTPParseError.invalidStatusLine(statusLine)
        }
        let reason: String
        if codeEnd < afterVersion.endIndex {
            reason = String(afterVersion[afterVersion.index(after: codeEnd)...]).trimmingCharacters(in: .whitespaces)
        } else {
            reason = HTTPResponse.defaultReasonPhrase(for: statusCode)
        }

        let headers = try parseHeaders(Array(lines.dropFirst()))
        let remaining = Data(buffer[bodyStart...])

        if isHeadResponse || statusCode == 204 || statusCode == 304 || (statusCode >= 100 && statusCode < 200) {
            return HTTPResponse(version: version, statusCode: statusCode, reasonPhrase: reason, headers: headers, body: Data())
        }

        if isChunked(headers: headers) {
            if let decoded = try HTTPChunkedDecoder.decode(from: remaining, maxBytes: maxBodyBytes) {
                return HTTPResponse(version: version, statusCode: statusCode, reasonPhrase: reason, headers: headers, body: decoded.body)
            }
            if eofReached {
                // Tolerate truncated final chunk from misbehaving servers if partial chunks decoded
                if let partial = HTTPChunkedDecoder.decodeBestEffort(from: remaining, maxBytes: maxBodyBytes) {
                    return HTTPResponse(version: version, statusCode: statusCode, reasonPhrase: reason, headers: headers, body: partial)
                }
                throw HTTPParseError.invalidChunkedEncoding
            }
            return nil
        }

        if let contentLength = parseContentLength(headers: headers) {
            if contentLength > maxBodyBytes {
                throw HTTPParseError.bodyTooLarge
            }
            if remaining.count >= contentLength {
                return HTTPResponse(
                    version: version,
                    statusCode: statusCode,
                    reasonPhrase: reason,
                    headers: headers,
                    body: Data(remaining.prefix(contentLength))
                )
            }
            if eofReached {
                return HTTPResponse(version: version, statusCode: statusCode, reasonPhrase: reason, headers: headers, body: remaining)
            }
            return nil
        }

        // No Content-Length and not chunked: read until EOF
        if remaining.count > maxBodyBytes {
            throw HTTPParseError.bodyTooLarge
        }
        if eofReached {
            return HTTPResponse(version: version, statusCode: statusCode, reasonPhrase: reason, headers: headers, body: remaining)
        }
        return nil
    }

    // MARK: - Internal Header Utilities

    private static let crlfcrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let lflf = Data([0x0A, 0x0A])

    private static func findHeaderEnd(in data: Data) -> (Range<Data.Index>, Data.Index)? {
        if let range = data.range(of: crlfcrlf) {
            return (data.startIndex..<range.lowerBound, range.upperBound)
        }
        if let range = data.range(of: lflf) {
            return (data.startIndex..<range.lowerBound, range.upperBound)
        }
        return nil
    }

    private static func splitHeaderLines(_ head: Data) -> [String] {
        let str = String(decoding: head, as: UTF8.self)
        return str
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
    }

    private static func parseHeaders(_ lines: [String]) throws -> [(String, String)] {
        var result: [(String, String)] = []
        result.reserveCapacity(lines.count)
        for line in lines {
            if line.isEmpty { continue }
            // Obs-fold continuation line
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), !result.isEmpty {
                let last = result.removeLast()
                result.append((last.0, last.1 + " " + line.trimmingCharacters(in: .whitespaces)))
                continue
            }
            guard let colon = line.firstIndex(of: ":") else {
                throw HTTPParseError.invalidHeader(line)
            }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                throw HTTPParseError.invalidHeader(line)
            }
            result.append((name, value))
        }
        return result
    }

    private static func isChunked(headers: [(String, String)]) -> Bool {
        for (k, v) in headers where k.lowercased() == "transfer-encoding" {
            if v.lowercased().contains("chunked") { return true }
        }
        return false
    }

    private static func parseContentLength(headers: [(String, String)]) -> Int? {
        for (k, v) in headers where k.lowercased() == "content-length" {
            if let value = Int(v.trimmingCharacters(in: .whitespaces)), value >= 0 {
                return value
            }
        }
        return nil
    }
}

// MARK: - Chunked Transfer-Encoding Decoder

public enum HTTPChunkedDecoder {
    private static let crlf = Data([0x0D, 0x0A])

    /// Decodes a complete RFC 9112 chunked body. Returns `nil` if incomplete.
    public static func decode(
        from data: Data,
        maxBytes: Int = 32 * 1024 * 1024
    ) throws -> (body: Data, bytesConsumed: Int)? {
        var output = Data()
        var cursor = data.startIndex

        while true {
            guard let lineEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
                return nil
            }
            let sizeLine = String(decoding: data[cursor..<lineEnd.lowerBound], as: UTF8.self)
            let hexToken = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !hexToken.isEmpty, let chunkSize = Int(hexToken, radix: 16), chunkSize >= 0 else {
                throw HTTPParseError.invalidChunkedEncoding
            }

            cursor = lineEnd.upperBound

            if chunkSize == 0 {
                // Consume optional trailer headers until empty CRLF line
                while true {
                    guard let trailerEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
                        return nil
                    }
                    let isEmptyLine = (trailerEnd.lowerBound == cursor)
                    cursor = trailerEnd.upperBound
                    if isEmptyLine {
                        return (output, data.distance(from: data.startIndex, to: cursor))
                    }
                }
            }

            if output.count + chunkSize > maxBytes {
                throw HTTPParseError.bodyTooLarge
            }

            guard data.distance(from: cursor, to: data.endIndex) >= chunkSize + 2 else {
                return nil
            }
            let chunkEnd = data.index(cursor, offsetBy: chunkSize)
            output.append(data[cursor..<chunkEnd])

            let afterChunk = data.index(chunkEnd, offsetBy: 2)
            guard data[chunkEnd] == 0x0D && data[data.index(after: chunkEnd)] == 0x0A else {
                throw HTTPParseError.invalidChunkedEncoding
            }
            cursor = afterChunk
        }
    }

    static func decodeBestEffort(from data: Data, maxBytes: Int) -> Data? {
        var output = Data()
        var cursor = data.startIndex
        var decodedAny = false

        while cursor < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: cursor..<data.endIndex) else { break }
            let sizeLine = String(decoding: data[cursor..<lineEnd.lowerBound], as: UTF8.self)
            let hexToken = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !hexToken.isEmpty, let chunkSize = Int(hexToken, radix: 16), chunkSize >= 0 else {
                return decodedAny ? output : nil
            }
            cursor = lineEnd.upperBound
            if chunkSize == 0 { return output }
            if output.count + chunkSize > maxBytes { break }
            let avail = data.distance(from: cursor, to: data.endIndex)
            let take = min(avail, chunkSize)
            output.append(data[cursor..<data.index(cursor, offsetBy: take)])
            decodedAny = true
            cursor = data.index(cursor, offsetBy: take)
            if data.distance(from: cursor, to: data.endIndex) >= 2 &&
                data[cursor] == 0x0D && data[data.index(after: cursor)] == 0x0A {
                cursor = data.index(cursor, offsetBy: 2)
            }
        }
        return decodedAny ? output : nil
    }
}
