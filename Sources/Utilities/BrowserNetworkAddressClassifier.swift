// BrowserNetworkAddressClassifier.swift
// Utilities
//
// Pure-Swift classifier identifying private, loopback, link-local, CGNAT, ULA,
// and mDNS `.local` targets that a web browser sandbox cannot reach outside
// AfterTalk's in-browser virtual TCP/IP LAN (`10.0.2.0/24` / `*.internal`).

// Pure-Swift standard-library classifier (zero Foundation / ICU dependency so
// `AfterTalkEmbed.wasm` stays lean).

/// Classification of a TCP/UDP host or IP string entered in the browser web demo.
///
/// Web browsers isolate WebAssembly pages from the user's physical home/office LAN
/// and loopback stack. Inside AfterTalk's `/demo/` virtual LAN, only three target
/// categories can work:
/// 1. The in-browser virtual TCP/IP subnet `10.0.2.0/24` and its local `*.internal`
///    DNS zone (served by `VirtualTCPIPRouter` at `10.0.2.1/24`).
/// 2. Classic AppleTalk `net.node` / `net.node.socket` addresses routed over the
///    in-browser EtherTalk Phase 2 switch (`wasm0`).
/// 3. Public IPv4/IPv6 addresses and public internet hostnames (which can route out
///    via an opt-in Wisp v1/v2 relay).
///
/// Private, loopback, link-local, CGNAT, ULA, unspecified, and `.local` mDNS
/// targets outside `10.0.2.0/24` are classified as `.blockedPrivateOrLocal` so
/// AfterTalk can immediately explain why a web browser cannot reach them.
///
/// References:
/// - RFC 1918 §3 (Private IPv4: `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`)
/// - RFC 6890 §2.2.2 (Special-Purpose IPv4: `0.0.0.0/8`, `100.64.0.0/10`, `127.0.0.0/8`, `169.254.0.0/16`)
/// - RFC 6598 §7 (Shared Address Space / CGNAT: `100.64.0.0/10`)
/// - RFC 3927 §2.1 (IPv4 Link-Local: `169.254.0.0/16`)
/// - RFC 4291 §2.5.3, §2.5.5.2, §2.5.6 (IPv6 Loopback `::1`, Unspecified `::`,
///   IPv4-Mapped `::ffff:0:0/96`, Link-Local `fe80::/10`)
/// - RFC 4193 §3.1 (IPv6 Unique Local Addresses: `fc00::/7`)
/// - RFC 6761 §6.3 (`localhost` and `*.localhost`)
/// - RFC 6762 §3 (mDNS / Bonjour `*.local`)
public enum BrowserNetworkAddressKind: Equatable, Sendable {
    /// Allowed in the web demo: in-browser virtual LAN (`10.0.2.0/24`, `*.internal`),
    /// AppleTalk `net.node[.socket]`, or public IPv4/IPv6/hostname.
    case allowed
    /// Blocked in the web demo: private RFC 1918 (outside `10.0.2.0/24`), loopback,
    /// link-local, CGNAT, IPv6 ULA, unspecified, or `.local` mDNS hostname.
    case blockedPrivateOrLocal
}

/// Pure-Swift classifier and user-facing error formatter for web demo TCP/UDP targets.
///
/// Kept free of platform-specific imports and `#if os(WASI)` guards so the exact same
/// parsing and classification logic runs inside WebAssembly and is unit-tested natively
/// under `swift test`.
public enum BrowserNetworkAddressClassifier {
    /// Classifies `rawHost` for web-demo TCP/UDP reachability.
    ///
    /// Handles bare IPv4/IPv6 addresses, hostnames, trailing DNS dots, bracketed IPv6
    /// (`[::1]`, `[fe80::1%en0]:548`), `host:port` pairs, and optional URL prefixes
    /// (`afp://192.168.1.50:548`, `eppc://mac.local`, `timbuktu://127.0.0.1`).
    public static func classify(_ rawHost: String) -> BrowserNetworkAddressKind {
        let host = extractNormalizedHost(from: rawHost)
        guard !host.isEmpty else { return .allowed }

        // 1. Allow AppleTalk `net.node` and `net.node.socket` addresses (2 or 3 numeric
        //    dotted components — never a 4-octet IPv4 literal). These travel over `wasm0`
        //    EtherTalk Phase 2 rather than TCP/IP.
        if isAppleTalkNumericAddress(host) {
            return .allowed
        }

        // 2. Allow the virtual LAN's local `.internal` DNS zone (`aftertalk.internal`,
        //    `gateway.internal`, DHCP lease `<host>.internal`).
        if host.hasSuffix(".internal") && host.count > ".internal".count {
            return .allowed
        }

        // 3. Reject loopback and mDNS/Bonjour local hostnames (RFC 6761 §6.3, RFC 6762 §3).
        if host == "localhost" || host.hasSuffix(".localhost") {
            return .blockedPrivateOrLocal
        }
        if host.hasSuffix(".local") && host.count > ".local".count {
            return .blockedPrivateOrLocal
        }

        // 4. Parse IPv4 literal (`a.b.c.d`) and test special-purpose/private ranges.
        if let octets = parseIPv4(host) {
            return isBlockedIPv4(octets) ? .blockedPrivateOrLocal : .allowed
        }

        // 5. Parse IPv6 literal (including compressed `::`, zone IDs `%en0`, and
        //    IPv4-mapped `::ffff:a.b.c.d`) and test loopback/link-local/ULA/unspecified.
        if let bytes = parseIPv6(host) {
            return isBlockedIPv6(bytes) ? .blockedPrivateOrLocal : .allowed
        }

        // 6. All other hostnames are treated as public internet domains (Wisp-routable).
        return .allowed
    }

    /// Returns a clear, user-friendly explanation when `rawHost` is blocked in the web
    /// demo, or `nil` when connecting to `rawHost` is allowed.
    public static func rejectionMessage(for rawHost: String) -> String? {
        guard classify(rawHost) == .blockedPrivateOrLocal else {
            return nil
        }
        let displayHost = displayHostLabel(from: rawHost)
        return "Cannot connect to \"\(displayHost)\" from the web demo. "
            + "Web browsers cannot access private or local network addresses outside "
            + "the in-browser virtual LAN (10.0.2.0/24). "
            + "To connect to Macs on your home or office network, download the native "
            + "AfterTalk app for macOS or Linux."
    }

    // MARK: - Host Normalization (Pure State Machine, No Regex)

    /// Extracts a lowercase, trimmed host token without scheme, credentials, path,
    /// port, IPv6 brackets, IPv6 zone identifier, or trailing DNS root dot.
    static func extractNormalizedHost(from raw: String) -> String {
        var s = trimWhitespaceAndNewlines(raw)
        guard !s.isEmpty else { return "" }

        // Strip optional URL scheme (`afp://`, `eppc://`, `timbuktu://`, `http://`, etc.).
        if let afterScheme = substringAfterFirst("://", in: s) {
            s = afterScheme
        }

        // Strip path, query, or fragment if a full URL was pasted.
        if let slashIdx = s.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            s = String(s[..<slashIdx])
        }

        // Strip optional `user:pass@` authority prefix.
        if let atIdx = s.lastIndex(of: "@") {
            s = String(s[s.index(after: atIdx)...])
        }

        // Handle bracketed IPv6 (`[::1]` or `[fe80::1%en0]:548`).
        if s.hasPrefix("[") {
            if let closeIdx = s.firstIndex(of: "]") {
                s = String(s[s.index(after: s.startIndex)..<closeIdx])
            } else {
                s = String(s.dropFirst())
            }
        } else {
            // Strip `:port` only when there is a single colon (IPv6 literals contain >= 2 colons).
            let colonCount = s.reduce(0) { $0 + ($1 == ":" ? 1 : 0) }
            if colonCount == 1, let colonIdx = s.firstIndex(of: ":") {
                let portPart = s[s.index(after: colonIdx)...]
                if !portPart.isEmpty && portPart.allSatisfy(\.isASCII) && portPart.allSatisfy(\.isNumber) {
                    s = String(s[..<colonIdx])
                }
            }
        }

        // Strip RFC 6874 IPv6 zone identifier (`fe80::1%en0` or `fe80::1%25en0`).
        if let pctIdx = s.firstIndex(of: "%") {
            s = String(s[..<pctIdx])
        }

        // Strip trailing DNS root dot (`quadra.local.` -> `quadra.local`).
        while s.hasSuffix(".") {
            s.removeLast()
        }

        return s.lowercased()
    }

    /// Formats a clean host label for error messages while preserving the user's input
    /// (trimmed of surrounding whitespace).
    private static func displayHostLabel(from raw: String) -> String {
        let trimmed = trimWhitespaceAndNewlines(raw)
        return trimmed.isEmpty ? extractNormalizedHost(from: raw) : trimmed
    }

    /// Pure-stdlib whitespace and newline trimmer avoiding `Foundation.CharacterSet`.
    private static func trimWhitespaceAndNewlines(_ input: String) -> String {
        guard let first = input.firstIndex(where: { !$0.isWhitespace && !$0.isNewline }) else {
            return ""
        }
        guard let last = input.lastIndex(where: { !$0.isWhitespace && !$0.isNewline }) else {
            return ""
        }
        return String(input[first...last])
    }

    /// Pure-stdlib substring search returning the slice immediately following the first
    /// occurrence of `needle` inside `haystack`, or `nil` if not found.
    private static func substringAfterFirst(_ needle: String, in haystack: String) -> String? {
        let h = Array(haystack)
        let n = Array(needle)
        guard !n.isEmpty, h.count >= n.count else { return nil }
        for i in 0...(h.count - n.count) {
            var matched = true
            for j in 0..<n.count where h[i + j] != n[j] {
                matched = false
                break
            }
            if matched {
                return String(h[(i + n.count)...])
            }
        }
        return nil
    }

    /// Pure-stdlib splitter on `"::"` returning all segments (preserving empty edge segments)
    /// without invoking `Foundation.String.components(separatedBy:)`.
    private static func splitOnDoubleColon(_ s: String) -> [String] {
        let chars = Array(s)
        var parts: [String] = []
        var start = 0
        var i = 0
        while i + 1 < chars.count {
            if chars[i] == ":" && chars[i + 1] == ":" {
                parts.append(String(chars[start..<i]))
                i += 2
                start = i
            } else {
                i += 1
            }
        }
        parts.append(String(chars[start...]))
        return parts
    }

    /// Returns `true` when `host` is a 2-part (`net.node`) or 3-part (`net.node.socket`)
    /// dotted decimal Classic AppleTalk address (e.g. `65280.128` or `65280.128.250`).
    private static func isAppleTalkNumericAddress(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return false }
        guard let net = UInt16(parts[0]), let node = UInt8(parts[1]) else { return false }
        _ = (net, node)
        if parts.count == 3 {
            guard UInt8(parts[2]) != nil else { return false }
        }
        return parts.allSatisfy { !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }
    }

    // MARK: - IPv4 Classification (RFC 1918, RFC 3927, RFC 6598, RFC 6890)

    /// Parses a dotted-quad IPv4 literal (`a.b.c.d`) into four octets, rejecting
    /// non-ASCII digits, extra parts, or out-of-range values.
    private static func parseIPv4(_ s: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let val = UInt8(part) else {
                return nil
            }
            octets.append(val)
        }
        return (octets[0], octets[1], octets[2], octets[3])
    }

    /// Returns `true` when an IPv4 address belongs to a private, loopback, link-local,
    /// CGNAT, or unspecified range outside the browser's virtual LAN (`10.0.2.0/24`).
    private static func isBlockedIPv4(_ ip: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        let (a, b, c, _) = ip

        // Virtual browser LAN subnet `10.0.2.0/24` is always allowed.
        if a == 10 && b == 0 && c == 2 {
            return false
        }

        // RFC 1918 `10.0.0.0/8` (except `10.0.2.0/24` handled above)
        if a == 10 {
            return true
        }
        // RFC 1918 `172.16.0.0/12` (`172.16.0.0` – `172.31.255.255`)
        if a == 172 && (16...31).contains(b) {
            return true
        }
        // RFC 1918 `192.168.0.0/16`
        if a == 192 && b == 168 {
            return true
        }
        // RFC 6890 Loopback `127.0.0.0/8`
        if a == 127 {
            return true
        }
        // RFC 3927 Link-Local `169.254.0.0/16`
        if a == 169 && b == 254 {
            return true
        }
        // RFC 6598 Shared Address Space / CGNAT `100.64.0.0/10` (`100.64.0.0` – `100.127.255.255`)
        if a == 100 && (64...127).contains(b) {
            return true
        }
        // RFC 6890 "This network" / Unspecified `0.0.0.0/8` (includes `0.0.0.0`)
        if a == 0 {
            return true
        }

        return false
    }

    // MARK: - IPv6 Parsing & Classification (RFC 4291, RFC 4193)

    /// Parses a standard RFC 4291 IPv6 literal (including `::` zero compression and
    /// embedded IPv4 suffix such as `::ffff:192.168.1.50`) into 16 big-endian bytes.
    private static func parseIPv6(_ s: String) -> [UInt8]? {
        guard s.contains(":") else { return nil }

        // Split on at most one `::` zero-compression marker.
        let doubleColonParts = splitOnDoubleColon(s)
        guard doubleColonParts.count <= 2 else { return nil }

        func parseHextets(_ segment: String, allowTrailingIPv4: Bool) -> [UInt16]? {
            if segment.isEmpty { return [] }
            let tokens = segment.split(separator: ":", omittingEmptySubsequences: false)
            var words: [UInt16] = []
            words.reserveCapacity(tokens.count + 1)
            for (idx, tok) in tokens.enumerated() {
                guard !tok.isEmpty else { return nil }
                if allowTrailingIPv4 && idx == tokens.count - 1 && tok.contains(".") {
                    guard let (a, b, c, d) = parseIPv4(String(tok)) else { return nil }
                    words.append((UInt16(a) << 8) | UInt16(b))
                    words.append((UInt16(c) << 8) | UInt16(d))
                } else {
                    guard tok.count <= 4,
                          tok.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                          let val = UInt16(tok, radix: 16) else {
                        return nil
                    }
                    words.append(val)
                }
            }
            return words
        }

        let words: [UInt16]
        if doubleColonParts.count == 1 {
            guard let full = parseHextets(doubleColonParts[0], allowTrailingIPv4: true),
                  full.count == 8 else {
                return nil
            }
            words = full
        } else {
            guard let head = parseHextets(doubleColonParts[0], allowTrailingIPv4: false),
                  let tail = parseHextets(doubleColonParts[1], allowTrailingIPv4: true),
                  head.count + tail.count <= 7 else {
                return nil
            }
            let zeros = Array(repeating: UInt16(0), count: 8 - head.count - tail.count)
            words = head + zeros + tail
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for w in words {
            bytes.append(UInt8((w >> 8) & 0xFF))
            bytes.append(UInt8(w & 0xFF))
        }
        return bytes
    }

    /// Returns `true` when a 16-byte IPv6 address is loopback (`::1`), unspecified (`::`),
    /// link-local (`fe80::/10`), Unique Local (`fc00::/7`), or an IPv4-mapped address
    /// (`::ffff:0:0/96`) wrapping a blocked IPv4 address.
    private static func isBlockedIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }

        // RFC 4291 §2.5.2 Unspecified `::` and §2.5.3 Loopback `::1`
        let prefixAllZero = bytes[0..<15].allSatisfy { $0 == 0 }
        if prefixAllZero && (bytes[15] == 0 || bytes[15] == 1) {
            return true
        }

        // RFC 4291 §2.5.5.2 IPv4-Mapped IPv6 `::ffff:a.b.c.d`
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return isBlockedIPv4((bytes[12], bytes[13], bytes[14], bytes[15]))
        }

        // RFC 4291 §2.5.6 Link-Local Unicast `fe80::/10` (`fe80` .. `febf`)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return true
        }

        // RFC 4193 §3.1 Unique Local IPv6 Unicast `fc00::/7` (`fc00` .. `fdff`)
        if (bytes[0] & 0xFE) == 0xFC {
            return true
        }

        return false
    }
}
