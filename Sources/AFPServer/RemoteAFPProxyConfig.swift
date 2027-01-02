// RemoteAFPProxyConfig.swift
// AFPServer
//
// Settings of a shared volume that comes from another AFP server, and its address.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Error thrown when parsing or validating an `afp://` proxy volume specification.
public enum RemoteAFPProxyConfigError: Error, LocalizedError, Equatable, Sendable {
    /// The specification did not begin with the `afp://` scheme.
    case invalidScheme(String)
    /// The authority component lacked a non-empty hostname or IP literal.
    case missingHost
    /// The TCP port was outside the valid range `1...65535`.
    case invalidPort(String)
    /// The URI path did not specify a remote AFP volume name.
    case missingVolumeName
    /// A `%XX` percent-encoded sequence in the URI was malformed.
    case invalidPercentEncoding(String)
    /// An unrecognized or malformed query flag value was supplied.
    case invalidQueryValue(key: String, value: String)

    public var errorDescription: String? {
        switch self {
        case .invalidScheme(let raw):
            return "Invalid proxy volume URL scheme '\(raw)'; expected 'afp://'."
        case .missingHost:
            return "Proxy volume URL requires a remote host (e.g. afp://192.168.1.50/VolumeName)."
        case .invalidPort(let raw):
            return "Invalid TCP port '\(raw)'; expected an integer between 1 and 65535."
        case .missingVolumeName:
            return "Proxy volume URL requires a remote volume name path (e.g. afp://host/VolumeName)."
        case .invalidPercentEncoding(let raw):
            return "Malformed percent-encoding in proxy volume URL component '\(raw)'."
        case .invalidQueryValue(let key, let value):
            return "Invalid value '\(value)' for query parameter '\(key)'."
        }
    }
}

/// Configuration for bridging an upstream AFP-over-TCP (DSI) volume into ``AFPServerCore``
/// via ``RemoteAFPProxyVolume``.
///
/// Authoritative references:
/// - *Apple Filing Protocol Reference* (AFP 3.0–3.2 over DSI/TCP port `548`)
/// - *Inside AppleTalk, Second Edition* (1990), Ch. 13 (`FPOpenVol`, pp. 13-121–13-122)
/// - RFC 3986 (URI Generic Syntax for `afp://[user[:pass]@]host[:port]/VolumeName[?name=DisplayName&ro=1]`)
///
/// Secrets (`password`, `volumePassword`) are carried in memory for runtime/CLI/MCP use;
/// frontends persisting configuration to disk MUST call ``withoutSecrets()`` first and store
/// credentials exclusively in Keychain (or equivalent secure store).
public struct RemoteAFPProxyConfig: Sendable, Codable, Equatable {
    /// Standard AFP-over-TCP (DSI) port (`548`, IANA `afpovertcp`).
    public static let defaultPort: UInt16 = 548

    /// Upstream AFP-over-TCP hostname or IPv4/IPv6 literal.
    public var host: String
    /// Upstream AFP-over-TCP (DSI) port (default `548`).
    public var port: UInt16
    /// Exact AFP volume name on the upstream server (`FPOpenVol`).
    public var remoteVolume: String
    /// Advertised AFP volume name shown to downstream Classic Mac / P2P clients.
    /// When empty, ``effectiveDisplayName`` defaults to ``remoteVolume``.
    public var displayName: String
    /// When `true`, authenticates upstream via `"No User Authent"` (Guest UAM).
    public var isGuest: Bool
    /// Upstream registered username (used when ``isGuest`` is `false`).
    public var username: String
    /// Optional upstream login password (kept in memory/Keychain only; never logged or written to JSON).
    public var password: String?
    /// Optional 8-byte upstream volume password sent in `FPOpenVol` when the remote share requires one.
    public var volumePassword: String?
    /// When `true`, enforces read-only mode (`kFPVolLocked -5031`) at the proxy boundary even if
    /// the upstream share is writable.
    public var isReadOnly: Bool
    /// Send the login password unencrypted if the upstream server accepts nothing else.
    /// Optional so that configurations saved before it existed still decode.
    public var allowCleartextPassword: Bool?

    /// Whether both settings open the same volume on the same server.
    public func hasSameVolume(as other: RemoteAFPProxyConfig?) -> Bool {
        guard let other else { return false }
        return host.lowercased() == other.host.lowercased()
            && port == other.port && remoteVolume == other.remoteVolume
    }

    public init(
        host: String,
        port: UInt16 = Self.defaultPort,
        remoteVolume: String,
        displayName: String = "",
        isGuest: Bool? = nil,
        username: String = "",
        password: String? = nil,
        volumePassword: String? = nil,
        isReadOnly: Bool = false,
        allowCleartextPassword: Bool? = nil
    ) {
        self.allowCleartextPassword = allowCleartextPassword
        let trimmedHost = host.trimmingWhitespace()
        let trimmedRemote = remoteVolume.trimmingWhitespace()
        let trimmedDisplay = displayName.trimmingWhitespace()
        let trimmedUser = username.trimmingWhitespace()
        self.host = trimmedHost
        self.port = port == 0 ? Self.defaultPort : port
        self.remoteVolume = trimmedRemote
        self.displayName = trimmedDisplay.isEmpty ? trimmedRemote : trimmedDisplay
        self.username = trimmedUser
        self.isGuest = isGuest ?? trimmedUser.isEmpty
        self.password = password
        self.volumePassword = volumePassword
        self.isReadOnly = isReadOnly
    }

    /// Effective volume name advertised to downstream AFP clients.
    public var effectiveDisplayName: String {
        let trimmedDisplay = displayName.trimmingWhitespace()
        if !trimmedDisplay.isEmpty { return trimmedDisplay }
        let trimmedRemote = remoteVolume.trimmingWhitespace()
        return trimmedRemote.isEmpty ? "Remote AFP" : trimmedRemote
    }

    /// Return a copy with `password` and `volumePassword` cleared for safe disk persistence,
    /// logging, or MCP status snapshots.
    public func withoutSecrets() -> RemoteAFPProxyConfig {
        var copy = self
        copy.password = nil
        copy.volumePassword = nil
        return copy
    }

    /// Format a canonical `afp://` display URL (redacting passwords by default).
    ///
    /// Example outputs:
    /// - `afp://192.168.1.50/Snow%20Leopard`
    /// - `afp://alex@mac-mini.local:5480/Archive`
    public func formattedURL(includeCredentials: Bool = false) -> String {
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let portSuffix = port == Self.defaultPort ? "" : ":\(port)"
        let userPrefix: String
        if includeCredentials && !isGuest && !username.isEmpty {
            let encodedUser = Self.percentEncode(username, allowSlash: false)
            if let pwd = password, !pwd.isEmpty {
                userPrefix = "\(encodedUser):\(Self.percentEncode(pwd, allowSlash: false))@"
            } else {
                userPrefix = "\(encodedUser)@"
            }
        } else if !isGuest && !username.isEmpty {
            userPrefix = "\(Self.percentEncode(username, allowSlash: false))@"
        } else {
            userPrefix = ""
        }
        let encodedVol = Self.percentEncode(remoteVolume, allowSlash: false)
        return "afp://\(userPrefix)\(formattedHost)\(portSuffix)/\(encodedVol)"
    }

    /// Parse a structured `afp://` proxy volume URI using an explicit RFC 3986 component parser
    /// (zero regexes; 100% WASI-safe).
    ///
    /// Accepted syntax:
    /// `afp://[user[:pass]@]host[:port]/VolumeName[?name=DisplayName&ro=1&guest=1&volpass=...]`
    ///
    /// - Parameter rawSpec: Raw `afp://` URI string.
    /// - Returns: Validated ``RemoteAFPProxyConfig``.
    public static func parse(_ rawSpec: String) throws -> RemoteAFPProxyConfig {
        let trimmed = rawSpec.trimmingWhitespace()
        guard let schemeRange = findASCII("://", in: trimmed) else {
            throw RemoteAFPProxyConfigError.invalidScheme(trimmed)
        }
        let scheme = String(trimmed[..<schemeRange.lowerBound]).lowercased()
        guard scheme == "afp" else {
            throw RemoteAFPProxyConfigError.invalidScheme(scheme)
        }

        // Split off optional #fragment (RFC 3986 §3.5) and ?query (RFC 3986 §3.4) before authority/path.
        let afterScheme = String(trimmed[schemeRange.upperBound...])
        let withoutFragment: String
        if let hashIdx = afterScheme.firstIndex(of: "#") {
            withoutFragment = String(afterScheme[..<hashIdx])
        } else {
            withoutFragment = afterScheme
        }

        let authorityAndPath: String
        let rawQuery: String?
        if let qIdx = withoutFragment.firstIndex(of: "?") {
            authorityAndPath = String(withoutFragment[..<qIdx])
            rawQuery = String(withoutFragment[withoutFragment.index(after: qIdx)...])
        } else {
            authorityAndPath = withoutFragment
            rawQuery = nil
        }

        // Split authority from path at the first '/' (RFC 3986 §3.2).
        guard let slashIdx = authorityAndPath.firstIndex(of: "/") else {
            throw RemoteAFPProxyConfigError.missingVolumeName
        }
        let authority = String(authorityAndPath[..<slashIdx])
        let rawPath = String(authorityAndPath[authorityAndPath.index(after: slashIdx)...])

        // Trim any trailing slash on the volume name segment (e.g. afp://host/Share/).
        var volumeSegment = rawPath
        while volumeSegment.hasSuffix("/") {
            volumeSegment.removeLast()
        }
        guard !volumeSegment.isEmpty else {
            throw RemoteAFPProxyConfigError.missingVolumeName
        }
        let remoteVolume = try percentDecode(volumeSegment)
        guard !remoteVolume.trimmingWhitespace().isEmpty else {
            throw RemoteAFPProxyConfigError.missingVolumeName
        }

        // Parse optional userinfo@ prefix (last '@' separates userinfo from hostport so '@' in passwords works).
        let userInfoPart: String?
        let hostPortPart: String
        if let atIdx = authority.lastIndex(of: "@") {
            userInfoPart = String(authority[..<atIdx])
            hostPortPart = String(authority[authority.index(after: atIdx)...])
        } else {
            userInfoPart = nil
            hostPortPart = authority
        }

        var username = ""
        var password: String? = nil
        if let userInfoPart, !userInfoPart.isEmpty {
            if let colonIdx = userInfoPart.firstIndex(of: ":") {
                username = try percentDecode(String(userInfoPart[..<colonIdx]))
                password = try percentDecode(String(userInfoPart[userInfoPart.index(after: colonIdx)...]))
            } else {
                username = try percentDecode(userInfoPart)
            }
        }

        // Parse host[:port], honoring RFC 3986 §3.2.2 bracketed IPv6 literals ([::1]:548).
        let host: String
        var port: UInt16 = Self.defaultPort
        if hostPortPart.hasPrefix("[") {
            guard let closeBracket = hostPortPart.firstIndex(of: "]") else {
                throw RemoteAFPProxyConfigError.missingHost
            }
            host = String(hostPortPart[hostPortPart.index(after: hostPortPart.startIndex)..<closeBracket])
            let remainder = hostPortPart[hostPortPart.index(after: closeBracket)...]
            if !remainder.isEmpty {
                guard remainder.hasPrefix(":") else {
                    throw RemoteAFPProxyConfigError.invalidPort(String(remainder))
                }
                let portStr = String(remainder.dropFirst())
                guard let parsedPort = UInt16(portStr), parsedPort > 0 else {
                    throw RemoteAFPProxyConfigError.invalidPort(portStr)
                }
                port = parsedPort
            }
        } else if let colonIdx = hostPortPart.lastIndex(of: ":") {
            host = try percentDecode(String(hostPortPart[..<colonIdx]))
            let portStr = String(hostPortPart[hostPortPart.index(after: colonIdx)...])
            guard let parsedPort = UInt16(portStr), parsedPort > 0 else {
                throw RemoteAFPProxyConfigError.invalidPort(portStr)
            }
            port = parsedPort
        } else {
            host = try percentDecode(hostPortPart)
        }

        guard !host.trimmingWhitespace().isEmpty else {
            throw RemoteAFPProxyConfigError.missingHost
        }

        // Parse query parameters: name|display_name, ro|read_only|readonly, guest, volpass.
        var displayName = remoteVolume
        var isReadOnly = false
        var explicitGuest: Bool? = nil
        var volumePassword: String? = nil

        if let rawQuery, !rawQuery.isEmpty {
            for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: true) {
                let key: String
                let value: String
                if let eqIdx = pair.firstIndex(of: "=") {
                    key = try percentDecode(String(pair[..<eqIdx])).lowercased()
                    value = try percentDecode(String(pair[pair.index(after: eqIdx)...]), plusAsSpace: true)
                } else {
                    key = try percentDecode(String(pair)).lowercased()
                    value = "1"
                }

                switch key {
                case "name", "display_name", "displayname":
                    let trimmedName = value.trimmingWhitespace()
                    if !trimmedName.isEmpty {
                        displayName = trimmedName
                    }
                case "ro", "read_only", "readonly":
                    guard let flag = parseBoolFlag(value) else {
                        throw RemoteAFPProxyConfigError.invalidQueryValue(key: key, value: value)
                    }
                    isReadOnly = flag
                case "guest":
                    guard let flag = parseBoolFlag(value) else {
                        throw RemoteAFPProxyConfigError.invalidQueryValue(key: key, value: value)
                    }
                    explicitGuest = flag
                case "volpass", "volume_password":
                    if !value.isEmpty {
                        volumePassword = value
                    }
                default:
                    // Ignore unknown query keys for forward compatibility.
                    break
                }
            }
        }

        return RemoteAFPProxyConfig(
            host: host,
            port: port,
            remoteVolume: remoteVolume,
            displayName: displayName,
            isGuest: explicitGuest ?? username.isEmpty,
            username: username,
            password: password,
            volumePassword: volumePassword,
            isReadOnly: isReadOnly
        )
    }

    private static func parseBoolFlag(_ value: String) -> Bool? {
        switch value.trimmingWhitespace().lowercased() {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return nil
        }
    }

    /// Strict RFC 3986 §2.1 percent-decoder (no regex, pure UTF-8 byte pass).
    private static func percentDecode(_ input: String, plusAsSpace: Bool = false) throws -> String {
        let bytes = Array(input.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x25 { // '%'
                guard i + 2 < bytes.count,
                      let hi = hexNibble(bytes[i + 1]),
                      let lo = hexNibble(bytes[i + 2]) else {
                    throw RemoteAFPProxyConfigError.invalidPercentEncoding(input)
                }
                out.append((hi << 4) | lo)
                i += 3
            } else if plusAsSpace && b == 0x2B { // '+'
                out.append(0x20)
                i += 1
            } else {
                out.append(b)
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30         // '0'..'9'
        case 0x41...0x46: return byte - 0x41 + 10    // 'A'..'F'
        case 0x61...0x66: return byte - 0x61 + 10    // 'a'..'f'
        default: return nil
        }
    }

    /// RFC 3986 §2.3 unreserved percent-encoder for formatting `afp://` URLs.
    private static func percentEncode(_ input: String, allowSlash: Bool) -> String {
        let hexDigits = Array("0123456789ABCDEF".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(input.utf8.count)
        for b in input.utf8 {
            let isUnreserved =
                (b >= 0x41 && b <= 0x5A) // A-Z
                || (b >= 0x61 && b <= 0x7A) // a-z
                || (b >= 0x30 && b <= 0x39) // 0-9
                || b == 0x2D || b == 0x2E || b == 0x5F || b == 0x7E // - . _ ~
                || (allowSlash && b == 0x2F)
            if isUnreserved {
                out.append(b)
            } else {
                out.append(0x25) // '%'
                out.append(hexDigits[Int(b >> 4)])
                out.append(hexDigits[Int(b & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Pure-Swift UTF-8 ASCII substring search (avoids Foundation `NSString.range(of:)`,
    /// which is unavailable in WASI `FoundationEssentials`).
    private static func findASCII(_ needle: String, in haystack: String) -> Range<String.Index>? {
        let h = haystack.utf8
        let n = Array(needle.utf8)
        guard !n.isEmpty, h.count >= n.count else { return nil }
        var i = h.startIndex
        while i < h.endIndex {
            var hi = i
            var ni = 0
            while ni < n.count && hi < h.endIndex && h[hi] == n[ni] {
                hi = h.index(after: hi)
                ni += 1
            }
            if ni == n.count {
                return i..<hi
            }
            i = h.index(after: i)
        }
        return nil
    }
}
