// NBPNameParser.swift
// AppleTalkCore
//
// Shared parser for AppleTalk NBP entity names (`object:type@zone`,
// `object:type:zone`, `object:type`, or bare `object`) and host interface
// helpers shared across CLI, GUI, and MCP frontends.
//
// Authoritative specification:
// - Inside AppleTalk, Second Edition (1990), Chapter 7 "Name Binding Protocol",
//   Section "Entity Names" (pp. 7-4 to 7-6): entity tuples consist of
//   (object, type, zone) with wildcard defaults `=` (object) and `*` (local zone).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Parsed AppleTalk NBP entity tuple (`object:type@zone`).
///
/// Reference: *Inside AppleTalk, 2nd Ed.*, Ch. 7, "Entity Names" (pp. 7-4–7-6).
public struct ParsedNBPName: Equatable, Hashable, Codable, Sendable {
    /// NBP object name (e.g. `"Mac9"`, `"LaserWriter IIg"`, or wildcard `"="`).
    public let object: String
    /// NBP entity type (e.g. `"AFPServer"`, `"LaserWriter"`, `"PPCToolBox"`, or `"="`).
    public let type: String
    /// NBP zone name (e.g. `"Engineering"` or `"*"` for the local zone).
    public let zone: String

    /// Creates a parsed NBP entity tuple.
    public init(object: String, type: String, zone: String) {
        self.object = object
        self.type = type
        self.zone = zone
    }

    /// Canonical `object:type@zone` string representation.
    public var canonicalString: String {
        "\(object):\(type)@\(zone)"
    }

    /// Whether this names the entity (`object`, `type`) in `zone`, for a node in `localZone`.
    ///
    /// Two zones can hold entities of the same name, so a name with a zone never means one in another
    /// zone. `"*"` is the zone of the node that asks (*Inside AppleTalk, 2nd Ed.*, Ch. 7, p. 7-6).
    public func isName(of object: String, type: String, zone: String, localZone: String?) -> Bool {
        func explicit(_ name: String) -> String { name == "*" || name.isEmpty ? localZone ?? "*" : name }
        return AppleTalkNameCodec.equalsCaseInsensitive(self.object, object)
            && (self.type == "=" || AppleTalkNameCodec.equalsCaseInsensitive(self.type, type))
            && AppleTalkNameCodec.equalsCaseInsensitive(explicit(self.zone), explicit(zone))
    }

    /// The entry of `entries` that this names. Without a zone the local one comes first, then any other.
    public func firstMatch<Entry>(
        in entries: [Entry], localZone: String?, name: (Entry) -> (object: String, type: String, zone: String)
    ) -> Entry? {
        func match(_ wanted: ParsedNBPName, ignoringZone: Bool = false) -> Entry? {
            entries.first {
                let (object, type, zone) = name($0)
                return wanted.isName(of: object, type: type, zone: ignoringZone ? wanted.zone : zone, localZone: localZone)
            }
        }
        return match(self) ?? (zone == "*" ? match(self, ignoringZone: true) : nil)
    }
}

/// Shared parser for user-entered AppleTalk NBP entity specifications.
///
/// Accepts `object:type@zone`, `object:type:zone`, `object:type`, `object@zone`,
/// or a bare `object` name, filling omitted `type` with `defaultType` and omitted
/// `zone` with `"*"` per *Inside AppleTalk, 2nd Ed.*, Ch. 7 (pp. 7-4–7-6).
public enum NBPNameParser {
    /// Parses a user-supplied NBP entity specification into its `(object, type, zone)` tuple.
    ///
    /// - Parameters:
    ///   - raw: User input such as `"Mac9"`, `"Mac9:AFPServer@Engineering"`, or `"LaserWriter IIg@*"`.
    ///   - defaultType: NBP type substituted when omitted (defaults to `"AFPServer"`).
    /// - Returns: Normalized ``ParsedNBPName``.
    public static func parse(_ raw: String, defaultType: String = "AFPServer") -> ParsedNBPName {
        // Trim leading/trailing whitespace using Swift stdlib so this parser remains WASI-compatible
        // without relying on Foundation's `CharacterSet` / `trimmingCharacters(in:)`.
        var slice = Substring(raw)
        while let first = slice.first, first.isWhitespace || first.isNewline {
            slice = slice.dropFirst()
        }
        while let last = slice.last, last.isWhitespace || last.isNewline {
            slice = slice.dropLast()
        }
        let name = String(slice)
        // Prefer standard Inside AppleTalk `object:type@zone` syntax when `@` is present.
        if let atIndex = name.lastIndex(of: "@") {
            let left = String(name[..<atIndex])
            let zone = String(name[name.index(after: atIndex)...])
            let parts = left.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let object = parts.count > 0 && !parts[0].isEmpty ? String(parts[0]) : "="
            let type = parts.count > 1 && !parts[1].isEmpty ? String(parts[1]) : defaultType
            return ParsedNBPName(object: object, type: type, zone: zone.isEmpty ? "*" : zone)
        }

        // Legacy colon-delimited `object:type:zone` or `object:type` / `object`.
        let parts = name.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        let object = parts.count > 0 && !parts[0].isEmpty ? String(parts[0]) : "="
        let type = parts.count > 1 && !parts[1].isEmpty ? String(parts[1]) : defaultType
        let zone = parts.count > 2 && !parts[2].isEmpty ? String(parts[2]) : "*"
        return ParsedNBPName(object: object, type: type, zone: zone)
    }
}

#if !os(WASI)
/// Host network interface discovery and address-format transport inference
/// shared by `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
public enum NetworkInterfaces {
    /// Returns all active Ethernet interfaces on this host.
    public static func allEthernetInterfaces() -> [String] {
        PlatformFactory.activeEthernetInterfaces()
    }

    /// Returns the default route Ethernet interface, falling back to the first
    /// active Ethernet interface or a platform default (`en0` on macOS, `eth0` on Linux).
    public static func defaultEthernetInterface() -> String {
        if let iface = PlatformFactory.defaultEthernetInterface() {
            return iface
        }
        if let active = PlatformFactory.activeEthernetInterfaces().first {
            return active
        }
        #if os(Linux)
        return "eth0"
        #else
        return "en0"
        #endif
    }

    /// Returns the 6-byte hardware MAC address for `interface`, if available.
    public static func macAddress(for interface: String) -> [UInt8]? {
        try? PlatformFactory.macAddress(for: interface)
    }

    /// Infers transport mode from a host string: a valid 3-part AppleTalk
    /// `net.node.socket` address selects `"ethertalk"`, otherwise `"tcp"`.
    public static func detectTransport(from host: String) -> String {
        let parts = host.components(separatedBy: CharacterSet(charactersIn: ".:"))
            .filter { !$0.isEmpty }
        // AppleTalk DDP address tuple: 16-bit network, 8-bit node, 8-bit socket
        // (Inside AppleTalk, 2nd Ed., Ch. 4, "DDP Addresses", p. 4-5).
        if parts.count == 3,
           let _ = UInt16(parts[0]),
           let node = UInt16(parts[1]), node <= 255,
           let socket = UInt16(parts[2]), socket <= 255 {
            return "ethertalk"
        }
        return "tcp"
    }

    /// Whether `target`, typed by a person who named no network, means a computer on AppleTalk.
    ///
    /// AppleTalk: an address (`net.node` or `net.node.socket`) and an NBP name, with or without its type and
    /// zone (*Inside AppleTalk, 2nd Ed.*, Ch. 7, "Entity Names", pp. 7-4 to 7-6), such as `Mac9`,
    /// `Mac9:AFPServer` or `Mac OS 8.1 Server`. TCP/IP: `localhost`, a name with a dot, `host:port`, an IP
    /// address and a URL. An NBP name that has one of these forms needs its zone, as in `mac.old@*`.
    public static func isAppleTalkTarget(_ target: String) -> Bool {
        let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !target.contains("://") else { return false }
        if AddressParser.parseNodeOrSocketAddress(target) != nil { return true }
        // Host names have neither (RFC 1123, section 2.1).
        if target.contains("@") || target.contains(where: \.isWhitespace) { return true }
        if target.contains("[") || target.lowercased() == "localhost" { return false }

        let parts = target.split(separator: ":", omittingEmptySubsequences: false)
        // An IPv6 address, with an interface after "%" if it has one (RFC 4291, section 2.2; RFC 4007, section 11).
        if parts.count > 2, target.prefix(while: { $0 != "%" }).allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) {
            return false
        }
        // `host:port`, or `object:type` and `object:type:zone`.
        if parts.count == 2 { return UInt16(parts[1]) == nil }
        return parts.count > 2 || !target.contains(".")
    }
}
#endif
