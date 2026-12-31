// SLPProtocol.swift
// AppleTalkCore
//
// Service Location Protocol (SLPv1 — RFC 2165, SLPv2 — RFC 2608) wire format
// encoder/decoder, RFC 2609 / Apple URL parser & formatter, recursive-descent
// LDAPv3/SLPv1 predicate parser, scope & attribute matcher, and pure WASI-safe
// Service Agent responder engine.
//
// Interoperates with Mac OS 8.5–9 Network Browser, Mac OS X 10.0–10.1 NSL/SLP,
// AppleShare IP 5/6, Netatalk 2.x, and OpenSLP on UDP port 427
// (multicast 224.0.1.22 for SLPv1 and 239.255.255.253 for SLPv2).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

// MARK: - Protocol Constants

/// Well-known constants for Service Location Protocol v1 (RFC 2165) and v2 (RFC 2608).
///
/// Covers IANA-assigned port and multicast group addresses, header byte widths,
/// IANA character-set MIBEnum identifiers used in SLPv1 headers, and standard
/// Apple Filing Protocol / LPR service type strings.
public enum SLPConstants {
    /// Standard IANA UDP and TCP port for both SLPv1 and SLPv2 (`svrloc`, RFC 2165 §23, RFC 2608 §6.1).
    public static let port: UInt16 = 427

    /// SLPv1 general multicast group (`SVRLOC`, RFC 2165 §3.6.2 & §23).
    /// Service Agents MUST join this group to receive general `SrvReq`, `SrvTypeRqst`, and `DAAdvert` packets.
    public static let v1MulticastAddress = "224.0.1.22"

    /// SLPv1 Directory Agent discovery multicast group (`SVRLOC-DA`, RFC 2165 §5.2 & §23).
    public static let v1DADiscoveryMulticastAddress = "224.0.1.35"

    /// Base IPv4 multicast address for RFC 2165 §3.6.2 SLPv1 service-specific discovery groups
    /// (`base + v1ServiceHash(serviceType)` across 1024 contiguous addresses `0...1023`).
    public static let v1ServiceSpecificMulticastBase = "224.0.1.35"

    /// SLPv2 administratively scoped multicast group (RFC 2608 §6.1 & §17).
    /// Used by both User Agents and Service Agents for multicast discovery on port 427.
    public static let v2MulticastAddress = "239.255.255.253"

    /// Mandatory default scope name in SLPv2 when unconfigured (RFC 2608 §6 & §11).
    /// Also used as the SLPv1 unscoped interop mapping per RFC 2608 Appendix A.
    public static let defaultScope = "DEFAULT"

    /// Default RFC 1766 / ISO 639:1988 language tag (`"en"`, RFC 2165 §4 & §17, RFC 2608 §8).
    public static let defaultLanguage = "en"

    /// Default service advertisement lifetime in seconds (3 hours; RFC 2608 §4.3 max is `0xFFFF`).
    public static let defaultLifetime: UInt16 = 10_800

    /// Default SLP UDP Path MTU in bytes excluding IP/UDP headers (RFC 2165 §18.1, RFC 2608 §6.1).
    public static let defaultMTU = 1400

    /// Fixed size in bytes of the SLPv1 common header (RFC 2165 §4, offsets `0...11`).
    public static let v1HeaderSize = 12

    /// Fixed prefix size in bytes of the SLPv2 common header before the variable-length Language Tag
    /// (RFC 2608 §8, offsets `0...13`).
    public static let v2FixedHeaderSize = 14

    /// IANA Character Set MIBEnum for US-ASCII (`3`, mandatory baseline in RFC 2165 §17.1 & §21.2).
    public static let charsetUSASCII: UInt16 = 3
    /// IANA Character Set MIBEnum for ISO-8859-1 / Latin-1 (`4`, RFC 2165 §17.1).
    public static let charsetISOLatin1: UInt16 = 4
    /// IANA Character Set MIBEnum for UTF-8 (`106`, recommended by RFC 2165 §17.1; mandatory in SLPv2).
    public static let charsetUTF8: UInt16 = 106
    /// IANA Character Set MIBEnum for Classic Mac Roman (`2027`, emitted by Mac OS 8.5–9 SLPv1 stacks).
    public static let charsetMacRoman: UInt16 = 2027

    /// RFC 2609 `service:` scheme type for AFP over TCP/DSI.
    public static let afpOverTCPServiceType = "service:afpovertcp"
    /// Legacy scheme queried by Mac OS 8.5–9 Network Browser, Mac OS X 10.0–10.1 NSL (`DSNSLPlugins`),
    /// and registered by Netatalk 2.x (`etc/afpd/afp_config.c`).
    public static let afpLegacyServiceType = "afp"
    /// RFC 2609 `service:` scheme type for RFC 1179 LPR virtual printing.
    public static let lprServiceType = "service:lpr"
    /// SLPv2 Service Agent discovery type (RFC 2608 §8.6, triggers `SAAdvert`).
    public static let serviceAgentServiceType = "service:service-agent"
    /// SLPv2 Directory Agent discovery type (RFC 2608 §8.5, triggers `DAAdvert`).
    public static let directoryAgentServiceType = "service:directory-agent"

    /// Default IANA TCP port for AFP over TCP/DSI (`afpovertcp`).
    public static let defaultAFPPort: UInt16 = 548

    /// Default IANA TCP port for LPR line printer daemon (`printer`).
    public static let defaultLPRPort: UInt16 = 515
}

// MARK: - Protocol Enums & Flags

/// SLP protocol version encoded in header byte offset `0` (RFC 2165 §4, RFC 2608 §8).
public enum SLPVersion: UInt8, Sendable, Equatable, Hashable, CaseIterable {
    /// Service Location Protocol Version 1 (RFC 2165; 12-byte header, multicast `224.0.1.22:427`).
    case v1 = 1
    /// Service Location Protocol Version 2 (RFC 2608; 14-byte + LangTag header, multicast `239.255.255.253:427`).
    case v2 = 2
}

/// SLP message Function-ID encoded in header byte offset `1` (RFC 2165 §4, RFC 2608 §8).
public enum SLPFunction: UInt8, Sendable, Equatable, Hashable {
    /// Service Request (`SrvReq` in RFC 2165 §5; `SrvRqst` in RFC 2608 §8.1).
    case srvRqst = 1
    /// Service Reply (`SrvRply`, RFC 2165 §6, RFC 2608 §8.2).
    case srvRply = 2
    /// Service Registration (`SrvReg`, RFC 2165 §9, RFC 2608 §8.3).
    case srvReg = 3
    /// Service Deregistration (`SrvDereg`, RFC 2165 §10; `SrvDeReg`, RFC 2608 §10.6).
    case srvDereg = 4
    /// Service Acknowledge (`SrvAck`, RFC 2165 §11, RFC 2608 §8.4).
    case srvAck = 5
    /// Attribute Request (`AttrRqst`, RFC 2165 §12, RFC 2608 §10.3).
    case attrRqst = 6
    /// Attribute Reply (`AttrRply`, RFC 2165 §13, RFC 2608 §10.4).
    case attrRply = 7
    /// Directory Agent Advertisement (`DAAdvert`, RFC 2165 §14, RFC 2608 §8.5).
    case daAdvert = 8
    /// Service Type Request (`SrvTypeRqst`, RFC 2165 §7, RFC 2608 §10.1).
    case srvTypeRqst = 9
    /// Service Type Reply (`SrvTypeRply`, RFC 2165 §8, RFC 2608 §10.2).
    case srvTypeRply = 10
    /// Service Agent Advertisement (`SAAdvert`, SLPv2 only, RFC 2608 §8.6).
    case saAdvert = 11
}

/// 16-bit SLP error codes carried in reply bodies (RFC 2165 §23 & RFC 2608 §7).
///
/// Note that code `8` is intentionally unassigned in RFC 2608 §7, and code `5` means
/// `CHARSET_NOT_UNDERSTOOD` in SLPv1 vs `AUTHENTICATION_UNKNOWN` in SLPv2.
public enum SLPErrorCode: UInt16, Sendable, Equatable, Hashable {
    /// Success / no error (`0`).
    case ok = 0
    /// Requested language is not supported (`1`, RFC 2165 §23, RFC 2608 §7).
    case languageNotSupported = 1
    /// Message failed to parse (`2`, `PROTOCOL_PARSE_ERROR` / `PARSE_ERROR`).
    case parseError = 2
    /// Service registration was invalid (`3`).
    case invalidRegistration = 3
    /// Request targeted an unsupported or (in SLPv2) empty scope (`4`).
    case scopeNotSupported = 4
    /// RFC 2165: `CHARSET_NOT_UNDERSTOOD`; RFC 2608: `AUTHENTICATION_UNKNOWN` (`5`).
    case authenticationUnknown = 5
    /// Required authentication block was absent (`6`).
    case authenticationAbsent = 6
    /// Authentication verification failed (`7`).
    case authenticationFailed = 7
    /// SLP version not supported by responder (`9`, RFC 2608 §7).
    case versionNotSupported = 9
    /// Internal responder error (`10`, RFC 2608 §7).
    case internalError = 10
    /// Directory Agent temporarily busy (`11`, RFC 2608 §7).
    case daBusyNow = 11
    /// Mandatory SLP extension option not understood (`12`, RFC 2608 §7).
    case optionNotUnderstood = 12
    /// Incremental update registration invalid (`13`, RFC 2608 §7).
    case invalidUpdate = 13
    /// Message function not supported (`14`, RFC 2608 §7).
    case msgNotSupported = 14
    /// Registration refresh rejected (`15`, RFC 2608 §7).
    case refreshRejected = 15
}

/// 8-bit header flags byte for SLPv1 messages at wire offset `4` (RFC 2165 §4).
///
/// Wire bit layout (MSB to LSB): `|O|M|U|A|F|rsvd(3)|`.
/// Note: Unlike SLPv2, SLPv1 has NO multicast-request flag bit in the header.
public struct SLPv1Flags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// Overflow (`O`, bit 7 = `0x80`): message exceeded UDP datagram MTU (RFC 2165 §4, §18.1).
    public static let overflow = SLPv1Flags(rawValue: 0x80)
    /// Monolingual (`M`, bit 6 = `0x40`): responder only supports a single language (RFC 2165 §4).
    public static let monolingual = SLPv1Flags(rawValue: 0x40)
    /// URL Authentication Present (`U`, bit 5 = `0x20`): URL auth blocks follow URL entries (RFC 2165 §4.2).
    public static let urlAuth = SLPv1Flags(rawValue: 0x20)
    /// Attribute Authentication Present (`A`, bit 4 = `0x10`): attribute auth block present (RFC 2165 §4, §13).
    public static let attrAuth = SLPv1Flags(rawValue: 0x10)
    /// Fresh (`F`, bit 3 = `0x08`): fresh registration indicator in `SrvReg` / `SrvAck` (RFC 2165 §4).
    public static let fresh = SLPv1Flags(rawValue: 0x08)
}

/// 16-bit header flags field for SLPv2 messages at wire offsets `5...6` (RFC 2608 §8).
///
/// Wire bit layout (big-endian 16-bit, MSB to LSB): `|O|F|R|reserved(13 bits = 0)|`.
public struct SLPv2Flags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    /// Overflow (`O`, bit 15 = `0x8000`, byte 5 `0x80`): UDP reply truncated at MTU (RFC 2608 §6.1, §8).
    public static let overflow = SLPv2Flags(rawValue: 0x8000)
    /// Fresh (`F`, bit 14 = `0x4000`, byte 5 `0x40`): new `SrvReg` registration (RFC 2608 §8, §8.3).
    public static let fresh = SLPv2Flags(rawValue: 0x4000)
    /// Request Multicast (`R`, bit 13 = `0x2000`, byte 5 `0x20`): MUST be set on multicast/broadcast requests
    /// so SAs enforce multicast error/empty-reply silence (RFC 2608 §6.1, §8, §11.1).
    public static let requestMulticast = SLPv2Flags(rawValue: 0x2000)
}

/// Errors thrown when encoding or decoding SLPv1 / SLPv2 wire frames.
public enum SLPCodecError: Error, Equatable, Sendable {
    /// Input buffer ended before a required header or body field completed.
    case truncated(String)
    /// Header byte `0` contained a protocol version other than `1` or `2`.
    case unsupportedVersion(UInt8)
    /// Header byte `1` contained an unknown or version-unsupported Function-ID.
    case unsupportedFunction(UInt8)
    /// Declared header length was smaller than header size or exceeded the datagram size.
    case invalidLength(declared: Int, actual: Int)
    /// A structural field (e.g. Next Extension Offset, auth block length, or length overflow) was invalid.
    case invalidField(String)
}

// MARK: - Message Models

/// Single service URL entry inside `SrvRply` (RFC 2165 §4.2, RFC 2608 §4.3).
///
/// Wire layout differs between versions:
/// - **SLPv1 (RFC 2165 §4.2):** `Lifetime(2B)` + `URLLen(2B)` + `URL` (+ optional URL Auth Block if `U` flag set).
/// - **SLPv2 (RFC 2608 §4.3):** `Reserved(1B = 0x00)` + `Lifetime(2B)` + `URLLen(2B)` + `URL` + `NumAuths(1B)` (+ auth blocks).
public struct SLPURLEntry: Sendable, Equatable, Hashable {
    /// Lifetime in seconds during which a UA may cache this URL (`0` = do not cache, RFC 2165 §4.4, RFC 2608 §4.3).
    public var lifetime: UInt16
    /// Service URL string (e.g. `service:afpovertcp://192.168.1.42/?NAME=AfterTalk`).
    public var url: String

    public init(lifetime: UInt16 = SLPConstants.defaultLifetime, url: String) {
        self.lifetime = lifetime
        self.url = url
    }
}

/// Single SLP service attribute `(tag=val1,val2)` or bare keyword `tag` (RFC 2165 §20.3, RFC 2608 §5).
public struct SLPAttribute: Sendable, Equatable, Hashable {
    /// Attribute tag name (compared case-insensitively per RFC 2608 §6.4 / RFC 2165 §5.5).
    public var tag: String
    /// Attribute values; an empty array represents a valueless keyword attribute.
    public var values: [String]

    /// Create a multi-valued attribute `(tag=v1,v2,...)`.
    public init(tag: String, values: [String]) {
        self.tag = tag
        self.values = values
    }

    /// Create a single-valued attribute `(tag=value)`.
    public init(tag: String, value: String) {
        self.tag = tag
        self.values = [value]
    }

    /// Create a valueless keyword attribute (`keyword`).
    public init(keyword: String) {
        self.tag = keyword
        self.values = []
    }

    /// True if this attribute carries no values (keyword form).
    public var isKeyword: Bool { values.isEmpty }
    /// Convenience accessor for the first attribute value, if any.
    public var firstValue: String? { values.first }
}

/// Naming Authority selector carried in `SrvTypeRqst` (RFC 2165 §7, RFC 2608 §10.1).
public enum SLPNamingAuthority: Sendable, Equatable, Hashable {
    /// Default IANA naming authority only (wire length sentinel `0x0000`, 0 string bytes follow).
    case iana
    /// Wildcard matching all naming authorities (wire length sentinel `0xFFFF`, 0 string bytes follow).
    case all
    /// Explicit naming authority string (wire length `1...0xFFFE` followed by string bytes, e.g. `"apple"`).
    case named(String)
}

/// Service Request message body (`SrvReq` RFC 2165 §5 / `SrvRqst` RFC 2608 §8.1, Function-ID `1`).
public struct SLPSrvRqst: Sendable, Equatable {
    /// Previous Responder List: IPv4 addresses of SAs/DAs that have already answered this multicast
    /// convergence cycle and MUST silently drop duplicates (RFC 2165 §21.2, RFC 2608 §6.3).
    public var prList: [String]
    /// Requested service type (e.g. `"service:afpovertcp"`, `"afp"`, `"service:lpr"`, `"service:service-agent"`).
    public var serviceType: String
    /// Requested scope list (e.g. `["DEFAULT"]`; may be empty in SLPv1 unscoped queries or SLPv2 SA/DA discovery).
    public var scopes: [String]
    /// Optional attribute filter predicate (LDAPv3 filter RFC 2254 in SLPv2; SLPv1 `<where>` clause in RFC 2165 §5.4).
    public var predicate: String
    /// SLPv2 Security Parameter Index string (RFC 2608 §8.1; empty when unauthenticated; omitted in SLPv1).
    public var spi: String

    public init(
        prList: [String] = [],
        serviceType: String,
        scopes: [String] = [SLPConstants.defaultScope],
        predicate: String = "",
        spi: String = ""
    ) {
        self.prList = prList
        self.serviceType = serviceType
        self.scopes = scopes
        self.predicate = predicate
        self.spi = spi
    }
}

/// Service Reply message body (`SrvRply`, RFC 2165 §6, RFC 2608 §8.2, Function-ID `2`).
public struct SLPSrvRply: Sendable, Equatable {
    /// 16-bit SLP error code (`0` = success).
    public var errorCode: UInt16
    /// Matching service URL entries (MUST NOT be empty in reply to a multicast request, RFC 2608 §8.2).
    public var entries: [SLPURLEntry]

    public init(errorCode: UInt16 = SLPErrorCode.ok.rawValue, entries: [SLPURLEntry] = []) {
        self.errorCode = errorCode
        self.entries = entries
    }
}

/// Attribute Request message body (`AttrRqst`, RFC 2165 §12, RFC 2608 §10.3, Function-ID `6`).
public struct SLPAttrRqst: Sendable, Equatable {
    /// Previous Responder List (RFC 2608 §6.3).
    public var prList: [String]
    /// Target full service URL or service type string whose attributes are requested.
    public var urlOrServiceType: String
    /// Requested scopes (ignored in SLPv1 when `urlOrServiceType` is a full URL, RFC 2165 §12).
    public var scopes: [String]
    /// Optional attribute tag filter patterns (supports `*` wildcards, RFC 2608 §9.4; empty = all attributes).
    public var tags: [String]
    /// SLPv2 Security Parameter Index (empty when unauthenticated).
    public var spi: String

    public init(
        prList: [String] = [],
        urlOrServiceType: String,
        scopes: [String] = [SLPConstants.defaultScope],
        tags: [String] = [],
        spi: String = ""
    ) {
        self.prList = prList
        self.urlOrServiceType = urlOrServiceType
        self.scopes = scopes
        self.tags = tags
        self.spi = spi
    }
}

/// Attribute Reply message body (`AttrRply`, RFC 2165 §13, RFC 2608 §10.4, Function-ID `7`).
public struct SLPAttrRply: Sendable, Equatable {
    /// 16-bit SLP error code (`0` = success).
    public var errorCode: UInt16
    /// Matched service attributes formatted on the wire as `(tag=val1,val2),keyword`.
    public var attributes: [SLPAttribute]

    public init(errorCode: UInt16 = SLPErrorCode.ok.rawValue, attributes: [SLPAttribute] = []) {
        self.errorCode = errorCode
        self.attributes = attributes
    }
}

/// Service Type Request message body (`SrvTypeRqst`, RFC 2165 §7, RFC 2608 §10.1, Function-ID `9`).
public struct SLPSrvTypeRqst: Sendable, Equatable {
    /// Previous Responder List (RFC 2608 §6.3).
    public var prList: [String]
    /// Naming authority selector (`0x0000` = IANA, `0xFFFF` = all, or explicit string).
    public var namingAuthority: SLPNamingAuthority
    /// Target scopes to enumerate service types within.
    public var scopes: [String]

    public init(
        prList: [String] = [],
        namingAuthority: SLPNamingAuthority = .all,
        scopes: [String] = [SLPConstants.defaultScope]
    ) {
        self.prList = prList
        self.namingAuthority = namingAuthority
        self.scopes = scopes
    }
}

/// Service Type Reply message body (`SrvTypeRply`, RFC 2165 §8, RFC 2608 §10.2, Function-ID `10`).
///
/// Note the critical wire difference between versions:
/// - **SLPv1 (RFC 2165 §8):** `ErrorCode(2B)` + `ItemCount(2B)` + repeated `(StrLen(2B) + Str)`.
/// - **SLPv2 (RFC 2608 §10.2):** `ErrorCode(2B)` + `ListByteLen(2B)` + comma-delimited UTF-8 string list.
public struct SLPSrvTypeRply: Sendable, Equatable {
    /// 16-bit SLP error code (`0` = success).
    public var errorCode: UInt16
    /// Discovered service type strings (e.g. `["service:afpovertcp", "service:lpr"]`).
    public var serviceTypes: [String]

    public init(errorCode: UInt16 = SLPErrorCode.ok.rawValue, serviceTypes: [String] = []) {
        self.errorCode = errorCode
        self.serviceTypes = serviceTypes
    }
}

/// SLPv2 Service Agent Advertisement body (`SAAdvert`, RFC 2608 §8.6, Function-ID `11`).
///
/// Sent in reply to a `SrvRqst` for `"service:service-agent"` (commonly sent by Mac OS 9 /
/// Mac OS X Network Browser to discover SAs and available scopes). Unlike `SrvRply`/`AttrRply`,
/// `SAAdvert` carries **no** leading 16-bit `ErrorCode` field on the wire (RFC 2608 §8.6).
public struct SLPSAAdvert: Sendable, Equatable {
    /// Service Agent URL (`"service:service-agent://<ipv4>"`).
    public var url: String
    /// Non-empty list of scopes supported by this Service Agent.
    public var scopes: [String]
    /// Attributes describing the SA (RFC 2608 §8.6 recommends `(service-type=...)`).
    public var attributes: [SLPAttribute]

    public init(url: String, scopes: [String], attributes: [SLPAttribute] = []) {
        self.url = url
        self.scopes = scopes
        self.attributes = attributes
    }
}

/// Tagged union of all SLPv1 and SLPv2 message bodies supported by `SLPCodec`.
public enum SLPMessageBody: Sendable, Equatable {
    case srvRqst(SLPSrvRqst)
    case srvRply(SLPSrvRply)
    case attrRqst(SLPAttrRqst)
    case attrRply(SLPAttrRply)
    case srvTypeRqst(SLPSrvTypeRqst)
    case srvTypeRply(SLPSrvTypeRply)
    case saAdvert(SLPSAAdvert)

    /// Wire Function-ID byte corresponding to this message body (RFC 2165 §4, RFC 2608 §8).
    public var function: SLPFunction {
        switch self {
        case .srvRqst: return .srvRqst
        case .srvRply: return .srvRply
        case .attrRqst: return .attrRqst
        case .attrRply: return .attrRply
        case .srvTypeRqst: return .srvTypeRqst
        case .srvTypeRply: return .srvTypeRply
        case .saAdvert: return .saAdvert
        }
    }
}

/// Complete decoded or encodable SLPv1 (RFC 2165) or SLPv2 (RFC 2608) datagram.
///
/// ### SLPv1 Common Header (RFC 2165 §4 — Fixed 12 bytes)
/// ```text
///  0                   1                   2                   3
///  0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// | Version (1)   | Function      |            Length             |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |O|M|U|A|F|rsvd | Dialect (0)   |        Language Code          |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |         Char Encoding         |             XID               |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// ```
///
/// ### SLPv2 Common Header (RFC 2608 §8 — 14 bytes + variable Language Tag)
/// ```text
///  0                   1                   2                   3
///  0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// | Version (2)   | Function-ID   |          Length (24b)         |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// | Length, cont. |O|F|R|rsvd(13b)                | Next Ext Off  |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |      Next Ext Off, cont.      |             XID               |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |      Language Tag Length      |        Language Tag ...       |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// ```
public struct SLPPacket: Sendable, Equatable {
    /// Protocol version (`1` = RFC 2165, `2` = RFC 2608).
    public var version: SLPVersion
    /// 16-bit Transaction ID echoed verbatim from request to reply (RFC 2165 §4.1, RFC 2608 §8).
    public var xid: UInt16
    /// Language tag (`"en"` default; truncated/normalized to 2 ASCII bytes in SLPv1 per RFC 2165 §4).
    public var languageTag: String
    /// SLPv2 `REQUEST_MCAST` flag (`0x2000`, RFC 2608 §8). Not encoded on the wire in SLPv1.
    public var isMulticast: Bool
    /// `OVERFLOW` flag (`0x80` in SLPv1, `0x8000` in SLPv2) indicating UDP MTU truncation.
    public var isOverflow: Bool
    /// `FRESH` flag (`0x08` in SLPv1, `0x4000` in SLPv2) for fresh registrations.
    public var isFresh: Bool
    /// SLPv1 IANA MIBEnum character encoding (defaults to UTF-8 `106`; ignored in SLPv2 which mandates UTF-8).
    public var charEncoding: UInt16
    /// Function-specific message payload.
    public var body: SLPMessageBody

    public init(
        version: SLPVersion,
        xid: UInt16,
        languageTag: String = SLPConstants.defaultLanguage,
        isMulticast: Bool = false,
        isOverflow: Bool = false,
        isFresh: Bool = false,
        charEncoding: UInt16 = SLPConstants.charsetUTF8,
        body: SLPMessageBody
    ) {
        self.version = version
        self.xid = xid
        self.languageTag = languageTag
        self.isMulticast = isMulticast
        self.isOverflow = isOverflow
        self.isFresh = isFresh
        self.charEncoding = charEncoding
        self.body = body
    }

    /// Wire Function-ID derived from `body`.
    public var function: SLPFunction { body.function }
}

// MARK: - Wire Codec (SLPv1 RFC 2165 & SLPv2 RFC 2608)

/// Stateless wire serializer and deserializer for SLPv1 (RFC 2165) and SLPv2 (RFC 2608) datagrams.
///
/// All multi-byte integers are encoded in network byte order (big-endian), and strings are
/// length-prefixed without null terminators (RFC 2165 §2.2, RFC 2608 §2.1).
public enum SLPCodec {

    // MARK: Encode

    /// Encode an `SLPPacket` into exact RFC 2165 (SLPv1) or RFC 2608 (SLPv2) wire bytes.
    public static func encode(_ packet: SLPPacket) throws -> Data {
        switch packet.version {
        case .v1:
            return try encodeV1(packet)
        case .v2:
            return try encodeV2(packet)
        }
    }

    /// Encode an `SLPPacket` for UDP transport within `maxBytes` (default `SLPConstants.defaultMTU` = 1400 bytes,
    /// RFC 2608 §6.1 & §8.2, RFC 2165 §18.1).
    ///
    /// If the full message fits within `maxBytes`, it is returned unmodified. Otherwise, reply bodies are
    /// truncated strictly on complete entry boundaries (never splitting a URL entry or attribute mid-field per
    /// RFC 2608 §8.2) and the header `OVERFLOW` flag (`0x80` in SLPv1, `0x8000` in SLPv2) is set so UAs know
    /// the reply was truncated at MTU.
    public static func encodeForUDP(_ packet: SLPPacket, maxBytes: Int = SLPConstants.defaultMTU) throws -> Data {
        let full = try encode(packet)
        guard full.count > maxBytes else {
            return full
        }

        var truncated = packet
        truncated.isOverflow = true

        switch packet.body {
        case .srvRply(let rply):
            // Pack as many complete URL entries as fit within `maxBytes` (RFC 2608 §8.2).
            var kept: [SLPURLEntry] = []
            for entry in rply.entries {
                var candidate = truncated
                candidate.body = .srvRply(SLPSrvRply(errorCode: rply.errorCode, entries: kept + [entry]))
                if let encoded = try? encode(candidate), encoded.count <= maxBytes {
                    kept.append(entry)
                } else {
                    break
                }
            }
            truncated.body = .srvRply(SLPSrvRply(errorCode: rply.errorCode, entries: kept))
            return try encode(truncated)

        case .srvTypeRply(let rply):
            var kept: [String] = []
            for st in rply.serviceTypes {
                var candidate = truncated
                candidate.body = .srvTypeRply(SLPSrvTypeRply(errorCode: rply.errorCode, serviceTypes: kept + [st]))
                if let encoded = try? encode(candidate), encoded.count <= maxBytes {
                    kept.append(st)
                } else {
                    break
                }
            }
            truncated.body = .srvTypeRply(SLPSrvTypeRply(errorCode: rply.errorCode, serviceTypes: kept))
            return try encode(truncated)

        case .attrRply(let rply):
            var kept: [SLPAttribute] = []
            for attr in rply.attributes {
                var candidate = truncated
                candidate.body = .attrRply(SLPAttrRply(errorCode: rply.errorCode, attributes: kept + [attr]))
                if let encoded = try? encode(candidate), encoded.count <= maxBytes {
                    kept.append(attr)
                } else {
                    break
                }
            }
            truncated.body = .attrRply(SLPAttrRply(errorCode: rply.errorCode, attributes: kept))
            return try encode(truncated)

        case .saAdvert(let advert):
            var kept: [SLPAttribute] = []
            for attr in advert.attributes {
                var candidate = truncated
                candidate.body = .saAdvert(SLPSAAdvert(url: advert.url, scopes: advert.scopes, attributes: kept + [attr]))
                if let encoded = try? encode(candidate), encoded.count <= maxBytes {
                    kept.append(attr)
                } else {
                    break
                }
            }
            truncated.body = .saAdvert(SLPSAAdvert(url: advert.url, scopes: advert.scopes, attributes: kept))
            return try encode(truncated)

        default:
            return try encode(truncated)
        }
    }

    /// Encode an SLPv1 message with its 12-byte header (RFC 2165 §4) and version-1 body layout.
    private static func encodeV1(_ packet: SLPPacket) throws -> Data {
        let charset = packet.charEncoding
        var bodyData = Data()

        switch packet.body {
        case .srvRqst(let req):
            // RFC 2165 §5: PRList followed by a SINGLE combined predicate string
            // `<srvtype>[.<na>]/[<scope>]/[<where>]/` (all three `/` delimiters required).
            appendLengthPrefixedString(&bodyData, req.prList.joined(separator: ","), charset: charset)
            let scope = req.scopes.first ?? ""
            let combined = "\(req.serviceType)/\(scope)/\(req.predicate)/"
            appendLengthPrefixedString(&bodyData, combined, charset: charset)

        case .srvRply(let rply):
            // RFC 2165 §6 & §4.2: ErrorCode(2B) + URLCount(2B) + entries of [Lifetime(2B) + URLLen(2B) + URL].
            // Unlike SLPv2, SLPv1 URL entries have NO leading reserved byte and NO trailing auth-count byte.
            appendUInt16(&bodyData, rply.errorCode)
            appendUInt16(&bodyData, UInt16(clamping: rply.entries.count))
            for entry in rply.entries {
                appendUInt16(&bodyData, entry.lifetime)
                appendLengthPrefixedString(&bodyData, entry.url, charset: charset)
            }

        case .attrRqst(let req):
            // RFC 2165 §12: PRList + URL/ServiceType + Scope + SelectList.
            appendLengthPrefixedString(&bodyData, req.prList.joined(separator: ","), charset: charset)
            appendLengthPrefixedString(&bodyData, req.urlOrServiceType, charset: charset)
            appendLengthPrefixedString(&bodyData, req.scopes.first ?? "", charset: charset)
            appendLengthPrefixedString(&bodyData, req.tags.joined(separator: ","), charset: charset)

        case .attrRply(let rply):
            // RFC 2165 §13: ErrorCode(2B) + AttrListLen(2B) + AttrList (no auth-count byte when `A` flag = 0).
            appendUInt16(&bodyData, rply.errorCode)
            let formatted = SLPAttributeCodec.format(rply.attributes, version: .v1)
            appendLengthPrefixedString(&bodyData, formatted, charset: charset)

        case .srvTypeRqst(let req):
            // RFC 2165 §7: PRList + NamingAuthority (`0x0000` = IANA, `0xFFFF` = all, else len + str) + Scope.
            appendLengthPrefixedString(&bodyData, req.prList.joined(separator: ","), charset: charset)
            switch req.namingAuthority {
            case .iana:
                appendUInt16(&bodyData, 0x0000)
            case .all:
                appendUInt16(&bodyData, 0xFFFF)
            case .named(let na):
                appendLengthPrefixedString(&bodyData, na, charset: charset)
            }
            appendLengthPrefixedString(&bodyData, req.scopes.first ?? "", charset: charset)

        case .srvTypeRply(let rply):
            // RFC 2165 §8: ErrorCode(2B) + NumServiceTypes(2B ITEM COUNT, not byte length)
            // followed by repeated (StrLen(2B) + ServiceTypeString).
            appendUInt16(&bodyData, rply.errorCode)
            appendUInt16(&bodyData, UInt16(clamping: rply.serviceTypes.count))
            for st in rply.serviceTypes {
                appendLengthPrefixedString(&bodyData, st, charset: charset)
            }

        case .saAdvert:
            // SAAdvert (Function-ID 11) was introduced in SLPv2 (RFC 2608 §8.6) and does not exist in RFC 2165.
            throw SLPCodecError.unsupportedFunction(SLPFunction.saAdvert.rawValue)
        }

        // RFC 2165 §4: Length is 16-bit total message length including the 12-byte header.
        let totalLength = SLPConstants.v1HeaderSize + bodyData.count
        guard totalLength <= Int(UInt16.max) else {
            throw SLPCodecError.invalidField("SLPv1 message length \(totalLength) exceeds 65535")
        }

        var flags = SLPv1Flags()
        if packet.isOverflow { flags.insert(.overflow) }
        if packet.isFresh { flags.insert(.fresh) }

        // RFC 2165 §4: Language Code is strictly 2 lowercase ASCII ISO 639:1988 bytes (offsets 6..7).
        let langBytes = twoByteV1LanguageCode(packet.languageTag)

        var out = Data(capacity: totalLength)
        out.append(SLPVersion.v1.rawValue)     // Offset 0: Version = 0x01
        out.append(packet.function.rawValue)   // Offset 1: Function
        appendUInt16(&out, UInt16(totalLength)) // Offsets 2..3: 16-bit total length
        out.append(flags.rawValue)             // Offset 4: O|M|U|A|F|rsvd(3)
        out.append(0x00)                       // Offset 5: Dialect (MUST be 0 per RFC 2165 §4)
        out.append(langBytes[0])               // Offset 6: ISO 639 byte 0
        out.append(langBytes[1])               // Offset 7: ISO 639 byte 1
        appendUInt16(&out, charset)            // Offsets 8..9: IANA MIBEnum charset
        appendUInt16(&out, packet.xid)         // Offsets 10..11: Transaction ID
        out.append(bodyData)
        return out
    }

    /// Encode an SLPv2 message with its 14-byte + Language Tag header (RFC 2608 §8) and version-2 body layout.
    private static func encodeV2(_ packet: SLPPacket) throws -> Data {
        var bodyData = Data()

        switch packet.body {
        case .srvRqst(let req):
            // RFC 2608 §8.1: PRList + ServiceType + ScopeList + Predicate + SLP SPI (all UTF-8).
            appendLengthPrefixedUTF8(&bodyData, req.prList.joined(separator: ","))
            appendLengthPrefixedUTF8(&bodyData, req.serviceType)
            appendLengthPrefixedUTF8(&bodyData, req.scopes.joined(separator: ","))
            appendLengthPrefixedUTF8(&bodyData, req.predicate)
            appendLengthPrefixedUTF8(&bodyData, req.spi)

        case .srvRply(let rply):
            // RFC 2608 §8.2 & §4.3: ErrorCode(2B) + URLCount(2B) + entries of
            // [Reserved(1B = 0x00) + Lifetime(2B) + URLLen(2B) + URL + NumURLAuths(1B = 0x00)].
            appendUInt16(&bodyData, rply.errorCode)
            appendUInt16(&bodyData, UInt16(clamping: rply.entries.count))
            for entry in rply.entries {
                bodyData.append(0x00) // Mandatory 1-byte reserved field before lifetime (RFC 2608 §4.3)
                appendUInt16(&bodyData, entry.lifetime)
                appendLengthPrefixedUTF8(&bodyData, entry.url)
                bodyData.append(0x00) // # of URL auth blocks = 0
            }

        case .attrRqst(let req):
            // RFC 2608 §10.3: PRList + URL + ScopeList + TagList + SLP SPI.
            appendLengthPrefixedUTF8(&bodyData, req.prList.joined(separator: ","))
            appendLengthPrefixedUTF8(&bodyData, req.urlOrServiceType)
            appendLengthPrefixedUTF8(&bodyData, req.scopes.joined(separator: ","))
            appendLengthPrefixedUTF8(&bodyData, req.tags.joined(separator: ","))
            appendLengthPrefixedUTF8(&bodyData, req.spi)

        case .attrRply(let rply):
            // RFC 2608 §10.4: ErrorCode(2B) + AttrListLen(2B) + AttrList + NumAttrAuths(1B = 0x00).
            appendUInt16(&bodyData, rply.errorCode)
            let formatted = SLPAttributeCodec.format(rply.attributes, version: .v2)
            appendLengthPrefixedUTF8(&bodyData, formatted)
            bodyData.append(0x00) // # of Attr auth blocks = 0

        case .srvTypeRqst(let req):
            // RFC 2608 §10.1: PRList + NamingAuthority (`0x0000` = IANA, `0xFFFF` = all, else len + str) + ScopeList.
            appendLengthPrefixedUTF8(&bodyData, req.prList.joined(separator: ","))
            switch req.namingAuthority {
            case .iana:
                appendUInt16(&bodyData, 0x0000)
            case .all:
                appendUInt16(&bodyData, 0xFFFF)
            case .named(let na):
                appendLengthPrefixedUTF8(&bodyData, na)
            }
            appendLengthPrefixedUTF8(&bodyData, req.scopes.joined(separator: ","))

        case .srvTypeRply(let rply):
            // RFC 2608 §10.2: ErrorCode(2B) + ByteLen(2B) + comma-delimited service-type string list.
            appendUInt16(&bodyData, rply.errorCode)
            appendLengthPrefixedUTF8(&bodyData, rply.serviceTypes.joined(separator: ","))

        case .saAdvert(let advert):
            // RFC 2608 §8.6: URL + ScopeList + AttrList + NumAuths(1B = 0x00). No ErrorCode field!
            appendLengthPrefixedUTF8(&bodyData, advert.url)
            appendLengthPrefixedUTF8(&bodyData, advert.scopes.joined(separator: ","))
            let formatted = SLPAttributeCodec.format(advert.attributes, version: .v2)
            appendLengthPrefixedUTF8(&bodyData, formatted)
            bodyData.append(0x00) // # of Auth blocks = 0
        }

        // RFC 2608 §8: Total message length is a 24-bit big-endian integer including the full header.
        let langBytes = Data(packet.languageTag.utf8)
        let headerSize = SLPConstants.v2FixedHeaderSize + langBytes.count
        let totalLength = headerSize + bodyData.count
        guard totalLength <= 0x00FF_FFFF else {
            throw SLPCodecError.invalidField("SLPv2 message length \(totalLength) exceeds 24-bit max")
        }

        var flags = SLPv2Flags()
        if packet.isOverflow { flags.insert(.overflow) }
        if packet.isFresh { flags.insert(.fresh) }
        if packet.isMulticast { flags.insert(.requestMulticast) }

        var out = Data(capacity: totalLength)
        out.append(SLPVersion.v2.rawValue)        // Offset 0: Version = 0x02
        out.append(packet.function.rawValue)      // Offset 1: Function-ID
        appendUInt24(&out, UInt32(totalLength))   // Offsets 2..4: 24-bit total length
        appendUInt16(&out, flags.rawValue)        // Offsets 5..6: 16-bit flags (O|F|R|rsvd)
        appendUInt24(&out, 0)                     // Offsets 7..9: 24-bit Next Extension Offset (0 = none)
        appendUInt16(&out, packet.xid)            // Offsets 10..11: 16-bit XID
        appendUInt16(&out, UInt16(langBytes.count)) // Offsets 12..13: Language Tag Length
        out.append(langBytes)                     // Offsets 14..<(14+L): RFC 1766 Language Tag
        out.append(bodyData)
        return out
    }

    // MARK: Decode

    /// Decode wire bytes into an `SLPPacket`, automatically dispatching SLPv1 (RFC 2165) vs SLPv2 (RFC 2608)
    /// based on header byte `0`.
    public static func decode(_ data: Data) throws -> SLPPacket {
        guard data.count >= 2 else {
            throw SLPCodecError.truncated("Packet shorter than 2 bytes")
        }
        let versionByte = data[data.startIndex]
        guard let version = SLPVersion(rawValue: versionByte) else {
            throw SLPCodecError.unsupportedVersion(versionByte)
        }
        switch version {
        case .v1:
            return try decodeV1(data)
        case .v2:
            return try decodeV2(data)
        }
    }

    /// Decode an SLPv1 packet according to RFC 2165 §4–§13.
    private static func decodeV1(_ data: Data) throws -> SLPPacket {
        guard data.count >= SLPConstants.v1HeaderSize else {
            throw SLPCodecError.truncated("SLPv1 header requires 12 bytes, got \(data.count)")
        }
        var cursor = Cursor(data: data)
        _ = try cursor.readUInt8() // Offset 0: Version == 1
        let fnByte = try cursor.readUInt8() // Offset 1: Function
        guard let function = SLPFunction(rawValue: fnByte) else {
            throw SLPCodecError.unsupportedFunction(fnByte)
        }
        // Offsets 2..3: 16-bit total message length; clamp cursor to declared length so trailing UDP pad is ignored.
        let declaredLen = Int(try cursor.readUInt16())
        guard declaredLen >= SLPConstants.v1HeaderSize && declaredLen <= data.count else {
            throw SLPCodecError.invalidLength(declared: declaredLen, actual: data.count)
        }
        cursor.limit = data.startIndex + declaredLen

        let flags = SLPv1Flags(rawValue: try cursor.readUInt8()) // Offset 4: Flags
        _ = try cursor.readUInt8()                               // Offset 5: Dialect
        let langData = try cursor.readBytes(2)                   // Offsets 6..7: 2-byte ISO 639 lang code
        let lang = String(decoding: langData, as: UTF8.self)
        let charEncoding = try cursor.readUInt16()               // Offsets 8..9: IANA MIBEnum charset
        let xid = try cursor.readUInt16()                        // Offsets 10..11: Transaction ID

        let body: SLPMessageBody
        switch function {
        case .srvRqst:
            // RFC 2165 §5: PRList + combined `<srvtype>[.<na>]/[<scope>]/[<where>]/` predicate.
            let prStr = try readLengthPrefixedString(&cursor, charset: charEncoding)
            let predStr = try readLengthPrefixedString(&cursor, charset: charEncoding)
            let parsed = parseV1Predicate(predStr)
            body = .srvRqst(SLPSrvRqst(
                prList: splitCommaList(prStr),
                serviceType: parsed.serviceType,
                scopes: parsed.scope.isEmpty ? [] : [parsed.scope],
                predicate: parsed.whereClause,
                spi: ""
            ))

        case .srvRply:
            // RFC 2165 §6 & §4.2: ErrorCode + Count + repeated [Lifetime(2B) + URL (+ AuthBlock if U flag set)].
            let errCode = try cursor.readUInt16()
            let count = cursor.remaining >= 2 ? Int(try cursor.readUInt16()) : 0
            var entries: [SLPURLEntry] = []
            // Cap preallocation to maximum possible 4-byte entries (2B lifetime + 2B url len) in remaining bytes.
            entries.reserveCapacity(min(count, cursor.remaining / 4))
            for _ in 0..<count {
                let lifetime = try cursor.readUInt16()
                let url = try readLengthPrefixedString(&cursor, charset: charEncoding)
                if flags.contains(.urlAuth) {
                    try skipV1AuthBlock(&cursor)
                }
                entries.append(SLPURLEntry(lifetime: lifetime, url: url))
            }
            body = .srvRply(SLPSrvRply(errorCode: errCode, entries: entries))

        case .attrRqst:
            // RFC 2165 §12: PRList + URL/ServiceType + Scope + SelectList.
            let prStr = try readLengthPrefixedString(&cursor, charset: charEncoding)
            let url = try readLengthPrefixedString(&cursor, charset: charEncoding)
            let scopeStr = try readLengthPrefixedString(&cursor, charset: charEncoding)
            let selectStr = try readLengthPrefixedString(&cursor, charset: charEncoding)
            body = .attrRqst(SLPAttrRqst(
                prList: splitCommaList(prStr),
                urlOrServiceType: url,
                scopes: scopeStr.isEmpty ? [] : [scopeStr],
                tags: splitCommaList(selectStr),
                spi: ""
            ))

        case .attrRply:
            // RFC 2165 §13: ErrorCode + AttrList (+ optional AuthBlock when A flag is set).
            let errCode = try cursor.readUInt16()
            let attrStr = cursor.remaining >= 2
                ? try readLengthPrefixedString(&cursor, charset: charEncoding)
                : ""
            if flags.contains(.attrAuth), cursor.remaining > 0 {
                try skipV1AuthBlock(&cursor)
            }
            let attrs = SLPAttributeCodec.parse(attrStr, version: .v1)
            body = .attrRply(SLPAttrRply(errorCode: errCode, attributes: attrs))

        case .srvTypeRqst:
            // RFC 2165 §7: PRList + NamingAuthority (`0x0000` IANA / `0xFFFF` all / explicit) + Scope.
            let prStr = try readLengthPrefixedString(&cursor, charset: charEncoding)
            let naLen = try cursor.readUInt16()
            let namingAuthority: SLPNamingAuthority
            if naLen == 0x0000 {
                namingAuthority = .iana
            } else if naLen == 0xFFFF {
                namingAuthority = .all
            } else {
                let naBytes = try cursor.readBytes(Int(naLen))
                namingAuthority = .named(decodeString(naBytes, charset: charEncoding))
            }
            let scopeStr = try readLengthPrefixedString(&cursor, charset: charEncoding)
            body = .srvTypeRqst(SLPSrvTypeRqst(
                prList: splitCommaList(prStr),
                namingAuthority: namingAuthority,
                scopes: scopeStr.isEmpty ? [] : [scopeStr]
            ))

        case .srvTypeRply:
            // RFC 2165 §8: ErrorCode + NumServiceTypes (item count) + repeated length-prefixed strings.
            let errCode = try cursor.readUInt16()
            let count = cursor.remaining >= 2 ? Int(try cursor.readUInt16()) : 0
            var types: [String] = []
            // Cap preallocation to maximum possible 2-byte length-prefixed entries in remaining bytes.
            types.reserveCapacity(min(count, cursor.remaining / 2))
            for _ in 0..<count {
                types.append(try readLengthPrefixedString(&cursor, charset: charEncoding))
            }
            body = .srvTypeRply(SLPSrvTypeRply(errorCode: errCode, serviceTypes: types))

        default:
            throw SLPCodecError.unsupportedFunction(fnByte)
        }

        return SLPPacket(
            version: .v1,
            xid: xid,
            languageTag: lang,
            isMulticast: false,
            isOverflow: flags.contains(.overflow),
            isFresh: flags.contains(.fresh),
            charEncoding: charEncoding,
            body: body
        )
    }

    /// Decode an SLPv2 packet according to RFC 2608 §8–§10.
    private static func decodeV2(_ data: Data) throws -> SLPPacket {
        guard data.count >= SLPConstants.v2FixedHeaderSize else {
            throw SLPCodecError.truncated("SLPv2 header requires at least 14 bytes, got \(data.count)")
        }
        var cursor = Cursor(data: data)
        _ = try cursor.readUInt8() // Offset 0: Version == 2
        let fnByte = try cursor.readUInt8() // Offset 1: Function-ID
        guard let function = SLPFunction(rawValue: fnByte) else {
            throw SLPCodecError.unsupportedFunction(fnByte)
        }
        // Offsets 2..4: 24-bit big-endian total message length (RFC 2608 §8).
        let declaredLen = Int(try cursor.readUInt24())
        guard declaredLen >= SLPConstants.v2FixedHeaderSize && declaredLen <= data.count else {
            throw SLPCodecError.invalidLength(declared: declaredLen, actual: data.count)
        }
        cursor.limit = data.startIndex + declaredLen

        let flags = SLPv2Flags(rawValue: try cursor.readUInt16()) // Offsets 5..6: 16-bit flags
        let nextExtOffset = Int(try cursor.readUInt24())          // Offsets 7..9: 24-bit Next Extension Offset
        let xid = try cursor.readUInt16()                         // Offsets 10..11: XID
        let langTag = try readLengthPrefixedUTF8(&cursor)         // Offsets 12..<(14+L): LangTag

        // RFC 2608 §9.1: If SLP extensions are appended after the body, cap body parsing at Next Extension Offset.
        if nextExtOffset > 0 {
            guard nextExtOffset >= cursor.offset - data.startIndex && nextExtOffset <= declaredLen else {
                throw SLPCodecError.invalidField("Invalid Next Extension Offset \(nextExtOffset)")
            }
            cursor.limit = data.startIndex + nextExtOffset
        }

        let body: SLPMessageBody
        switch function {
        case .srvRqst:
            // RFC 2608 §8.1: PRList + ServiceType + ScopeList + Predicate + SPI.
            let prStr = try readLengthPrefixedUTF8(&cursor)
            let srvType = try readLengthPrefixedUTF8(&cursor)
            let scopeStr = try readLengthPrefixedUTF8(&cursor)
            let predicate = try readLengthPrefixedUTF8(&cursor)
            let spi = try readLengthPrefixedUTF8(&cursor)
            body = .srvRqst(SLPSrvRqst(
                prList: splitCommaList(prStr),
                serviceType: srvType,
                scopes: splitCommaList(scopeStr),
                predicate: predicate,
                spi: spi
            ))

        case .srvRply:
            // RFC 2608 §8.2 & §4.3: ErrorCode + Count + entries of
            // [Reserved(1B) + Lifetime(2B) + URL + NumAuths(1B) + AuthBlocks].
            // Non-zero error replies may omit remaining fields (RFC 2608 §7).
            let errCode = try cursor.readUInt16()
            let count = cursor.remaining >= 2 ? Int(try cursor.readUInt16()) : 0
            var entries: [SLPURLEntry] = []
            // Cap preallocation to maximum possible 6-byte entries (1B rsv + 2B lifetime + 2B url len + 1B numAuths).
            entries.reserveCapacity(min(count, cursor.remaining / 6))
            for _ in 0..<count {
                _ = try cursor.readUInt8() // 1-byte reserved field (RFC 2608 §4.3)
                let lifetime = try cursor.readUInt16()
                let url = try readLengthPrefixedUTF8(&cursor)
                let numAuths = Int(try cursor.readUInt8())
                for _ in 0..<numAuths {
                    try skipV2AuthBlock(&cursor)
                }
                entries.append(SLPURLEntry(lifetime: lifetime, url: url))
            }
            body = .srvRply(SLPSrvRply(errorCode: errCode, entries: entries))

        case .attrRqst:
            // RFC 2608 §10.3: PRList + URL/ServiceType + ScopeList + TagList + SPI.
            let prStr = try readLengthPrefixedUTF8(&cursor)
            let url = try readLengthPrefixedUTF8(&cursor)
            let scopeStr = try readLengthPrefixedUTF8(&cursor)
            let tagStr = try readLengthPrefixedUTF8(&cursor)
            let spi = try readLengthPrefixedUTF8(&cursor)
            body = .attrRqst(SLPAttrRqst(
                prList: splitCommaList(prStr),
                urlOrServiceType: url,
                scopes: splitCommaList(scopeStr),
                tags: splitCommaList(tagStr),
                spi: spi
            ))

        case .attrRply:
            // RFC 2608 §10.4: ErrorCode + AttrList + NumAttrAuths + AuthBlocks.
            let errCode = try cursor.readUInt16()
            let attrStr = cursor.remaining >= 2 ? try readLengthPrefixedUTF8(&cursor) : ""
            if cursor.remaining >= 1 {
                let numAuths = Int(try cursor.readUInt8())
                for _ in 0..<numAuths {
                    try skipV2AuthBlock(&cursor)
                }
            }
            let attrs = SLPAttributeCodec.parse(attrStr, version: .v2)
            body = .attrRply(SLPAttrRply(errorCode: errCode, attributes: attrs))

        case .srvTypeRqst:
            // RFC 2608 §10.1: PRList + NamingAuthority (`0x0000` IANA / `0xFFFF` all / explicit) + ScopeList.
            let prStr = try readLengthPrefixedUTF8(&cursor)
            let naLen = try cursor.readUInt16()
            let namingAuthority: SLPNamingAuthority
            if naLen == 0x0000 {
                namingAuthority = .iana
            } else if naLen == 0xFFFF {
                namingAuthority = .all
            } else {
                let naBytes = try cursor.readBytes(Int(naLen))
                namingAuthority = .named(String(decoding: naBytes, as: UTF8.self))
            }
            let scopeStr = try readLengthPrefixedUTF8(&cursor)
            body = .srvTypeRqst(SLPSrvTypeRqst(
                prList: splitCommaList(prStr),
                namingAuthority: namingAuthority,
                scopes: splitCommaList(scopeStr)
            ))

        case .srvTypeRply:
            // RFC 2608 §10.2: ErrorCode + 16-bit byte length + comma-delimited string list.
            let errCode = try cursor.readUInt16()
            let listStr = cursor.remaining >= 2 ? try readLengthPrefixedUTF8(&cursor) : ""
            body = .srvTypeRply(SLPSrvTypeRply(errorCode: errCode, serviceTypes: splitCommaList(listStr)))

        case .saAdvert:
            // RFC 2608 §8.6: URL + ScopeList + AttrList + NumAuths + AuthBlocks (no ErrorCode).
            let url = try readLengthPrefixedUTF8(&cursor)
            let scopeStr = try readLengthPrefixedUTF8(&cursor)
            let attrStr = try readLengthPrefixedUTF8(&cursor)
            if cursor.remaining >= 1 {
                let numAuths = Int(try cursor.readUInt8())
                for _ in 0..<numAuths {
                    try skipV2AuthBlock(&cursor)
                }
            }
            body = .saAdvert(SLPSAAdvert(
                url: url,
                scopes: splitCommaList(scopeStr),
                attributes: SLPAttributeCodec.parse(attrStr, version: .v2)
            ))

        default:
            throw SLPCodecError.unsupportedFunction(fnByte)
        }

        return SLPPacket(
            version: .v2,
            xid: xid,
            languageTag: langTag,
            isMulticast: flags.contains(.requestMulticast),
            isOverflow: flags.contains(.overflow),
            isFresh: flags.contains(.fresh),
            charEncoding: SLPConstants.charsetUTF8,
            body: body
        )
    }

    // MARK: SLPv1 Predicate & Service Hash Helpers

    /// Parse an SLPv1 `SrvReq` combined predicate `<srvtype>[.<na>]/[<scope>]/[<where>]/` (RFC 2165 §5.4).
    ///
    /// Uses explicit `/` boundary scanning rather than regex. Also tolerates non-strict clients that
    /// omit trailing `/` delimiters (e.g. `afpovertcp` or `afpovertcp/DEFAULT`) as well as `/` characters
    /// inside `<where>` attribute values.
    public static func parseV1Predicate(_ raw: String) -> (serviceType: String, scope: String, whereClause: String) {
        let parts = raw.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false)
        let serviceType = parts.count > 0 ? slpTrimWhitespace(parts[0]) : ""
        let scope = parts.count > 1 ? slpTrimWhitespace(parts[1]) : ""
        let whereClause: String
        if parts.count > 2 {
            // Standard form has 4 slices with an empty 4th slice after the terminating `/`.
            if parts.count == 4 && parts[3].isEmpty {
                whereClause = slpTrimWhitespace(parts[2])
            } else if parts.count == 4 {
                // Preserve any interior `/` within the `<where>` clause, stripping only the single terminator.
                var joined = String(parts[2]) + "/" + String(parts[3])
                if joined.hasSuffix("/") { joined.removeLast() }
                whereClause = slpTrimWhitespace(joined)
            } else {
                whereClause = slpTrimWhitespace(parts[2])
            }
        } else {
            whereClause = ""
        }
        return (serviceType, scope, whereClause)
    }

    /// Compute the RFC 2165 §3.6.2 service-specific multicast group offset (`0...1023`) for an SLPv1 service type.
    ///
    /// Implements the exact polynomial rolling hash (`h = h * 33 + byte; return h & 0x3FF`) specified in RFC 2165 §3.6.2.
    public static func v1ServiceHash(_ serviceType: String) -> UInt16 {
        var h: UInt32 = 0
        for byte in serviceType.utf8 {
            h = h &* 33 &+ UInt32(byte)
        }
        return UInt16(h & 0x03FF)
    }

    /// Derive the IPv4 service-specific multicast group address for an SLPv1 service type per RFC 2165 §3.6.2
    /// by adding `v1ServiceHash(serviceType)` (`0...1023`) to `base` (default `224.0.1.35`).
    ///
    /// Returns `nil` if `base` is not a valid IPv4 dotted-quad literal or if the resulting address
    /// falls outside the IPv4 multicast range (`224.0.0.0/4`). Pure Swift stdlib (WASI-safe).
    public static func v1ServiceSpecificMulticastAddress(
        for serviceType: String,
        base: String = SLPConstants.v1ServiceSpecificMulticastBase
    ) -> String? {
        let trimmedType = slpTrimWhitespace(serviceType)
        guard !trimmedType.isEmpty, let baseIPv4 = slpParseIPv4(base) else {
            return nil
        }
        let offset = UInt32(v1ServiceHash(trimmedType))
        let derived = baseIPv4 &+ offset
        // Ensure result remains within IPv4 multicast space (224.0.0.0/4)
        guard (derived & 0xF000_0000) == 0xE000_0000 else {
            return nil
        }
        return slpFormatIPv4(derived)
    }

    // MARK: Binary Cursor Helpers

    /// Bounds-checked big-endian binary reader restricted to `[data.startIndex, limit)`.
    private struct Cursor {
        let data: Data
        var offset: Int
        var limit: Int

        init(data: Data) {
            self.data = data
            self.offset = data.startIndex
            self.limit = data.endIndex
        }

        var remaining: Int { max(0, limit - offset) }

        mutating func readUInt8() throws -> UInt8 {
            guard remaining >= 1 else { throw SLPCodecError.truncated("Unexpected EOF reading UInt8") }
            let val = data[offset]
            offset += 1
            return val
        }

        mutating func readUInt16() throws -> UInt16 {
            guard remaining >= 2 else { throw SLPCodecError.truncated("Unexpected EOF reading UInt16") }
            let val = (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
            offset += 2
            return val
        }

        mutating func readUInt24() throws -> UInt32 {
            guard remaining >= 3 else { throw SLPCodecError.truncated("Unexpected EOF reading UInt24") }
            let val = (UInt32(data[offset]) << 16)
                | (UInt32(data[offset + 1]) << 8)
                | UInt32(data[offset + 2])
            offset += 3
            return val
        }

        mutating func readBytes(_ count: Int) throws -> Data {
            guard count >= 0, remaining >= count else {
                throw SLPCodecError.truncated("Unexpected EOF reading \(count) bytes (remaining \(remaining))")
            }
            let slice = Data(data[offset..<(offset + count)])
            offset += count
            return slice
        }
    }

    /// Skip an SLPv1 Authentication Block (RFC 2165 §4.3: 8B NTP timestamp + 2B BSD + 2B authLen + auth bytes).
    private static func skipV1AuthBlock(_ cursor: inout Cursor) throws {
        _ = try cursor.readBytes(10)
        let authLen = Int(try cursor.readUInt16())
        _ = try cursor.readBytes(authLen)
    }

    /// Skip an SLPv2 Authentication Block (RFC 2608 §9.2: 2B BSD + 2B total blockLen including BSD & length).
    private static func skipV2AuthBlock(_ cursor: inout Cursor) throws {
        _ = try cursor.readUInt16()
        let blockLen = Int(try cursor.readUInt16())
        guard blockLen >= 4 else {
            throw SLPCodecError.invalidField("Invalid SLPv2 auth block length \(blockLen)")
        }
        _ = try cursor.readBytes(blockLen - 4)
    }

    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt24(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendLengthPrefixedUTF8(_ data: inout Data, _ string: String) {
        let bytes = Data(string.utf8)
        appendUInt16(&data, UInt16(clamping: bytes.count))
        data.append(bytes)
    }

    private static func appendLengthPrefixedString(_ data: inout Data, _ string: String, charset: UInt16) {
        let bytes = encodeString(string, charset: charset)
        appendUInt16(&data, UInt16(clamping: bytes.count))
        data.append(bytes)
    }

    private static func readLengthPrefixedUTF8(_ cursor: inout Cursor) throws -> String {
        let len = Int(try cursor.readUInt16())
        let bytes = try cursor.readBytes(len)
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func readLengthPrefixedString(_ cursor: inout Cursor, charset: UInt16) throws -> String {
        let len = Int(try cursor.readUInt16())
        let bytes = try cursor.readBytes(len)
        return decodeString(bytes, charset: charset)
    }

    /// Encode a Swift `String` into the requested SLPv1 IANA MIBEnum character set (RFC 2165 §17.1).
    /// Supports MacRoman (`2027` for Classic Mac OS 8.5–9), ISO-8859-1 (`4`), and UTF-8/US-ASCII (`106`/`3`).
    private static func encodeString(_ string: String, charset: UInt16) -> Data {
        switch charset {
        case SLPConstants.charsetMacRoman:
            return MacRomanCodec.encode(string) ?? Data(string.utf8)
        case SLPConstants.charsetISOLatin1:
            return Data(string.unicodeScalars.map { $0.value <= 0xFF ? UInt8($0.value) : UInt8(ascii: "?") })
        default:
            return Data(string.utf8)
        }
    }

    /// Decode wire bytes using the SLPv1 header's IANA MIBEnum character set (RFC 2165 §17.1).
    private static func decodeString(_ data: Data, charset: UInt16) -> String {
        switch charset {
        case SLPConstants.charsetMacRoman:
            return MacRomanCodec.decode(data) ?? String(decoding: data, as: UTF8.self)
        case SLPConstants.charsetISOLatin1:
            return String(data.map { Character(UnicodeScalar($0)) })
        default:
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// Normalize a language tag to the 2-byte lowercase ISO 639:1988 code mandated by RFC 2165 §4.
    private static func twoByteV1LanguageCode(_ tag: String) -> [UInt8] {
        let ascii = tag.lowercased().utf8.filter { $0 >= 0x61 && $0 <= 0x7A }
        if ascii.count >= 2 {
            return [ascii[0], ascii[1]]
        }
        return [UInt8(ascii: "e"), UInt8(ascii: "n")]
    }

    private static func splitCommaList(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        return raw.split(separator: ",", omittingEmptySubsequences: true)
            .map { slpTrimWhitespace($0) }
            .filter { !$0.isEmpty }
    }
}

// MARK: - Attribute List Codec (RFC 2608 §5, §6.4 & RFC 2165 §20.3)

/// Structured formatter, character-cursor parser, escaper, and wildcard tag filter for SLP attribute lists.
///
/// Implements the exact `<attr-list>` grammar from RFC 2608 §5 / RFC 2165 §20.3:
/// `attr-list = attribute / attribute "," attr-list`, where each `attribute` is either
/// `(` tag `=` val *(`,` val) `)` or a bare keyword `tag`.
public enum SLPAttributeCodec {

    /// Format attributes into a wire `<attr-list>` string using version-appropriate character escaping
    /// (`\XX` hex UTF-8 per RFC 2608 §6.4 for SLPv2; `&#NNN;` decimal per RFC 2165 §17.1.1 for SLPv1).
    public static func format(_ attributes: [SLPAttribute], version: SLPVersion = .v2) -> String {
        attributes.map { attr in
            if attr.values.isEmpty {
                return attr.tag
            }
            let escapedValues = attr.values.map { escapeValue($0, version: version) }
            return "(\(attr.tag)=\(escapedValues.joined(separator: ",")))"
        }.joined(separator: ",")
    }

    /// Parse a wire `<attr-list>` string into `[SLPAttribute]` using an explicit character-cursor state machine.
    public static func parse(_ raw: String, version: SLPVersion = .v2) -> [SLPAttribute] {
        let trimmed = slpTrimWhitespace(raw)
        guard !trimmed.isEmpty else { return [] }

        var result: [SLPAttribute] = []
        var idx = trimmed.startIndex

        while idx < trimmed.endIndex {
            // State: skip inter-attribute commas and whitespace.
            while idx < trimmed.endIndex && (trimmed[idx] == "," || trimmed[idx].isWhitespace) {
                idx = trimmed.index(after: idx)
            }
            guard idx < trimmed.endIndex else { break }

            if trimmed[idx] == "(" {
                // State: parenthesized `(tag=val1,val2)` or `(keyword)` attribute.
                idx = trimmed.index(after: idx) // consume '('
                let contentStart = idx
                while idx < trimmed.endIndex && trimmed[idx] != ")" {
                    idx = trimmed.index(after: idx)
                }
                let inner = String(trimmed[contentStart..<idx])
                if idx < trimmed.endIndex && trimmed[idx] == ")" {
                    idx = trimmed.index(after: idx) // consume ')'
                }
                if let eqIdx = inner.firstIndex(of: "=") {
                    let tag = slpTrimWhitespace(inner[..<eqIdx])
                    let valPart = String(inner[inner.index(after: eqIdx)...])
                    // Commas inside literal values are escaped (`\2C` / `&#44;`), so unescaped `,` separates values.
                    let vals = valPart.split(separator: ",", omittingEmptySubsequences: false)
                        .map { unescapeValue(slpTrimWhitespace($0), version: version) }
                    if !tag.isEmpty {
                        result.append(SLPAttribute(tag: tag, values: vals))
                    }
                } else {
                    let kw = slpTrimWhitespace(inner)
                    if !kw.isEmpty {
                        result.append(SLPAttribute(keyword: kw))
                    }
                }
            } else {
                // State: bare keyword token terminated by `,` or end-of-string (RFC 2608 §5).
                let start = idx
                while idx < trimmed.endIndex && trimmed[idx] != "," {
                    idx = trimmed.index(after: idx)
                }
                let kw = slpTrimWhitespace(trimmed[start..<idx])
                if !kw.isEmpty {
                    result.append(SLPAttribute(keyword: kw))
                }
            }
        }
        return result
    }

    /// Escape reserved SLP attribute value characters `(`, `)`, `,`, `\`, `!`, `<`, `=`, `>`, `~`
    /// and ASCII control bytes per RFC 2608 §6.4 (`\XX`) and RFC 2165 §17.1.1 (`&#NNN;`),
    /// while preserving all non-ASCII Unicode scalars intact (e.g. `Café`).
    public static func escapeValue(_ value: String, version: SLPVersion = .v2) -> String {
        let reserved: Set<UInt8> = [
            UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: ","),
            UInt8(ascii: "\\"), UInt8(ascii: "!"), UInt8(ascii: "<"),
            UInt8(ascii: "="), UInt8(ascii: ">"), UInt8(ascii: "~"),
        ]
        let hex: [Character] = Array("0123456789ABCDEF")
        var out = ""
        for scalar in value.unicodeScalars {
            if scalar.value < 0x80 {
                let byte = UInt8(scalar.value)
                if reserved.contains(byte) || byte < 0x20 {
                    if version == .v2 {
                        // RFC 2608 §6.4: backslash followed by 2 uppercase hex digits.
                        out.append("\\")
                        out.append(hex[Int(byte >> 4)])
                        out.append(hex[Int(byte & 0x0F)])
                    } else {
                        // RFC 2165 §17.1.1: decimal character entity `&#NNN;`.
                        out += "&#\(byte);"
                    }
                    continue
                }
            }
            // Preserve valid Unicode scalars directly (never re-interpret raw UTF-8 bytes as Latin-1 scalars).
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    /// Unescape `\XX` (SLPv2, RFC 2608 §6.4) or `&#NNN;` (SLPv1, RFC 2165 §17.1.1) sequences
    /// into raw UTF-8 bytes and decode to `String`.
    public static func unescapeValue(_ raw: String, version: SLPVersion = .v2) -> String {
        var bytes: [UInt8] = []
        let utf8 = Array(raw.utf8)
        var i = 0
        while i < utf8.count {
            if version == .v2, utf8[i] == UInt8(ascii: "\\"), i + 2 < utf8.count,
               let hi = hexValue(utf8[i + 1]), let lo = hexValue(utf8[i + 2]) {
                bytes.append((hi << 4) | lo)
                i += 3
                continue
            }
            if version == .v1, utf8[i] == UInt8(ascii: "&"), i + 3 < utf8.count, utf8[i + 1] == UInt8(ascii: "#") {
                var j = i + 2
                var acc = 0
                var digits = 0
                while j < utf8.count && utf8[j] >= UInt8(ascii: "0") && utf8[j] <= UInt8(ascii: "9") && digits < 4 {
                    acc = acc * 10 + Int(utf8[j] - UInt8(ascii: "0"))
                    j += 1
                    digits += 1
                }
                if digits > 0, j < utf8.count, utf8[j] == UInt8(ascii: ";"), acc <= 255 {
                    bytes.append(UInt8(acc))
                    i = j + 1
                    continue
                }
            }
            bytes.append(utf8[i])
            i += 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Filter an attribute list against requested `<tag-list>` patterns (RFC 2608 §9.4 / RFC 2165 §12).
    /// An empty `tags` list returns all attributes; non-empty entries support case-insensitive `*` wildcards.
    public static func filter(_ attributes: [SLPAttribute], matchingTags tags: [String]) -> [SLPAttribute] {
        guard !tags.isEmpty else { return attributes }
        return attributes.filter { attr in
            tags.contains { tagPattern in
                SLPMatcher.wildcardMatch(attr.tag, pattern: tagPattern)
            }
        }
    }

    private static func hexValue(_ b: UInt8) -> UInt8? {
        switch b {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return b - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return 10 + (b - UInt8(ascii: "a"))
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return 10 + (b - UInt8(ascii: "A"))
        default: return nil
        }
    }
}

// MARK: - Service URL Parser & Formatter (RFC 2609, RFC 2165 §4.2, Netatalk / Apple NSL)

/// Parsed SLP service URL supporting RFC 2609 `service:<type>://...`,
/// legacy Apple / Netatalk `afp://<host>[:<port>]/?NAME=<name>&ZONE=<zone>`,
/// AppleTalk-transport `service:afpovertcp:/at/<server>:<zone>` / `afp:/at/<server>:<zone>`,
/// and LPR `service:lpr://<host>[:<port>]/<queue>`.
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
        let trimmed = slpTrimWhitespace(raw)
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
        let trimmed = slpTrimWhitespace(raw)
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

// MARK: - Recursive-Descent Predicate Parser (RFC 2254 §4 / RFC 2608 §8.1 / RFC 2165 §5.4)

/// Comparison operators supported by SLPv2 LDAPv3 search filters (RFC 2254 §4, RFC 2608 §8.1)
/// and SLPv1 `<where>` predicates (RFC 2165 §5.4).
public enum SLPPredicateOperator: Sendable, Equatable, Hashable {
    /// Equality / wildcard match (`=` in RFC 2254, `==` in RFC 2165 §5.4).
    case equal
    /// Inequality (`!=`, RFC 2165 §5.4).
    case notEqual
    /// Less than or equal (`<=`, RFC 2254 §4, RFC 2165 §5.4).
    case lessOrEqual
    /// Greater than or equal (`>=`, RFC 2254 §4, RFC 2165 §5.4).
    case greaterOrEqual
    /// Strictly less than (`<`, RFC 2165 §5.4).
    case lessThan
    /// Strictly greater than (`>`, RFC 2165 §5.4).
    case greaterThan
    /// Approximate match (`~=`, RFC 2254 §4).
    case approx
}

/// Compiled wildcard-aware value pattern inside an `SLPPredicateNode` comparison.
///
/// Preserves the RFC 2608 §8.1 / RFC 2254 §4 distinction between unescaped `*` wildcards and
/// escaped literal asterisks (`\2A` in SLPv2, `&#42;` in SLPv1) by splitting unescaped `*` tokens
/// BEFORE unescaping literal segments.
public struct SLPPredicatePattern: Sendable, Equatable {
    /// A single component of a compiled predicate pattern.
    public enum Segment: Sendable, Equatable {
        /// Literal text segment (already unescaped for the packet's SLP version).
        case literal(String)
        /// Unescaped `*` wildcard matching zero or more characters.
        case wildcard
    }

    /// Ordered segments composing this pattern.
    public let segments: [Segment]

    public init(segments: [Segment]) {
        self.segments = segments
    }

    /// Compile a raw (still-escaped) predicate RHS value into literal and wildcard segments
    /// according to `version` (RFC 2608 §6.4 `\XX` for v2; RFC 2165 §17.1.1 `&#NNN;` for v1).
    public static func compile(_ rawValue: String, version: SLPVersion) -> SLPPredicatePattern {
        let chars = Array(rawValue)
        var segments: [Segment] = []
        var buf = ""
        var i = 0

        func flushLiteral() {
            if !buf.isEmpty {
                segments.append(.literal(SLPAttributeCodec.unescapeValue(buf, version: version)))
                buf = ""
            }
        }

        while i < chars.count {
            let c = chars[i]
            if version == .v2, c == "\\", i + 2 < chars.count {
                // Keep `\XX` escape intact inside literal buffer (e.g. `\2A` becomes literal `*`, not wildcard).
                buf.append(c)
                buf.append(chars[i + 1])
                buf.append(chars[i + 2])
                i += 3
                continue
            }
            if version == .v1, c == "&", i + 3 < chars.count, chars[i + 1] == "#" {
                // Keep `&#NNN;` decimal entity intact inside literal buffer (e.g. `&#42;` becomes literal `*`).
                var j = i + 2
                while j < chars.count && chars[j].isNumber && j - (i + 2) < 4 {
                    j += 1
                }
                if j > i + 2, j < chars.count, chars[j] == ";" {
                    buf.append(contentsOf: chars[i...j])
                    i = j + 1
                    continue
                }
            }
            if c == "*" {
                flushLiteral()
                if segments.last != .wildcard {
                    segments.append(.wildcard)
                }
                i += 1
                continue
            }
            buf.append(c)
            i += 1
        }
        flushLiteral()
        return SLPPredicatePattern(segments: segments)
    }

    /// True if this pattern consists solely of a single unescaped `*` (attribute presence `(tag=*)`).
    public var isPureWildcard: Bool {
        segments == [.wildcard]
    }

    /// Flatten literal segments into a plain string for ordered comparisons (`<=`, `>=`, `<`, `>`).
    public var plainStringValue: String {
        segments.map { seg in
            switch seg {
            case .literal(let s): return s
            case .wildcard: return "*"
            }
        }.joined()
    }

    /// Match `value` against this compiled pattern (case-insensitive after SLP string normalization).
    public func matches(_ value: String) -> Bool {
        let target = SLPMatcher.normalize(value)
        if segments.isEmpty {
            return target.isEmpty
        }

        // Convert normalized segments into exact substring constraints separated by wildcards.
        let anchoredStart = (segments.first != .wildcard)
        let anchoredEnd = (segments.last != .wildcard)
        let literals = segments.compactMap { seg -> String? in
            if case .literal(let s) = seg { return SLPMatcher.normalize(s) }
            return nil
        }

        if literals.isEmpty {
            return true // Only `.wildcard`
        }
        if anchoredStart && anchoredEnd && literals.count == 1 {
            return target == literals[0]
        }

        var cursor = target.startIndex
        for (idx, lit) in literals.enumerated() {
            if idx == 0 && anchoredStart {
                guard target[cursor...].hasPrefix(lit) else { return false }
                cursor = target.index(cursor, offsetBy: lit.count)
            } else if idx == literals.count - 1 && anchoredEnd {
                guard target[cursor...].hasSuffix(lit) else { return false }
                // Ensure the suffix does not overlap bytes already consumed by earlier segments.
                let remainingCount = target.distance(from: cursor, to: target.endIndex)
                return remainingCount >= lit.count
            } else {
                guard let found = slpFindSubstring(in: String(target[cursor...]), of: lit) else {
                    return false
                }
                let advance = String(target[cursor...]).distance(
                    from: String(target[cursor...]).startIndex,
                    to: found.upperBound
                )
                cursor = target.index(cursor, offsetBy: advance)
            }
        }
        return true
    }
}

/// Abstract syntax tree node for a parsed SLPv1 / SLPv2 search predicate.
public indirect enum SLPPredicateNode: Sendable, Equatable {
    /// Logical conjunction `(& (f1) (f2) ...)` or RFC 2165 §5.4 comma-joined clauses.
    case and([SLPPredicateNode])
    /// Logical disjunction `(| (f1) (f2) ...)`.
    case or([SLPPredicateNode])
    /// Logical negation `(! (f))`.
    case not(SLPPredicateNode)
    /// Attribute or keyword presence test `(tag=*)` or `(keyword)` (RFC 2254 §4, RFC 2165 §5.4).
    case present(tag: String)
    /// Attribute comparison `(tag <op> pattern)` distinguishing unescaped `*` wildcards from literal `*`.
    case comparison(tag: String, op: SLPPredicateOperator, pattern: SLPPredicatePattern)
}

/// Recursive-descent parser for SLPv2 LDAPv3 search filters (RFC 2254 §4, RFC 2608 §8.1)
/// and SLPv1 `<where>` predicates (RFC 2165 §5.4).
///
/// Uses an explicit character cursor with zero regexes, respecting version-specific escapes
/// (`\XX` for SLPv2 per RFC 2608 §6.4; `&#NNN;` for SLPv1 per RFC 2165 §17.1.1) and preserving
/// the distinction between unescaped `*` wildcards and escaped literal asterisks (`\2A` / `&#42;`).
public struct SLPPredicateParser: Sendable {
    private let chars: [Character]
    private let version: SLPVersion
    private var pos: Int = 0
    private var depth: Int = 0

    /// Deepest accepted nesting of parentheses. Neither RFC 2254 §4 nor RFC 2165 §5.4 sets a
    /// limit, but parsing, evaluating and freeing the tree are recursive and a single UDP request
    /// has room for thousands of levels, which would overflow the stack.
    public static let maxNesting = 32

    /// Parse `raw` into a structured `SLPPredicateNode` AST using escape rules for `version`.
    /// Returns `nil` for empty or malformed filters, and for ones nested deeper than ``maxNesting``.
    public static func parse(_ raw: String, version: SLPVersion = .v2) -> SLPPredicateNode? {
        let trimmed = slpTrimWhitespace(raw)
        guard !trimmed.isEmpty else { return nil }
        var parser = SLPPredicateParser(chars: Array(trimmed), version: version)
        return parser.parseTopLevel()
    }

    private mutating func skipWhitespace() {
        while pos < chars.count && chars[pos].isWhitespace {
            pos += 1
        }
    }

    private func peek() -> Character? {
        pos < chars.count ? chars[pos] : nil
    }

    /// Parse either a single filter or an RFC 2165 §5.4 comma-separated `query-join` conjunction.
    private mutating func parseTopLevel() -> SLPPredicateNode? {
        skipWhitespace()
        guard let first = parseFilter() else { return nil }
        skipWhitespace()

        var items = [first]
        while peek() == "," {
            pos += 1 // consume ','
            skipWhitespace()
            guard let next = parseFilter() else { return nil }
            items.append(next)
            skipWhitespace()
        }
        guard pos == chars.count else { return nil }
        return items.count == 1 ? items[0] : .and(items)
    }

    /// Parse a single filter expression, either parenthesized `(...)` or a bare top-level item.
    private mutating func parseFilter() -> SLPPredicateNode? {
        skipWhitespace()
        guard let ch = peek() else { return nil }
        if ch == "(" {
            guard depth < Self.maxNesting else { return nil }
            depth += 1
            defer { depth -= 1 }
            pos += 1 // consume '('
            skipWhitespace()
            guard let inner = parseFilterComp() else { return nil }
            skipWhitespace()
            guard peek() == ")" else { return nil }
            pos += 1 // consume ')'
            return inner
        }
        return parseItem(stopAtCloseParen: false)
    }

    /// Parse the interior of `(...)`: `&` / `|` / `!` boolean combinator or comparison/presence item.
    private mutating func parseFilterComp() -> SLPPredicateNode? {
        guard let ch = peek() else { return nil }
        switch ch {
        case "&":
            pos += 1
            let children = parseFilterList()
            return children.isEmpty ? nil : .and(children)
        case "|":
            pos += 1
            let children = parseFilterList()
            return children.isEmpty ? nil : .or(children)
        case "!":
            pos += 1
            guard let child = parseFilter() else { return nil }
            return .not(child)
        default:
            return parseItem(stopAtCloseParen: true)
        }
    }

    /// Parse one or more consecutive `(...)` child filters inside `(& ...)` or `(| ...)`.
    private mutating func parseFilterList() -> [SLPPredicateNode] {
        var list: [SLPPredicateNode] = []
        while true {
            skipWhitespace()
            guard peek() == "(" else { break }
            guard let child = parseFilter() else { return [] }
            list.append(child)
        }
        return list
    }

    /// Parse an atomic `<tag> <op> <value>` comparison or keyword presence item.
    private mutating func parseItem(stopAtCloseParen: Bool) -> SLPPredicateNode? {
        let start = pos
        var opStart: Int?
        var opEnd: Int?
        var parsedOp: SLPPredicateOperator?

        // Scan forward until matching ')' (or top-level ','), recording the first operator encountered.
        while pos < chars.count {
            let c = chars[pos]
            if stopAtCloseParen && c == ")" { break }
            if !stopAtCloseParen && c == "," { break }

            // Skip version-specific escape sequences so escaped operators or ')' never split an item.
            if version == .v2 && c == "\\" && pos + 2 < chars.count {
                pos += 3
                continue
            }
            if version == .v1 && c == "&" && pos + 3 < chars.count && chars[pos + 1] == "#" {
                var j = pos + 2
                while j < chars.count && chars[j].isNumber && j - (pos + 2) < 4 {
                    j += 1
                }
                if j > pos + 2 && j < chars.count && chars[j] == ";" {
                    pos = j + 1
                    continue
                }
            }

            if parsedOp == nil {
                let next: Character? = (pos + 1 < chars.count) ? chars[pos + 1] : nil
                if c == "!" && next == "=" {
                    opStart = pos; opEnd = pos + 2; parsedOp = .notEqual; pos += 2; continue
                } else if c == "=" && next == "=" {
                    opStart = pos; opEnd = pos + 2; parsedOp = .equal; pos += 2; continue
                } else if c == "<" && next == "=" {
                    opStart = pos; opEnd = pos + 2; parsedOp = .lessOrEqual; pos += 2; continue
                } else if c == ">" && next == "=" {
                    opStart = pos; opEnd = pos + 2; parsedOp = .greaterOrEqual; pos += 2; continue
                } else if c == "~" && next == "=" {
                    opStart = pos; opEnd = pos + 2; parsedOp = .approx; pos += 2; continue
                } else if c == "=" {
                    opStart = pos; opEnd = pos + 1; parsedOp = .equal; pos += 1; continue
                } else if c == "<" {
                    opStart = pos; opEnd = pos + 1; parsedOp = .lessThan; pos += 1; continue
                } else if c == ">" {
                    opStart = pos; opEnd = pos + 1; parsedOp = .greaterThan; pos += 1; continue
                }
            }
            pos += 1
        }

        guard pos > start else { return nil }
        guard let op = parsedOp, let oStart = opStart, let oEnd = opEnd else {
            // No operator found: keyword presence test `(keyword)` (RFC 2165 §5.4).
            let kw = slpTrimWhitespace(String(chars[start..<pos]))
            return kw.isEmpty ? nil : .present(tag: kw)
        }

        let tag = slpTrimWhitespace(String(chars[start..<oStart]))
        guard !tag.isEmpty else { return nil }
        let rawVal = slpTrimWhitespace(String(chars[oEnd..<pos]))
        let pattern = SLPPredicatePattern.compile(rawVal, version: version)
        if op == .equal && pattern.isPureWildcard {
            return .present(tag: tag)
        }
        return .comparison(tag: tag, op: op, pattern: pattern)
    }
}

// MARK: - Scope, Service Type & Predicate Matching

/// String normalization, scope matching, wildcard matching, and predicate evaluation per
/// RFC 2165 §5.3–§5.5 and RFC 2608 §6.4 & §8.1.
public enum SLPMatcher {

    /// Normalize an SLP string for comparison per RFC 2608 §6.4 / RFC 2165 §5.5:
    /// trims leading/trailing whitespace, folds internal whitespace runs to a single space,
    /// and lowercases ASCII characters.
    public static func normalize(_ string: String) -> String {
        let trimmed = slpTrimWhitespace(string)
        var out = ""
        var prevWasSpace = false
        for ch in trimmed {
            if ch.isWhitespace {
                if !prevWasSpace {
                    out.append(" ")
                    prevWasSpace = true
                }
            } else {
                out.append(ch.lowercased())
                prevWasSpace = false
            }
        }
        return out
    }

    /// Evaluate whether a request's scope list matches a registered service's scopes.
    ///
    /// - **SLPv1 (RFC 2165 §5.3 + RFC 2608 App. A interop):** An unscoped request (`requested.isEmpty`)
    ///   matches unscoped registrations or `"DEFAULT"`; a scoped request matches services registered in
    ///   that scope or unscoped services.
    /// - **SLPv2 (RFC 2608 §6, §8.1, §11.1):** `requested` MUST be non-empty (for non-SA/DA queries)
    ///   and share at least one scope case-insensitively with `registered`.
    public static func scopeMatches(
        requested: [String],
        registered: [String],
        version: SLPVersion
    ) -> Bool {
        let normReg = Set(registered.map(normalize).filter { !$0.isEmpty })
        let normReq = requested.map(normalize).filter { !$0.isEmpty }

        switch version {
        case .v1:
            if normReq.isEmpty {
                return normReg.isEmpty || normReg.contains("default")
            }
            if normReg.isEmpty {
                return true
            }
            return normReq.contains { normReg.contains($0) }

        case .v2:
            guard !normReq.isEmpty else { return false }
            let effectiveReg = normReg.isEmpty ? Set(["default"]) : normReg
            return normReq.contains { effectiveReg.contains($0) }
        }
    }

    /// Normalize a service type string for case-insensitive matching by stripping any optional
    /// `"service:"` prefix and trailing `"://"` or `":"` delimiters.
    public static func canonicalServiceTypeKey(_ raw: String) -> String {
        var s = normalize(raw)
        if s.hasPrefix("service:") {
            s = String(s.dropFirst("service:".count))
        }
        while s.hasSuffix("/") || s.hasSuffix(":") {
            s.removeLast()
        }
        return s
    }

    /// Linear-time case-insensitive wildcard matcher supporting `*` (used for RFC 2608 §8.1/§9.4
    /// substring filters and attribute tag selection lists).
    public static func wildcardMatch(_ value: String, pattern: String) -> Bool {
        let v = Array(normalize(value))
        let p = Array(normalize(pattern))
        var vi = 0
        var pi = 0
        var starIdx = -1
        var matchIdx = 0

        while vi < v.count {
            if pi < p.count && p[pi] == v[vi] {
                vi += 1
                pi += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi
                matchIdx = vi
                pi += 1
            } else if starIdx != -1 {
                pi = starIdx + 1
                matchIdx += 1
                vi = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" {
            pi += 1
        }
        return pi == p.count
    }

    /// Evaluate an SLPv2 LDAPv3 search filter (RFC 2254 / RFC 2608 §8.1) or SLPv1 `<where>` predicate
    /// (RFC 2165 §5.4) against a service's attributes using the escape syntax for `version`.
    ///
    /// An empty predicate matches every service. Non-empty predicates are parsed by `SLPPredicateParser`
    /// into an AST and evaluated recursively; malformed predicates evaluate to `false`.
    public static func predicateMatches(
        _ predicate: String,
        attributes: [SLPAttribute],
        version: SLPVersion = .v2
    ) -> Bool {
        let trimmed = slpTrimWhitespace(predicate)
        guard !trimmed.isEmpty else { return true }
        guard let ast = SLPPredicateParser.parse(trimmed, version: version) else { return false }
        return evaluate(ast, attributes: attributes)
    }

    private static func evaluate(_ node: SLPPredicateNode, attributes: [SLPAttribute]) -> Bool {
        switch node {
        case .and(let children):
            return children.allSatisfy { evaluate($0, attributes: attributes) }
        case .or(let children):
            return children.contains { evaluate($0, attributes: attributes) }
        case .not(let child):
            return !evaluate(child, attributes: attributes)
        case .present(let tag):
            let normTag = normalize(tag)
            return attributes.contains { normalize($0.tag) == normTag }
        case .comparison(let tag, let op, let pattern):
            let normTag = normalize(tag)
            let matchingAttrs = attributes.filter { normalize($0.tag) == normTag }
            guard !matchingAttrs.isEmpty else { return false }
            switch op {
            case .equal, .approx:
                return matchingAttrs.contains { attr in
                    attr.values.contains { pattern.matches($0) }
                }
            case .notEqual:
                return !matchingAttrs.contains { attr in
                    attr.values.contains { pattern.matches($0) }
                }
            case .lessOrEqual, .greaterOrEqual, .lessThan, .greaterThan:
                let targetValue = pattern.plainStringValue
                return matchingAttrs.contains { attr in
                    attr.values.contains { compareValues($0, targetValue, op: op) }
                }
            }
        }
    }

    /// Compare two attribute values numerically if both are 64-bit signed integers (RFC 2608 §5 / RFC 2165 §20.3),
    /// otherwise lexically after SLP string normalization (RFC 2608 §6.4).
    private static func compareValues(_ lhs: String, _ rhs: String, op: SLPPredicateOperator) -> Bool {
        if let li = Int64(slpTrimWhitespace(lhs)), let ri = Int64(slpTrimWhitespace(rhs)) {
            switch op {
            case .lessOrEqual: return li <= ri
            case .greaterOrEqual: return li >= ri
            case .lessThan: return li < ri
            case .greaterThan: return li > ri
            default: return false
            }
        }
        let nl = normalize(lhs)
        let nr = normalize(rhs)
        switch op {
        case .lessOrEqual: return nl <= nr
        case .greaterOrEqual: return nl >= nr
        case .lessThan: return nl < nr
        case .greaterThan: return nl > nr
        default: return false
        }
    }
}

// MARK: - Extensible Service Registration & Pure SA Responder Engine

/// Extensible service entry advertised by an `SLPServiceAgent`.
///
/// Supports AFP over TCP (`service:afpovertcp` + legacy `afp` alias for Mac OS 8.5–9 Network Browser),
/// LPR virtual printing (`service:lpr`), and arbitrary future SLP service types.
public struct SLPServiceRegistration: Sendable, Equatable, Hashable, Identifiable {
    /// Unique registry identifier used for updates and unregistration.
    public var id: String
    /// Canonical advertised service type returned in `SrvTypeRply` (e.g. `"service:afpovertcp"`, `"service:lpr"`).
    public var serviceType: String
    /// Additional service type aliases that match incoming `SrvRqst` queries (e.g. `["afpovertcp", "service:afp", "afp"]`).
    public var serviceTypeAliases: [String]
    /// Primary service URL advertised for `serviceType` (e.g. `"service:afpovertcp://192.168.1.42/?NAME=AfterTalk"`).
    public var url: String
    /// Optional per-alias URL overrides keyed by canonical service type (e.g. `"afp"` → `"afp://192.168.1.42/?NAME=AfterTalk"`).
    public var aliasURLs: [String: String]
    /// Scopes in which this service is advertised (defaults to `["DEFAULT"]`, RFC 2608 §6).
    public var scopes: [String]
    /// Service attributes returned in `AttrRply` and evaluated against `SrvRqst` predicates.
    public var attributes: [SLPAttribute]
    /// Advertisement lifetime in seconds (RFC 2165 §4.4, RFC 2608 §4.3).
    public var lifetime: UInt16
    /// Naming authority (`""` for default IANA, RFC 2608 §10.1).
    public var namingAuthority: String

    public init(
        id: String? = nil,
        serviceType: String,
        serviceTypeAliases: [String] = [],
        url: String,
        aliasURLs: [String: String] = [:],
        scopes: [String] = [SLPConstants.defaultScope],
        attributes: [SLPAttribute] = [],
        lifetime: UInt16 = SLPConstants.defaultLifetime,
        namingAuthority: String = ""
    ) {
        self.id = id ?? "\(serviceType)|\(url)"
        self.serviceType = serviceType
        self.serviceTypeAliases = serviceTypeAliases
        self.url = url
        self.aliasURLs = aliasURLs
        self.scopes = scopes.isEmpty ? [SLPConstants.defaultScope] : scopes
        self.attributes = attributes
        self.lifetime = lifetime
        self.namingAuthority = namingAuthority
    }

    /// Build a standard AFP-over-TCP registration compatible with Mac OS 8.5–9 Network Browser,
    /// Mac OS X 10.0–10.1 NSL/SLP, Netatalk 2.x, and RFC 2608 `service:afpovertcp` UAs.
    ///
    /// Queries for `service:afpovertcp` / `afpovertcp` receive `service:afpovertcp://<host>[:<port>]/?NAME=<name>`,
    /// while legacy Mac OS 8.5–9 / NSL queries for `afp` / `service:afp` receive `afp://<host>[:<port>]/?NAME=<name>`.
    public static func afpOverTCP(
        name: String,
        host: String,
        port: UInt16 = SLPConstants.defaultAFPPort,
        scopes: [String] = [SLPConstants.defaultScope],
        lifetime: UInt16 = SLPConstants.defaultLifetime
    ) -> SLPServiceRegistration {
        let primaryURL = SLPServiceURL.afpOverTCPURL(host: host, port: port, name: name, legacyScheme: false)
        let legacyURL = SLPServiceURL.afpOverTCPURL(host: host, port: port, name: name, legacyScheme: true)
        let attrs: [SLPAttribute] = [
            SLPAttribute(tag: "NAME", value: name),
            SLPAttribute(tag: "server-name", value: name),
            SLPAttribute(tag: "port", value: "\(port)"),
        ]
        return SLPServiceRegistration(
            id: "afpovertcp|\(host):\(port)|\(name)",
            serviceType: SLPConstants.afpOverTCPServiceType,
            serviceTypeAliases: ["afpovertcp", "service:afp", "afp"],
            url: primaryURL,
            aliasURLs: ["afp": legacyURL],
            scopes: scopes,
            attributes: attrs,
            lifetime: lifetime
        )
    }

    /// Build a standard RFC 2609 LPR printer registration (`service:lpr://<host>[:<port>]/<queue>`).
    public static func lpr(
        name: String,
        host: String,
        port: UInt16 = SLPConstants.defaultLPRPort,
        queue: String = "lp",
        scopes: [String] = [SLPConstants.defaultScope],
        lifetime: UInt16 = SLPConstants.defaultLifetime
    ) -> SLPServiceRegistration {
        let url = SLPServiceURL.lprURL(host: host, port: port, queue: queue)
        let attrs: [SLPAttribute] = [
            SLPAttribute(tag: "NAME", value: name),
            SLPAttribute(tag: "printer-name", value: name),
            SLPAttribute(tag: "queue", value: queue),
        ]
        return SLPServiceRegistration(
            id: "lpr|\(host):\(port)|\(queue)",
            serviceType: SLPConstants.lprServiceType,
            serviceTypeAliases: ["lpr", "service:printer:lpr", "printer:lpr"],
            url: url,
            scopes: scopes,
            attributes: attrs,
            lifetime: lifetime
        )
    }

    /// Return the URL to advertise for a queried service type, or `nil` if this registration does not match.
    public func matchingURL(forQueriedServiceType queried: String) -> String? {
        let key = SLPMatcher.canonicalServiceTypeKey(queried)
        guard !key.isEmpty else { return nil }
        if SLPMatcher.canonicalServiceTypeKey(serviceType) == key {
            return url
        }
        for alias in serviceTypeAliases {
            if SLPMatcher.canonicalServiceTypeKey(alias) == key {
                return aliasURLs[key] ?? url
            }
        }
        return nil
    }

    /// Return true if an `AttrRqst` target matches this registration's primary URL, an alias URL,
    /// its service type, or (for AFP-over-TCP only, where clients may omit `?NAME=`) the same
    /// `(concreteType, host, port)` endpoint. Non-AFP services (such as `service:lpr://host/queue1`
    /// vs `/queue2`) preserve their URL resource path when comparing endpoints.
    public func matchesAttrTarget(_ urlOrType: String) -> Bool {
        let normTarget = SLPMatcher.normalize(urlOrType)
        if SLPMatcher.normalize(url) == normTarget {
            return true
        }
        if aliasURLs.values.contains(where: { SLPMatcher.normalize($0) == normTarget }) {
            return true
        }
        if let reqURL = SLPServiceURL.parse(urlOrType),
           let reqHost = reqURL.host,
           let regURL = SLPServiceURL.parse(url),
           let regHost = regURL.host {
            let sameEndpoint = reqHost.lowercased() == regHost.lowercased()
                && reqURL.port == regURL.port
                && matchingURL(forQueriedServiceType: reqURL.serviceType) != nil
            if sameEndpoint {
                // Path-insensitive fallback is restricted to AFP-over-TCP (which carries server name in `?NAME=`).
                // Services like LPR distinguish distinct resources by path (`/queue1` vs `/queue2`).
                if reqURL.isAFPOverTCP && regURL.isAFPOverTCP {
                    return true
                }
                if SLPMatcher.normalize(reqURL.path ?? "") == SLPMatcher.normalize(regURL.path ?? "") {
                    return true
                }
            }
        }
        return matchingURL(forQueriedServiceType: urlOrType) != nil
    }

    /// All distinct SLPv1 service type strings (canonical, stripped concrete, and aliases) whose
    /// RFC 2165 §3.6.2 hash-derived multicast groups an SA should join for this registration.
    public var v1MulticastServiceTypeNames: [String] {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let trimmed = slpTrimWhitespace(raw)
            guard !trimmed.isEmpty else { return }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
            let stripped = SLPMatcher.canonicalServiceTypeKey(trimmed)
            if !stripped.isEmpty && seen.insert(stripped).inserted {
                result.append(stripped)
            }
        }
        add(serviceType)
        for alias in serviceTypeAliases {
            add(alias)
        }
        return result
    }

    /// All distinct URLs associated with this registration (primary URL plus any alias overrides).
    public var allURLs: [String] {
        var result = [url]
        for candidate in aliasURLs.values where !result.contains(candidate) {
            result.append(candidate)
        }
        return result
    }
}

/// Pure, deterministic SLPv1 & SLPv2 Service Agent request-to-reply state machine (WASI-safe).
///
/// Enforces RFC 2165 and RFC 2608 responder rules:
/// - **PRList suppression (RFC 2165 §21.2, RFC 2608 §6.3):** silently drops requests listing any local IPv4 address.
/// - **Multicast silence (RFC 2165 §5.1, RFC 2608 §6.1, §7, §8.2, §11.1):** never emits empty replies or error
///   packets in response to multicast/broadcast queries.
/// - **Unicast error reporting (RFC 2608 §7):** returns `PARSE_ERROR` or `SCOPE_NOT_SUPPORTED` for invalid unicast requests.
/// - **SLPv2 SA discovery (RFC 2608 §8.6):** replies to `SrvRqst("service:service-agent")` with `SAAdvert`.
public enum SLPServiceResponder {

    /// Evaluate an incoming decoded SLP request and return the reply `SLPPacket` to unicast back,
    /// or `nil` if the request must be silently ignored.
    public static func handleRequest(
        _ packet: SLPPacket,
        registrations: [SLPServiceRegistration],
        localAddresses: Set<String> = [],
        receivedViaMulticast: Bool = false
    ) -> SLPPacket? {
        // SLPv2 carries REQUEST_MCAST in header flags; SLPv1 relies on socket destination detection.
        let isMulticast = receivedViaMulticast || packet.isMulticast
        let normalizedLocal = Set(localAddresses.map { slpTrimWhitespace($0).lowercased() })

        // RFC 2608 §6.3 / RFC 2165 §21.2: SA MUST NOT reply if any of its addresses is already in PRList.
        func suppressedByPRList(_ prList: [String]) -> Bool {
            guard !normalizedLocal.isEmpty else { return false }
            return prList.contains { normalizedLocal.contains(slpTrimWhitespace($0).lowercased()) }
        }

        switch packet.body {
        case .srvRqst(let req):
            if suppressedByPRList(req.prList) {
                return nil
            }
            let queriedKey = SLPMatcher.canonicalServiceTypeKey(req.serviceType)
            if queriedKey.isEmpty {
                // RFC 2608 §8.1: Empty service type is a PARSE_ERROR (unicast only).
                return isMulticast ? nil : errorReply(for: packet, code: .parseError)
            }

            // RFC 2608 §8.6: Service Agent Discovery (`SrvRqst` for `"service:service-agent"` → `SAAdvert`).
            if packet.version == .v2 && queriedKey == "service-agent" {
                guard !registrations.isEmpty else { return nil }
                let saScopes = uniqueScopes(from: registrations)
                // RFC 2608 §8.6 & §11.2 explicitly permit an empty scope list for SA discovery.
                if !req.scopes.isEmpty && !SLPMatcher.scopeMatches(requested: req.scopes, registered: saScopes, version: .v2) {
                    return nil
                }
                let saHost = localAddresses.sorted().first ?? "127.0.0.1"
                let types = uniqueServiceTypes(from: registrations)
                let attrs = types.isEmpty ? [] : [SLPAttribute(tag: "service-type", values: types)]
                return SLPPacket(
                    version: .v2,
                    xid: packet.xid,
                    languageTag: packet.languageTag,
                    body: .saAdvert(SLPSAAdvert(
                        url: "\(SLPConstants.serviceAgentServiceType)://\(saHost)",
                        scopes: saScopes,
                        attributes: attrs
                    ))
                )
            }

            // RFC 2608 §8.1 & §11.1: Empty scope list is forbidden on regular SLPv2 requests.
            if packet.version == .v2 && req.scopes.isEmpty {
                return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
            }

            var matchedEntries: [SLPURLEntry] = []
            var anyScopeMatched = false
            for reg in registrations {
                guard SLPMatcher.scopeMatches(requested: req.scopes, registered: reg.scopes, version: packet.version) else {
                    continue
                }
                anyScopeMatched = true
                guard let matchedURL = reg.matchingURL(forQueriedServiceType: req.serviceType) else {
                    continue
                }
                guard SLPMatcher.predicateMatches(req.predicate, attributes: reg.attributes, version: packet.version) else {
                    continue
                }
                matchedEntries.append(SLPURLEntry(lifetime: reg.lifetime, url: matchedURL))
            }

            if !anyScopeMatched && !registrations.isEmpty {
                return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
            }
            if matchedEntries.isEmpty && isMulticast {
                // RFC 2608 §8.2 & RFC 2165 §5.1: MUST NOT send an empty SrvRply to a multicast request.
                return nil
            }
            return SLPPacket(
                version: packet.version,
                xid: packet.xid,
                languageTag: packet.languageTag,
                charEncoding: packet.charEncoding,
                body: .srvRply(SLPSrvRply(errorCode: SLPErrorCode.ok.rawValue, entries: matchedEntries))
            )

        case .srvTypeRqst(let req):
            if suppressedByPRList(req.prList) {
                return nil
            }
            if packet.version == .v2 && req.scopes.isEmpty {
                return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
            }

            var matchedTypes: [String] = []
            var seen = Set<String>()
            var anyScopeMatched = false
            for reg in registrations {
                guard SLPMatcher.scopeMatches(requested: req.scopes, registered: reg.scopes, version: packet.version) else {
                    continue
                }
                anyScopeMatched = true
                guard namingAuthorityMatches(req.namingAuthority, serviceNA: reg.namingAuthority) else {
                    continue
                }
                // RFC 2608 §10.2 & RFC 2165 §8: append `.na` suffix only for non-IANA naming authorities.
                let formattedType: String
                if reg.namingAuthority.isEmpty {
                    formattedType = reg.serviceType
                } else {
                    formattedType = "\(reg.serviceType).\(reg.namingAuthority)"
                }
                let key = formattedType.lowercased()
                if seen.insert(key).inserted {
                    matchedTypes.append(formattedType)
                }
            }

            if !anyScopeMatched && !registrations.isEmpty {
                return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
            }
            if matchedTypes.isEmpty && isMulticast {
                return nil
            }
            return SLPPacket(
                version: packet.version,
                xid: packet.xid,
                languageTag: packet.languageTag,
                charEncoding: packet.charEncoding,
                body: .srvTypeRply(SLPSrvTypeRply(errorCode: SLPErrorCode.ok.rawValue, serviceTypes: matchedTypes))
            )

        case .attrRqst(let req):
            if suppressedByPRList(req.prList) {
                return nil
            }
            if packet.version == .v2 && req.scopes.isEmpty {
                return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
            }

            let isFullURL = slpFindSubstring(in: req.urlOrServiceType, of: ":/") != nil
            var collected: [SLPAttribute] = []
            var anyScopeMatched = false
            var anyTargetMatched = false

            for reg in registrations {
                // RFC 2165 §12: Scope in SLPv1 AttrRqst is ignored if a full service URL is provided.
                let scopeOK = (packet.version == .v1 && isFullURL)
                    || SLPMatcher.scopeMatches(requested: req.scopes, registered: reg.scopes, version: packet.version)
                guard scopeOK else { continue }
                anyScopeMatched = true
                guard reg.matchesAttrTarget(req.urlOrServiceType) else { continue }
                anyTargetMatched = true
                let filtered = SLPAttributeCodec.filter(reg.attributes, matchingTags: req.tags)
                for attr in filtered where !collected.contains(attr) {
                    collected.append(attr)
                }
            }

            if !anyScopeMatched && !registrations.isEmpty {
                return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
            }
            if (!anyTargetMatched || collected.isEmpty) && isMulticast {
                return nil
            }
            return SLPPacket(
                version: packet.version,
                xid: packet.xid,
                languageTag: packet.languageTag,
                charEncoding: packet.charEncoding,
                body: .attrRply(SLPAttrRply(errorCode: SLPErrorCode.ok.rawValue, attributes: collected))
            )

        default:
            return nil
        }
    }

    /// Construct a matching unicast error reply preserving version, XID, language tag, and charset (RFC 2608 §7).
    private static func errorReply(for request: SLPPacket, code: SLPErrorCode) -> SLPPacket? {
        let replyBody: SLPMessageBody
        switch request.body {
        case .srvRqst:
            replyBody = .srvRply(SLPSrvRply(errorCode: code.rawValue, entries: []))
        case .srvTypeRqst:
            replyBody = .srvTypeRply(SLPSrvTypeRply(errorCode: code.rawValue, serviceTypes: []))
        case .attrRqst:
            replyBody = .attrRply(SLPAttrRply(errorCode: code.rawValue, attributes: []))
        default:
            return nil
        }
        return SLPPacket(
            version: request.version,
            xid: request.xid,
            languageTag: request.languageTag,
            charEncoding: request.charEncoding,
            body: replyBody
        )
    }

    private static func namingAuthorityMatches(_ requested: SLPNamingAuthority, serviceNA: String) -> Bool {
        switch requested {
        case .all:
            return true
        case .iana:
            return serviceNA.isEmpty || serviceNA.lowercased() == "iana"
        case .named(let na):
            return SLPMatcher.normalize(na) == SLPMatcher.normalize(serviceNA)
        }
    }

    private static func uniqueScopes(from registrations: [SLPServiceRegistration]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for reg in registrations {
            for s in reg.scopes {
                let norm = SLPMatcher.normalize(s)
                if !norm.isEmpty && seen.insert(norm).inserted {
                    result.append(s)
                }
            }
        }
        return result.isEmpty ? [SLPConstants.defaultScope] : result
    }

    private static func uniqueServiceTypes(from registrations: [SLPServiceRegistration]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for reg in registrations {
            let key = reg.serviceType.lowercased()
            if seen.insert(key).inserted {
                result.append(reg.serviceType)
            }
        }
        return result
    }
}

// MARK: - WASI-Safe Pure Swift String Helpers

/// Trim leading and trailing whitespace/newlines without depending on Foundation's `CharacterSet`.
private func slpTrimWhitespace<S: StringProtocol>(_ input: S) -> String {
    var start = input.startIndex
    var end = input.endIndex
    while start < end && input[start].isWhitespace {
        start = input.index(after: start)
    }
    while end > start {
        let prev = input.index(before: end)
        if input[prev].isWhitespace {
            end = prev
        } else {
            break
        }
    }
    return String(input[start..<end])
}

/// Find the first range of `needle` inside `haystack` using pure Swift standard library indexing.
private func slpFindSubstring(in haystack: String, of needle: String) -> Range<String.Index>? {
    guard !needle.isEmpty else { return haystack.startIndex..<haystack.startIndex }
    var searchStart = haystack.startIndex
    while searchStart < haystack.endIndex {
        if haystack[searchStart...].hasPrefix(needle) {
            let end = haystack.index(searchStart, offsetBy: needle.count)
            return searchStart..<end
        }
        searchStart = haystack.index(after: searchStart)
    }
    return nil
}

/// Strictly decode UTF-8 bytes using only Swift stdlib (macOS 14+, Linux, and WASI compatible).
private func slpDecodeStrictUTF8(_ bytes: [UInt8]) -> String? {
    var decoder = UTF8()
    var iterator = bytes.makeIterator()
    var scalars = String.UnicodeScalarView()
    while true {
        switch decoder.decode(&iterator) {
        case .scalarValue(let scalar):
            scalars.append(scalar)
        case .emptyInput:
            return String(scalars)
        case .error:
            return nil
        }
    }
}

/// Parse a dotted-quad IPv4 literal into a host-byte-order `UInt32` (pure Swift stdlib, WASI-safe).
private func slpParseIPv4(_ ip: String) -> UInt32? {
    let parts = slpTrimWhitespace(ip).split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return nil }
    var result: UInt32 = 0
    for part in parts {
        guard let octet = UInt8(part) else { return nil }
        result = (result << 8) | UInt32(octet)
    }
    return result
}

/// Format a host-byte-order IPv4 `UInt32` as dotted-quad text (pure Swift stdlib, WASI-safe).
private func slpFormatIPv4(_ value: UInt32) -> String {
    let a = (value >> 24) & 0xFF
    let b = (value >> 16) & 0xFF
    let c = (value >> 8) & 0xFF
    let d = value & 0xFF
    return "\(a).\(b).\(c).\(d)"
}
