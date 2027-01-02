// SLPServiceURL.swift
// AppleTalkCore

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

// MARK: - Service URL Parser & Formatter (RFC 2609, RFC 2165 §4.2, Netatalk / Apple NSL)

/// The parts of an SLP service URL: type, host, port, name and zone.
///
/// It reads RFC 2609 `service:<type>://...`, the `afp://<host>[:<port>]/?NAME=<name>&ZONE=<zone>` of Apple and
/// Netatalk, `service:afpovertcp:/at/<server>:<zone>` and `afp:/at/<server>:<zone>` for AppleTalk, and
/// `service:lpr://<host>[:<port>]/<queue>`.
///
/// ### Apple & Netatalk Interop Conventions
/// - Mac OS 8.5–9 Network Browser and Mac OS X 10.0–10.1 NSL (`DSNSLPlugins/SLP/CSLPServiceLookupThread.cpp`)
///   strip an optional leading `"service:"`, locate `":/"` (supporting both `"://"` TCP and `":/at/"` AppleTalk),
///   and extract the human-readable server name from `/?NAME=<percent-encoded>` while stripping any trailing `&ZONE=...`.
/// - Netatalk 2.x (`etc/afpd/afp_config.c`) encodes non-ASCII server names in MacRoman before percent-encoding;
///   `percentDecode(_:)` therefore tries strict UTF-8 first and falls back to `MacRomanCodec`.
public struct SLPServiceURL: Sendable, Equatable, Hashable {
    /// Original unparsed URL string as received on the wire.
    public let rawURL: String
    /// Full service type prefix before `":/"` (e.g. `"service:afpovertcp"`, `"afp"`, `"service:lpr"`).
    public let serviceType: String
    /// Concrete scheme with any leading `"service:"` prefix removed (e.g. `"afpovertcp"`, `"afp"`, `"lpr"`).
    public let concreteType: String
    /// Target hostname or IPv4/IPv6 literal (`nil` for non-TCP AppleTalk `:/at/` URLs).
    public let host: String?
    /// Target TCP port (defaults to `548` for AFP/afpovertcp and `515` for LPR when omitted from URL).
    public let port: UInt16
    /// Optional human-readable server/service name decoded from `?NAME=` or `/at/<server>:<zone>`.
    public let name: String?
    /// Optional AppleTalk zone decoded from `&ZONE=` or `/at/<server>:<zone>`.
    public let zone: String?
    /// Optional URL path component (e.g. LPR printer queue name).
    public let path: String?
    /// True if this URL uses the AppleTalk `:/at/` transport syntax rather than TCP `://`.
    public let isAppleTalk: Bool

    public init(
        rawURL: String,
        serviceType: String,
        concreteType: String,
        host: String?,
        port: UInt16,
        name: String? = nil,
        zone: String? = nil,
        path: String? = nil,
        isAppleTalk: Bool = false
    ) {
        self.rawURL = rawURL
        self.serviceType = serviceType
        self.concreteType = concreteType
        self.host = host
        self.port = port
        self.name = name
        self.zone = zone
        self.path = path
        self.isAppleTalk = isAppleTalk
    }

    /// True if this URL advertises a reachable AFP-over-TCP endpoint (`afpovertcp` or `afp` with a TCP host).
    public var isAFPOverTCP: Bool {
        let lower = concreteType.lowercased()
        let isAFP = (lower == "afpovertcp" || lower == "afp" || lower.hasPrefix("afpovertcp.") || lower.hasPrefix("afp."))
        return isAFP && !isAppleTalk && host != nil
    }

    /// Format a canonical AFP-over-TCP SLP URL:
    /// `service:afpovertcp://<host>[:<port>]/?NAME=<encoded>` (or `afp://...` when `legacyScheme` is true
    /// for Mac OS 8.5–9 Network Browser & Netatalk `afp` queries).
    ///
    /// Omits `:548` when `port == 548` to match Netatalk (`afp_config.c`) and AppleShare IP conventions.
    public static func afpOverTCPURL(
        host: String,
        port: UInt16 = SLPConstants.defaultAFPPort,
        name: String? = nil,
        zone: String? = nil,
        legacyScheme: Bool = false
    ) -> String {
        let scheme = legacyScheme ? "afp" : SLPConstants.afpOverTCPServiceType
        let hostPart = host.contains(Character(":")) && !host.hasPrefix("[") ? "[\(host)]" : host
        let authority = port == SLPConstants.defaultAFPPort ? hostPart : "\(hostPart):\(port)"
        var url = "\(scheme)://\(authority)"
        if let name, !name.isEmpty {
            url += "/?NAME=\(percentEncodeQueryValue(name))"
            if let zone, !zone.isEmpty {
                url += "&ZONE=\(percentEncodeQueryValue(zone))"
            }
        }
        return url
    }

    /// Format an RFC 2609 LPR printer URL: `service:lpr://<host>[:<port>]/<queue>`.
    public static func lprURL(
        host: String,
        port: UInt16 = SLPConstants.defaultLPRPort,
        queue: String
    ) -> String {
        let hostPart = host.contains(Character(":")) && !host.hasPrefix("[") ? "[\(host)]" : host
        let authority = port == SLPConstants.defaultLPRPort ? hostPart : "\(hostPart):\(port)"
        return "\(SLPConstants.lprServiceType)://\(authority)/\(percentEncodeQueryValue(queue))"
    }

    /// Parse any SLP service URL using explicit delimiter scanning (no regex).
    ///
    /// Returns `nil` if the input does not contain `":/"` (matching Apple `slpd/URLUtilities.cpp:IsURL`)
    /// or has an invalid host/port authority.
    public static func parse(_ raw: String) -> SLPServiceURL? {
        let trimmed = raw.trimmingWhitespace()
        guard !trimmed.isEmpty, let sepRange = slpFindSubstring(in: trimmed, of: ":/") else {
            return nil
        }

        let serviceType = String(trimmed[..<sepRange.lowerBound])
        guard !serviceType.isEmpty else { return nil }

        // Strip RFC 2609 `"service:"` abstract prefix to obtain the concrete transport scheme.
        let concreteType: String
        if serviceType.lowercased().hasPrefix("service:") {
            concreteType = String(serviceType.dropFirst("service:".count))
        } else {
            concreteType = serviceType
        }
        guard !concreteType.isEmpty else { return nil }

        let afterColonSlash = String(trimmed[sepRange.upperBound...])
        let defaultPort = defaultPortForType(concreteType)

        // Classic AppleTalk-over-SLP URL form: `service:afpovertcp:/at/<server>:<zone>` or `afp:/at/<server>:<zone>`.
        if afterColonSlash.lowercased().hasPrefix("at/") {
            let atRest = String(afterColonSlash.dropFirst(3))
            let (base, queryName, queryZone) = splitQueryParameters(atRest)
            let atParts = base.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let serverName = percentDecode(String(atParts[0]))
            let atZone = atParts.count > 1 ? percentDecode(String(atParts[1])) : nil
            return SLPServiceURL(
                rawURL: trimmed,
                serviceType: serviceType,
                concreteType: concreteType,
                host: nil,
                port: defaultPort,
                name: queryName ?? (serverName.isEmpty ? nil : serverName),
                zone: queryZone ?? atZone,
                path: nil,
                isAppleTalk: true
            )
        }

        // Standard IP URL form: `://<host>[:<port>][/<path>][;url-attrs][?NAME=...&ZONE=...]` (RFC 2609 §2.1).
        guard afterColonSlash.hasPrefix("/") else {
            return nil
        }
        let authorityAndRest = String(afterColonSlash.dropFirst())
        let (beforeQuery, queryName, queryZone) = splitQueryParameters(authorityAndRest)

        // Strip optional RFC 2609 / Apple NSL `;attr=val` URL-embedded attribute suffixes.
        let cleanBeforeQuery: String
        if let semi = beforeQuery.firstIndex(of: ";") {
            cleanBeforeQuery = String(beforeQuery[..<semi])
        } else {
            cleanBeforeQuery = beforeQuery
        }

        let authority: String
        let path: String?
        if let slashIdx = cleanBeforeQuery.firstIndex(of: "/") {
            authority = String(cleanBeforeQuery[..<slashIdx])
            let rawPath = String(cleanBeforeQuery[cleanBeforeQuery.index(after: slashIdx)...])
            path = rawPath.isEmpty ? nil : percentDecode(rawPath)
        } else {
            authority = cleanBeforeQuery
            path = nil
        }

        // Strip optional `user[:password]@` prefix per RFC 2165 §20.2 / RFC 2609 §2.1.
        let hostPortPart: String
        if let atIdx = authority.lastIndex(of: "@") {
            hostPortPart = String(authority[authority.index(after: atIdx)...])
        } else {
            hostPortPart = authority
        }

        guard let (host, port) = parseHostPort(hostPortPart, defaultPort: defaultPort) else {
            return nil
        }

        return SLPServiceURL(
            rawURL: trimmed,
            serviceType: serviceType,
            concreteType: concreteType,
            host: host,
            port: port,
            name: queryName,
            zone: queryZone,
            path: path,
            isAppleTalk: false
        )
    }

    private static func defaultPortForType(_ concrete: String) -> UInt16 {
        let lower = concrete.lowercased()
        if lower == "afpovertcp" || lower == "afp" || lower.hasPrefix("afpovertcp.") || lower.hasPrefix("afp.") {
            return SLPConstants.defaultAFPPort
        }
        if lower == "lpr" || lower == "printer:lpr" || lower.hasPrefix("lpr.") {
            return SLPConstants.defaultLPRPort
        }
        return 0
    }

    /// Parse `<host>[:<port>]` or `[<ipv6>][:<port>]`, applying `defaultPort` when omitted.
    private static func parseHostPort(_ raw: String, defaultPort: UInt16) -> (String, UInt16)? {
        let trimmed = raw.trimmingWhitespace()
        guard !trimmed.isEmpty else { return nil }

        // Bracketed IPv6 literal: `[fe80::1]:548`
        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            guard !host.isEmpty else { return nil }
            let rest = trimmed[trimmed.index(after: closeIdx)...]
            if rest.isEmpty {
                return (host, defaultPort)
            }
            guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), port > 0 else {
                return nil
            }
            return (host, port)
        }

        // Hostname or IPv4 literal with optional `:port`
        if let colonIdx = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colonIdx])
            let portStr = String(trimmed[trimmed.index(after: colonIdx)...])
            guard !host.isEmpty, let port = UInt16(portStr), port > 0 else {
                return nil
            }
            return (host, port)
        }

        return (trimmed, defaultPort)
    }

    /// Split optional `?NAME=...&ZONE=...` query parameters used by Apple NSL and Netatalk.
    private static func splitQueryParameters(_ raw: String) -> (base: String, name: String?, zone: String?) {
        guard let qIdx = raw.firstIndex(of: "?") else {
            return (raw, nil, nil)
        }
        let base = String(raw[..<qIdx])
        let query = String(raw[raw.index(after: qIdx)...])
        var name: String?
        var zone: String?
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(kv[0]).uppercased()
            let val = kv.count > 1 ? percentDecode(String(kv[1])) : ""
            if key == "NAME" && !val.isEmpty {
                name = val
            } else if key == "ZONE" && !val.isEmpty {
                zone = val
            }
        }
        return (base, name, zone)
    }

    /// Percent-encode a query parameter value (`NAME=` / `ZONE=`) leaving RFC 3986 unreserved bytes literal.
    public static func percentEncodeQueryValue(_ value: String) -> String {
        let hex: [Character] = Array("0123456789ABCDEF")
        var out = ""
        for byte in value.utf8 {
            let isUnreserved = (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || (byte >= 0x30 && byte <= 0x39) // 0-9
                || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E // - . _ ~
            if isUnreserved {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append("%")
                out.append(hex[Int(byte >> 4)])
                out.append(hex[Int(byte & 0x0F)])
            }
        }
        return out
    }

    /// Percent-decode `%XX` sequences, trying strict UTF-8 first and falling back to MacRoman
    /// for Classic Mac OS 8.5–9 and Netatalk 2.x (`srvloc_encode`) compatibility.
    public static func percentDecode(_ value: String) -> String {
        let utf8 = Array(value.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count)
        var i = 0
        while i < utf8.count {
            if utf8[i] == UInt8(ascii: "%"), i + 2 < utf8.count,
               let hi = hexNibble(utf8[i + 1]), let lo = hexNibble(utf8[i + 2]) {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(utf8[i])
                i += 1
            }
        }
        if let str = slpDecodeStrictUTF8(out) {
            return str
        }
        return MacRomanCodec.decode(Data(out)) ?? String(decoding: out, as: UTF8.self)
    }

    private static func hexNibble(_ b: UInt8) -> UInt8? {
        switch b {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return b - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return 10 + (b - UInt8(ascii: "a"))
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return 10 + (b - UInt8(ascii: "A"))
        default: return nil
        }
    }
}
