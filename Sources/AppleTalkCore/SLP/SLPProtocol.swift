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
import FoundationEssentials
#else
import Foundation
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
