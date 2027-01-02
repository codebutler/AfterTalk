// SLPCodec.swift
// AppleTalkCore

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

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
        let serviceType = parts.count > 0 ? parts[0].trimmingWhitespace() : ""
        let scope = parts.count > 1 ? parts[1].trimmingWhitespace() : ""
        let whereClause: String
        if parts.count > 2 {
            // Standard form has 4 slices with an empty 4th slice after the terminating `/`.
            if parts.count == 4 && parts[3].isEmpty {
                whereClause = parts[2].trimmingWhitespace()
            } else if parts.count == 4 {
                // Preserve any interior `/` within the `<where>` clause, stripping only the single terminator.
                var joined = String(parts[2]) + "/" + String(parts[3])
                if joined.hasSuffix("/") { joined.removeLast() }
                whereClause = joined.trimmingWhitespace()
            } else {
                whereClause = parts[2].trimmingWhitespace()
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
        let trimmedType = serviceType.trimmingWhitespace()
        guard !trimmedType.isEmpty, let baseIPv4 = IPv4Text.parse(base.trimmingWhitespace()) else {
            return nil
        }
        let offset = UInt32(v1ServiceHash(trimmedType))
        let derived = baseIPv4 &+ offset
        // Ensure result remains within IPv4 multicast space (224.0.0.0/4)
        guard (derived & 0xF000_0000) == 0xE000_0000 else {
            return nil
        }
        return IPv4Text.format(derived)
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
            .map { $0.trimmingWhitespace() }
            .filter { !$0.isEmpty }
    }
}
