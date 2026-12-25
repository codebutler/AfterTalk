// SLPProtocol.swift
// AppleTalkCore
//
// Service Location Protocol (SLPv1 — RFC 2165, SLPv2 — RFC 2608) wire format
// encoder/decoder, URL parser/formatter, scope & attribute matching, and pure
// Service Agent responder engine.
//
// Interoperates with Mac OS 8.5–9 Network Browser, Mac OS X 10.0–10.1 NSL/SLP,
// AppleShare IP, Netatalk 2.x, and OpenSLP (UDP port 427, multicast 224.0.1.22
// for SLPv1 and 239.255.255.253 for SLPv2).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

// MARK: - Constants

public enum SLPConstants {
    /// Standard IANA UDP/TCP port for SLPv1 and SLPv2 (`svrloc`).
    public static let port: UInt16 = 427

    /// SLPv1 general multicast group (RFC 2165 §23, `SVRLOC`).
    public static let v1MulticastAddress = "224.0.1.22"

    /// SLPv1 Directory Agent discovery multicast group (RFC 2165 §23, `SVRLOC-DA`).
    public static let v1DADiscoveryMulticastAddress = "224.0.1.35"

    /// SLPv2 administratively scoped multicast group (RFC 2608 §6.1).
    public static let v2MulticastAddress = "239.255.255.253"

    /// Default SLPv2 scope name (RFC 2608 §6, §11).
    public static let defaultScope = "DEFAULT"

    /// Default RFC 1766 / ISO 639 language tag.
    public static let defaultLanguage = "en"

    /// Default service lifetime in seconds (3 hours).
    public static let defaultLifetime: UInt16 = 10_800

    /// Default SLP UDP MTU (RFC 2165 §18.1, RFC 2608 §6.1).
    public static let defaultMTU = 1400

    /// SLPv1 common header size (RFC 2165 §4).
    public static let v1HeaderSize = 12

    /// SLPv2 fixed common header size before variable Language Tag (RFC 2608 §8).
    public static let v2FixedHeaderSize = 14

    /// IANA Character Set MIBEnum values used in SLPv1 headers (RFC 2165 §17.1).
    public static let charsetUSASCII: UInt16 = 3
    public static let charsetISOLatin1: UInt16 = 4
    public static let charsetUTF8: UInt16 = 106
    public static let charsetMacRoman: UInt16 = 2027

    /// Standard AFP-over-TCP service types.
    public static let afpOverTCPServiceType = "service:afpovertcp"
    public static let afpLegacyServiceType = "afp"
    public static let lprServiceType = "service:lpr"
    public static let serviceAgentServiceType = "service:service-agent"
    public static let directoryAgentServiceType = "service:directory-agent"

    /// Default TCP port for AFP over TCP (DSI).
    public static let defaultAFPPort: UInt16 = 548

    /// Default TCP port for LPR printing.
    public static let defaultLPRPort: UInt16 = 515
}

// MARK: - Protocol Enums & Flags

public enum SLPVersion: UInt8, Sendable, Equatable, Hashable, CaseIterable {
    case v1 = 1
    case v2 = 2
}

public enum SLPFunction: UInt8, Sendable, Equatable, Hashable {
    case srvRqst = 1
    case srvRply = 2
    case srvReg = 3
    case srvDereg = 4
    case srvAck = 5
    case attrRqst = 6
    case attrRply = 7
    case daAdvert = 8
    case srvTypeRqst = 9
    case srvTypeRply = 10
    case saAdvert = 11
}

/// SLP error codes (RFC 2165 §23 & RFC 2608 §7).
public enum SLPErrorCode: UInt16, Sendable, Equatable, Hashable {
    case ok = 0
    case languageNotSupported = 1
    case parseError = 2
    case invalidRegistration = 3
    case scopeNotSupported = 4
    /// RFC 2165: `CHARSET_NOT_UNDERSTOOD`; RFC 2608: `AUTHENTICATION_UNKNOWN`.
    case authenticationUnknown = 5
    case authenticationAbsent = 6
    case authenticationFailed = 7
    case versionNotSupported = 9
    case internalError = 10
    case daBusyNow = 11
    case optionNotUnderstood = 12
    case invalidUpdate = 13
    case msgNotSupported = 14
    case refreshRejected = 15
}

/// SLPv1 header flags byte (RFC 2165 §4).
public struct SLPv1Flags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let overflow = SLPv1Flags(rawValue: 0x80)
    public static let monolingual = SLPv1Flags(rawValue: 0x40)
    public static let urlAuth = SLPv1Flags(rawValue: 0x20)
    public static let attrAuth = SLPv1Flags(rawValue: 0x10)
    public static let fresh = SLPv1Flags(rawValue: 0x08)
}

/// SLPv2 16-bit header flags (RFC 2608 §8).
public struct SLPv2Flags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let overflow = SLPv2Flags(rawValue: 0x8000)
    public static let fresh = SLPv2Flags(rawValue: 0x4000)
    public static let requestMulticast = SLPv2Flags(rawValue: 0x2000)
}

public enum SLPCodecError: Error, Equatable, Sendable {
    case truncated(String)
    case unsupportedVersion(UInt8)
    case unsupportedFunction(UInt8)
    case invalidLength(declared: Int, actual: Int)
    case invalidField(String)
}

// MARK: - Message Models

public struct SLPURLEntry: Sendable, Equatable, Hashable {
    public var lifetime: UInt16
    public var url: String

    public init(lifetime: UInt16 = SLPConstants.defaultLifetime, url: String) {
        self.lifetime = lifetime
        self.url = url
    }
}

public struct SLPAttribute: Sendable, Equatable, Hashable {
    public var tag: String
    public var values: [String]

    public init(tag: String, values: [String]) {
        self.tag = tag
        self.values = values
    }

    public init(tag: String, value: String) {
        self.tag = tag
        self.values = [value]
    }

    /// Keyword attribute (no value).
    public init(keyword: String) {
        self.tag = keyword
        self.values = []
    }

    public var isKeyword: Bool { values.isEmpty }
    public var firstValue: String? { values.first }
}

public enum SLPNamingAuthority: Sendable, Equatable, Hashable {
    /// Default IANA naming authority (wire length `0x0000`).
    case iana
    /// Wildcard matching all naming authorities (wire length `0xFFFF`).
    case all
    /// Explicit naming authority string (e.g. `"apple"`).
    case named(String)
}

public struct SLPSrvRqst: Sendable, Equatable {
    public var prList: [String]
    public var serviceType: String
    public var scopes: [String]
    public var predicate: String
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

public struct SLPSrvRply: Sendable, Equatable {
    public var errorCode: UInt16
    public var entries: [SLPURLEntry]

    public init(errorCode: UInt16 = SLPErrorCode.ok.rawValue, entries: [SLPURLEntry] = []) {
        self.errorCode = errorCode
        self.entries = entries
    }
}

public struct SLPAttrRqst: Sendable, Equatable {
    public var prList: [String]
    public var urlOrServiceType: String
    public var scopes: [String]
    public var tags: [String]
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

public struct SLPAttrRply: Sendable, Equatable {
    public var errorCode: UInt16
    public var attributes: [SLPAttribute]

    public init(errorCode: UInt16 = SLPErrorCode.ok.rawValue, attributes: [SLPAttribute] = []) {
        self.errorCode = errorCode
        self.attributes = attributes
    }
}

public struct SLPSrvTypeRqst: Sendable, Equatable {
    public var prList: [String]
    public var namingAuthority: SLPNamingAuthority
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

public struct SLPSrvTypeRply: Sendable, Equatable {
    public var errorCode: UInt16
    public var serviceTypes: [String]

    public init(errorCode: UInt16 = SLPErrorCode.ok.rawValue, serviceTypes: [String] = []) {
        self.errorCode = errorCode
        self.serviceTypes = serviceTypes
    }
}

/// SLPv2 Service Agent Advertisement (RFC 2608 §8.6, Function ID 11).
public struct SLPSAAdvert: Sendable, Equatable {
    public var url: String
    public var scopes: [String]
    public var attributes: [SLPAttribute]

    public init(url: String, scopes: [String], attributes: [SLPAttribute] = []) {
        self.url = url
        self.scopes = scopes
        self.attributes = attributes
    }
}

public enum SLPMessageBody: Sendable, Equatable {
    case srvRqst(SLPSrvRqst)
    case srvRply(SLPSrvRply)
    case attrRqst(SLPAttrRqst)
    case attrRply(SLPAttrRply)
    case srvTypeRqst(SLPSrvTypeRqst)
    case srvTypeRply(SLPSrvTypeRply)
    case saAdvert(SLPSAAdvert)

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

/// A complete SLPv1 or SLPv2 message (header + body).
public struct SLPPacket: Sendable, Equatable {
    public var version: SLPVersion
    public var xid: UInt16
    public var languageTag: String
    public var isMulticast: Bool
    public var isOverflow: Bool
    public var isFresh: Bool
    /// SLPv1 IANA MIBEnum character encoding (defaults to UTF-8 `106`). Ignored in SLPv2.
    public var charEncoding: UInt16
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

    public var function: SLPFunction { body.function }
}

// MARK: - Wire Codec (SLPv1 RFC 2165 & SLPv2 RFC 2608)

public enum SLPCodec {

    // MARK: Encode

    /// Encode an `SLPPacket` into its exact wire bytes (SLPv1 RFC 2165 or SLPv2 RFC 2608).
    public static func encode(_ packet: SLPPacket) throws -> Data {
        switch packet.version {
        case .v1:
            return try encodeV1(packet)
        case .v2:
            return try encodeV2(packet)
        }
    }

    private static func encodeV1(_ packet: SLPPacket) throws -> Data {
        let charset = packet.charEncoding
        var bodyData = Data()

        switch packet.body {
        case .srvRqst(let req):
            appendLengthPrefixedString(&bodyData, req.prList.joined(separator: ","), charset: charset)
            // RFC 2165 §5: single predicate `<srvtype>[.<na>]/[<scope>]/[<where>]/`
            let scope = req.scopes.first ?? ""
            let combined = "\(req.serviceType)/\(scope)/\(req.predicate)/"
            appendLengthPrefixedString(&bodyData, combined, charset: charset)

        case .srvRply(let rply):
            appendUInt16(&bodyData, rply.errorCode)
            appendUInt16(&bodyData, UInt16(clamping: rply.entries.count))
            // RFC 2165 §4.2: Lifetime(2) + URLLen(2) + URL (NO reserved byte, NO auth-count byte)
            for entry in rply.entries {
                appendUInt16(&bodyData, entry.lifetime)
                appendLengthPrefixedString(&bodyData, entry.url, charset: charset)
            }

        case .attrRqst(let req):
            appendLengthPrefixedString(&bodyData, req.prList.joined(separator: ","), charset: charset)
            appendLengthPrefixedString(&bodyData, req.urlOrServiceType, charset: charset)
            appendLengthPrefixedString(&bodyData, req.scopes.first ?? "", charset: charset)
            appendLengthPrefixedString(&bodyData, req.tags.joined(separator: ","), charset: charset)

        case .attrRply(let rply):
            appendUInt16(&bodyData, rply.errorCode)
            let formatted = SLPAttributeCodec.format(rply.attributes, version: .v1)
            appendLengthPrefixedString(&bodyData, formatted, charset: charset)

        case .srvTypeRqst(let req):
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
            // RFC 2165 §8: ErrorCode(2) + NumServiceTypes(2) + repeated (StrLen(2) + Str)
            appendUInt16(&bodyData, rply.errorCode)
            appendUInt16(&bodyData, UInt16(clamping: rply.serviceTypes.count))
            for st in rply.serviceTypes {
                appendLengthPrefixedString(&bodyData, st, charset: charset)
            }

        case .saAdvert:
            throw SLPCodecError.unsupportedFunction(SLPFunction.saAdvert.rawValue)
        }

        let totalLength = SLPConstants.v1HeaderSize + bodyData.count
        guard totalLength <= Int(UInt16.max) else {
            throw SLPCodecError.invalidField("SLPv1 message length \(totalLength) exceeds 65535")
        }

        var flags = SLPv1Flags()
        if packet.isOverflow { flags.insert(.overflow) }
        if packet.isFresh { flags.insert(.fresh) }

        // Language code: exactly 2 ASCII lowercase bytes (RFC 2165 §4)
        let langBytes = twoByteV1LanguageCode(packet.languageTag)

        var out = Data(capacity: totalLength)
        out.append(SLPVersion.v1.rawValue)
        out.append(packet.function.rawValue)
        appendUInt16(&out, UInt16(totalLength))
        out.append(flags.rawValue)
        out.append(0x00) // Dialect = 0
        out.append(langBytes[0])
        out.append(langBytes[1])
        appendUInt16(&out, charset)
        appendUInt16(&out, packet.xid)
        out.append(bodyData)
        return out
    }

    private static func encodeV2(_ packet: SLPPacket) throws -> Data {
        var bodyData = Data()

        switch packet.body {
        case .srvRqst(let req):
            appendLengthPrefixedUTF8(&bodyData, req.prList.joined(separator: ","))
            appendLengthPrefixedUTF8(&bodyData, req.serviceType)
            appendLengthPrefixedUTF8(&bodyData, req.scopes.joined(separator: ","))
            appendLengthPrefixedUTF8(&bodyData, req.predicate)
            appendLengthPrefixedUTF8(&bodyData, req.spi)

        case .srvRply(let rply):
            appendUInt16(&bodyData, rply.errorCode)
            appendUInt16(&bodyData, UInt16(clamping: rply.entries.count))
            // RFC 2608 §4.3: Reserved(1)=0x00 + Lifetime(2) + URLLen(2) + URL + NumAuths(1)=0x00
            for entry in rply.entries {
                bodyData.append(0x00)
                appendUInt16(&bodyData, entry.lifetime)
                appendLengthPrefixedUTF8(&bodyData, entry.url)
                bodyData.append(0x00)
            }

        case .attrRqst(let req):
            appendLengthPrefixedUTF8(&bodyData, req.prList.joined(separator: ","))
            appendLengthPrefixedUTF8(&bodyData, req.urlOrServiceType)
            appendLengthPrefixedUTF8(&bodyData, req.scopes.joined(separator: ","))
            appendLengthPrefixedUTF8(&bodyData, req.tags.joined(separator: ","))
            appendLengthPrefixedUTF8(&bodyData, req.spi)

        case .attrRply(let rply):
            appendUInt16(&bodyData, rply.errorCode)
            let formatted = SLPAttributeCodec.format(rply.attributes, version: .v2)
            appendLengthPrefixedUTF8(&bodyData, formatted)
            bodyData.append(0x00) // NumAttrAuths = 0

        case .srvTypeRqst(let req):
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
            // RFC 2608 §10.2: ErrorCode(2) + ByteLen(2) + comma-delimited string list
            appendUInt16(&bodyData, rply.errorCode)
            appendLengthPrefixedUTF8(&bodyData, rply.serviceTypes.joined(separator: ","))

        case .saAdvert(let advert):
            // RFC 2608 §8.6: NO ErrorCode field!
            appendLengthPrefixedUTF8(&bodyData, advert.url)
            appendLengthPrefixedUTF8(&bodyData, advert.scopes.joined(separator: ","))
            let formatted = SLPAttributeCodec.format(advert.attributes, version: .v2)
            appendLengthPrefixedUTF8(&bodyData, formatted)
            bodyData.append(0x00) // NumAuthBlocks = 0
        }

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
        out.append(SLPVersion.v2.rawValue)
        out.append(packet.function.rawValue)
        appendUInt24(&out, UInt32(totalLength))
        appendUInt16(&out, flags.rawValue)
        appendUInt24(&out, 0) // Next Extension Offset = 0
        appendUInt16(&out, packet.xid)
        appendUInt16(&out, UInt16(langBytes.count))
        out.append(langBytes)
        out.append(bodyData)
        return out
    }

    // MARK: Decode

    /// Decode wire bytes into an `SLPPacket` (automatically dispatches SLPv1 vs SLPv2).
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

    private static func decodeV1(_ data: Data) throws -> SLPPacket {
        guard data.count >= SLPConstants.v1HeaderSize else {
            throw SLPCodecError.truncated("SLPv1 header requires 12 bytes, got \(data.count)")
        }
        var cursor = Cursor(data: data)
        _ = try cursor.readUInt8() // version == 1
        let fnByte = try cursor.readUInt8()
        guard let function = SLPFunction(rawValue: fnByte) else {
            throw SLPCodecError.unsupportedFunction(fnByte)
        }
        let declaredLen = Int(try cursor.readUInt16())
        guard declaredLen >= SLPConstants.v1HeaderSize && declaredLen <= data.count else {
            throw SLPCodecError.invalidLength(declared: declaredLen, actual: data.count)
        }
        // Restrict body parsing strictly to declared message length
        cursor.limit = data.startIndex + declaredLen

        let flags = SLPv1Flags(rawValue: try cursor.readUInt8())
        _ = try cursor.readUInt8() // dialect
        let langData = try cursor.readBytes(2)
        let lang = String(decoding: langData, as: UTF8.self)
        let charEncoding = try cursor.readUInt16()
        let xid = try cursor.readUInt16()

        let body: SLPMessageBody
        switch function {
        case .srvRqst:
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
            let errCode = try cursor.readUInt16()
            let count = cursor.remaining >= 2 ? Int(try cursor.readUInt16()) : 0
            var entries: [SLPURLEntry] = []
            entries.reserveCapacity(count)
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
            let errCode = try cursor.readUInt16()
            let count = cursor.remaining >= 2 ? Int(try cursor.readUInt16()) : 0
            var types: [String] = []
            types.reserveCapacity(count)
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

    private static func decodeV2(_ data: Data) throws -> SLPPacket {
        guard data.count >= SLPConstants.v2FixedHeaderSize else {
            throw SLPCodecError.truncated("SLPv2 header requires at least 14 bytes, got \(data.count)")
        }
        var cursor = Cursor(data: data)
        _ = try cursor.readUInt8() // version == 2
        let fnByte = try cursor.readUInt8()
        guard let function = SLPFunction(rawValue: fnByte) else {
            throw SLPCodecError.unsupportedFunction(fnByte)
        }
        let declaredLen = Int(try cursor.readUInt24())
        guard declaredLen >= SLPConstants.v2FixedHeaderSize && declaredLen <= data.count else {
            throw SLPCodecError.invalidLength(declared: declaredLen, actual: data.count)
        }
        cursor.limit = data.startIndex + declaredLen

        let flags = SLPv2Flags(rawValue: try cursor.readUInt16())
        let nextExtOffset = Int(try cursor.readUInt24())
        let xid = try cursor.readUInt16()
        let langTag = try readLengthPrefixedUTF8(&cursor)

        // If extensions exist, stop body parsing before the first extension offset.
        if nextExtOffset > 0 {
            guard nextExtOffset >= cursor.offset - data.startIndex && nextExtOffset <= declaredLen else {
                throw SLPCodecError.invalidField("Invalid Next Extension Offset \(nextExtOffset)")
            }
            cursor.limit = data.startIndex + nextExtOffset
        }

        let body: SLPMessageBody
        switch function {
        case .srvRqst:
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
            let errCode = try cursor.readUInt16()
            let count = cursor.remaining >= 2 ? Int(try cursor.readUInt16()) : 0
            var entries: [SLPURLEntry] = []
            entries.reserveCapacity(count)
            for _ in 0..<count {
                _ = try cursor.readUInt8() // reserved (RFC 2608 §4.3)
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
            let errCode = try cursor.readUInt16()
            let listStr = cursor.remaining >= 2 ? try readLengthPrefixedUTF8(&cursor) : ""
            body = .srvTypeRply(SLPSrvTypeRply(errorCode: errCode, serviceTypes: splitCommaList(listStr)))

        case .saAdvert:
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

    // MARK: SLPv1 Predicate Parsing

    /// Parse SLPv1 `SrvReq` predicate `<srvtype>[.<na>]/[<scope>]/[<where>]/` (RFC 2165 §5.4).
    /// Also tolerates bare `<srvtype>` or `<srvtype>/<scope>` from non-strict clients.
    public static func parseV1Predicate(_ raw: String) -> (serviceType: String, scope: String, whereClause: String) {
        let parts = raw.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false)
        let serviceType = parts.count > 0 ? slpTrimWhitespace(parts[0]) : ""
        let scope = parts.count > 1 ? slpTrimWhitespace(parts[1]) : ""
        let whereClause: String
        if parts.count > 2 {
            // If trailing "/" was omitted or extra "/" appeared inside predicate, preserve interior content
            if parts.count == 4 && parts[3].isEmpty {
                whereClause = slpTrimWhitespace(parts[2])
            } else if parts.count == 4 {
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

    /// RFC 2165 §3.6.2 hash for SLPv1 service-specific multicast offset (`0...1023`).
    public static func v1ServiceHash(_ serviceType: String) -> UInt16 {
        var h: UInt32 = 0
        for byte in serviceType.utf8 {
            h = h &* 33 &+ UInt32(byte)
        }
        return UInt16(h & 0x03FF)
    }

    // MARK: Binary Helpers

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

    private static func skipV1AuthBlock(_ cursor: inout Cursor) throws {
        // RFC 2165 §4.3: 8-byte NTP timestamp + 2-byte BSD + 2-byte length + auth bytes
        _ = try cursor.readBytes(10)
        let authLen = Int(try cursor.readUInt16())
        _ = try cursor.readBytes(authLen)
    }

    private static func skipV2AuthBlock(_ cursor: inout Cursor) throws {
        // RFC 2608 §9.2: 2-byte BSD + 2-byte total block length (including BSD & length)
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

// MARK: - Attribute List Formatting & Parsing

public enum SLPAttributeCodec {

    /// Format attributes per RFC 2608 §5 / RFC 2165 §20.3: `(tag=val1,val2),keyword`.
    public static func format(_ attributes: [SLPAttribute], version: SLPVersion = .v2) -> String {
        attributes.map { attr in
            if attr.values.isEmpty {
                return attr.tag
            }
            let escapedValues = attr.values.map { escapeValue($0, version: version) }
            return "(\(attr.tag)=\(escapedValues.joined(separator: ",")))"
        }.joined(separator: ",")
    }

    /// Parse an SLP attribute list string into `[SLPAttribute]`.
    public static func parse(_ raw: String, version: SLPVersion = .v2) -> [SLPAttribute] {
        let trimmed = slpTrimWhitespace(raw)
        guard !trimmed.isEmpty else { return [] }

        var result: [SLPAttribute] = []
        var idx = trimmed.startIndex

        while idx < trimmed.endIndex {
            // Skip leading whitespace and commas
            while idx < trimmed.endIndex && (trimmed[idx] == "," || trimmed[idx].isWhitespace) {
                idx = trimmed.index(after: idx)
            }
            guard idx < trimmed.endIndex else { break }

            if trimmed[idx] == "(" {
                idx = trimmed.index(after: idx) // consume '('
                let contentStart = idx
                while idx < trimmed.endIndex && trimmed[idx] != ")" {
                    idx = trimmed.index(after: idx)
                }
                let inner = String(trimmed[contentStart..<idx])
                if idx < trimmed.endIndex && trimmed[idx] == ")" {
                    idx = trimmed.index(after: idx)
                }
                if let eqIdx = inner.firstIndex(of: "=") {
                    let tag = slpTrimWhitespace(inner[..<eqIdx])
                    let valPart = String(inner[inner.index(after: eqIdx)...])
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

    /// Escape reserved SLP attribute characters (`(`, `)`, `,`, `\`, `!`, `<`, `=`, `>`, `~`).
    public static func escapeValue(_ value: String, version: SLPVersion = .v2) -> String {
        let reserved: Set<UInt8> = [
            UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: ","),
            UInt8(ascii: "\\"), UInt8(ascii: "!"), UInt8(ascii: "<"),
            UInt8(ascii: "="), UInt8(ascii: ">"), UInt8(ascii: "~"),
        ]
        let hex: [Character] = Array("0123456789ABCDEF")
        var out = ""
        for byte in value.utf8 {
            if reserved.contains(byte) || byte < 0x20 {
                if version == .v2 {
                    out.append("\\")
                    out.append(hex[Int(byte >> 4)])
                    out.append(hex[Int(byte & 0x0F)])
                } else {
                    out += "&#\(byte);"
                }
            } else {
                out.append(Character(UnicodeScalar(byte)))
            }
        }
        return out
    }

    /// Unescape `\XX` (SLPv2) and `&#NNN;` (SLPv1) attribute escapes.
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

    /// Filter an attribute list against requested tag patterns (supports `*` wildcards, case-insensitive).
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

// MARK: - Service URL Parser & Formatter

/// Parsed SLP service URL supporting RFC 2609 `service:<type>://...`,
/// legacy Apple `afp://<host>[:<port>]/?NAME=<name>&ZONE=<zone>`,
/// AppleTalk `service:afpovertcp:/at/<server>:<zone>` / `afp:/at/<server>:<zone>`,
/// and LPR `service:lpr://<host>[:<port>]/<queue>`.
public struct SLPServiceURL: Sendable, Equatable, Hashable {
    public let rawURL: String
    /// Full service type string as advertised (e.g. `"service:afpovertcp"`, `"afp"`, `"service:lpr"`).
    public let serviceType: String
    /// Concrete scheme without `"service:"` prefix (e.g. `"afpovertcp"`, `"afp"`, `"lpr"`).
    public let concreteType: String
    /// Hostname or IP address (nil for non-TCP AppleTalk `:/at/` URLs).
    public let host: String?
    /// TCP port (default 548 for AFP, 515 for LPR).
    public let port: UInt16
    /// Optional human-readable server/service name (percent-decoded from `?NAME=` or `/at/`).
    public let name: String?
    /// Optional AppleTalk zone from `&ZONE=` or `/at/<server>:<zone>`.
    public let zone: String?
    /// Optional path component (e.g. LPR printer queue name).
    public let path: String?
    /// True if this is an AppleTalk-transport URL (`:/at/...`) rather than TCP (`://...`).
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

    /// True if this URL advertises an AFP-over-TCP endpoint (`afpovertcp` or `afp` with TCP host).
    public var isAFPOverTCP: Bool {
        let lower = concreteType.lowercased()
        let isAFP = (lower == "afpovertcp" || lower == "afp" || lower.hasPrefix("afpovertcp.") || lower.hasPrefix("afp."))
        return isAFP && !isAppleTalk && host != nil
    }

    /// Build a canonical AFP-over-TCP SLP URL:
    /// `service:afpovertcp://<host>[:<port>]/?NAME=<encoded>` (or `afp://...` when `legacyScheme` is true).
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

    /// Build an LPR SLP URL: `service:lpr://<host>[:<port>]/<queue>`.
    public static func lprURL(
        host: String,
        port: UInt16 = SLPConstants.defaultLPRPort,
        queue: String
    ) -> String {
        let hostPart = host.contains(Character(":")) && !host.hasPrefix("[") ? "[\(host)]" : host
        let authority = port == SLPConstants.defaultLPRPort ? hostPart : "\(hostPart):\(port)"
        return "\(SLPConstants.lprServiceType)://\(authority)/\(percentEncodeQueryValue(queue))"
    }

    /// Parse any SLP service URL. Returns `nil` if the string does not contain `:/`.
    public static func parse(_ raw: String) -> SLPServiceURL? {
        let trimmed = slpTrimWhitespace(raw)
        guard !trimmed.isEmpty, let sepRange = slpFindSubstring(in: trimmed, of: ":/") else {
            return nil
        }

        let serviceType = String(trimmed[..<sepRange.lowerBound])
        guard !serviceType.isEmpty else { return nil }

        let concreteType: String
        if serviceType.lowercased().hasPrefix("service:") {
            concreteType = String(serviceType.dropFirst("service:".count))
        } else {
            concreteType = serviceType
        }
        guard !concreteType.isEmpty else { return nil }

        let afterColonSlash = String(trimmed[sepRange.upperBound...])
        let defaultPort = defaultPortForType(concreteType)

        // AppleTalk URL form: `service:afpovertcp:/at/<server>:<zone>` or `afp:/at/<server>:<zone>`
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

        // Standard TCP/IP URL form: `://<host>[:<port>][/<path>][?NAME=...&ZONE=...]`
        guard afterColonSlash.hasPrefix("/") else {
            return nil
        }
        let authorityAndRest = String(afterColonSlash.dropFirst())
        let (beforeQuery, queryName, queryZone) = splitQueryParameters(authorityAndRest)

        // Strip optional trailing `;attr=val` SLP URL attribute suffixes if present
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

        // Strip optional `user:pass@` prefix if present (RFC 2165 §20.2)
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

    private static func parseHostPort(_ raw: String, defaultPort: UInt16) -> (String, UInt16)? {
        let trimmed = slpTrimWhitespace(raw)
        guard !trimmed.isEmpty else { return nil }

        // IPv6 bracketed literal: `[fe80::1]:548`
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

        // Hostname or IPv4 with optional `:port`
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

    /// Percent-encode a server name / query value compatible with Netatalk & Mac OS 8.5–9 Network Browser.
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

    /// Percent-decode `%XX` sequences (UTF-8 first, falling back to MacRoman for Classic Mac OS 9 / Netatalk).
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

// MARK: - Scope, Service Type & Predicate Matching

public enum SLPMatcher {

    /// Normalize an SLP string for comparison per RFC 2608 §6.4 / RFC 2165 §5.5:
    /// trim leading/trailing whitespace, collapse internal whitespace, ASCII lowercase.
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

    /// Check whether a request scope list matches a registered service's scopes.
    /// - SLPv1: unscoped (`requested.isEmpty`) matches unscoped services OR `"DEFAULT"` (RFC 2608 App. A interop);
    ///   scoped requests match if the scope matches OR the service is unscoped (RFC 2165 §5.3).
    /// - SLPv2: `requested` must be non-empty (except for SA/DA discovery) and share at least one scope case-insensitively.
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

    /// Normalize a service type string for matching (strips optional leading `"service:"` and trailing `"://"` / `":"`).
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

    /// Case-insensitive wildcard matcher supporting `*` (used for SLP attribute tags & predicates).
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

    /// Evaluate an SLPv2 LDAPv3 / SLPv1 predicate against a service's attributes.
    /// Empty predicates always match. Supports `(tag=value)`, `(tag==value)`, `!(...)`, `(&...)`, `(|...)`.
    public static func predicateMatches(_ predicate: String, attributes: [SLPAttribute]) -> Bool {
        let trimmed = slpTrimWhitespace(predicate)
        guard !trimmed.isEmpty else { return true }
        return evalFilter(trimmed, attributes: attributes)
    }

    private static func evalFilter(_ expr: String, attributes: [SLPAttribute]) -> Bool {
        var s = slpTrimWhitespace(expr)
        guard !s.isEmpty else { return true }
        if s.hasPrefix("(") && s.hasSuffix(")") && matchingCloseParen(s) == s.index(before: s.endIndex) {
            s = slpTrimWhitespace(s.dropFirst().dropLast())
        }
        if s.hasPrefix("&") {
            let children = splitSubfilters(String(s.dropFirst()))
            return children.allSatisfy { evalFilter($0, attributes: attributes) }
        }
        if s.hasPrefix("|") {
            let children = splitSubfilters(String(s.dropFirst()))
            return children.contains { evalFilter($0, attributes: attributes) }
        }
        if s.hasPrefix("!") {
            let rest = slpTrimWhitespace(s.dropFirst())
            return !evalFilter(rest, attributes: attributes)
        }
        // Simple comparison: tag==val, tag!=val, tag=val
        if let range = slpFindSubstring(in: s, of: "!=") {
            let tag = String(s[..<range.lowerBound])
            let val = String(s[range.upperBound...])
            return !attributeEquals(tag: tag, pattern: val, in: attributes)
        }
        if let range = slpFindSubstring(in: s, of: "==") {
            let tag = String(s[..<range.lowerBound])
            let val = String(s[range.upperBound...])
            return attributeEquals(tag: tag, pattern: val, in: attributes)
        }
        if let range = slpFindSubstring(in: s, of: "=") {
            let tag = String(s[..<range.lowerBound])
            let val = String(s[range.upperBound...])
            return attributeEquals(tag: tag, pattern: val, in: attributes)
        }
        // Keyword presence
        let normTag = normalize(s)
        return attributes.contains { normalize($0.tag) == normTag }
    }

    private static func attributeEquals(tag: String, pattern: String, in attributes: [SLPAttribute]) -> Bool {
        let normTag = normalize(tag)
        let normPattern = normalize(pattern)
        for attr in attributes where normalize(attr.tag) == normTag {
            if normPattern == "*" { return true }
            if attr.values.contains(where: { wildcardMatch($0, pattern: pattern) }) {
                return true
            }
        }
        return false
    }

    private static func matchingCloseParen(_ s: String) -> String.Index? {
        var depth = 0
        for idx in s.indices {
            if s[idx] == "(" { depth += 1 }
            else if s[idx] == ")" {
                depth -= 1
                if depth == 0 { return idx }
            }
        }
        return nil
    }

    private static func splitSubfilters(_ s: String) -> [String] {
        var result: [String] = []
        var depth = 0
        var start: String.Index?
        for idx in s.indices {
            if s[idx] == "(" {
                if depth == 0 { start = idx }
                depth += 1
            } else if s[idx] == ")" {
                depth -= 1
                if depth == 0, let st = start {
                    result.append(String(s[st...idx]))
                    start = nil
                }
            }
        }
        return result
    }
}

// MARK: - Extensible Service Registration & Pure SA Responder Engine

/// A service advertised by an `SLPServiceAgent`.
/// Extensible across AFP (`service:afpovertcp`), LPR (`service:lpr`), and any other SLP service type.
public struct SLPServiceRegistration: Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    /// Canonical advertised service type (e.g. `"service:afpovertcp"` or `"service:lpr"`).
    public var serviceType: String
    /// Additional service type aliases that match incoming `SrvRqst` queries (e.g. `["afpovertcp", "service:afp", "afp"]`).
    public var serviceTypeAliases: [String]
    /// Primary service URL (e.g. `"service:afpovertcp://192.168.1.42/?NAME=AfterTalk"`).
    public var url: String
    /// Optional per-alias URL overrides keyed by canonical service type (e.g. `"afp"` -> `"afp://192.168.1.42/?NAME=AfterTalk"`).
    public var aliasURLs: [String: String]
    /// Scopes this service belongs to (defaults to `["DEFAULT"]`).
    public var scopes: [String]
    /// Attributes returned in `AttrRply` and matched against `SrvRqst` predicates.
    public var attributes: [SLPAttribute]
    /// Lifetime in seconds (default 10800).
    public var lifetime: UInt16
    /// Naming authority (`""` for default IANA).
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
    /// Mac OS X 10.0–10.1 NSL/SLP, Netatalk, and RFC 2608 `service:afpovertcp` clients.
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

    /// Build a standard LPR printer registration (`service:lpr://host[:port]/queue`).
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

    /// Return the URL to advertise for a queried service type, if this registration matches it.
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

    /// True if `urlOrType` matches this registration's primary URL, an alias URL,
    /// the same parsed endpoint `(concreteType, host, port)`, or its service type.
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
            if reqHost.lowercased() == regHost.lowercased()
                && reqURL.port == regURL.port
                && matchingURL(forQueriedServiceType: reqURL.serviceType) != nil {
                return true
            }
        }
        return matchingURL(forQueriedServiceType: urlOrType) != nil
    }

    /// All distinct URLs associated with this registration (primary + alias overrides).
    public var allURLs: [String] {
        var result = [url]
        for candidate in aliasURLs.values where !result.contains(candidate) {
            result.append(candidate)
        }
        return result
    }
}

/// Pure, deterministic SLP Service Agent request-to-reply engine (WASI-safe).
/// Evaluates RFC 2165 (SLPv1) & RFC 2608 (SLPv2) `SrvRqst`, `SrvTypeRqst`, and `AttrRqst`
/// including PRList suppression, multicast silence rules, scope matching, and `SAAdvert`.
public enum SLPServiceResponder {

    public static func handleRequest(
        _ packet: SLPPacket,
        registrations: [SLPServiceRegistration],
        localAddresses: Set<String> = [],
        receivedViaMulticast: Bool = false
    ) -> SLPPacket? {
        let isMulticast = receivedViaMulticast || packet.isMulticast
        let normalizedLocal = Set(localAddresses.map { slpTrimWhitespace($0).lowercased() })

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
                return isMulticast ? nil : errorReply(for: packet, code: .parseError)
            }

            // RFC 2608 §8.6: SA Discovery (`SrvRqst` for `service:service-agent` -> `SAAdvert`)
            if packet.version == .v2 && queriedKey == "service-agent" {
                guard !registrations.isEmpty else { return nil }
                let saScopes = uniqueScopes(from: registrations)
                // Empty scope list is explicitly allowed for SA discovery (RFC 2608 §8.6)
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

            // RFC 2608 §8.1: empty scope list is illegal for non-SA/DA SLPv2 requests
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
                guard SLPMatcher.predicateMatches(req.predicate, attributes: reg.attributes) else {
                    continue
                }
                matchedEntries.append(SLPURLEntry(lifetime: reg.lifetime, url: matchedURL))
            }

            if !anyScopeMatched && !registrations.isEmpty {
                return isMulticast ? nil : errorReply(for: packet, code: .scopeNotSupported)
            }
            if matchedEntries.isEmpty && isMulticast {
                // RFC 2608 §8.2 & RFC 2165 §5.1: MUST NOT send empty SrvRply to multicast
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
                // RFC 2165 §12: scope is ignored in SLPv1 AttrRqst if a full URL is supplied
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
            if !anyTargetMatched && isMulticast {
                return nil
            }
            if collected.isEmpty && isMulticast {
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
