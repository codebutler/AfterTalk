// IPPWire.swift
// AirPrintBridge
//
// Pure-Swift, WASI-safe, strict-memory-safe binary encoder and decoder for the
// Internet Printing Protocol (IPP/1.1 & IPP/2.0).
//
// Authoritative specifications:
// - RFC 8010: Internet Printing Protocol/1.1: Encoding and Transport
//   - §3.1.1 Request and Response Header (version-number, operation-id/status-code, request-id)
//   - §3.1.2 Attribute Groups (delimiter tags 0x01–0x0A, end-of-attributes-tag 0x03)
//   - §3.1.4 Additional-Value (1setOf multi-valued attributes via zero-length name)
//   - §3.1.6 Collection Encoding (`begCollection` 0x34, `memberAttrName` 0x4A, `endCollection` 0x37)
//   - §3.5.1 Delimiter Tags & §3.5.2 Value Tags
//   - §3.9 Encoding of Values (integer, boolean, enum, octetString, dateTime, resolution,
//     rangeOfInteger, textWithLanguage, nameWithLanguage, character-string syntaxes)
// - RFC 8011: Internet Printing Protocol/1.1: Model and Semantics
//   - §3.1.8 Version Number Negotiation
//   - §3.2 Printer Operations (`Print-Job`, `Validate-Job`, `Create-Job`, `Get-Printer-Attributes`, `Get-Jobs`)
//   - §3.3 Job Operations (`Send-Document`, `Cancel-Job`, `Get-Job-Attributes`)
//   - §13 Status Codes and Suggested Status Code Messages
// - PWG 5100.11 (IPP Job and Printer Extensions — Set 2): `Cancel-My-Jobs` (0x0039), `Close-Job` (0x003B)
// - PWG 5100.13 (IPP Job and Printer Extensions — Set 3): `Identify-Printer` (0x003C)
// - PWG 5100.14 (IPP Everywhere) & Apple AirPrint 1.4+

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - IPP Protocol Version (RFC 8010 §3.1.1, RFC 8011 §3.1.8)

/// Two-octet IPP protocol version `(major, minor)` transmitted at offsets `0...1` of every
/// IPP request and response header (RFC 8010 §3.1.1).
public struct IPPVersion: Equatable, Hashable, Comparable, Sendable, CustomStringConvertible {
    /// Major version octet (e.g. `1` for IPP/1.1, `2` for IPP/2.0).
    public let major: UInt8
    /// Minor version octet (e.g. `1` for IPP/1.1, `0` for IPP/2.0).
    public let minor: UInt8

    /// Create an IPP protocol version pair.
    public init(major: UInt8, minor: UInt8) {
        self.major = major
        self.minor = minor
    }

    /// IPP/1.0 (RFC 2565).
    public static let v1_0 = IPPVersion(major: 1, minor: 0)
    /// IPP/1.1 (RFC 8010 / RFC 8011).
    public static let v1_1 = IPPVersion(major: 1, minor: 1)
    /// IPP/2.0 (PWG 5100.12 — standard AirPrint / IPP Everywhere baseline).
    public static let v2_0 = IPPVersion(major: 2, minor: 0)

    /// Human-readable `"<major>.<minor>"` representation (e.g. `"2.0"`).
    public var description: String {
        "\(major).\(minor)"
    }

    /// Lexicographic ordering by `(major, minor)`.
    public static func < (lhs: IPPVersion, rhs: IPPVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        return lhs.minor < rhs.minor
    }
}

// MARK: - IPP Operation IDs (RFC 8011 §3, PWG 5100.11, PWG 5100.13)

/// 16-bit IPP operation identifier transmitted in request header bytes `2...3`
/// (RFC 8010 §3.1.1; RFC 8011 §4.4.15; IANA IPP Operations Registry).
public enum IPPOperation: UInt16, Equatable, Hashable, Sendable, CaseIterable {
    /// `Print-Job` (RFC 8011 §3.2.1): submit a single-document job with inline document data.
    case printJob = 0x0002
    /// `Validate-Job` (RFC 8011 §3.2.3): validate job template attributes without creating a job.
    case validateJob = 0x0004
    /// `Create-Job` (RFC 8011 §3.2.4): create a job object awaiting subsequent `Send-Document`.
    case createJob = 0x0005
    /// `Send-Document` (RFC 8011 §3.3.1): attach document data to a job created via `Create-Job`.
    case sendDocument = 0x0006
    /// `Cancel-Job` (RFC 8011 §3.3.3): cancel a pending or processing job.
    case cancelJob = 0x0008
    /// `Get-Job-Attributes` (RFC 8011 §3.3.4): retrieve status and description attributes of a job.
    case getJobAttributes = 0x0009
    /// `Get-Jobs` (RFC 8011 §3.2.6): enumerate jobs queued or completed on a printer.
    case getJobs = 0x000A
    /// `Get-Printer-Attributes` (RFC 8011 §3.2.5): retrieve printer capabilities and live status.
    case getPrinterAttributes = 0x000B
    /// `Cancel-My-Jobs` (PWG 5100.11 §3.2): cancel all active jobs owned by the requesting user.
    case cancelMyJobs = 0x0039
    /// `Close-Job` (PWG 5100.11 §3.3): finalize an open `Create-Job` without sending more documents.
    case closeJob = 0x003B
    /// `Identify-Printer` (PWG 5100.13 §5.3): trigger printer identification (no-op / log on bridge).
    case identifyPrinter = 0x003C
}

// MARK: - IPP Status Codes (RFC 8011 §13)

/// 16-bit IPP status code transmitted in response header bytes `2...3`
/// (RFC 8010 §3.1.1; RFC 8011 §13.1).
public enum IPPStatusCode: UInt16, Equatable, Hashable, Sendable {
    /// `successful-ok` (RFC 8011 §13.1.2.1).
    case successfulOK = 0x0000
    /// `successful-ok-ignored-or-substituted-attributes` (RFC 8011 §13.1.2.2).
    case successfulOKIgnoredOrSubstitutedAttributes = 0x0001
    /// `successful-ok-conflicting-attributes` (RFC 8011 §13.1.2.3).
    case successfulOKConflictingAttributes = 0x0002

    /// `client-error-bad-request` (RFC 8011 §13.1.4.1).
    case clientErrorBadRequest = 0x0400
    /// `client-error-forbidden` (RFC 8011 §13.1.4.2).
    case clientErrorForbidden = 0x0401
    /// `client-error-not-authenticated` (RFC 8011 §13.1.4.3).
    case clientErrorNotAuthenticated = 0x0402
    /// `client-error-not-authorized` (RFC 8011 §13.1.4.4).
    case clientErrorNotAuthorized = 0x0403
    /// `client-error-not-possible` (RFC 8011 §13.1.4.5).
    case clientErrorNotPossible = 0x0404
    /// `client-error-timeout` (RFC 8011 §13.1.4.6).
    case clientErrorTimeout = 0x0405
    /// `client-error-not-found` (RFC 8011 §13.1.4.7).
    case clientErrorNotFound = 0x0406
    /// `client-error-gone` (RFC 8011 §13.1.4.8).
    case clientErrorGone = 0x0407
    /// `client-error-request-entity-too-large` (RFC 8011 §13.1.4.9).
    case clientErrorRequestEntityTooLarge = 0x0408
    /// `client-error-request-value-too-long` (RFC 8011 §13.1.4.10).
    case clientErrorRequestValueTooLong = 0x0409
    /// `client-error-document-format-not-supported` (RFC 8011 §13.1.4.11).
    case clientErrorDocumentFormatNotSupported = 0x040A
    /// `client-error-attributes-or-values-not-supported` (RFC 8011 §13.1.4.12).
    case clientErrorAttributesOrValuesNotSupported = 0x040B
    /// `client-error-uri-scheme-not-supported` (RFC 8011 §13.1.4.13).
    case clientErrorURISchemeNotSupported = 0x040C
    /// `client-error-charset-not-supported` (RFC 8011 §13.1.4.14).
    case clientErrorCharsetNotSupported = 0x040D
    /// `client-error-conflicting-attributes` (RFC 8011 §13.1.4.15).
    case clientErrorConflictingAttributes = 0x040E
    /// `client-error-compression-not-supported` (RFC 8011 §13.1.4.16).
    case clientErrorCompressionNotSupported = 0x040F
    /// `client-error-compression-error` (RFC 8011 §13.1.4.17).
    case clientErrorCompressionError = 0x0410
    /// `client-error-document-format-error` (RFC 8011 §13.1.4.18).
    case clientErrorDocumentFormatError = 0x0411

    /// `server-error-internal-error` (RFC 8011 §13.1.5.1).
    case serverErrorInternalError = 0x0500
    /// `server-error-operation-not-supported` (RFC 8011 §13.1.5.2).
    case serverErrorOperationNotSupported = 0x0501
    /// `server-error-service-unavailable` (RFC 8011 §13.1.5.3).
    case serverErrorServiceUnavailable = 0x0502
    /// `server-error-version-not-supported` (RFC 8011 §13.1.5.4).
    case serverErrorVersionNotSupported = 0x0503
    /// `server-error-device-error` (RFC 8011 §13.1.5.5).
    case serverErrorDeviceError = 0x0504
    /// `server-error-temporary-error` (RFC 8011 §13.1.5.6).
    case serverErrorTemporaryError = 0x0505
    /// `server-error-not-accepting-jobs` (RFC 8011 §13.1.5.7).
    case serverErrorNotAcceptingJobs = 0x0506
    /// `server-error-busy` (RFC 8011 §13.1.5.8).
    case serverErrorBusy = 0x0507
    /// `server-error-multiple-document-jobs-not-supported` (RFC 8011 §13.1.5.10).
    case serverErrorMultipleDocumentJobsNotSupported = 0x0509

    /// Standard IPP `status-message` string for diagnostic responses (RFC 8011 §3.1.6.2).
    public var defaultMessage: String {
        switch self {
        case .successfulOK: return "successful-ok"
        case .successfulOKIgnoredOrSubstitutedAttributes: return "successful-ok-ignored-or-substituted-attributes"
        case .successfulOKConflictingAttributes: return "successful-ok-conflicting-attributes"
        case .clientErrorBadRequest: return "client-error-bad-request"
        case .clientErrorForbidden: return "client-error-forbidden"
        case .clientErrorNotAuthenticated: return "client-error-not-authenticated"
        case .clientErrorNotAuthorized: return "client-error-not-authorized"
        case .clientErrorNotPossible: return "client-error-not-possible"
        case .clientErrorTimeout: return "client-error-timeout"
        case .clientErrorNotFound: return "client-error-not-found"
        case .clientErrorGone: return "client-error-gone"
        case .clientErrorRequestEntityTooLarge: return "client-error-request-entity-too-large"
        case .clientErrorRequestValueTooLong: return "client-error-request-value-too-long"
        case .clientErrorDocumentFormatNotSupported: return "client-error-document-format-not-supported"
        case .clientErrorAttributesOrValuesNotSupported: return "client-error-attributes-or-values-not-supported"
        case .clientErrorURISchemeNotSupported: return "client-error-uri-scheme-not-supported"
        case .clientErrorCharsetNotSupported: return "client-error-charset-not-supported"
        case .clientErrorConflictingAttributes: return "client-error-conflicting-attributes"
        case .clientErrorCompressionNotSupported: return "client-error-compression-not-supported"
        case .clientErrorCompressionError: return "client-error-compression-error"
        case .clientErrorDocumentFormatError: return "client-error-document-format-error"
        case .serverErrorInternalError: return "server-error-internal-error"
        case .serverErrorOperationNotSupported: return "server-error-operation-not-supported"
        case .serverErrorServiceUnavailable: return "server-error-service-unavailable"
        case .serverErrorVersionNotSupported: return "server-error-version-not-supported"
        case .serverErrorDeviceError: return "server-error-device-error"
        case .serverErrorTemporaryError: return "server-error-temporary-error"
        case .serverErrorNotAcceptingJobs: return "server-error-not-accepting-jobs"
        case .serverErrorBusy: return "server-error-busy"
        case .serverErrorMultipleDocumentJobsNotSupported: return "server-error-multiple-document-jobs-not-supported"
        }
    }
}

// MARK: - IPP Delimiter & Value Tags (RFC 8010 §3.5.1–§3.5.2)

/// Attribute group delimiter tags (`0x01...0x0A`) and `end-of-attributes-tag` (`0x03`)
/// defined in RFC 8010 §3.5.1.
public enum IPPGroupTag: UInt8, Equatable, Hashable, Sendable {
    /// Operation attributes group (`0x01`, RFC 8010 §3.5.1).
    case operationAttributes = 0x01
    /// Job template / job object attributes group (`0x02`, RFC 8010 §3.5.1).
    case jobAttributes = 0x02
    /// End-of-attributes delimiter (`0x03`, RFC 8010 §3.5.1); document bytes follow immediately.
    case endOfAttributes = 0x03
    /// Printer object attributes group (`0x04`, RFC 8010 §3.5.1).
    case printerAttributes = 0x04
    /// Unsupported attributes group (`0x05`, RFC 8010 §3.5.1).
    case unsupportedAttributes = 0x05
    /// Subscription attributes group (`0x06`, RFC 3995).
    case subscriptionAttributes = 0x06
    /// Event notification attributes group (`0x07`, RFC 3995).
    case eventNotificationAttributes = 0x07
    /// Resource attributes group (`0x08`, PWG 5100.22).
    case resourceAttributes = 0x08
    /// Document attributes group (`0x09`, PWG 5100.5).
    case documentAttributes = 0x09
    /// System attributes group (`0x0A`, PWG 5100.22).
    case systemAttributes = 0x0A
}

/// Binary IPP attribute value syntax tags (`0x10...0x4A`) defined in RFC 8010 §3.5.2.
public enum IPPValueTag: UInt8, Equatable, Hashable, Sendable {
    // Out-of-band value tags (RFC 8010 §3.5.2, 0x10–0x1F)
    case unsupported = 0x10
    case `default` = 0x11
    case unknown = 0x12
    case noValue = 0x13
    case notSettable = 0x15
    case deleteAttribute = 0x16
    case adminDefine = 0x17

    // Integer syntax value tags (RFC 8010 §3.5.2, 0x20–0x2F)
    case integer = 0x21
    case boolean = 0x22
    case `enum` = 0x23

    // Octet-string syntax value tags (RFC 8010 §3.5.2, 0x30–0x3F)
    case octetString = 0x30
    case dateTime = 0x31
    case resolution = 0x32
    case rangeOfInteger = 0x33
    case begCollection = 0x34
    case textWithLanguage = 0x35
    case nameWithLanguage = 0x36
    case endCollection = 0x37

    // Character-string syntax value tags (RFC 8010 §3.5.2, 0x40–0x4F)
    case textWithoutLanguage = 0x41
    case nameWithoutLanguage = 0x42
    case keyword = 0x44
    case uri = 0x45
    case uriScheme = 0x46
    case charset = 0x47
    case naturalLanguage = 0x48
    case mimeMediaType = 0x49
    case memberAttrName = 0x4A
}

// MARK: - Structured IPP Value Types (RFC 8010 §3.9)

/// Resolution units octet used inside the 9-octet IPP `resolution` value (RFC 8010 §3.9).
public enum IPPResolutionUnits: UInt8, Equatable, Hashable, Sendable {
    /// Dots per inch (`0x03`, RFC 8010 §3.9 / RFC 3805).
    case dotsPerInch = 3
    /// Dots per centimeter (`0x04`, RFC 8010 §3.9 / RFC 3805).
    case dotsPerCentimeter = 4
}

/// Nine-octet IPP `resolution` syntax value (tag `0x32`, RFC 8010 §3.9):
/// `crossFeedResolution` (4B BE signed), `feedResolution` (4B BE signed), `units` (1B).
public struct IPPResolution: Equatable, Hashable, Sendable {
    /// Horizontal (cross-feed) resolution.
    public let crossFeed: Int32
    /// Vertical (feed) resolution.
    public let feed: Int32
    /// Resolution units (`.dotsPerInch` or `.dotsPerCentimeter`).
    public let units: IPPResolutionUnits

    /// Create an IPP resolution value.
    public init(crossFeed: Int32, feed: Int32, units: IPPResolutionUnits = .dotsPerInch) {
        self.crossFeed = crossFeed
        self.feed = feed
        self.units = units
    }
}

/// Eleven-octet IPP `dateTime` value (tag `0x31`, RFC 8010 §3.9; RFC 2579 `DateAndTime`).
public struct IPPDateTime: Equatable, Hashable, Sendable {
    public let year: UInt16
    public let month: UInt8
    public let day: UInt8
    public let hour: UInt8
    public let minute: UInt8
    public let second: UInt8
    public let deciseconds: UInt8
    /// UTC offset direction: `0x2B` (`'+'`) or `0x2D` (`'-'`).
    public let utcDirection: UInt8
    public let utcHours: UInt8
    public let utcMinutes: UInt8

    public init(
        year: UInt16,
        month: UInt8,
        day: UInt8,
        hour: UInt8,
        minute: UInt8,
        second: UInt8,
        deciseconds: UInt8 = 0,
        utcDirection: UInt8 = 0x2B,
        utcHours: UInt8 = 0,
        utcMinutes: UInt8 = 0
    ) {
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
        self.second = second
        self.deciseconds = deciseconds
        self.utcDirection = utcDirection
        self.utcHours = utcHours
        self.utcMinutes = utcMinutes
    }
}

/// Strongly-typed IPP attribute value covering every RFC 8010 §3.5.2 / §3.9 syntax,
/// including recursive collections (`begCollection` ... `endCollection`).
public indirect enum IPPValue: Equatable, Hashable, Sendable {
    case unsupported
    case `default`
    case unknown
    case noValue
    case notSettable
    case deleteAttribute
    case adminDefine

    case integer(Int32)
    case boolean(Bool)
    case `enum`(Int32)

    case octetString(Data)
    case dateTime(IPPDateTime)
    case resolution(IPPResolution)
    case rangeOfInteger(lower: Int32, upper: Int32)
    case collection([IPPAttribute])
    case textWithLanguage(language: String, text: String)
    case nameWithLanguage(language: String, name: String)

    case textWithoutLanguage(String)
    case nameWithoutLanguage(String)
    case keyword(String)
    case uri(String)
    case uriScheme(String)
    case charset(String)
    case naturalLanguage(String)
    case mimeMediaType(String)

    /// Preserves any unrecognized non-delimiter value tag losslessly.
    case raw(tag: UInt8, data: Data)

    /// Wire value tag byte for this value (RFC 8010 §3.5.2).
    public var tagByte: UInt8 {
        switch self {
        case .unsupported: return IPPValueTag.unsupported.rawValue
        case .default: return IPPValueTag.default.rawValue
        case .unknown: return IPPValueTag.unknown.rawValue
        case .noValue: return IPPValueTag.noValue.rawValue
        case .notSettable: return IPPValueTag.notSettable.rawValue
        case .deleteAttribute: return IPPValueTag.deleteAttribute.rawValue
        case .adminDefine: return IPPValueTag.adminDefine.rawValue
        case .integer: return IPPValueTag.integer.rawValue
        case .boolean: return IPPValueTag.boolean.rawValue
        case .enum: return IPPValueTag.enum.rawValue
        case .octetString: return IPPValueTag.octetString.rawValue
        case .dateTime: return IPPValueTag.dateTime.rawValue
        case .resolution: return IPPValueTag.resolution.rawValue
        case .rangeOfInteger: return IPPValueTag.rangeOfInteger.rawValue
        case .collection: return IPPValueTag.begCollection.rawValue
        case .textWithLanguage: return IPPValueTag.textWithLanguage.rawValue
        case .nameWithLanguage: return IPPValueTag.nameWithLanguage.rawValue
        case .textWithoutLanguage: return IPPValueTag.textWithoutLanguage.rawValue
        case .nameWithoutLanguage: return IPPValueTag.nameWithoutLanguage.rawValue
        case .keyword: return IPPValueTag.keyword.rawValue
        case .uri: return IPPValueTag.uri.rawValue
        case .uriScheme: return IPPValueTag.uriScheme.rawValue
        case .charset: return IPPValueTag.charset.rawValue
        case .naturalLanguage: return IPPValueTag.naturalLanguage.rawValue
        case .mimeMediaType: return IPPValueTag.mimeMediaType.rawValue
        case .raw(let tag, _): return tag
        }
    }

    /// Convenience string accessor for string-like IPP syntaxes (`text`, `name`, `keyword`, `uri`, etc.).
    public var stringValue: String? {
        switch self {
        case .textWithoutLanguage(let s),
             .nameWithoutLanguage(let s),
             .keyword(let s),
             .uri(let s),
             .uriScheme(let s),
             .charset(let s),
             .naturalLanguage(let s),
             .mimeMediaType(let s):
            return s
        case .textWithLanguage(_, let s),
             .nameWithLanguage(_, let s):
            return s
        default:
            return nil
        }
    }

    /// Convenience integer accessor for `.integer` and `.enum` values.
    public var intValue: Int32? {
        switch self {
        case .integer(let v), .enum(let v):
            return v
        default:
            return nil
        }
    }

    /// Convenience boolean accessor for `.boolean` values.
    public var boolValue: Bool? {
        if case .boolean(let b) = self { return b }
        return nil
    }
}

/// Named IPP attribute carrying one or more values (`1setOf`, RFC 8010 §3.1.4).
public struct IPPAttribute: Equatable, Hashable, Sendable {
    /// Attribute name (ASCII/UTF-8 lowercase hyphenated identifier per RFC 8011 §5.1).
    public var name: String
    /// Ordered values belonging to this attribute (`count >= 1` for valid IPP attributes).
    public var values: [IPPValue]

    /// Create an attribute with one or more values.
    public init(name: String, values: [IPPValue]) {
        self.name = name
        self.values = values
    }

    /// Create a single-valued attribute.
    public init(name: String, value: IPPValue) {
        self.name = name
        self.values = [value]
    }
}

/// Attribute group delimited by an ``IPPGroupTag`` (`0x01`, `0x02`, `0x04`, `0x05`, etc.;
/// RFC 8010 §3.1.2).
public struct IPPAttributeGroup: Equatable, Hashable, Sendable {
    /// Delimiter tag opening this attribute group.
    public var tag: IPPGroupTag
    /// Ordered attributes inside this group.
    public var attributes: [IPPAttribute]

    /// Create an attribute group.
    public init(tag: IPPGroupTag, attributes: [IPPAttribute] = []) {
        self.tag = tag
        self.attributes = attributes
    }

    /// Lookup the first attribute matching `name` (case-sensitive per RFC 8010).
    public func attribute(named name: String) -> IPPAttribute? {
        attributes.first(where: { $0.name == name })
    }

    /// Lookup the first string value of the attribute named `name`.
    public func stringValue(for name: String) -> String? {
        attribute(named: name)?.values.first?.stringValue
    }

    /// Lookup all string values of a `1setOf` attribute named `name`.
    public func stringValues(for name: String) -> [String] {
        attribute(named: name)?.values.compactMap(\.stringValue) ?? []
    }

    /// Lookup the first integer or enum value of the attribute named `name`.
    public func intValue(for name: String) -> Int32? {
        attribute(named: name)?.values.first?.intValue
    }

    /// Lookup the first boolean value of the attribute named `name`.
    public func boolValue(for name: String) -> Bool? {
        attribute(named: name)?.values.first?.boolValue
    }
}

// MARK: - IPP Codec Errors

/// Errors raised when decoding malformed or truncated RFC 8010 binary IPP messages.
public enum IPPCodecError: Error, Equatable, Sendable, CustomStringConvertible {
    case truncatedHeader
    case missingEndOfAttributes
    case unexpectedEOF(context: String)
    case invalidGroupTag(UInt8)
    case attributeOutsideGroup
    case unexpectedAdditionalValueWithoutAttribute
    case invalidValueLength(tag: UInt8, expected: Int, actual: Int)
    case invalidBooleanByte(UInt8)
    case invalidResolutionUnits(UInt8)
    case collectionNestingTooDeep
    case unexpectedEndCollection
    case invalidCollectionMember
    case tooManyAttributes
    case invalidLength(Int)

    public var description: String {
        switch self {
        case .truncatedHeader:
            return "IPP message shorter than 8-byte RFC 8010 header."
        case .missingEndOfAttributes:
            return "IPP message missing mandatory end-of-attributes-tag (0x03)."
        case .unexpectedEOF(let ctx):
            return "Unexpected end of IPP message while decoding \(ctx)."
        case .invalidGroupTag(let tag):
            return "Unrecognized IPP delimiter tag 0x\(String(tag, radix: 16))."
        case .attributeOutsideGroup:
            return "Encountered IPP attribute value before any attribute group delimiter tag."
        case .unexpectedAdditionalValueWithoutAttribute:
            return "Encountered zero-length additional attribute value with no preceding named attribute."
        case .invalidValueLength(let tag, let expected, let actual):
            return "Invalid length \(actual) for IPP value tag 0x\(String(tag, radix: 16)) (expected \(expected))."
        case .invalidBooleanByte(let b):
            return "Invalid IPP boolean value byte 0x\(String(b, radix: 16)) (must be 0x00 or 0x01)."
        case .invalidResolutionUnits(let u):
            return "Invalid IPP resolution units 0x\(String(u, radix: 16)) (expected 3=dpi or 4=dpcm)."
        case .collectionNestingTooDeep:
            return "IPP collection nesting exceeded safety limit."
        case .unexpectedEndCollection:
            return "Unexpected endCollection (0x37) outside an active collection."
        case .invalidCollectionMember:
            return "Malformed member inside IPP collection."
        case .tooManyAttributes:
            return "IPP message exceeded maximum attribute count safety limit."
        case .invalidLength(let len):
            return "Invalid negative or out-of-range IPP length \(len)."
        }
    }
}

#if !os(WASI)
extension IPPCodecError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

// MARK: - IPP Request / Response Message (RFC 8010 §3.1)

/// Complete RFC 8010 binary IPP request or response message, including header fields,
/// ordered attribute groups, and optional trailing document payload.
///
/// Wire layout (RFC 8010 §3.1.1):
/// ```
/// Offset  Size  Field
/// 0       1     version-major (SIGNED-BYTE)
/// 1       1     version-minor (SIGNED-BYTE)
/// 2       2     operation-id (request) / status-code (response) (SIGNED-SHORT, BE)
/// 4       4     request-id (SIGNED-INTEGER, BE)
/// 8       var   0 or more attribute-groups (each starting with delimiter tag 0x01–0x0A)
/// ...     1     end-of-attributes-tag (0x03)
/// ...     var   optional document data (e.g., PDF, URF, PWG-Raster, PostScript, text)
/// ```
public struct IPPMessage: Equatable, Sendable {
    /// Maximum allowed collection recursion depth to prevent stack exhaustion on untrusted input.
    public static let maxCollectionDepth = 8
    /// Maximum total attributes accepted while decoding a single IPP message.
    public static let maxAttributeCount = 4096
    /// Maximum total attribute groups and values accepted while decoding a single IPP message. Real requests have
    /// a few hundred. An additional value (RFC 8010 §3.1.4) takes 5 bytes in a request, but far more once decoded.
    public static let maxItemCount = 65_536

    /// Protocol version `(major, minor)`.
    public var version: IPPVersion
    /// Raw 16-bit operation-id (for requests) or status-code (for responses).
    public var code: UInt16
    /// Client-assigned request correlation ID (`>= 1`, RFC 8010 §3.1.1).
    public var requestID: Int32
    /// Ordered attribute groups preceding `end-of-attributes-tag` (`0x03`).
    public var groups: [IPPAttributeGroup]
    /// Raw document bytes immediately following `end-of-attributes-tag` (`0x03`).
    public var data: Data

    /// Create an IPP message directly from its wire components.
    public init(
        version: IPPVersion = .v2_0,
        code: UInt16,
        requestID: Int32,
        groups: [IPPAttributeGroup] = [],
        data: Data = Data()
    ) {
        self.version = version
        self.code = code
        self.requestID = requestID
        self.groups = groups
        self.data = data
    }

    /// Create an IPP request message for a typed ``IPPOperation``.
    public init(
        version: IPPVersion = .v2_0,
        operation: IPPOperation,
        requestID: Int32,
        groups: [IPPAttributeGroup] = [],
        data: Data = Data()
    ) {
        self.init(version: version, code: operation.rawValue, requestID: requestID, groups: groups, data: data)
    }

    /// Create an IPP response message for a typed ``IPPStatusCode``.
    ///
    /// Automatically prepends the mandatory `operation-attributes-tag` (`0x01`) containing
    /// `attributes-charset` (`"utf-8"`), `attributes-natural-language` (`"en"`), and optional
    /// `status-message` per RFC 8011 §3.1.6.
    public static func response(
        version: IPPVersion = .v2_0,
        status: IPPStatusCode,
        requestID: Int32,
        statusMessage: String? = nil,
        additionalGroups: [IPPAttributeGroup] = []
    ) -> IPPMessage {
        // RFC 8011 §3.1.6.1: `attributes-charset` MUST be first and `attributes-natural-language`
        // MUST be second in the operation-attributes group of every response.
        var opAttrs: [IPPAttribute] = [
            IPPAttribute(name: "attributes-charset", value: .charset("utf-8")),
            IPPAttribute(name: "attributes-natural-language", value: .naturalLanguage("en")),
        ]
        if let msg = statusMessage ?? (status != .successfulOK ? status.defaultMessage : nil) {
            opAttrs.append(IPPAttribute(name: "status-message", value: .textWithoutLanguage(msg)))
        }
        var allGroups = [IPPAttributeGroup(tag: .operationAttributes, attributes: opAttrs)]
        allGroups.append(contentsOf: additionalGroups)
        return IPPMessage(
            version: version,
            code: status.rawValue,
            requestID: requestID,
            groups: allGroups,
            data: Data()
        )
    }

    /// Typed ``IPPOperation`` when interpreting this message as a request.
    public var operation: IPPOperation? {
        IPPOperation(rawValue: code)
    }

    /// Typed ``IPPStatusCode`` when interpreting this message as a response.
    public var statusCode: IPPStatusCode? {
        IPPStatusCode(rawValue: code)
    }

    /// First operation-attributes group (`0x01`), if present.
    public var operationAttributes: IPPAttributeGroup? {
        groups.first(where: { $0.tag == .operationAttributes })
    }

    /// First job-attributes group (`0x02`), if present.
    public var jobAttributes: IPPAttributeGroup? {
        groups.first(where: { $0.tag == .jobAttributes })
    }

    /// First printer-attributes group (`0x04`), if present.
    public var printerAttributes: IPPAttributeGroup? {
        groups.first(where: { $0.tag == .printerAttributes })
    }

    // MARK: - Binary Encoding (RFC 8010 §3.1)

    /// Encode this IPP message into its exact RFC 8010 binary wire representation.
    public func encode() -> Data {
        var out = Data()
        out.reserveCapacity(128 + data.count)

        // RFC 8010 §3.1.1: 8-byte header (major, minor, code BE16, request-id BE32).
        out.append(version.major)
        out.append(version.minor)
        appendUInt16BE(&out, code)
        appendInt32BE(&out, requestID)

        // RFC 8010 §3.1.2: attribute groups, each preceded by its 1-octet delimiter tag.
        for group in groups {
            guard group.tag != .endOfAttributes else { continue }
            out.append(group.tag.rawValue)
            for attr in group.attributes {
                encodeAttribute(attr, into: &out)
            }
        }

        // RFC 8010 §3.1.2: mandatory end-of-attributes-tag (0x03) before any document bytes.
        out.append(IPPGroupTag.endOfAttributes.rawValue)
        if !data.isEmpty {
            out.append(data)
        }
        return out
    }

    private func encodeAttribute(_ attr: IPPAttribute, into out: inout Data) {
        guard !attr.values.isEmpty else { return }
        for (index, value) in attr.values.enumerated() {
            // RFC 8010 §3.1.4: first value carries attribute name; subsequent values use name-length 0.
            let wireName = (index == 0) ? attr.name : ""
            encodeTaggedValue(value, name: wireName, into: &out)
        }
    }

    private func encodeTaggedValue(_ value: IPPValue, name: String, into out: inout Data) {
        if case .collection(let members) = value {
            // RFC 8010 §3.1.6: begCollection (0x34) has value-length 0, followed by memberAttrName (0x4A)
            // + member values (all with name-length 0), terminated by endCollection (0x37) with nameLen=0, valLen=0.
            out.append(IPPValueTag.begCollection.rawValue)
            appendLengthPrefixedUTF8(&out, name)
            appendUInt16BE(&out, 0)

            for member in members where !member.values.isEmpty {
                out.append(IPPValueTag.memberAttrName.rawValue)
                appendUInt16BE(&out, 0) // memberAttrName always has name-length 0
                appendLengthPrefixedUTF8(&out, member.name)
                for memberVal in member.values {
                    encodeTaggedValue(memberVal, name: "", into: &out)
                }
            }

            out.append(IPPValueTag.endCollection.rawValue)
            appendUInt16BE(&out, 0)
            appendUInt16BE(&out, 0)
            return
        }

        out.append(value.tagByte)
        appendLengthPrefixedUTF8(&out, name)
        let payload = encodeScalarValuePayload(value)
        appendUInt16BE(&out, UInt16(clamping: payload.count))
        out.append(payload)
    }

    private func encodeScalarValuePayload(_ value: IPPValue) -> Data {
        var buf = Data()
        switch value {
        case .unsupported, .default, .unknown, .noValue, .notSettable, .deleteAttribute, .adminDefine:
            // RFC 8010 §3.9: out-of-band value tags carry zero-length payloads.
            break
        case .integer(let v), .enum(let v):
            // RFC 8010 §3.9: 4-octet big-endian signed two's-complement integer.
            appendInt32BE(&buf, v)
        case .boolean(let b):
            // RFC 8010 §3.9: 1 octet: 0x00 = false, 0x01 = true.
            buf.append(b ? 0x01 : 0x00)
        case .octetString(let d):
            buf.append(d)
        case .dateTime(let dt):
            // RFC 8010 §3.9 / RFC 2579 DateAndTime: 11 octets.
            appendUInt16BE(&buf, dt.year)
            buf.append(dt.month)
            buf.append(dt.day)
            buf.append(dt.hour)
            buf.append(dt.minute)
            buf.append(dt.second)
            buf.append(dt.deciseconds)
            buf.append(dt.utcDirection)
            buf.append(dt.utcHours)
            buf.append(dt.utcMinutes)
        case .resolution(let r):
            // RFC 8010 §3.9: 9 octets (crossFeed BE32 + feed BE32 + units U8).
            appendInt32BE(&buf, r.crossFeed)
            appendInt32BE(&buf, r.feed)
            buf.append(r.units.rawValue)
        case .rangeOfInteger(let lower, let upper):
            // RFC 8010 §3.9: 8 octets (lower BE32 + upper BE32).
            appendInt32BE(&buf, lower)
            appendInt32BE(&buf, upper)
        case .textWithLanguage(let lang, let text):
            // RFC 8010 §3.9: naturalLanguage len+bytes followed by text len+bytes.
            appendLengthPrefixedUTF8(&buf, lang)
            appendLengthPrefixedUTF8(&buf, text)
        case .nameWithLanguage(let lang, let name):
            // RFC 8010 §3.9: naturalLanguage len+bytes followed by name len+bytes.
            appendLengthPrefixedUTF8(&buf, lang)
            appendLengthPrefixedUTF8(&buf, name)
        case .textWithoutLanguage(let s),
             .nameWithoutLanguage(let s),
             .keyword(let s),
             .uri(let s),
             .uriScheme(let s),
             .charset(let s),
             .naturalLanguage(let s),
             .mimeMediaType(let s):
            buf.append(contentsOf: s.utf8)
        case .raw(_, let d):
            buf.append(d)
        case .collection:
            break
        }
        return buf
    }

    // MARK: - Binary Decoding (RFC 8010 §3.1)

    /// Decode a binary RFC 8010 IPP request or response message, preserving any trailing
    /// document payload immediately after `end-of-attributes-tag` (`0x03`).
    public static func decode(from rawData: Data) throws -> IPPMessage {
        let bytes = Array(rawData)
        guard bytes.count >= 8 else {
            throw IPPCodecError.truncatedHeader
        }

        // RFC 8010 §3.1.1: parse fixed 8-octet header.
        let version = IPPVersion(major: bytes[0], minor: bytes[1])
        let code = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        let requestID = readInt32BE(bytes, at: 4)

        var cursor = 8
        var groups: [IPPAttributeGroup] = []
        var counts = DecodedCounts()
        var sawEndTag = false

        while cursor < bytes.count {
            let tag = bytes[cursor]
            cursor += 1

            // Delimiter tags occupy 0x00...0x0F (RFC 8010 §3.5.1).
            if tag <= 0x0F {
                if tag == IPPGroupTag.endOfAttributes.rawValue {
                    sawEndTag = true
                    break
                }
                guard let groupTag = IPPGroupTag(rawValue: tag) else {
                    throw IPPCodecError.invalidGroupTag(tag)
                }
                try counts.addItem()
                groups.append(IPPAttributeGroup(tag: groupTag))
                continue
            }

            // Attribute value entry inside the current attribute group.
            guard !groups.isEmpty else {
                throw IPPCodecError.attributeOutsideGroup
            }
            let (name, value) = try decodeAttributeEntry(
                tag: tag,
                bytes: bytes,
                cursor: &cursor,
                collectionDepth: 0,
                counts: &counts
            )

            let groupIdx = groups.count - 1
            if name.isEmpty {
                // RFC 8010 §3.1.4: additional-value appends to the most recent named attribute.
                guard !groups[groupIdx].attributes.isEmpty else {
                    throw IPPCodecError.unexpectedAdditionalValueWithoutAttribute
                }
                let attrIdx = groups[groupIdx].attributes.count - 1
                groups[groupIdx].attributes[attrIdx].values.append(value)
            } else {
                try counts.addAttribute()
                groups[groupIdx].attributes.append(IPPAttribute(name: name, value: value))
            }
        }

        guard sawEndTag else {
            throw IPPCodecError.missingEndOfAttributes
        }

        let payload = cursor < bytes.count ? Data(bytes[cursor...]) : Data()
        return IPPMessage(
            version: version,
            code: code,
            requestID: requestID,
            groups: groups,
            data: payload
        )
    }

    /// What was decoded of one message so far, checked against ``maxAttributeCount`` and ``maxItemCount``.
    private struct DecodedCounts {
        private var attributes = 0
        private var items = 0

        /// Count one more named attribute or collection member.
        mutating func addAttribute() throws {
            attributes += 1
            guard attributes <= maxAttributeCount else { throw IPPCodecError.tooManyAttributes }
        }

        /// Count one more attribute group or value.
        mutating func addItem() throws {
            items += 1
            guard items <= maxItemCount else { throw IPPCodecError.tooManyAttributes }
        }
    }

    private static func decodeAttributeEntry(
        tag: UInt8,
        bytes: [UInt8],
        cursor: inout Int,
        collectionDepth: Int,
        counts: inout DecodedCounts
    ) throws -> (name: String, value: IPPValue) {
        try counts.addItem()
        let nameLen = try readSignedShortLength(bytes, cursor: &cursor, context: "attribute name-length")
        guard cursor + nameLen <= bytes.count else {
            throw IPPCodecError.unexpectedEOF(context: "attribute name")
        }
        let name = String(decoding: bytes[cursor..<(cursor + nameLen)], as: UTF8.self)
        cursor += nameLen

        let valueLen = try readSignedShortLength(bytes, cursor: &cursor, context: "attribute value-length")
        guard cursor + valueLen <= bytes.count else {
            throw IPPCodecError.unexpectedEOF(context: "attribute value")
        }
        let valueSlice = Array(bytes[cursor..<(cursor + valueLen)])
        cursor += valueLen

        if tag == IPPValueTag.begCollection.rawValue {
            guard collectionDepth < maxCollectionDepth else {
                throw IPPCodecError.collectionNestingTooDeep
            }
            let members = try decodeCollectionMembers(
                bytes: bytes,
                cursor: &cursor,
                collectionDepth: collectionDepth + 1,
                counts: &counts
            )
            return (name, .collection(members))
        }

        if tag == IPPValueTag.endCollection.rawValue {
            throw IPPCodecError.unexpectedEndCollection
        }

        let decodedValue = try decodeScalarValue(tag: tag, payload: valueSlice)
        return (name, decodedValue)
    }

    /// Decode collection members following `begCollection` (`0x34`) until `endCollection` (`0x37`)
    /// per RFC 8010 §3.1.6.
    private static func decodeCollectionMembers(
        bytes: [UInt8],
        cursor: inout Int,
        collectionDepth: Int,
        counts: inout DecodedCounts
    ) throws -> [IPPAttribute] {
        var members: [IPPAttribute] = []

        while cursor < bytes.count {
            let memberTag = bytes[cursor]
            cursor += 1

            if memberTag == IPPValueTag.endCollection.rawValue {
                // RFC 8010 §3.1.6: endCollection has name-length 0 and value-length 0.
                let endNameLen = try readSignedShortLength(bytes, cursor: &cursor, context: "endCollection name-length")
                let endValLen = try readSignedShortLength(bytes, cursor: &cursor, context: "endCollection value-length")
                guard cursor + endNameLen + endValLen <= bytes.count else {
                    throw IPPCodecError.unexpectedEOF(context: "endCollection")
                }
                cursor += endNameLen + endValLen
                return members
            }

            if memberTag == IPPValueTag.memberAttrName.rawValue {
                let mNameLen = try readSignedShortLength(bytes, cursor: &cursor, context: "memberAttrName name-length")
                guard cursor + mNameLen <= bytes.count else {
                    throw IPPCodecError.unexpectedEOF(context: "memberAttrName name")
                }
                cursor += mNameLen
                let mValLen = try readSignedShortLength(bytes, cursor: &cursor, context: "memberAttrName value-length")
                guard cursor + mValLen <= bytes.count else {
                    throw IPPCodecError.unexpectedEOF(context: "memberAttrName value")
                }
                let memberName = String(decoding: bytes[cursor..<(cursor + mValLen)], as: UTF8.self)
                cursor += mValLen
                try counts.addAttribute()
                members.append(IPPAttribute(name: memberName, values: []))
                continue
            }

            // Member value belonging to the most recent `memberAttrName` entry.
            guard !members.isEmpty else {
                throw IPPCodecError.invalidCollectionMember
            }
            let (_, val) = try decodeAttributeEntry(
                tag: memberTag,
                bytes: bytes,
                cursor: &cursor,
                collectionDepth: collectionDepth,
                counts: &counts
            )
            members[members.count - 1].values.append(val)
        }

        throw IPPCodecError.unexpectedEOF(context: "collection endCollection tag")
    }

    private static func decodeScalarValue(tag: UInt8, payload: [UInt8]) throws -> IPPValue {
        guard let valueTag = IPPValueTag(rawValue: tag) else {
            return .raw(tag: tag, data: Data(payload))
        }
        switch valueTag {
        case .unsupported: return .unsupported
        case .default: return .default
        case .unknown: return .unknown
        case .noValue: return .noValue
        case .notSettable: return .notSettable
        case .deleteAttribute: return .deleteAttribute
        case .adminDefine: return .adminDefine

        case .integer:
            guard payload.count == 4 else {
                throw IPPCodecError.invalidValueLength(tag: tag, expected: 4, actual: payload.count)
            }
            return .integer(readInt32BE(payload, at: 0))

        case .boolean:
            guard payload.count == 1 else {
                throw IPPCodecError.invalidValueLength(tag: tag, expected: 1, actual: payload.count)
            }
            switch payload[0] {
            case 0x00: return .boolean(false)
            case 0x01: return .boolean(true)
            default: throw IPPCodecError.invalidBooleanByte(payload[0])
            }

        case .enum:
            guard payload.count == 4 else {
                throw IPPCodecError.invalidValueLength(tag: tag, expected: 4, actual: payload.count)
            }
            return .enum(readInt32BE(payload, at: 0))

        case .octetString:
            return .octetString(Data(payload))

        case .dateTime:
            guard payload.count == 11 else {
                throw IPPCodecError.invalidValueLength(tag: tag, expected: 11, actual: payload.count)
            }
            let year = (UInt16(payload[0]) << 8) | UInt16(payload[1])
            return .dateTime(IPPDateTime(
                year: year,
                month: payload[2],
                day: payload[3],
                hour: payload[4],
                minute: payload[5],
                second: payload[6],
                deciseconds: payload[7],
                utcDirection: payload[8],
                utcHours: payload[9],
                utcMinutes: payload[10]
            ))

        case .resolution:
            guard payload.count == 9 else {
                throw IPPCodecError.invalidValueLength(tag: tag, expected: 9, actual: payload.count)
            }
            guard let units = IPPResolutionUnits(rawValue: payload[8]) else {
                throw IPPCodecError.invalidResolutionUnits(payload[8])
            }
            return .resolution(IPPResolution(
                crossFeed: readInt32BE(payload, at: 0),
                feed: readInt32BE(payload, at: 4),
                units: units
            ))

        case .rangeOfInteger:
            guard payload.count == 8 else {
                throw IPPCodecError.invalidValueLength(tag: tag, expected: 8, actual: payload.count)
            }
            return .rangeOfInteger(
                lower: readInt32BE(payload, at: 0),
                upper: readInt32BE(payload, at: 4)
            )

        case .textWithLanguage:
            let (lang, text) = try decodeStringWithLanguage(payload)
            return .textWithLanguage(language: lang, text: text)

        case .nameWithLanguage:
            let (lang, name) = try decodeStringWithLanguage(payload)
            return .nameWithLanguage(language: lang, name: name)

        case .textWithoutLanguage:
            return .textWithoutLanguage(String(decoding: payload, as: UTF8.self))
        case .nameWithoutLanguage:
            return .nameWithoutLanguage(String(decoding: payload, as: UTF8.self))
        case .keyword:
            return .keyword(String(decoding: payload, as: UTF8.self))
        case .uri:
            return .uri(String(decoding: payload, as: UTF8.self))
        case .uriScheme:
            return .uriScheme(String(decoding: payload, as: UTF8.self))
        case .charset:
            return .charset(String(decoding: payload, as: UTF8.self))
        case .naturalLanguage:
            return .naturalLanguage(String(decoding: payload, as: UTF8.self))
        case .mimeMediaType:
            return .mimeMediaType(String(decoding: payload, as: UTF8.self))

        case .begCollection, .endCollection, .memberAttrName:
            throw IPPCodecError.invalidCollectionMember
        }
    }

    private static func decodeStringWithLanguage(_ payload: [UInt8]) throws -> (String, String) {
        var idx = 0
        let langLen = try readSignedShortLength(payload, cursor: &idx, context: "language length")
        guard idx + langLen <= payload.count else {
            throw IPPCodecError.unexpectedEOF(context: "language string")
        }
        let lang = String(decoding: payload[idx..<(idx + langLen)], as: UTF8.self)
        idx += langLen
        let textLen = try readSignedShortLength(payload, cursor: &idx, context: "text-with-language length")
        guard idx + textLen <= payload.count else {
            throw IPPCodecError.unexpectedEOF(context: "text-with-language body")
        }
        let text = String(decoding: payload[idx..<(idx + textLen)], as: UTF8.self)
        return (lang, text)
    }

    // MARK: - Big-Endian Primitive Helpers

    private func appendUInt16BE(_ out: inout Data, _ value: UInt16) {
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8(value & 0xFF))
    }

    private func appendInt32BE(_ out: inout Data, _ value: Int32) {
        let bits = UInt32(bitPattern: value)
        out.append(UInt8((bits >> 24) & 0xFF))
        out.append(UInt8((bits >> 16) & 0xFF))
        out.append(UInt8((bits >> 8) & 0xFF))
        out.append(UInt8(bits & 0xFF))
    }

    private func appendLengthPrefixedUTF8(_ out: inout Data, _ text: String) {
        let utf8 = Array(text.utf8.prefix(Int(Int16.max)))
        appendUInt16BE(&out, UInt16(utf8.count))
        out.append(contentsOf: utf8)
    }

    private static func readInt32BE(_ bytes: [UInt8], at offset: Int) -> Int32 {
        let bits = (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
        return Int32(bitPattern: bits)
    }

    private static func readSignedShortLength(_ bytes: [UInt8], cursor: inout Int, context: String) throws -> Int {
        guard cursor + 2 <= bytes.count else {
            throw IPPCodecError.unexpectedEOF(context: context)
        }
        let raw = Int16(bitPattern: (UInt16(bytes[cursor]) << 8) | UInt16(bytes[cursor + 1]))
        cursor += 2
        guard raw >= 0 else {
            throw IPPCodecError.invalidLength(Int(raw))
        }
        return Int(raw)
    }
}
