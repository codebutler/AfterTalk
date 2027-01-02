// HTTPTargetEndpoint.swift
// RetroProxy
//
// Cross-platform RFC 3986 §3 HTTP(S) target endpoint & host:port parser.

import Foundation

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
    /// bracketed IPv6 literals (`[::1]:8080`) as well as DNS names and IPv4 addresses. The port may be empty (`host:`).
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
        if let colon = trimmed.lastIndex(of: ":"), trimmed[..<colon].firstIndex(of: ":") == nil {
            let host = String(trimmed[..<colon])
            let port = trimmed[trimmed.index(after: colon)...]
            if port.isEmpty { return (host, nil) }
            if let port = UInt16(port) { return (host, port) }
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
