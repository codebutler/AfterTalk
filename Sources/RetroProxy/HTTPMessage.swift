// HTTPMessage.swift
// RetroProxy
//
// Tolerant HTTP/1.0 (RFC 1945) and HTTP/1.1 (RFC 9110 / RFC 9112) wire parser,
// overflow-safe & bounded RFC 9112 §7.1 chunked transfer-coding decoder, O(n)
// incremental response parser (with RFC 9110 §15.2 1xx informational response
// handling), RFC 3986 authority/IPv6 URI parser, and Classic Mac–friendly HTTP
// response serializer.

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
    ///     `Proxy-Authorization`) and `Referer` so private session tokens never leak to `web.archive.org`.
    ///   - via: This proxy's `Via` pseudonym (RFC 9110 §7.6.3), appended to the client's own.
    public func serializeUpstreamRequest(
        endpoint: HTTPTargetEndpoint,
        acceptEncoding: String = "gzip, deflate",
        stripCredentials: Bool = false,
        via: String? = nil
    ) -> Data {
        let isHTTPS = endpoint.scheme == "https"
        // A script may have copied a cookie's value, for example into a form, and the site compares the two.
        func unmarked(_ text: String) -> String { isHTTPS && !stripCredentials ? SecureCookie.unmarked(text) : text }
        let body = isHTTPS && !stripCredentials ? SecureCookie.unmarked(body) : body
        var lines: [String] = []
        lines.append("\(method) \(unmarked(endpoint.pathAndQuery)) HTTP/1.1")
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
            strippedHeaders.insert("referer")
        }

        var hasUserAgent = false
        for (name, value) in headers {
            let lower = name.lowercased()
            if strippedHeaders.contains(lower) { continue }
            if lower == "user-agent" { hasUserAgent = true }
            var value = value
            if lower == "cookie" {
                guard let cookies = SecureCookie.cookies(from: value, overHTTPS: isHTTPS) else { continue }
                value = cookies
            } else if lower == "referer" {
                value = unmarked(Self.referer(value, for: endpoint))
            } else {
                value = unmarked(value)
            }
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
        if let via {
            lines.append("Via: \(isHTTP10 ? "1.0" : "1.1") \(via)")
        }
        lines.append("Connection: close")
        if !body.isEmpty || method.uppercased() == "POST" || method.uppercased() == "PUT" {
            lines.append("Content-Length: \(body.count)")
        }

        let headString = lines.joined(separator: "\r\n") + "\r\n\r\n"
        var result = Data(HTTPHeaderText.bytes(of: headString))
        result.append(body)
        return result
    }
}

extension HTTPRequest {
    /// The address of the page that a request comes from, as it may be told to `endpoint`.
    ///
    /// Another site only learns the site, not the page, whose address may hold something private. That is what
    /// browsers do today ("strict-origin-when-cross-origin", W3C Referrer Policy §3.7), and old ones don't.
    static func referer(_ referer: String, for endpoint: HTTPTargetEndpoint) -> String {
        guard let page = HTTPTargetEndpoint.parse(absoluteURL: referer) else { return referer }
        guard page.host.lowercased() != endpoint.host.lowercased() || page.port != endpoint.port else { return referer }
        // The browser sees `http://` also for pages that the proxy gets with `https://`.
        if page.host.lowercased() == endpoint.host.lowercased(), page.port == 80,
           endpoint.scheme == "https", endpoint.port == 443 { return referer }
        return HTTPTargetEndpoint(scheme: page.scheme, host: page.host, port: page.port, pathAndQuery: "/").absoluteURLString
    }
}

extension HTTPRequest {
    /// Puts cookies into the request as a browser does that got them from `endpoint` and asks for the same address
    /// again (RFC 6265 §5.3 and §5.4).
    ///
    /// - Parameter headers: The values of `Set-Cookie` headers.
    mutating func takeCookies(_ headers: [String], from endpoint: HTTPTargetEndpoint) {
        func trimmed(_ text: some StringProtocol) -> String { text.trimmingCharacters(in: .whitespaces) }
        func name(of pair: String) -> Substring { pair.prefix { $0 != "=" } }
        var old = (headerValue(named: "Cookie") ?? "").split(separator: ";").map(trimmed)
        // A site may have several cookies of one name, for different paths.
        var new: [(pair: String, scope: [String])] = []
        let path = endpoint.pathAndQuery.prefix { $0 != "?" }
        let host = "." + endpoint.host.lowercased()
        for header in headers {
            let parts = header.split(separator: ";").map(trimmed)
            guard let pair = parts.first, pair.contains("=") else { continue }
            var attributes: [String: String] = [:]
            for part in parts.dropFirst() {
                let (key, value) = (name(of: part), part.drop { $0 != "=" }.dropFirst())
                attributes[trimmed(key).lowercased()] = trimmed(value)
            }
            let cookiePath = attributes["path"].flatMap { $0.hasPrefix("/") ? $0 : nil }
                ?? path.lastIndex(of: "/").flatMap { $0 == path.startIndex ? nil : String(path[..<$0]) } ?? "/"
            guard path == cookiePath || path.hasPrefix(cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/") else { continue }
            let domain = (attributes["domain"]?.lowercased() ?? "").drop { $0 == "." }
            guard domain.isEmpty || host.hasSuffix("." + domain) else { continue }
            let isDeleted = attributes["max-age"].flatMap { Int($0) }.map { $0 <= 0 }
                ?? attributes["expires"].flatMap(Self.cookieDate).map { $0 <= Date() } ?? false
            let scope = [String(name(of: pair)), String(domain), cookiePath]
            old.removeAll { name(of: $0) == name(of: pair) }
            new.removeAll { $0.scope == scope }
            if !isDeleted { new.append((attributes["secure"] != nil ? SecureCookie.marked(pair) : pair, scope)) }
        }
        // Those with longer paths come first. Sorting by the place too keeps the order of the others.
        let sorted = new.enumerated().sorted { ($1.element.scope[2].count, $0.offset) < ($0.element.scope[2].count, $1.offset) }
        let pairs = old + sorted.map(\.element.pair)
        self.headers.removeAll { $0.name.lowercased() == "cookie" }
        if !pairs.isEmpty { self.headers.append(("Cookie", pairs.joined(separator: "; "))) }
    }

    /// The date of a cookie's `Expires`, whose parts sites write in different ways (RFC 6265 §5.1.1).
    static func cookieDate(_ text: String) -> Date? {
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        var (day, month, year): (Int?, Int?, Int?) = (nil, nil, nil)
        var time: [Int]?
        for token in text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != ":" }) {
            let numbers = token.split(separator: ":").map { Int($0) }
            if time == nil, numbers.count == 3, !numbers.contains(nil) {
                time = numbers.compactMap(\.self)
            } else if let number = Int(token) {
                if day == nil, token.count <= 2 { day = number } else if year == nil { year = number }
            } else if month == nil {
                month = months.firstIndex(of: String(token.prefix(3))).map { $0 + 1 }
            }
        }
        guard let time, let day, let month, var year else { return nil }
        if year < 70 { year += 2000 } else if year < 100 { year += 1900 }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: time[0], minute: time[1], second: time[2]
        ))
    }
}

extension HTTPTargetEndpoint {
    /// Whether a browser takes this `Set-Cookie` value from here. Over plain HTTP, where anyone on the way can have put
    /// it in, no site may set a cookie that is for HTTPS only (RFC 6265bis §5.7, steps 8, 20 and 21).
    func maySetCookie(_ header: String) -> Bool {
        let lower = header.lowercased()
        let isForHTTPS = lower.split(separator: ";").dropFirst().contains { $0.trimmingCharacters(in: .whitespaces) == "secure" }
            || lower.hasPrefix("__host-") || lower.hasPrefix("__secure-")
        return scheme == "https" || !isForHTTPS
    }
}

/// Cookies that a site wants to get over HTTPS only (`Secure`, RFC 6265 §4.1.2.5).
///
/// The browser talks plain HTTP to the proxy, so it must not see `Secure`, or it would never send the cookie. Instead
/// the proxy puts a mark before the cookie's value. It takes the mark off again on the way to the site, and leaves the
/// cookie out of every request that is not sent over HTTPS. The mark is not in the name, by which the site
/// replaces and deletes the cookie.
enum SecureCookie {
    private static let mark = "aftertalk-https."

    /// `pair`, the `name=value` of a `Set-Cookie` header, with the mark.
    static func marked(_ pair: String) -> String {
        guard let equals = pair.firstIndex(of: "=") else { return mark + pair }
        let value = pair[pair.index(after: equals)...].drop { $0 == " " || $0 == "\t" }
        return pair[...equals] + mark + value
    }

    /// `text`, such as another header that a script put a cookie's value into, without marks. The mark has only characters that
    /// forms and scripts don't encode (WHATWG URL §5.2).
    static func unmarked(_ text: String) -> String {
        text.replacingOccurrences(of: mark, with: "")
    }

    /// The body of a request without marks.
    static func unmarked(_ body: Data) -> Data {
        let mark = Data(mark.utf8)
        guard var found = body.range(of: mark) else { return body }
        var result = Data()
        var start = body.startIndex
        while true {
            result.append(body[start..<found.lowerBound])
            start = found.upperBound
            guard let next = body.range(of: mark, in: start..<body.endIndex) else { break }
            found = next
        }
        result.append(body[start...])
        return result
    }

    /// The `Cookie` header for the site, or `nil` if nothing of it may be sent.
    ///
    /// - Parameter header: The header from the browser, `name=value` pairs with `;` between them (RFC 6265 §4.2.1).
    static func cookies(from header: String, overHTTPS: Bool) -> String? {
        guard header.contains(mark) else { return header }
        let cookies = header.split(separator: ";").compactMap { part -> String? in
            let pair = part.trimmingCharacters(in: .whitespaces)
            let value = pair.firstIndex(of: "=").map { pair.index(after: $0) } ?? pair.startIndex
            guard pair[value...].hasPrefix(mark) else { return pair }
            return overHTTPS ? String(pair[..<value] + pair[value...].dropFirst(mark.count)) : nil
        }
        return cookies.isEmpty ? nil : cookies.joined(separator: "; ")
    }
}

// MARK: - Header Text

/// Header bytes as text and back, without changing any.
///
/// Header fields may have bytes that are no valid UTF-8 (RFC 9110 §5.5), such as a name in Latin-1 or Shift_JIS from
/// an old browser or server. Each such byte becomes a private character, U+F780 to U+F7FF, and the same byte again
/// when the header is sent on.
enum HTTPHeaderText {
    private static let firstPrivate: UInt32 = 0xF700
    private static let privateRange: ClosedRange<UInt32> = 0xF780...0xF7FF

    static func text(of bytes: some Collection<UInt8>) -> String {
        let bytes = Array(bytes)
        guard bytes.contains(where: { $0 > 0x7F }) else { return String(decoding: bytes, as: UTF8.self) }
        var text = String.UnicodeScalarView()
        func keep(_ raw: ArraySlice<UInt8>) {
            text.append(contentsOf: raw.compactMap { Unicode.Scalar(firstPrivate + UInt32($0)) })
        }
        var parser = Unicode.UTF8.ForwardParser()
        var input = bytes.makeIterator()
        var position = 0
        while true {
            switch parser.parseScalar(from: &input) {
            case .valid(let encoded):
                let scalar = Unicode.UTF8.decode(encoded)
                // The private characters themselves, so that they don't turn into single bytes
                if privateRange.contains(scalar.value) {
                    keep(bytes[position..<(position + encoded.count)])
                } else {
                    text.append(scalar)
                }
                position += encoded.count
            case .error(let length):
                keep(bytes[position..<(position + length)])
                position += length
            case .emptyInput:
                return String(text)
            }
        }
    }

    static func bytes(of text: some StringProtocol) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            if privateRange.contains(scalar.value) {
                bytes.append(UInt8(scalar.value - firstPrivate))
            } else {
                bytes.append(contentsOf: UTF8.encode(scalar)!)
            }
        }
        return bytes
    }
}

// MARK: - HTTP Response

/// Parsed HTTP/1.0 or HTTP/1.1 response message (RFC 1945 §6 / RFC 9112 §4).
public struct HTTPResponse: Sendable, Equatable {
    /// HTTP version string (e.g. `"HTTP/1.0"` or `"HTTP/1.1"`).
    public var version: String
    /// Three-digit HTTP status code (RFC 9110 §15). Some sites use numbers above 599, which the standard doesn't define.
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

    /// This response with 301 instead of 308, and 302 instead of 307, for browsers from before those codes.
    ///
    /// - Parameter isRepeatable: Whether the request was a GET or HEAD. Others keep their code, because old browsers
    ///   follow a 301 or 302 after a POST with a GET, which loses the form (RFC 9110 §15.4.2 and §15.4.3).
    public func withRedirectForOldBrowsers(isRepeatable: Bool) -> HTTPResponse {
        guard isRepeatable, let code = [307: 302, 308: 301][statusCode] else { return self }
        var response = self
        response.statusCode = code
        response.reasonPhrase = Self.defaultReasonPhrase(for: code)
        return response
    }

    /// Performs a case-insensitive lookup (RFC 9110 §5.1) for the first response header matching `name`.
    public func headerValue(named name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.name.lowercased() == lower }?.value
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
        var strippedHeaders: Set<String> = [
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
        // Else the body has been unpacked.
        if headerValue(named: "Content-Encoding").map(HTTPDecompressor.passesOn) == true {
            strippedHeaders.remove("content-encoding")
        }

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
        var out = Data(HTTPHeaderText.bytes(of: headString))
        // RFC 9110 §9.3.2 & §15.4.5: HEAD, 1xx, 204, and 304 carry zero body bytes on the wire.
        if !omitBody && !isNoBodyStatus && statusCode != 304 {
            out.append(body)
        }
        return out
    }

    #if !os(WASI) // HTMLRewriter needs SwiftSoup, which the web demo does not include.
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
    #endif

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
        let version = parts.count >= 3 ? parts[parts.count - 1].uppercased() : "HTTP/1.0"
        // Links such as `<a href="my file.html">` were common, and some browsers send the space as it is. The version is
        // the last word then. RFC 9112 §3.2 would rather have the request refused, because it may be made to get past
        // a filter, but the proxy's own checks see the corrected address.
        let target = parts.count > 3
            ? parts[1].base[parts[1].startIndex..<parts[parts.count - 2].endIndex].replacingOccurrences(of: " ", with: "%20")
            : String(parts[1])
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

    fileprivate static let lfcrlf = Data([0x0A, 0x0D, 0x0A])
    fileprivate static let lflf = Data([0x0A, 0x0A])

    /// Locates the empty line that ends the headers. Lines may end in CR LF or in LF alone (RFC 9112 §2.2), so this
    /// is the first LF that is followed by another line end, whichever kind comes first.
    fileprivate static func findHeaderEnd(in data: Data) -> (Range<Data.Index>, Data.Index)? {
        let candidates = [data.range(of: lflf), data.range(of: lfcrlf)].compactMap { $0 }
        guard let range = candidates.min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        var end = range.lowerBound
        if end > data.startIndex, data[data.index(before: end)] == 0x0D { end = data.index(before: end) }
        return (data.startIndex..<end, range.upperBound)
    }

    /// Splits a header block into individual lines, normalizing `CRLF` to `LF`.
    fileprivate static func splitHeaderLines(_ head: Data) -> [String] {
        HTTPHeaderText.text(of: head)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
    }

    /// Parses RFC 9112 §5 header field-lines, unfolding legacy obs-fold continuations (RFC 1945 §4.2).
    /// - Parameter skipsInvalid: Leave out lines that are no header, as browsers do. Some old CGI scripts print them.
    fileprivate static func parseHeaders(_ lines: [String], skipsInvalid: Bool = false) throws -> [(String, String)] {
        var result: [(String, String)] = []
        result.reserveCapacity(lines.count)
        var skipped = false
        for line in lines {
            if line.isEmpty { continue }
            if skipped, line.hasPrefix(" ") || line.hasPrefix("\t") { continue }
            skipped = false
            // Legacy obs-fold continuation line starting with SP or HTAB.
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), !result.isEmpty {
                let last = result.removeLast()
                result.append((last.0, last.1 + " " + line.trimmingCharacters(in: .whitespaces)))
                continue
            }
            guard let colon = line.firstIndex(of: ":") else {
                if skipsInvalid { skipped = true; continue }
                throw HTTPParseError.invalidHeader(line)
            }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                if skipsInvalid { skipped = true; continue }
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

// MARK: - Incremental HTTP Request Reader

/// Collects one HTTP request from a TCP stream (RFC 9112 §3, §6), scanning every byte once.
///
/// ``HTTPWireParser/parseRequest(from:maxBodyBytes:)`` starts over on each call, which costs
/// quadratic time for a large body arriving in small segments.
public struct HTTPRequestReader: Sendable {
    private enum State: Sendable {
        case head
        /// `Content-Length` framing: complete once `total` bytes are buffered.
        case fixed(total: Int)
        /// Chunked framing, decoded by the incremental response parser, which shares it
        /// (RFC 9112 §7.1).
        case chunked(HTTPRequest, IncrementalHTTPResponseParser)
    }

    private let maxBodyBytes: Int
    private var state = State.head
    /// Received bytes. After a complete request, those that follow it.
    private(set) var buffer = Data()

    public init(maxBodyBytes: Int = 32 * 1024 * 1024) {
        self.maxBodyBytes = maxBodyBytes
    }

    /// Adds bytes that belong to whatever follows the request.
    mutating func appendTrailing(_ bytes: Data) {
        buffer.append(bytes)
    }

    /// Adds received bytes and returns the request once it is complete.
    public mutating func feed(_ bytes: Data) throws -> HTTPRequest? {
        if case .chunked(let request, var parser) = state {
            // `parser` must be the only owner of the body, or adding to it copies everything received so far.
            state = .head
            defer { state = .chunked(request, parser) }
            let response = try parser.feed(bytes)
            return response.map { Self.request(request, body: $0.body) }
        }

        // A header terminator can begin in the last three bytes of the previous segment.
        let scanStart = max(0, buffer.count - 3)
        buffer.append(bytes)
        if case .head = state {
            guard HTTPWireParser.findHeaderEnd(in: buffer[scanStart...]) != nil else {
                if buffer.count > HTTPWireParser.maxHeaderBytes { throw HTTPParseError.headerTooLarge }
                return nil
            }
            guard let (head, bodyStart) = HTTPWireParser.findHeaderEnd(in: buffer) else { return nil }
            if bodyStart > HTTPWireParser.maxHeaderBytes { throw HTTPParseError.headerTooLarge }
            let headers = try HTTPWireParser.parseHeaders(Array(HTTPWireParser.splitHeaderLines(buffer[head]).dropFirst()))
            if HTTPWireParser.isChunked(headers: headers) {
                let body = Data(buffer[bodyStart...])
                // Parse the head alone, as a request with an empty chunked body.
                guard let request = try HTTPWireParser.parseRequest(
                    from: buffer[..<bodyStart] + Data("0\r\n\r\n".utf8)
                )?.request else { return nil }
                buffer = Data()
                var parser = IncrementalHTTPResponseParser(maxBodyBytes: maxBodyBytes)
                _ = try parser.feed(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
                state = .chunked(request, parser)
                return try feed(body)
            }
            let length = HTTPWireParser.parseContentLength(headers: headers) ?? 0
            if length > maxBodyBytes { throw HTTPParseError.bodyTooLarge }
            state = .fixed(total: bodyStart + length)
        }
        guard case .fixed(let total) = state, buffer.count >= total,
              let parsed = try HTTPWireParser.parseRequest(from: buffer, maxBodyBytes: maxBodyBytes) else { return nil }
        buffer = Data(buffer.dropFirst(parsed.bytesConsumed))
        return parsed.request
    }

    private static func request(_ head: HTTPRequest, body: Data) -> HTTPRequest {
        var request = head
        request.body = body
        return request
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

    /// Signals upstream EOF (`channelInactive`) to complete close-delimited HTTP/1.0 bodies.
    ///
    /// A body that ends before its `Content-Length`, or without the last chunk, is incomplete and
    /// must not be passed on as complete (RFC 9112 §8), or a cut-off archive looks like a finished
    /// download. Only HTML is delivered as far as it goes: part of a page is readable, and old
    /// servers sometimes announce a wrong length.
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
        case .readingUntilEOF:
            state = .completed
            return makeResponse()
        case .readingFixedBody:
            guard isHTML, !body.isEmpty else { throw HTTPParseError.incomplete }
            state = .completed
            return makeResponse()
        case .readingChunkSize, .readingChunkData, .readingChunkCRLF:
            guard isHTML, decodedAnyChunk else { throw HTTPParseError.incomplete }
            state = .completed
            return makeResponse()
        case .readingChunkTrailers:
            // The last chunk has arrived, so the body is whole.
            state = .completed
            return makeResponse()
        case .completed:
            return nil
        }
    }

    /// Whether the response is an uncompressed HTML page. A cut-off compressed one can't be decoded.
    private var isHTML: Bool {
        func value(_ name: String) -> String? {
            headers.first { $0.name.lowercased() == name }?.value.lowercased()
        }
        guard value("content-encoding").map({ $0 == "identity" }) ?? true else { return false }
        return value("content-type")?.hasPrefix("text/html") ?? false
    }

    // MARK: - State Machine Driver

    private static let crlf = Data([0x0D, 0x0A])

    private mutating func advance() throws -> HTTPResponse? {
        while true {
            switch state {
            case .readingHeaders:
                guard let head = try takeHead() else { return nil }

                // RFC 9110 §15.2: 1xx informational responses (e.g. 100 Continue, 103 Early Hints)
                // precede the final response (except 101 Switching Protocols, which ends HTTP framing).
                if head.statusCode >= 100 && head.statusCode < 200 && head.statusCode != 101 {
                    continue
                }

                self.version = head.version
                self.statusCode = head.statusCode
                self.reasonPhrase = head.reasonPhrase
                self.headers = head.headers
                self.body.removeAll(keepingCapacity: false)

                // RFC 9112 §6.3 rule 1: HEAD, 101, 204, and 304 responses carry no message body.
                if isHeadResponse || head.statusCode == 101 || head.statusCode == 204 || head.statusCode == 304 {
                    state = .completed
                    return makeResponse()
                }

                // RFC 9112 §6.3 rule 3: chunked transfer-coding takes precedence over Content-Length.
                if HTTPWireParser.isChunked(headers: head.headers) {
                    state = .readingChunkSize
                    continue
                }

                // RFC 9112 §6.3 rule 5: fixed Content-Length framing.
                if let contentLength = HTTPWireParser.parseContentLength(headers: head.headers) {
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
                guard let chunkSize = try takeChunkSize() else { return nil }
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
                guard let lineEnd = pending.range(of: Self.crlf) else {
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

    /// The status line and headers of a response.
    private struct Head {
        let version: String
        let statusCode: Int
        let reasonPhrase: String
        let headers: [(name: String, value: String)]
    }

    /// Takes the status line and headers from the received bytes. Returns nil until all of them have arrived.
    private mutating func takeHead() throws -> Head? {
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
        guard let parsedCode = Int(afterVersion[..<codeEnd]), (100...999).contains(parsedCode) else {
            throw HTTPParseError.invalidStatusLine(statusLine)
        }
        let parsedReason: String
        if codeEnd < afterVersion.endIndex {
            parsedReason = String(afterVersion[afterVersion.index(after: codeEnd)...]).trimmingCharacters(in: .whitespaces)
        } else {
            parsedReason = HTTPResponse.defaultReasonPhrase(for: parsedCode)
        }

        let parsedHeaders = try HTTPWireParser.parseHeaders(Array(lines.dropFirst()), skipsInvalid: true)
        return Head(version: parsedVersion, statusCode: parsedCode, reasonPhrase: parsedReason, headers: parsedHeaders)
    }

    /// Takes the line with the size of the next chunk from the received bytes. Returns nil until it has arrived.
    private mutating func takeChunkSize() throws -> Int? {
        guard let lineEnd = pending.range(of: Self.crlf) else {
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
        return chunkSize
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
}
