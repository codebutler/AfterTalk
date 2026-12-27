// HTTPMessage.swift
// RetroProxy
//
// Tolerant HTTP/1.0 (RFC 1945) and HTTP/1.1 (RFC 9110 / RFC 9112) wire parser,
// overflow-safe & bounded RFC 9112 §7.1 chunked transfer-coding decoder, O(n)
// incremental response parser (with RFC 9110 §15.2 1xx informational response
// handling), RFC 3986 authority/IPv6 URI parser, and Classic Mac–friendly HTTP
// response serializer.

#if !os(WASI)
public import Foundation

// MARK: - HTTP Errors

/// Wire-framing and header-parsing errors emitted by ``HTTPWireParser``,
/// ``IncrementalHTTPResponseParser``, and ``HTTPChunkedDecoder`` (RFC 9112).
public enum HTTPParseError: Error, LocalizedError, Equatable, Sendable {
    /// More bytes are required before a complete HTTP message can be framed.
    case incomplete
    /// Request start-line violated RFC 9112 §3 (`METHOD SP request-target SP HTTP-version`).
    case invalidRequestLine(String)
    /// Response status-line violated RFC 9112 §4 (`HTTP-version SP status-code [SP reason]`).
    case invalidStatusLine(String)
    /// Header field-line lacked a valid `field-name ":" field-value` structure (RFC 9112 §5).
    case invalidHeader(String)
    /// Chunked transfer-coding framing violated RFC 9112 §7.1 (bad hex size, oversized extension line, or missing CRLF).
    case invalidChunkedEncoding
    /// Header or trailer section exceeded the configured safety ceiling before its CRLF terminator.
    case headerTooLarge
    /// Declared `Content-Length` or accumulated chunked payload exceeded the configured safety cap.
    case bodyTooLarge
    /// Neither an absolute-form request-target (RFC 9112 §3.2.2) nor a `Host` header (RFC 9110 §7.2) was present.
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

/// Normalized HTTP/HTTPS upstream destination parsed per RFC 3986 §3 (`scheme`,
/// `host`, `port`, and origin-form `pathAndQuery`).
///
/// Used both for interpreting Classic Mac proxy absolute-form request-targets
/// (`GET http://example.com/index.html HTTP/1.0`, RFC 9112 §3.2.2) and for building
/// origin-form upstream requests (RFC 9112 §3.2.1).
public struct HTTPTargetEndpoint: Sendable, Equatable {
    /// Lowercased URI scheme (`"http"` or `"https"`).
    public let scheme: String
    /// Target host name or literal IPv4/IPv6 address (stored without surrounding `[...]`).
    public let host: String
    /// Effective TCP port (`80` for default HTTP, `443` for default HTTPS).
    public let port: UInt16
    /// Origin-form request target (`path` plus optional `?query`, always starting with `"/"`).
    public let pathAndQuery: String

    /// Creates a normalized endpoint, lowercasing `scheme` and defaulting empty paths to `"/"`.
    public init(scheme: String, host: String, port: UInt16, pathAndQuery: String) {
        self.scheme = scheme.lowercased()
        self.host = host
        self.port = port
        self.pathAndQuery = pathAndQuery.isEmpty ? "/" : pathAndQuery
    }

    /// Standard default port for ``scheme`` (`443` for HTTPS, `80` for HTTP).
    public var defaultPort: UInt16 {
        scheme == "https" ? 443 : 80
    }

    /// RFC 9110 §7.2 `Host` header value, re-bracketing IPv6 literals per RFC 3986 §3.2.2
    /// (`[::1]` or `[::1]:8080`) and omitting the port when it matches ``defaultPort``.
    public var hostHeaderValue: String {
        let formattedHost = (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
        return port == defaultPort ? formattedHost : "\(formattedHost):\(port)"
    }

    /// Reconstructed absolute URI (`scheme://host[:port]/path[?query]`) with RFC 3986 §3.2.2
    /// bracketed IPv6 literals and without client-side fragments.
    public var absoluteURLString: String {
        "\(scheme)://\(hostHeaderValue)\(pathAndQuery)"
    }

    /// Returns a copy of this endpoint switched to `newScheme`, automatically translating
    /// standard default ports (`80` ↔ `443`) unless an explicit `newPort` is supplied.
    public func withScheme(_ newScheme: String, port newPort: UInt16? = nil) -> HTTPTargetEndpoint {
        let lower = newScheme.lowercased()
        let resolvedPort: UInt16
        if let newPort {
            resolvedPort = newPort
        } else if scheme == "http" && port == 80 && lower == "https" {
            resolvedPort = 443
        } else if scheme == "https" && port == 443 && lower == "http" {
            resolvedPort = 80
        } else {
            resolvedPort = port
        }
        return HTTPTargetEndpoint(scheme: lower, host: host, port: resolvedPort, pathAndQuery: pathAndQuery)
    }

    /// Parses an absolute HTTP(S) URI per RFC 3986 §3 (e.g.
    /// `"http://[::1]:8080/foo?bar=1#frag"` or `"https://example.com:8443/app"`).
    ///
    /// Strips any optional `userinfo@` prefix and client-side `#fragment` (RFC 9110 §7.1
    /// forbids transmitting fragments in HTTP request-targets).
    public static func parse(absoluteURL raw: String) -> HTTPTargetEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeRange = trimmed.range(of: "://") else { return nil }
        let scheme = String(trimmed[..<schemeRange.lowerBound]).lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }

        // Split authority from path/query/fragment per RFC 3986 §3.2 delimiters ("/", "?", "#").
        let afterScheme = trimmed[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        var authority = String(afterScheme[..<authorityEnd])
        var pathPart = authorityEnd < afterScheme.endIndex ? String(afterScheme[authorityEnd...]) : "/"

        // Strip `#fragment` (never sent on the wire per RFC 9110 §7.1).
        if let hashIdx = pathPart.firstIndex(of: "#") {
            pathPart = String(pathPart[..<hashIdx])
        }
        // RFC 9112 §3.2.1: origin-form must begin with "/" even when only "?query" was supplied.
        if pathPart.isEmpty {
            pathPart = "/"
        } else if pathPart.hasPrefix("?") {
            pathPart = "/" + pathPart
        }

        // Discard optional `userinfo@` subcomponent (RFC 3986 §3.2.1).
        if let atIdx = authority.lastIndex(of: "@") {
            authority = String(authority[authority.index(after: atIdx)...])
        }
        guard !authority.isEmpty else { return nil }

        let (host, parsedPort) = parseHostPort(authority)
        guard !host.isEmpty else { return nil }
        let port = parsedPort ?? (scheme == "https" ? 443 : 80)
        return HTTPTargetEndpoint(scheme: scheme, host: host, port: port, pathAndQuery: pathPart)
    }

    /// Parses an RFC 3986 §3.2.2–3.2.3 `host[:port]` authority string, handling
    /// bracketed IPv6 literals (`[::1]:8080`) as well as DNS names and IPv4 addresses.
    public static func parseHostPort(_ raw: String) -> (host: String, port: UInt16?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // RFC 3986 §3.2.2 IP-literal: "[" IPv6address "]" [":" port]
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
        // Only treat the last ":" as a port delimiter when it is followed by a valid UInt16
        // and there are no earlier colons (which would indicate an unbracketed IPv6 literal).
        if let colon = trimmed.lastIndex(of: ":"),
           trimmed[..<colon].firstIndex(of: ":") == nil,
           let port = UInt16(trimmed[trimmed.index(after: colon)...]) {
            let host = String(trimmed[..<colon])
            return (host, port)
        }
        return (trimmed, nil)
    }

    /// Returns `true` when `host` identifies a loopback, link-local, mDNS `.local`, or
    /// RFC 1918 / RFC 4193 private-network address (`localhost`, `*.local`, `127.0.0.0/8`,
    /// `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `169.254.0.0/16`, `::1`,
    /// `fe80::/10`, `fc00::/7`).
    ///
    /// Used by ``RetroHTTPProxyServer`` solely to avoid stalling on optimistic port-80 →
    /// port-443 HTTPS upgrades against plain-HTTP local/LAN servers (never to bypass
    /// HTML simplification or image transcoding).
    public static func isLocalOrPrivateHost(_ host: String) -> Bool {
        var lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("[") && lower.hasSuffix("]") {
            lower = String(lower.dropFirst().dropLast())
        }
        // Strip IPv6 zone index (`%en0`) if present (RFC 6874).
        if let pct = lower.firstIndex(of: "%") {
            lower = String(lower[..<pct])
        }
        if lower.isEmpty { return false }

        // RFC 6761 §6.3 (`localhost`) & RFC 6762 (mDNS `.local`).
        if lower == "localhost" || lower.hasSuffix(".localhost") || lower.hasSuffix(".local") {
            return true
        }

        // IPv4 literal check (`a.b.c.d`).
        let octets = lower.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4,
           let o0 = UInt8(octets[0]), let o1 = UInt8(octets[1]),
           UInt8(octets[2]) != nil, UInt8(octets[3]) != nil {
            if o0 == 127 || o0 == 10 || o0 == 0 { return true }
            if o0 == 172 && (16...31).contains(o1) { return true }
            if o0 == 192 && o1 == 168 { return true }
            if o0 == 169 && o1 == 254 { return true }
            return false
        }

        // IPv6 loopback (`::1`), unspecified (`::`), link-local (`fe80::/10`), ULA (`fc00::/7`),
        // and IPv4-mapped private literals (`::ffff:10.0.2.2`, `::ffff:127.0.0.1`).
        if lower == "::1" || lower == "::" || lower == "0:0:0:0:0:0:0:1" {
            return true
        }
        if lower.hasPrefix("::ffff:") {
            return isLocalOrPrivateHost(String(lower.dropFirst("::ffff:".count)))
        }
        if lower.contains(":") {
            let firstGroup = lower.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
            if let word = UInt16(firstGroup, radix: 16) {
                // `fe80::/10` (0xFE80...0xFEBF) or `fc00::/7` (0xFC00...0xFDFF).
                if (word & 0xFFC0) == 0xFE80 || (word & 0xFE00) == 0xFC00 {
                    return true
                }
            }
        }
        return false
    }
}

// MARK: - HTTP Request

/// Parsed HTTP/1.0 or HTTP/1.1 request message (RFC 1945 §5 / RFC 9112 §3).
///
/// Preserves header ordering and duplicate field names (e.g. multiple `Cookie` lines)
/// as sent by vintage browsers, and supports both proxy absolute-form targets
/// (`GET http://example.com/ HTTP/1.0`) and origin-form targets (`GET / HTTP/1.1`).
public struct HTTPRequest: Sendable, Equatable {
    /// Uppercased HTTP request method token (e.g. `"GET"`, `"POST"`, `"HEAD"`, `"CONNECT"`).
    public var method: String
    /// Raw request-target token as transmitted in the start-line (RFC 9112 §3.2).
    public var target: String
    /// HTTP protocol version string (e.g. `"HTTP/1.0"` or `"HTTP/1.1"`).
    public var version: String
    /// Ordered list of HTTP header `(name, value)` pairs preserving original casing.
    public var headers: [(name: String, value: String)]
    /// Decoded request payload bytes (already de-chunked if received with `Transfer-Encoding: chunked`).
    public var body: Data

    /// Creates an HTTP request value.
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

    /// Performs a case-insensitive lookup (RFC 9110 §5.1) for the first header matching `name`.
    public func headerValue(named name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.name.lowercased() == lower }?.value
    }

    /// Returns `true` when the client spoke HTTP/1.0 (RFC 1945), which does not support
    /// `Transfer-Encoding: chunked` or persistent connections by default.
    public var isHTTP10: Bool {
        version.uppercased() == "HTTP/1.0"
    }

    /// Resolves the upstream destination from this request's `target` and `Host` header:
    /// 1. Absolute-form (`GET http://host/path HTTP/1.0`, RFC 9112 §3.2.2) — standard for
    ///    Classic Mac HTTP proxies (Netscape, IE, MacWeb, Classilla).
    /// 2. Authority-form (`CONNECT host:443 HTTP/1.1`, RFC 9112 §3.2.3).
    /// 3. Origin-form (`GET /path HTTP/1.1`, RFC 9112 §3.2.1) combined with `Host` (RFC 9110 §7.2).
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

    /// Serializes an RFC 9112 §3.2.1 origin-form HTTP/1.1 request for the upstream origin
    /// server, stripping hop-by-hop proxy headers (RFC 9110 §7.6.1), normalizing `Host`,
    /// advertising `gzip, deflate`, and sending `Connection: close`.
    ///
    /// - Parameters:
    ///   - endpoint: Resolved upstream endpoint (used for `Host` and origin-form path).
    ///   - acceptEncoding: Encodings advertised upstream (default `"gzip, deflate"`).
    ///   - stripCredentials: When `true` (e.g. Wayback Machine rerouting to a third-party
    ///     archive host), strips origin-specific credential headers (`Cookie`, `Authorization`,
    ///     `Proxy-Authorization`) so private session tokens never leak to `web.archive.org`.
    public func serializeUpstreamRequest(
        endpoint: HTTPTargetEndpoint,
        acceptEncoding: String = "gzip, deflate",
        stripCredentials: Bool = false
    ) -> Data {
        var lines: [String] = []
        lines.append("\(method) \(endpoint.pathAndQuery) HTTP/1.1")
        lines.append("Host: \(endpoint.hostHeaderValue)")

        // RFC 9110 §7.6.1 hop-by-hop headers plus proxy-only headers that must not leak upstream.
        var strippedHeaders: Set<String> = [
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
        // When routing to a third-party archive host (Wayback Machine), never forward
        // origin-bound session cookies or HTTP Authorization credentials.
        if stripCredentials {
            strippedHeaders.insert("cookie")
            strippedHeaders.insert("authorization")
        }

        var hasUserAgent = false
        for (name, value) in headers {
            let lower = name.lowercased()
            if strippedHeaders.contains(lower) { continue }
            if lower == "user-agent" { hasUserAgent = true }
            lines.append("\(name): \(value)")
        }
        // Provide a sensible User-Agent if a minimalist 68k client (e.g. MacWeb) omitted one.
        if !hasUserAgent {
            lines.append("User-Agent: Mozilla/4.0 (compatible; AfterTalk RetroProxy)")
        }
        // Request only encodings our pure-Swift inflater decodes (never brotli/zstd).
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

/// Parsed HTTP/1.0 or HTTP/1.1 response message (RFC 1945 §6 / RFC 9112 §4).
public struct HTTPResponse: Sendable, Equatable {
    /// HTTP version string (e.g. `"HTTP/1.0"` or `"HTTP/1.1"`).
    public var version: String
    /// Three-digit HTTP status code (RFC 9110 §15, range `100...599`).
    public var statusCode: Int
    /// Optional human-readable reason phrase (RFC 9112 §4).
    public var reasonPhrase: String
    /// Ordered list of HTTP response header `(name, value)` pairs.
    public var headers: [(name: String, value: String)]
    /// Decoded response payload bytes (already de-chunked when parsed from chunked streams).
    public var body: Data

    /// Creates an HTTP response, filling in a standard RFC 9110 reason phrase when omitted.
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

    /// Performs a case-insensitive lookup (RFC 9110 §5.1) for the first response header matching `name`.
    public func headerValue(named name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.name.lowercased() == lower }?.value
    }

    /// Returns all header values matching `name` case-insensitively (e.g. multiple `Set-Cookie` lines).
    public func headerValues(named name: String) -> [String] {
        let lower = name.lowercased()
        return headers.filter { $0.name.lowercased() == lower }.map(\.value)
    }

    /// Replaces any existing headers matching `name` (case-insensitively) with a single header.
    public mutating func setHeader(_ name: String, value: String) {
        let lower = name.lowercased()
        headers.removeAll { $0.name.lowercased() == lower }
        headers.append((name, value))
    }

    /// Removes all headers matching `name` case-insensitively.
    public mutating func removeHeader(_ name: String) {
        let lower = name.lowercased()
        headers.removeAll { $0.name.lowercased() == lower }
    }

    /// Serializes a clean, uncompressed HTTP/1.0 or HTTP/1.1 response tailored for
    /// Classic Mac OS browsers:
    /// - Never emits `Transfer-Encoding: chunked` (RFC 1945 HTTP/1.0 clients such as
    ///   Netscape 1–4 and MacWeb do not implement RFC 9112 §7.1 chunking).
    /// - Follows RFC 9110 §8.6 `Content-Length` rules strictly:
    ///   - Never sends `Content-Length` on `1xx` or `204 No Content`.
    ///   - On `HEAD` (`omitBody == true`) and `304 Not Modified`, preserves any valid
    ///     origin `Content-Length` rather than synthesizing `Content-Length: 0`, and
    ///     omits `Content-Length` if unknown.
    ///   - On all other responses, emits exact `Content-Length: \(body.count)`.
    /// - Strips modern security/upgrade headers (`Strict-Transport-Security` RFC 6797,
    ///   `Content-Security-Policy`, `Alt-Svc`, `Cross-Origin-*`) and emits `Connection: close`.
    public func serializeForClassicClient(
        clientHTTPVersion: String = "HTTP/1.0",
        omitBody: Bool = false
    ) -> Data {
        let outVersion = clientHTTPVersion.uppercased() == "HTTP/1.1" ? "HTTP/1.1" : "HTTP/1.0"
        var lines: [String] = []
        lines.append("\(outVersion) \(statusCode) \(reasonPhrase)")

        // Strip framing headers (recomputed below), hop-by-hop headers (RFC 9110 §7.6.1),
        // and HTTPS-enforcement headers (HSTS RFC 6797, CSP, Alt-Svc, COOP/COEP/CORP).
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

        let originalContentLength = headerValue(named: "Content-Length")?.trimmingCharacters(in: .whitespaces)

        for (name, value) in headers {
            if strippedHeaders.contains(name.lowercased()) { continue }
            lines.append("\(name): \(value)")
        }

        // RFC 9110 §8.6:
        // - MUST NOT send Content-Length in 1xx or 204 responses.
        // - HEAD (omitBody) and 304 responses represent metadata of the selected resource:
        //   preserve original Content-Length if known; do NOT overwrite it with `0`.
        let isNoBodyStatus = (statusCode >= 100 && statusCode < 200) || statusCode == 204
        if isNoBodyStatus {
            // Omit Content-Length entirely per RFC 9110 §8.6.
        } else if omitBody || statusCode == 304 {
            if let origLen = originalContentLength, Int(origLen) != nil {
                lines.append("Content-Length: \(origLen)")
            }
        } else {
            lines.append("Content-Length: \(body.count)")
        }

        lines.append("Connection: close")

        let headString = lines.joined(separator: "\r\n") + "\r\n\r\n"
        var out = Data(headString.utf8)
        // RFC 9110 §9.3.2 & §15.4.5: HEAD, 1xx, 204, and 304 carry zero body bytes on the wire.
        if !omitBody && !isNoBodyStatus && statusCode != 304 {
            out.append(body)
        }
        return out
    }

    /// Builds a minimal HTML 4.01 Transitional error page readable on any 68k/PPC browser.
    /// Encodes all non-ASCII characters as HTML numeric character references (`&#...;`)
    /// so the emitted bytes strictly match the declared `charset=iso-8859-1` with no mojibake.
    public static func plainError(
        statusCode: Int,
        title: String,
        message: String,
        clientHTTPVersion: String = "HTTP/1.0"
    ) -> HTTPResponse {
        let escapedTitle = HTMLRewriter.encodeNonASCIIAsNumericEntities(HTMLRewriter.escapeHTML(title))
        let escapedMsg = HTMLRewriter.encodeNonASCIIAsNumericEntities(HTMLRewriter.escapeHTML(message))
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

    /// Standard RFC 9110 §15 reason phrase lookup for common HTTP status codes.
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

/// Wire parser for HTTP/1.0 (RFC 1945) and HTTP/1.1 (RFC 9112) requests and responses.
///
/// Tolerates both canonical `CRLF` (`\r\n`) and bare `LF` (`\n`) line endings (per
/// RFC 9112 §2.2 line-ending robustness guidance) as well as legacy obs-fold header
/// continuations (RFC 1945 §4.2). Enforces ``maxHeaderBytes`` before parsing even when
/// the header terminator is present in the same read.
public enum HTTPWireParser {
    /// Safety cap on HTTP header section length (64 KiB) to guard against slowloris/unbounded headers.
    public static let maxHeaderBytes = 64 * 1024

    /// Incrementally parses a complete HTTP request from `buffer` per RFC 9112 §3 and §6.
    ///
    /// - Parameters:
    ///   - buffer: Accumulated inbound bytes from the client TCP stream.
    ///   - maxBodyBytes: Maximum permitted request body size in bytes.
    /// - Returns: `(request, bytesConsumed)` once a full request is available, or `nil`
    ///   if additional bytes are required.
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

        // Enforce header size cap even when the CRLFCRLF delimiter arrived in the same read.
        let headerBytes = buffer.distance(from: buffer.startIndex, to: bodyStart)
        if headerBytes > maxHeaderBytes {
            throw HTTPParseError.headerTooLarge
        }

        let headData = buffer[headRange]
        let lines = splitHeaderLines(headData)
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw HTTPParseError.invalidRequestLine("")
        }

        // RFC 9112 §3: request-line = method SP request-target SP HTTP-version
        // (HTTP/0.9-style 2-token lines default to HTTP/1.0 for vintage tolerance).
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

        // RFC 9112 §6.3 rule 3: Transfer-Encoding takes precedence over Content-Length.
        if isChunked(headers: headers) {
            guard let decoded = try HTTPChunkedDecoder.decode(from: remaining, maxBytes: maxBodyBytes) else {
                return nil
            }
            let req = HTTPRequest(method: method, target: target, version: version, headers: headers, body: decoded.body)
            return (req, headerBytes + decoded.bytesConsumed)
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
        return (req, headerBytes + contentLength)
    }

    /// Parses an HTTP response from `buffer` per RFC 9112 §4 and §6.3, automatically
    /// skipping leading `1xx` informational responses (`100 Continue`, `103 Early Hints`,
    /// RFC 9110 §15.2) until the final response is complete.
    public static func parseResponse(
        from buffer: Data,
        eofReached: Bool,
        isHeadResponse: Bool = false,
        maxBodyBytes: Int = 32 * 1024 * 1024
    ) throws -> HTTPResponse? {
        var parser = IncrementalHTTPResponseParser(
            isHeadResponse: isHeadResponse,
            maxBodyBytes: maxBodyBytes
        )
        if let response = try parser.feed(buffer) {
            return response
        }
        if eofReached {
            return try parser.finishEOF()
        }
        return nil
    }

    // MARK: - Internal Header Utilities

    fileprivate static let crlfcrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
    fileprivate static let lflf = Data([0x0A, 0x0A])

    /// Locates the end-of-headers empty line (`CRLF CRLF`, falling back to `LF LF` per RFC 9112 §2.2).
    fileprivate static func findHeaderEnd(in data: Data) -> (Range<Data.Index>, Data.Index)? {
        if let range = data.range(of: crlfcrlf) {
            return (data.startIndex..<range.lowerBound, range.upperBound)
        }
        if let range = data.range(of: lflf) {
            return (data.startIndex..<range.lowerBound, range.upperBound)
        }
        return nil
    }

    /// Splits a header block into individual lines, normalizing `CRLF` to `LF`.
    fileprivate static func splitHeaderLines(_ head: Data) -> [String] {
        let str = String(decoding: head, as: UTF8.self)
        return str
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
    }

    /// Parses RFC 9112 §5 header field-lines, unfolding legacy obs-fold continuations (RFC 1945 §4.2).
    fileprivate static func parseHeaders(_ lines: [String]) throws -> [(String, String)] {
        var result: [(String, String)] = []
        result.reserveCapacity(lines.count)
        for line in lines {
            if line.isEmpty { continue }
            // Legacy obs-fold continuation line starting with SP or HTAB.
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

    fileprivate static func isChunked(headers: [(String, String)]) -> Bool {
        for (k, v) in headers where k.lowercased() == "transfer-encoding" {
            if v.lowercased().contains("chunked") { return true }
        }
        return false
    }

    fileprivate static func parseContentLength(headers: [(String, String)]) -> Int? {
        for (k, v) in headers where k.lowercased() == "content-length" {
            if let value = Int(v.trimmingCharacters(in: .whitespaces)), value >= 0 {
                return value
            }
        }
        return nil
    }
}

// MARK: - O(n) Incremental HTTP Response Parser

/// Streaming O(n) HTTP/1.0–1.1 response parser (RFC 9112 §4, §6.3, §7.1) that processes
/// each received TCP byte once without quadratic rescanning.
///
/// Handles:
/// - Leading `1xx` informational responses (`100 Continue`, `103 Early Hints`, RFC 9110 §15.2)
///   by discarding the informational header block and continuing to read the final response.
/// - Strict header size limits (`HTTPWireParser.maxHeaderBytes`) enforced even when headers
///   and body arrive in the same TCP segment.
/// - Overflow-safe, bounded incremental chunked transfer-coding (`HTTPChunkedDecoder.maxChunkLineBytes`,
///   `HTTPChunkedDecoder.maxTrailerBytes`, `maxBodyBytes`).
/// - Fixed `Content-Length` bodies and HTTP/1.0 close-delimited bodies.
public struct IncrementalHTTPResponseParser: Sendable {
    private enum State: Sendable {
        case readingHeaders
        case readingFixedBody(remaining: Int)
        case readingChunkSize
        case readingChunkData(remaining: Int)
        case readingChunkCRLF
        case readingChunkTrailers(accumulatedBytes: Int)
        case readingUntilEOF
        case completed
    }

    private let isHeadResponse: Bool
    private let maxBodyBytes: Int
    private let maxHeaderBytes: Int
    private var state: State = .readingHeaders
    private var pending = Data()
    private var version: String = "HTTP/1.1"
    private var statusCode: Int = 200
    private var reasonPhrase: String = "OK"
    private var headers: [(name: String, value: String)] = []
    private var body = Data()
    private var decodedAnyChunk = false

    /// Creates a fresh incremental HTTP response parser.
    public init(
        isHeadResponse: Bool = false,
        maxBodyBytes: Int = 32 * 1024 * 1024,
        maxHeaderBytes: Int = HTTPWireParser.maxHeaderBytes
    ) {
        self.isHeadResponse = isHeadResponse
        self.maxBodyBytes = maxBodyBytes
        self.maxHeaderBytes = maxHeaderBytes
    }

    /// `true` once any bytes have been fed into this parser.
    public var hasReceivedData: Bool {
        !pending.isEmpty || !body.isEmpty || {
            if case .readingHeaders = state { return false }
            return true
        }()
    }

    /// Feeds newly arrived bytes from the upstream TCP/TLS socket and returns the completed
    /// ``HTTPResponse`` as soon as framing finishes, or `nil` while more bytes are needed.
    public mutating func feed(_ chunk: Data) throws -> HTTPResponse? {
        guard case .completed = state else {
            if !chunk.isEmpty {
                pending.append(chunk)
            }
            return try advance()
        }
        return nil
    }

    /// Signals upstream EOF (`channelInactive`) to complete close-delimited HTTP/1.0 bodies
    /// or return a best-effort truncated body when permissible.
    public mutating func finishEOF() throws -> HTTPResponse? {
        if let already = try advance() {
            return already
        }
        switch state {
        case .readingHeaders:
            if !pending.isEmpty {
                throw HTTPParseError.invalidStatusLine("Truncated response headers")
            }
            return nil
        case .readingFixedBody, .readingUntilEOF:
            state = .completed
            return makeResponse()
        case .readingChunkSize, .readingChunkData, .readingChunkCRLF, .readingChunkTrailers:
            // Tolerate legacy servers that drop TCP after sending partial valid chunks.
            if decodedAnyChunk {
                state = .completed
                return makeResponse()
            }
            throw HTTPParseError.invalidChunkedEncoding
        case .completed:
            return nil
        }
    }

    // MARK: - State Machine Driver

    private mutating func advance() throws -> HTTPResponse? {
        let crlf = Data([0x0D, 0x0A])

        while true {
            switch state {
            case .readingHeaders:
                guard let (headRange, bodyStart) = HTTPWireParser.findHeaderEnd(in: pending) else {
                    if pending.count > maxHeaderBytes {
                        throw HTTPParseError.headerTooLarge
                    }
                    return nil
                }

                // Enforce header size cap BEFORE decoding even when CRLFCRLF arrived in one read.
                let headerByteCount = pending.distance(from: pending.startIndex, to: bodyStart)
                if headerByteCount > maxHeaderBytes {
                    throw HTTPParseError.headerTooLarge
                }

                let headData = Data(pending[headRange])
                pending.removeSubrange(pending.startIndex..<bodyStart)

                let lines = HTTPWireParser.splitHeaderLines(headData)
                guard let statusLine = lines.first, !statusLine.isEmpty else {
                    throw HTTPParseError.invalidStatusLine("")
                }

                // RFC 9112 §4: status-line = HTTP-version SP status-code [ SP [ reason-phrase ] ]
                guard let sp1 = statusLine.firstIndex(of: " ") else {
                    throw HTTPParseError.invalidStatusLine(statusLine)
                }
                let parsedVersion = String(statusLine[..<sp1]).uppercased()
                guard parsedVersion.hasPrefix("HTTP/") else {
                    throw HTTPParseError.invalidStatusLine(statusLine)
                }
                let afterVersion = statusLine[statusLine.index(after: sp1)...].drop(while: { $0 == " " })
                let codeEnd = afterVersion.firstIndex(of: " ") ?? afterVersion.endIndex
                guard let parsedCode = Int(afterVersion[..<codeEnd]), parsedCode >= 100, parsedCode <= 599 else {
                    throw HTTPParseError.invalidStatusLine(statusLine)
                }
                let parsedReason: String
                if codeEnd < afterVersion.endIndex {
                    parsedReason = String(afterVersion[afterVersion.index(after: codeEnd)...]).trimmingCharacters(in: .whitespaces)
                } else {
                    parsedReason = HTTPResponse.defaultReasonPhrase(for: parsedCode)
                }

                let parsedHeaders = try HTTPWireParser.parseHeaders(Array(lines.dropFirst()))

                // RFC 9110 §15.2: 1xx informational responses (e.g. 100 Continue, 103 Early Hints)
                // precede the final response (except 101 Switching Protocols, which ends HTTP framing).
                if parsedCode >= 100 && parsedCode < 200 && parsedCode != 101 {
                    continue
                }

                self.version = parsedVersion
                self.statusCode = parsedCode
                self.reasonPhrase = parsedReason
                self.headers = parsedHeaders
                self.body.removeAll(keepingCapacity: false)

                // RFC 9112 §6.3 rule 1: HEAD, 101, 204, and 304 responses carry no message body.
                if isHeadResponse || parsedCode == 101 || parsedCode == 204 || parsedCode == 304 {
                    state = .completed
                    return makeResponse()
                }

                // RFC 9112 §6.3 rule 3: chunked transfer-coding takes precedence over Content-Length.
                if HTTPWireParser.isChunked(headers: parsedHeaders) {
                    state = .readingChunkSize
                    continue
                }

                // RFC 9112 §6.3 rule 5: fixed Content-Length framing.
                if let contentLength = HTTPWireParser.parseContentLength(headers: parsedHeaders) {
                    if contentLength > maxBodyBytes {
                        throw HTTPParseError.bodyTooLarge
                    }
                    if contentLength == 0 {
                        state = .completed
                        return makeResponse()
                    }
                    body.reserveCapacity(min(contentLength, 64 * 1024))
                    state = .readingFixedBody(remaining: contentLength)
                    continue
                }

                // RFC 9112 §6.3 rule 8: close-delimited body (standard for HTTP/1.0).
                state = .readingUntilEOF
                continue

            case .readingFixedBody(let remaining):
                guard !pending.isEmpty else { return nil }
                let take = min(remaining, pending.count)
                let endIdx = pending.index(pending.startIndex, offsetBy: take)
                body.append(pending[pending.startIndex..<endIdx])
                pending.removeSubrange(pending.startIndex..<endIdx)
                let nextRemaining = remaining - take
                if nextRemaining == 0 {
                    state = .completed
                    return makeResponse()
                }
                state = .readingFixedBody(remaining: nextRemaining)
                return nil

            case .readingUntilEOF:
                guard !pending.isEmpty else { return nil }
                // Overflow-safe check before appending close-delimited bytes.
                if pending.count > maxBodyBytes - body.count {
                    throw HTTPParseError.bodyTooLarge
                }
                body.append(pending)
                pending.removeAll(keepingCapacity: true)
                return nil

            case .readingChunkSize:
                guard let lineEnd = pending.range(of: crlf) else {
                    // Bound unfinished chunk-size/extension lines so malicious streams cannot grow unbounded.
                    if pending.count > HTTPChunkedDecoder.maxChunkLineBytes {
                        throw HTTPParseError.invalidChunkedEncoding
                    }
                    return nil
                }
                let lineBytes = pending.distance(from: pending.startIndex, to: lineEnd.upperBound)
                if lineBytes > HTTPChunkedDecoder.maxChunkLineBytes {
                    throw HTTPParseError.invalidChunkedEncoding
                }

                let sizeLine = String(decoding: pending[pending.startIndex..<lineEnd.lowerBound], as: UTF8.self)
                pending.removeSubrange(pending.startIndex..<lineEnd.upperBound)

                // RFC 9112 §7.1.1: discard optional `;chunk-ext` parameters after chunk-size hex digits.
                let hexToken = sizeLine.split(separator: ";", maxSplits: 1).first?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                guard !hexToken.isEmpty, let chunkSize = Int(hexToken, radix: 16), chunkSize >= 0 else {
                    throw HTTPParseError.invalidChunkedEncoding
                }

                if chunkSize == 0 {
                    state = .readingChunkTrailers(accumulatedBytes: 0)
                    continue
                }

                // Overflow-safe body limit check (`chunkSize > maxBodyBytes - body.count` cannot overflow).
                if chunkSize > maxBodyBytes - body.count {
                    throw HTTPParseError.bodyTooLarge
                }
                state = .readingChunkData(remaining: chunkSize)
                continue

            case .readingChunkData(let remaining):
                guard !pending.isEmpty else { return nil }
                let take = min(remaining, pending.count)
                let endIdx = pending.index(pending.startIndex, offsetBy: take)
                body.append(pending[pending.startIndex..<endIdx])
                pending.removeSubrange(pending.startIndex..<endIdx)
                decodedAnyChunk = true
                let nextRemaining = remaining - take
                if nextRemaining == 0 {
                    state = .readingChunkCRLF
                    continue
                }
                state = .readingChunkData(remaining: nextRemaining)
                return nil

            case .readingChunkCRLF:
                guard pending.count >= 2 else { return nil }
                let i0 = pending.startIndex
                let i1 = pending.index(after: i0)
                guard pending[i0] == 0x0D && pending[i1] == 0x0A else {
                    throw HTTPParseError.invalidChunkedEncoding
                }
                pending.removeSubrange(i0..<pending.index(after: i1))
                state = .readingChunkSize
                continue

            case .readingChunkTrailers(let accumulated):
                guard let lineEnd = pending.range(of: crlf) else {
                    // Bound unfinished trailer lines against unbounded memory growth.
                    if pending.count > HTTPChunkedDecoder.maxTrailerBytes - accumulated {
                        throw HTTPParseError.headerTooLarge
                    }
                    return nil
                }
                let lineBytes = pending.distance(from: pending.startIndex, to: lineEnd.upperBound)
                if lineBytes > HTTPChunkedDecoder.maxTrailerBytes - accumulated {
                    throw HTTPParseError.headerTooLarge
                }
                let isEmptyLine = (lineEnd.lowerBound == pending.startIndex)
                pending.removeSubrange(pending.startIndex..<lineEnd.upperBound)
                if isEmptyLine {
                    state = .completed
                    return makeResponse()
                }
                state = .readingChunkTrailers(accumulatedBytes: accumulated + lineBytes)
                continue

            case .completed:
                return nil
            }
        }
    }

    private func makeResponse() -> HTTPResponse {
        HTTPResponse(
            version: version,
            statusCode: statusCode,
            reasonPhrase: reasonPhrase,
            headers: headers,
            body: body
        )
    }
}

// MARK: - Chunked Transfer-Encoding Decoder

/// Stateful RFC 9112 §7.1 chunked transfer-coding decoder with overflow-safe bounds
/// and strict limits on chunk-extension lines and trailer sections.
public enum HTTPChunkedDecoder {
    /// Maximum allowed length (8 KiB) for a single `chunk-size [chunk-ext] CRLF` line.
    public static let maxChunkLineBytes = 8 * 1024
    /// Maximum cumulative bytes (64 KiB) allowed across the optional RFC 9112 §7.1.2 trailer section.
    public static let maxTrailerBytes = 64 * 1024

    private static let crlf = Data([0x0D, 0x0A])

    /// Decodes a complete RFC 9112 §7.1 chunked body from `data`.
    ///
    /// - Parameters:
    ///   - data: Raw chunked payload starting at the first `chunk-size` line.
    ///   - maxBytes: Upper bound on decoded output bytes.
    /// - Returns: `(body, bytesConsumed)` once the terminal `0` chunk and empty trailer
    ///   terminator line have been consumed, or `nil` if more bytes are needed.
    public static func decode(
        from data: Data,
        maxBytes: Int = 32 * 1024 * 1024
    ) throws -> (body: Data, bytesConsumed: Int)? {
        var output = Data()
        var cursor = data.startIndex

        while true {
            guard let lineEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
                // Reject oversized unfinished chunk-size/extension lines immediately.
                if data.distance(from: cursor, to: data.endIndex) > maxChunkLineBytes {
                    throw HTTPParseError.invalidChunkedEncoding
                }
                return nil
            }
            let lineLen = data.distance(from: cursor, to: lineEnd.upperBound)
            if lineLen > maxChunkLineBytes {
                throw HTTPParseError.invalidChunkedEncoding
            }

            // RFC 9112 §7.1.1: discard optional `;chunk-ext` parameters after chunk-size hex digits.
            let sizeLine = String(decoding: data[cursor..<lineEnd.lowerBound], as: UTF8.self)
            let hexToken = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !hexToken.isEmpty, let chunkSize = Int(hexToken, radix: 16), chunkSize >= 0 else {
                throw HTTPParseError.invalidChunkedEncoding
            }

            cursor = lineEnd.upperBound

            // RFC 9112 §7.1: `last-chunk` (`0`) is followed by 0+ bounded trailer lines and an empty CRLF.
            if chunkSize == 0 {
                var trailerBytes = 0
                while true {
                    guard let trailerEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
                        if data.distance(from: cursor, to: data.endIndex) > maxTrailerBytes - trailerBytes {
                            throw HTTPParseError.headerTooLarge
                        }
                        return nil
                    }
                    let tLen = data.distance(from: cursor, to: trailerEnd.upperBound)
                    if tLen > maxTrailerBytes - trailerBytes {
                        throw HTTPParseError.headerTooLarge
                    }
                    trailerBytes += tLen
                    let isEmptyLine = (trailerEnd.lowerBound == cursor)
                    cursor = trailerEnd.upperBound
                    if isEmptyLine {
                        return (output, data.distance(from: data.startIndex, to: cursor))
                    }
                }
            }

            // Overflow-safe check (avoids signed Int overflow for crafted `7fffffffffffffff` chunk sizes).
            if chunkSize > maxBytes - output.count {
                throw HTTPParseError.bodyTooLarge
            }

            // Require both the `chunkSize` data bytes and the trailing CRLF frame terminator
            // without risking `chunkSize + 2` overflow.
            let available = data.distance(from: cursor, to: data.endIndex)
            guard available >= 2 && chunkSize <= available - 2 else {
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

    /// Best-effort fallback decoder invoked only when an upstream server closes the TCP
    /// socket prematurely without emitting the terminal `0\r\n\r\n` last-chunk.
    static func decodeBestEffort(from data: Data, maxBytes: Int) -> Data? {
        var output = Data()
        var cursor = data.startIndex
        var decodedAny = false

        while cursor < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: cursor..<data.endIndex) else { break }
            if data.distance(from: cursor, to: lineEnd.upperBound) > maxChunkLineBytes {
                return decodedAny ? output : nil
            }
            let sizeLine = String(decoding: data[cursor..<lineEnd.lowerBound], as: UTF8.self)
            let hexToken = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !hexToken.isEmpty, let chunkSize = Int(hexToken, radix: 16), chunkSize >= 0 else {
                return decodedAny ? output : nil
            }
            cursor = lineEnd.upperBound
            if chunkSize == 0 { return output }
            // Overflow-safe cap check.
            if chunkSize > maxBytes - output.count { break }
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
#endif
