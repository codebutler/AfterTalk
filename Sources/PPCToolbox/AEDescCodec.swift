// AEDescCodec.swift
// PPCToolbox
//
// Pure-Swift, WASI-safe binary serializer and deserializer for Classic Mac OS
// Apple Event Manager descriptors (`AEDesc`) and Apple Events (`'aevt'`),
// supporting:
// 1. Classic Mac OS PPC wire format (`HighLevelEventMsg` 36 B + `'aevt'` / `0x00010001` /
//    attributes / `';;;;'` / parameters), verified against System 7.6.1 `scod -16463`
//    (`0x7090`, `FUN_000058be`, `FUN_00005dd8`), System 7.6.1/8.1 `PACK 8` (`FUN_00002d84`,
//    `FUN_00002ff4`, `FUN_00004f3c`), and Mac OS 9.2.2 `PACK 8 AevtMgr` (`FUN_00002bd6`).
// 2. Carbon / macOS 16-byte `'dle2'` flattened envelopes (`CarbonLib` `AEFlattenDesc @
//    0x1007a3f4` / `AEUnflattenDesc @ 0x1007a63c`) and 136-byte OS X `AEEventRecord` bodies.
//
// Authoritative references:
// - *Inside Macintosh: Interapplication Communication* (1993), Chapters 3–6.
// - *Inside Macintosh: Macintosh Toolbox Essentials* (1992), Chapter 2 (`HighLevelEventMsg`).
// - System 7.6.1 / Mac OS 8.1 `System` -> `PACK 8` (`AevtMgr`) & `scod -16463` (Process Mgr).
// - Mac OS 9.2.2 `System` -> `PACK 8` (`AevtMgr`) & `CarbonLib` PEF (`AEFlattenDesc`).

public import Foundation
import Utilities

/// Errors thrown while encoding or decoding binary `AEDesc` / `'aevt'` wire payloads.
public enum AEDescCodecError: Error, Equatable, Sendable, LocalizedError {
    /// Input buffer ended before a required header, length, or payload field could be read.
    case truncated(expected: Int, available: Int, context: String)
    /// Flattened envelope did not begin with the `'dle2'` (`0x646C6532`) magic signature.
    case invalidFlattenedMagic(AEFourCC)
    /// Declared payload size in header disagrees with available bytes.
    case lengthMismatch(declared: Int, available: Int, context: String)
    /// `'aevt'` binary payload failed header validation (wrong signature, version, or separator).
    case invalidAppleEventFormat(String)
    /// `'obj '` descriptor was missing one of its required keys (`'want'`, `'from'`, `'form'`, `'seld'`).
    case invalidObjectSpecifier(String)
    /// Descriptor exceeded maximum allowed nesting depth (prevents stack exhaustion on malformed inputs).
    case nestingDepthExceeded(Int)
    /// Container declared an implausibly large item count relative to remaining bytes.
    case invalidItemCount(UInt32)
    /// The text has a character that `'TEXT'` (MacRoman) can't hold. Nothing was sent.
    case unencodableText(Character)

    /// Whether the event was refused before anything was sent, because of its text.
    public var isUnencodableText: Bool {
        if case .unencodableText = self { true } else { false }
    }

    public var errorDescription: String? {
        switch self {
        case .truncated(let expected, let available, let context):
            return "Truncated AEDesc (\(context)): expected \(expected) bytes, only \(available) available"
        case .invalidFlattenedMagic(let magic):
            return "Invalid flattened AEDesc magic \(magic.quotedDescription) (expected 'dle2')"
        case .lengthMismatch(let declared, let available, let context):
            return "AEDesc length mismatch (\(context)): declared \(declared) bytes, available \(available)"
        case .invalidAppleEventFormat(let detail):
            return "Invalid Apple Event ('aevt') wire format: \(detail)"
        case .invalidObjectSpecifier(let detail):
            return "Invalid Object Specifier ('obj ') wire format: \(detail)"
        case .nestingDepthExceeded(let limit):
            return "AEDesc exceeded maximum nesting depth of \(limit)"
        case .invalidItemCount(let count):
            return "Invalid AEDesc container item count: \(count)"
        case .unencodableText(let character):
            return "Classic Mac OS text has no character “\(character)”"
        }
    }
}

/// Reads and writes Apple event data as Mac OS sends it.
///
/// It covers `AEDesc` and `'aevt'` records (*Inside Macintosh: Interapplication Communication*, Ch. 3–6;
/// `AEDataModel.h`).
///
/// Key wire-format invariants verified against Apple's `AEFlattenDesc` / `AEUnflattenDesc`:
/// 1. All multi-byte integers and IEEE floats are **big-endian** regardless of host architecture.
/// 2. Inside any container (`'list'`, `'reco'`, `'obj '`, `'aevt'`), odd-length descriptor payloads
///    are padded with a single `0x00` byte to a 2-byte word boundary while the recorded `dataLen`
///    stores the **unpadded** byte count.
/// 3. Top-level `'list'` and `'reco'` payloads include a 24-byte header (`8B zero + BE32(24) +
///    4B type + BE32(count) + 4B zero`), whereas nested `'list'`/`'reco'` payloads AND `'obj '`
///    payloads (both top-level and nested) omit the first 16 bytes and begin directly with the
///    8-byte header (`BE32(count) + 4B zero`).
/// 4. `'aevt'` payloads have a 136-byte (`0x88`) header containing `paramOffset` (`+0x08`),
///    `paramCount` (`+0x10`), `eventClass` (`+0x20`), `eventID` (`+0x24`), `returnID` (`+0x28`),
///    signature `'aevt'` (`+0x80`), and version `0x00010001` (`+0x84`), followed by attribute
///    entries, the 4-byte separator `';;;;'` at `paramOffset - 4`, and `paramCount` parameter entries.
public enum AEDescCodec {
    /// 4-byte magic prefix emitted by `AEFlattenDesc` (`'dle2'` = `64 6C 65 32`).
    public static let flattenedMagic: AEFourCC = "dle2"
    /// Fixed length of the `'dle2'` flattened header (`magic + flags + descType + dataSize`).
    public static let flattenedHeaderLength = 16
    /// Byte length of the classic `'aevt'` header preceding the first attribute entry (`0x88`).
    public static let appleEventHeaderLength = 0x88
    /// Classic `'aevt'` header kind marker at offset `0x0C`.
    public static let appleEventHeaderKind: UInt32 = 0x0000_0004
    /// Classic `'aevt'` wire version marker at offset `0x84` (v1.1).
    public static let appleEventWireVersion: UInt32 = 0x0001_0001
    /// 4-byte sentinel separating `'aevt'` attributes from parameters (`';;;;'` = `3B 3B 3B 3B`).
    public static let appleEventSeparator: AEFourCC = ";;;;"
    /// Maximum recursion depth allowed during encoding/decoding to guard against hostile inputs.
    public static let maxNestingDepth = 64

    // MARK: - Public API (Flattened 'dle2' Format)

    /// Serialize any ``AEDesc`` using Apple's 16-byte `'dle2'` flattened envelope
    /// (`AEFlattenDesc` compatible, used by `eppc://` and macOS AE transport).
    public static func encodeFlattened(_ desc: AEDesc) throws -> Data {
        let payload = try encodePayload(desc, isTopLevel: true, depth: 0)
        var out = Data()
        out.reserveCapacity(flattenedHeaderLength + payload.count)
        // Offset 0x00..0x03: 'dle2' magic
        appendFourCC(&out, flattenedMagic)
        // Offset 0x04..0x07: reserved flags (0x00000000)
        appendBE32(&out, 0)
        // Offset 0x08..0x0B: descriptorType FourCC
        appendFourCC(&out, desc.descriptorType)
        // Offset 0x0C..0x0F: exact unpadded payload length
        appendBE32(&out, UInt32(payload.count))
        // Offset 0x10..: payload bytes
        out.append(payload)
        return out
    }

    /// Deserialize a `'dle2'` flattened ``AEDesc`` binary blob (`AEUnflattenDesc` compatible).
    public static func decodeFlattened(_ data: Data) throws -> AEDesc {
        guard data.count >= flattenedHeaderLength else {
            throw AEDescCodecError.truncated(
                expected: flattenedHeaderLength,
                available: data.count,
                context: "dle2 header"
            )
        }
        var cursor = BinaryCursor(data: data)
        let magic = try cursor.readFourCC(context: "dle2 magic")
        guard magic == flattenedMagic else {
            throw AEDescCodecError.invalidFlattenedMagic(magic)
        }
        _ = try cursor.readBE32(context: "dle2 flags")
        let descType = try cursor.readFourCC(context: "dle2 descriptorType")
        let dataSize = try cursor.readLength(context: "dle2 dataSize")
        guard cursor.remaining >= dataSize else {
            throw AEDescCodecError.lengthMismatch(
                declared: dataSize,
                available: cursor.remaining,
                context: "dle2 payload"
            )
        }
        let payload = try cursor.readData(count: dataSize, context: "dle2 payload")
        return try decodePayload(type: descType, from: BinaryCursor(data: payload), isTopLevel: true, depth: 0)
    }

    // MARK: - Public API (Classic Mac OS PPC Wire Format: HighLevelEventMsg + Wire 'aevt')

    /// Serialize an ``AppleEvent`` into the Classic Mac OS wire `'aevt'` body transmitted after
    /// `HighLevelEventMsg` over PPC Toolbox (both ADSP and Mac OS 9.2.2 `eppc://` TCP 3031).
    ///
    /// Wire layout verified against System 7.6.1 `PACK 8` (`FUN_00004f3c`, `FUN_00002d84`),
    /// System 7.6.1 `scod -16463` (`FUN_000058be`, `FUN_00005dd8`), and Mac OS 9.2.2 `PACK 8`:
    /// - `+0x00..0x03`: `'aevt'` (`0x61657674`) signature
    /// - `+0x04..0x07`: `0x00010001` (wire format major 1, minor 1)
    /// - `+0x08..`: zero or more attribute entries (`[keyword:4B][descType:4B][dataLen:BE32][data][odd-pad]`)
    /// - separator: `';;;;'` (`0x3B3B3B3B`)
    /// - zero or more parameter entries (`[keyword:4B][descType:4B][dataLen:BE32][data][odd-pad]`)
    public static func encodeClassicWireAppleEventBody(_ event: AppleEvent) throws -> Data {
        // Include non-zero transactionID in attributes per PACK 8 convention if not already present.
        var effectiveAttrs = event.attributes
        if event.transactionID != AEConstants.anyTransactionID,
           !effectiveAttrs.contains(where: { $0.keyword == AEConstants.keyTransactionIDAttr }) {
            effectiveAttrs.insert(
                AERecordField(keyword: AEConstants.keyTransactionIDAttr, value: .int32(event.transactionID)),
                at: 0
            )
        }

        var out = Data()
        out.reserveCapacity(12 + effectiveAttrs.count * 20 + event.parameters.count * 20)
        // +0x00..0x03: 'aevt' signature (PACK 8 FUN_00004f3c)
        appendFourCC(&out, AEConstants.typeAppleEvent)
        // +0x04..0x07: version 0x00010001 (major 1, minor 1)
        appendBE32(&out, appleEventWireVersion)
        // +0x08..: optional attributes (word-aligned)
        for attr in effectiveAttrs {
            try appendKeyedEntry(&out, field: attr, depth: 1)
        }
        // ';;;;' attribute/parameter separator sentinel
        appendFourCC(&out, appleEventSeparator)
        // parameters (word-aligned)
        for param in event.parameters {
            try appendKeyedEntry(&out, field: param, depth: 1)
        }
        return out
    }

    /// Serialize an ``AppleEvent`` into the complete Classic Mac OS PPC payload placed inside a
    /// 12-byte `PPCWrite` block (`blockCreator = eventClass`, `blockType = eventID`, `userData = 0`):
    /// 36-byte ``HighLevelEventMsg`` (`userRefCon = returnID`, `msgLength = body.count`) followed
    /// immediately by the Classic wire `'aevt'` body.
    ///
    /// Verified against System 7.6.1 / Mac OS 8.1 `PACK 8` (`FUN_00004440 @ 0x4618..0x4686`,
    /// `FUN_000042e0`, `FUN_00005020`), System 7.6.1 `scod -16463 @ 0x7090`, and Mac OS 9.2.2
    /// `PACK 8 AevtMgr` (`FUN_000047fe @ 0x4a9a..0x4b30`, `FUN_00004da2`, `FUN_00005d40`):
    /// - `AEProcessAppleEvent` ONLY constructs and transmits an `'aevt'/'ansr'` reply if the
    ///   incoming Classic wire `'aevt'` attribute section (before `';;;;'`) contains either
    ///   `'timo'` (`keyTimeoutAttr`, `'long'`) or `'repq'` (`keyReplyRequestedAttr`, `'true'`).
    ///   When `expectReply == true`, this encoder automatically injects `'inte' = 'enum'/'nevi'`
    ///   (`kAENeverInteract`) and `'timo' = 'long'(timeoutTicks)` (or `'repq' = 'true'` if
    ///   `timeoutTicks == 0`) whenever not already supplied by the caller.
    /// - Classic `AESend` sets `postingOptions = 0x00005000` (`receiverIDisTargetID`) for remote
    ///   requests and `0x00006000` (`receiverIDisSessionID`) for `'aevt'/'ansr'` replies.
    public static func encodeClassicPPCAppleEvent(
        _ event: AppleEvent,
        expectReply: Bool = false,
        timeoutTicks: Int32 = AEConstants.defaultTimeoutTicks,
        postingOptions: UInt32 = 0
    ) throws -> Data {
        var effectiveEvent = event
        if expectReply {
            var attrs = event.attributes
            if !attrs.contains(where: { $0.keyword == AEConstants.keyInteractLevelAttr }) {
                attrs.append(
                    AERecordField(
                        keyword: AEConstants.keyInteractLevelAttr,
                        value: .enumerated(AEConstants.enumNeverInteract)
                    )
                )
            }
            let hasReplyTrigger = attrs.contains(where: {
                $0.keyword == AEConstants.keyTimeoutAttr || $0.keyword == AEConstants.keyReplyRequestedAttr
            })
            if !hasReplyTrigger {
                if timeoutTicks != 0 {
                    // PACK_8_AevtMgr FUN_00005d40 @ 0x5d50: 'timo' / 'long' / 4B ticks triggers kAEWaitReply.
                    attrs.append(
                        AERecordField(
                            keyword: AEConstants.keyTimeoutAttr,
                            value: .int32(timeoutTicks)
                        )
                    )
                } else {
                    // PACK_8_AevtMgr FUN_00005d40 @ 0x5d80: 'repq' / 'true' / 0B triggers kAEQueueReply.
                    attrs.append(
                        AERecordField(
                            keyword: AEConstants.keyReplyRequestedAttr,
                            value: .raw(type: AEConstants.typeTrue, data: Data())
                        )
                    )
                }
            }
            effectiveEvent = AppleEvent(
                eventClass: event.eventClass,
                eventID: event.eventID,
                returnID: event.returnID,
                transactionID: event.transactionID,
                attributes: attrs,
                parameters: event.parameters
            )
        }
        let body = try encodeClassicWireAppleEventBody(effectiveEvent)
        let header = HighLevelEventMsg(
            eventClass: effectiveEvent.eventClass,
            eventID: effectiveEvent.eventID,
            when: 0,
            modifiers: 0,
            userRefCon: UInt32(effectiveEvent.returnID),
            postingOptions: postingOptions,
            messageLength: UInt32(body.count),
            version: 1
        )
        var out = header.encode()
        out.reserveCapacity(HighLevelEventMsg.wireSize + body.count)
        out.append(body)
        return out
    }

    /// Deserialize a Classic Mac OS wire `'aevt'` body (without the 36-byte `HighLevelEventMsg`
    /// prefix and without the 136-byte Carbon/OS X header).
    ///
    /// Per System 7.6.1 `PACK 8` `FUN_00004f3c`, an empty 0-byte body is valid for parameterless
    /// events (such as `scod -16463` `FUN_000058be`'s `'oapp'` shortcut); non-empty bodies must
    /// begin with `'aevt'` + `0x00010001` and contain the `';;;;'` separator.
    public static func decodeClassicWireAppleEventBody(
        _ body: Data,
        eventClass: AEFourCC,
        eventID: AEFourCC,
        returnID: UInt16 = 0
    ) throws -> AppleEvent {
        // PACK 8 FUN_00004f3c explicitly accepts msgLength == 0 as a valid empty Apple Event.
        if body.isEmpty {
            return AppleEvent(
                eventClass: eventClass,
                eventID: eventID,
                returnID: returnID
            )
        }
        guard body.count >= 12 else {
            throw AEDescCodecError.truncated(
                expected: 12,
                available: body.count,
                context: "Classic wire 'aevt' header + separator"
            )
        }
        var cursor = BinaryCursor(data: body)
        let signature = try cursor.readFourCC(context: "Classic wire 'aevt' signature")
        guard signature == AEConstants.typeAppleEvent else {
            throw AEDescCodecError.invalidAppleEventFormat(
                "Classic wire signature was \(signature.quotedDescription), expected 'aevt'"
            )
        }
        let version = try cursor.readBE32(context: "Classic wire 'aevt' version")
        guard version == appleEventWireVersion else {
            throw AEDescCodecError.invalidAppleEventFormat(
                "Unsupported Classic wire 'aevt' version 0x\(String(version, radix: 16))"
            )
        }

        // Scan attribute entries until the 4-byte ';;;;' separator sentinel (PACK 8 FUN_00002d84).
        var attributes: [AERecordField] = []
        var foundSeparator = false
        while cursor.remaining >= 4 {
            let nextFourCC = try cursor.peekFourCC(context: "Classic wire 'aevt' attr/separator")
            if nextFourCC == appleEventSeparator {
                _ = try cursor.readFourCC(context: "Classic wire 'aevt' separator")
                foundSeparator = true
                break
            }
            attributes.append(try decodeKeyedEntry(&cursor, depth: 1))
        }
        guard foundSeparator else {
            throw AEDescCodecError.invalidAppleEventFormat(
                "Classic wire 'aevt' body missing ';;;;' separator"
            )
        }

        // Remaining bytes after ';;;;' are word-aligned parameter entries.
        var parameters: [AERecordField] = []
        while cursor.remaining > 0 {
            parameters.append(try decodeKeyedEntry(&cursor, depth: 1))
        }

        // Extract transactionID from 'tran' attribute if present.
        var transactionID = AEConstants.anyTransactionID
        if let tranAttr = attributes.first(where: { $0.keyword == AEConstants.keyTransactionIDAttr })?.value,
           case .int32(let tid) = tranAttr {
            transactionID = tid
        }

        return AppleEvent(
            eventClass: eventClass,
            eventID: eventID,
            returnID: returnID,
            transactionID: transactionID,
            attributes: attributes,
            parameters: parameters
        )
    }

    /// Deserialize a Classic Mac OS PPC payload (`36-byte HighLevelEventMsg` + Classic wire `'aevt'`
    /// body, verified in System 7.6.1 `scod -16463` `0x8332`/`0x6880` & `PACK 8` `FUN_00004f3c`).
    public static func decodeClassicPPCAppleEvent(
        _ data: Data
    ) throws -> (header: HighLevelEventMsg, event: AppleEvent) {
        let header = try HighLevelEventMsg.decode(data)
        let bodyStart = HighLevelEventMsg.wireSize
        let declaredLen = Int(clamping: header.messageLength)
        guard declaredLen <= data.count - bodyStart else {
            throw AEDescCodecError.lengthMismatch(
                declared: declaredLen,
                available: max(0, data.count - bodyStart),
                context: "HighLevelEventMsg wire 'aevt' body"
            )
        }
        let bodyStartIdx = data.index(data.startIndex, offsetBy: bodyStart)
        let bodyEndIdx = data.index(bodyStartIdx, offsetBy: declaredLen)
        let body = Data(data[bodyStartIdx..<bodyEndIdx])
        let returnID = UInt16(truncatingIfNeeded: header.userRefCon)
        let event = try decodeClassicWireAppleEventBody(
            body,
            eventClass: header.eventClass,
            eventID: header.eventID,
            returnID: returnID
        )
        return (header: header, event: event)
    }

    /// Deserialize an incoming PPC message payload into an ``AppleEvent``, automatically supporting
    /// both authentic Classic Mac OS 7.6.1/8.1/9.2.2 (`HighLevelEventMsg` + Classic wire `'aevt'`)
    /// and Carbon/macOS `AEServer` (`'dle2'` / 136-byte `AEEventRecord`) payloads.
    public static func decodePPCAppleEventPayload(_ data: Data) throws -> AppleEvent {
        // 1. Carbon / macOS 'dle2' flattened descriptor envelope.
        if data.count >= 4, let prefix = AEFourCC(data: Data(data.prefix(4))), prefix == flattenedMagic {
            return try decodeAppleEvent(data)
        }
        // 2. Classic Mac OS HighLevelEventMsg (headerLength == 36 at +0x00, what == 23 at +0x08).
        if data.count >= HighLevelEventMsg.wireSize {
            let s = data.startIndex
            let headerLen = (UInt16(data[s]) << 8) | UInt16(data[s + 1])
            let what = (UInt16(data[s + 8]) << 8) | UInt16(data[s + 9])
            if headerLen == UInt16(HighLevelEventMsg.wireSize) && what == PPCConstants.highLevelEventWhat {
                return try decodeClassicPPCAppleEvent(data).event
            }
        }
        // 3. Fallback: 136-byte raw Carbon/OS X 'aevt' payload.
        return try decodeAppleEvent(data)
    }

    // MARK: - Public API (Raw Carbon/OS X 136-Byte 'aevt' Payload)

    /// Serialize an ``AppleEvent`` to its raw Classic Mac OS `'aevt'` binary payload
    /// (starting at offset `0x00`, without the 16-byte `'dle2'` wrapper).
    public static func encodeRawAppleEvent(_ event: AppleEvent) throws -> Data {
        try encodeAppleEventPayload(event, depth: 0)
    }

    /// Deserialize an ``AppleEvent`` from either a `'dle2'`-wrapped blob or a raw Classic
    /// `'aevt'` payload, automatically detecting the `'dle2'` prefix.
    public static func decodeAppleEvent(_ data: Data) throws -> AppleEvent {
        if data.count >= 4, let prefix = AEFourCC(data: Data(data.prefix(4))), prefix == flattenedMagic {
            let desc = try decodeFlattened(data)
            guard case .appleEvent(let event) = desc else {
                throw AEDescCodecError.invalidAppleEventFormat(
                    "Flattened descriptor type was \(desc.descriptorType.quotedDescription), expected 'aevt'"
                )
            }
            return event
        }
        return try decodeAppleEventPayload(BinaryCursor(data: data), depth: 0)
    }

    /// Encode a coerced `AERecord` payload (such as `'cmpd'` comparison descriptors, `'logi'`
    /// logical descriptors, or `'rang'` range descriptors per *Inside Macintosh: IAC*, Ch. 6
    /// and Mac OS 9.2.2 `PACK 8` `FUN_00002bd6`).
    ///
    /// Like `'obj '`, coerced `AERecord` descriptors omit the 16-byte top-level `'reco'` prefix
    /// and start directly with the 8-byte `[itemCount:BE32][0:BE32]` header followed by
    /// word-aligned keyed entries.
    public static func encodeCoercedRecordFields(_ fields: [AERecordField]) throws -> Data {
        try encodeRecordPayload(
            fields,
            containerType: AEConstants.typeAERecord,
            includeTopLevelHeader: false,
            depth: 1
        )
    }

    /// Decode a coerced `AERecord` payload (`'cmpd'`, `'logi'`, `'rang'`, etc.) encoded with the
    /// 8-byte `[itemCount:BE32][0:BE32]` header (`PACK 8` `FUN_00002bd6`).
    public static func decodeCoercedRecordFields(_ data: Data) throws -> [AERecordField] {
        try decodeRecordPayload(BinaryCursor(data: data), isTopLevel: false, allowTopLevelHeader: false, depth: 1)
    }

    // MARK: - Payload Encoding

    private static func encodePayload(_ desc: AEDesc, isTopLevel: Bool, depth: Int) throws -> Data {
        guard depth <= maxNestingDepth else {
            throw AEDescCodecError.nestingDepthExceeded(maxNestingDepth)
        }
        switch desc {
        case .null:
            return Data()
        case .boolean(let flag):
            return Data([flag ? 0x01 : 0x00])
        case .int16(let value):
            var d = Data(); appendBE16(&d, UInt16(bitPattern: value)); return d
        case .uint16(let value):
            var d = Data(); appendBE16(&d, value); return d
        case .int32(let value):
            var d = Data(); appendBE32(&d, UInt32(bitPattern: value)); return d
        case .uint32(let value):
            var d = Data(); appendBE32(&d, value); return d
        case .int64(let value):
            var d = Data(); appendBE64(&d, UInt64(bitPattern: value)); return d
        case .uint64(let value):
            var d = Data(); appendBE64(&d, value); return d
        case .float32(let value):
            var d = Data(); appendBE32(&d, value.bitPattern); return d
        case .float64(let value):
            var d = Data(); appendBE64(&d, value.bitPattern); return d
        case .text(let string):
            // Classic Mac OS 'TEXT' descriptors carry raw MacRoman bytes with no length prefix.
            // A "?" in place of a character would name another file, or change what a script wrote.
            guard let encoded = MacRomanCodec.encode(string) else {
                throw AEDescCodecError.unencodableText(
                    string.first { MacRomanCodec.encode(String($0)) == nil } ?? "?"
                )
            }
            return encoded
        case .unicodeText(let string):
            // 'utxt' on the wire is always big-endian UTF-16 code units (verified via AEFlattenDesc).
            var out = Data()
            out.reserveCapacity(string.utf16.count * 2)
            for unit in string.utf16 {
                appendBE16(&out, unit)
            }
            return out
        case .utf8Text(let string):
            return Data(string.utf8)
        case .type(let code), .enumerated(let code), .keyword(let code), .signature(let code):
            return code.data
        case .psn(let high, let low):
            var d = Data()
            appendBE32(&d, high)
            appendBE32(&d, low)
            return d
        case .alias(let bytes), .aete(let bytes), .raw(_, let bytes):
            return bytes
        case .list(let items):
            return try encodeListPayload(items, isTopLevel: isTopLevel, depth: depth + 1)
        case .record(let fields):
            return try encodeRecordPayload(
                fields,
                containerType: AEConstants.typeAERecord,
                includeTopLevelHeader: isTopLevel,
                depth: depth + 1
            )
        case .objectSpecifier(let spec):
            // Verified against AEFlattenDesc: 'obj ' omits the 16-byte top-level prefix
            // even at top level, starting directly with [itemCount:BE32][0:BE32].
            let fields: [AERecordField] = [
                AERecordField(keyword: AEConstants.keyAEDesiredClass, value: .type(spec.desiredClass)),
                AERecordField(keyword: AEConstants.keyAEContainer, value: spec.container),
                AERecordField(keyword: AEConstants.keyAEKeyForm, value: .enumerated(spec.keyForm)),
                AERecordField(keyword: AEConstants.keyAEKeyData, value: spec.keyData),
            ]
            return try encodeRecordPayload(
                fields,
                containerType: AEConstants.typeObjectSpecifier,
                includeTopLevelHeader: false,
                depth: depth + 1
            )
        case .appleEvent(let event):
            return try encodeAppleEventPayload(event, depth: depth + 1)
        }
    }

    /// Encode an `'list'` payload. Top-level lists emit the 24-byte header (`00*8 + BE32(24) +
    /// 'list' + BE32(count) + 00*4`); nested lists emit only the 8-byte header (`BE32(count) + 00*4`).
    private static func encodeListPayload(_ items: [AEDesc], isTopLevel: Bool, depth: Int) throws -> Data {
        var out = Data()
        if isTopLevel {
            // 0x00..0x07: 8 zero bytes
            out.append(contentsOf: repeatElement(UInt8(0), count: 8))
            // 0x08..0x0B: byte offset (24) to first entry
            appendBE32(&out, 24)
            // 0x0C..0x0F: 'list' container tag
            appendFourCC(&out, AEConstants.typeAEList)
        }
        // Item count + 4-byte reserved zero
        appendBE32(&out, UInt32(items.count))
        appendBE32(&out, 0)
        for item in items {
            let itemPayload = try encodePayload(item, isTopLevel: false, depth: depth)
            appendFourCC(&out, item.descriptorType)
            appendBE32(&out, UInt32(itemPayload.count))
            out.append(itemPayload)
            // Inside containers, odd-length payloads are padded with 1 zero byte to 2-byte alignment.
            if (itemPayload.count & 1) != 0 {
                out.append(0x00)
            }
        }
        return out
    }

    /// Encode a `'reco'` or `'obj '` keyed container payload.
    private static func encodeRecordPayload(
        _ fields: [AERecordField],
        containerType: AEFourCC,
        includeTopLevelHeader: Bool,
        depth: Int
    ) throws -> Data {
        var out = Data()
        if includeTopLevelHeader {
            out.append(contentsOf: repeatElement(UInt8(0), count: 8))
            appendBE32(&out, 24)
            appendFourCC(&out, containerType)
        }
        appendBE32(&out, UInt32(fields.count))
        appendBE32(&out, 0)
        for field in fields {
            try appendKeyedEntry(&out, field: field, depth: depth)
        }
        return out
    }

    /// Append a single `[keyword:4B][descType:4B][dataLen:BE32][data][even-pad]` entry.
    private static func appendKeyedEntry(_ out: inout Data, field: AERecordField, depth: Int) throws {
        let itemPayload = try encodePayload(field.value, isTopLevel: false, depth: depth)
        appendFourCC(&out, field.keyword)
        appendFourCC(&out, field.value.descriptorType)
        appendBE32(&out, UInt32(itemPayload.count))
        out.append(itemPayload)
        // Word-align odd-length values inside keyed containers.
        if (itemPayload.count & 1) != 0 {
            out.append(0x00)
        }
    }

    /// Encode an `'aevt'` Apple Event payload per the verified 136-byte (`0x88`) header layout.
    private static func encodeAppleEventPayload(_ event: AppleEvent, depth: Int) throws -> Data {
        // Ensure transaction ID is represented in the attribute list if non-zero and not already supplied.
        var effectiveAttrs = event.attributes
        if event.transactionID != AEConstants.anyTransactionID,
           !effectiveAttrs.contains(where: { $0.keyword == AEConstants.keyTransactionIDAttr }) {
            effectiveAttrs.insert(
                AERecordField(keyword: AEConstants.keyTransactionIDAttr, value: .int32(event.transactionID)),
                at: 0
            )
        }

        // Encode attribute section first so we know exact `paramOffset` (`0x88 + attrs.count + 4`).
        var attrBytes = Data()
        for attr in effectiveAttrs {
            try appendKeyedEntry(&attrBytes, field: attr, depth: depth + 1)
        }

        var paramBytes = Data()
        for param in event.parameters {
            try appendKeyedEntry(&paramBytes, field: param, depth: depth + 1)
        }

        // paramOffset points immediately AFTER the 4-byte ';;;;' separator sentinel.
        let paramOffset = UInt32(appleEventHeaderLength + attrBytes.count + 4)

        var out = Data()
        out.reserveCapacity(Int(paramOffset) + paramBytes.count)

        // 0x00..0x07: 8 bytes reserved (0)
        out.append(contentsOf: repeatElement(UInt8(0), count: 8))
        // 0x08..0x0B: paramOffset (BE32)
        appendBE32(&out, paramOffset)
        // 0x0C..0x0F: header kind = 0x00000004
        appendBE32(&out, appleEventHeaderKind)
        // 0x10..0x13: paramCount (BE32)
        appendBE32(&out, UInt32(event.parameters.count))
        // 0x14..0x1F: 12 bytes reserved (0)
        out.append(contentsOf: repeatElement(UInt8(0), count: 12))
        // 0x20..0x23: eventClass ('evcl')
        appendFourCC(&out, event.eventClass)
        // 0x24..0x27: eventID ('evid')
        appendFourCC(&out, event.eventID)
        // 0x28..0x2B: returnID ('rtid', low 16 bits in BE32)
        appendBE32(&out, UInt32(event.returnID))
        // 0x2C..0x7F: 84 bytes Classic internal/reserved fields (0)
        out.append(contentsOf: repeatElement(UInt8(0), count: 84))
        // 0x80..0x83: 'aevt' signature
        appendFourCC(&out, AEConstants.typeAppleEvent)
        // 0x84..0x87: wire version 0x00010001
        appendBE32(&out, appleEventWireVersion)
        // 0x88..: attributes
        out.append(attrBytes)
        // paramOffset - 4: ';;;;' sentinel separating attributes from parameters
        appendFourCC(&out, appleEventSeparator)
        // paramOffset..: parameters
        out.append(paramBytes)

        return out
    }

    // MARK: - Payload Decoding

    // Nested payloads are decoded in place through cursors over one shared buffer. Copying each
    // payload before decoding it would hold a full copy per nesting level.

    private static func decodePayload(
        type descType: AEFourCC,
        from payload: BinaryCursor,
        isTopLevel: Bool,
        depth: Int
    ) throws -> AEDesc {
        guard depth <= maxNestingDepth else {
            throw AEDescCodecError.nestingDepthExceeded(maxNestingDepth)
        }
        var cursor = payload

        switch descType {
        case AEConstants.typeNull:
            return .null
        case AEConstants.typeTrue:
            return .boolean(true)
        case AEConstants.typeFalse:
            return .boolean(false)
        case AEConstants.typeBoolean:
            let byte = try cursor.readUInt8(context: "'bool'")
            return .boolean(byte != 0)
        case AEConstants.typeSInt16:
            return .int16(Int16(bitPattern: try cursor.readBE16(context: "'shor'")))
        case AEConstants.typeUInt16:
            return .uint16(try cursor.readBE16(context: "'ushr'"))
        case AEConstants.typeSInt32:
            return .int32(Int32(bitPattern: try cursor.readBE32(context: "'long'")))
        case AEConstants.typeUInt32:
            return .uint32(try cursor.readBE32(context: "'magn'"))
        case AEConstants.typeSInt64:
            return .int64(Int64(bitPattern: try cursor.readBE64(context: "'comp'")))
        case AEConstants.typeUInt64:
            return .uint64(try cursor.readBE64(context: "'ucom'"))
        case AEConstants.typeIEEE32:
            return .float32(Float(bitPattern: try cursor.readBE32(context: "'sing'")))
        case AEConstants.typeIEEE64:
            return .float64(Double(bitPattern: try cursor.readBE64(context: "'doub'")))
        case AEConstants.typeChar:
            let data = payload.unreadData
            return .text(MacRomanCodec.decode(data) ?? String(decoding: data, as: UTF8.self))
        case AEConstants.typeUnicodeText:
            let byteCount = payload.remaining
            guard (byteCount & 1) == 0 else {
                throw AEDescCodecError.lengthMismatch(declared: byteCount, available: byteCount, context: "'utxt' odd byte length")
            }
            var units: [UInt16] = []
            units.reserveCapacity(byteCount / 2)
            while cursor.remaining >= 2 {
                units.append(try cursor.readBE16(context: "'utxt' code unit"))
            }
            return .unicodeText(String(decoding: units, as: UTF16.self))
        case AEConstants.typeUTF8Text:
            return .utf8Text(String(decoding: payload.unreadData, as: UTF8.self))
        case AEConstants.typeType:
            return .type(try cursor.readFourCC(context: "'type'"))
        case AEConstants.typeEnumerated:
            return .enumerated(try cursor.readFourCC(context: "'enum'"))
        case AEConstants.typeKeyword:
            return .keyword(try cursor.readFourCC(context: "'keyw'"))
        case AEConstants.typeApplSignature:
            return .signature(try cursor.readFourCC(context: "'sign'"))
        case AEConstants.typeProcessSerialNumber:
            let high = try cursor.readBE32(context: "'psn ' high")
            let low = try cursor.readBE32(context: "'psn ' low")
            return .psn(high: high, low: low)
        case AEConstants.typeAlias:
            return .alias(payload.unreadData)
        case AEConstants.typeAETE:
            return .aete(payload.unreadData)
        case AEConstants.typeAEList:
            return .list(try decodeListPayload(payload, isTopLevel: isTopLevel, depth: depth + 1))
        case AEConstants.typeAERecord:
            return .record(try decodeRecordPayload(payload, isTopLevel: isTopLevel, allowTopLevelHeader: true, depth: depth + 1))
        case AEConstants.typeObjectSpecifier:
            return .objectSpecifier(try decodeObjectSpecifierPayload(payload, depth: depth + 1))
        case AEConstants.typeAppleEvent:
            return .appleEvent(try decodeAppleEventPayload(payload, depth: depth + 1))
        default:
            return .raw(type: descType, data: payload.unreadData)
        }
    }

    private static func decodeListPayload(_ payload: BinaryCursor, isTopLevel: Bool, depth: Int) throws -> [AEDesc] {
        var cursor = payload
        if isTopLevel {
            // Top-level 'list' carries 16 extra header bytes (8B zero + BE32(24) + 'list').
            try cursor.skip(8, context: "top-level 'list' reserved")
            let firstItemOffset = try cursor.readLength(context: "top-level 'list' offset")
            _ = try cursor.readFourCC(context: "top-level 'list' tag")
            guard firstItemOffset >= 24 && firstItemOffset <= payload.remaining else {
                throw AEDescCodecError.lengthMismatch(
                    declared: firstItemOffset,
                    available: payload.remaining,
                    context: "top-level 'list' item offset"
                )
            }
        }
        let itemCount = try cursor.readBE32(context: "'list' itemCount")
        _ = try cursor.readBE32(context: "'list' reserved")
        // Minimum entry size is 8 bytes (type + length); reject impossible counts up front.
        guard UInt64(itemCount) * 8 <= UInt64(cursor.remaining) else {
            throw AEDescCodecError.invalidItemCount(itemCount)
        }

        var items: [AEDesc] = []
        items.reserveCapacity(Int(itemCount))
        for _ in 0..<itemCount {
            let itemType = try cursor.readFourCC(context: "'list' entry type")
            let itemLen = try cursor.readLength(context: "'list' entry length")
            let item = try cursor.readCursor(count: itemLen, context: "'list' entry payload")
            // Consume 1 alignment pad byte if the payload length is odd.
            if (itemLen & 1) != 0, cursor.remaining > 0 {
                try cursor.skip(1, context: "'list' entry pad")
            }
            items.append(try decodePayload(type: itemType, from: item, isTopLevel: false, depth: depth))
        }
        return items
    }

    private static func decodeRecordPayload(
        _ payload: BinaryCursor,
        isTopLevel: Bool,
        allowTopLevelHeader: Bool,
        depth: Int
    ) throws -> [AERecordField] {
        var cursor = payload
        if isTopLevel && allowTopLevelHeader {
            try cursor.skip(8, context: "top-level 'reco' reserved")
            let firstItemOffset = try cursor.readLength(context: "top-level 'reco' offset")
            _ = try cursor.readFourCC(context: "top-level 'reco' tag")
            guard firstItemOffset >= 24 && firstItemOffset <= payload.remaining else {
                throw AEDescCodecError.lengthMismatch(
                    declared: firstItemOffset,
                    available: payload.remaining,
                    context: "top-level 'reco' item offset"
                )
            }
        }
        let itemCount = try cursor.readBE32(context: "'reco' itemCount")
        _ = try cursor.readBE32(context: "'reco' reserved")
        // Minimum keyed entry size is 12 bytes (keyword + type + length).
        guard UInt64(itemCount) * 12 <= UInt64(cursor.remaining) else {
            throw AEDescCodecError.invalidItemCount(itemCount)
        }

        var fields: [AERecordField] = []
        fields.reserveCapacity(Int(itemCount))
        for _ in 0..<itemCount {
            fields.append(try decodeKeyedEntry(&cursor, depth: depth))
        }
        return fields
    }

    private static func decodeObjectSpecifierPayload(_ payload: BinaryCursor, depth: Int) throws -> AEObjectSpecifier {
        // Verified against AEFlattenDesc: 'obj ' starts directly with [count:BE32][0:BE32]
        // whether at top level or nested inside another container.
        let fields = try decodeRecordPayload(payload, isTopLevel: false, allowTopLevelHeader: false, depth: depth)
        guard let wantDesc = fields.first(where: { $0.keyword == AEConstants.keyAEDesiredClass })?.value,
              case .type(let desiredClass) = wantDesc else {
            throw AEDescCodecError.invalidObjectSpecifier("missing 'want' ('type') field")
        }
        guard let formDesc = fields.first(where: { $0.keyword == AEConstants.keyAEKeyForm })?.value else {
            throw AEDescCodecError.invalidObjectSpecifier("missing 'form' field")
        }
        let keyForm: AEFourCC
        switch formDesc {
        case .enumerated(let code), .type(let code):
            keyForm = code
        default:
            throw AEDescCodecError.invalidObjectSpecifier("'form' field was \(formDesc.descriptorType.quotedDescription), expected 'enum'")
        }
        let container = fields.first(where: { $0.keyword == AEConstants.keyAEContainer })?.value ?? .null
        let keyData = fields.first(where: { $0.keyword == AEConstants.keyAEKeyData })?.value ?? .null
        return AEObjectSpecifier(
            desiredClass: desiredClass,
            container: container,
            keyForm: keyForm,
            keyData: keyData
        )
    }

    private static func decodeKeyedEntry(_ cursor: inout BinaryCursor, depth: Int) throws -> AERecordField {
        let keyword = try cursor.readFourCC(context: "entry keyword")
        let itemType = try cursor.readFourCC(context: "entry descType")
        let itemLen = try cursor.readLength(context: "entry dataLen")
        let item = try cursor.readCursor(count: itemLen, context: "entry payload \(keyword.quotedDescription)")
        if (itemLen & 1) != 0, cursor.remaining > 0 {
            try cursor.skip(1, context: "entry pad \(keyword.quotedDescription)")
        }
        let value = try decodePayload(type: itemType, from: item, isTopLevel: false, depth: depth)
        return AERecordField(keyword: keyword, value: value)
    }

    private static func decodeAppleEventPayload(_ payload: BinaryCursor, depth: Int) throws -> AppleEvent {
        // Minimum valid 'aevt' payload is the 136-byte (0x88) header + 4-byte ';;;;' separator.
        let byteCount = payload.remaining
        guard byteCount >= appleEventHeaderLength + 4 else {
            throw AEDescCodecError.truncated(
                expected: appleEventHeaderLength + 4,
                available: byteCount,
                context: "'aevt' header + separator"
            )
        }
        var cursor = payload
        // 0x00..0x07: reserved
        try cursor.skip(8, context: "'aevt' reserved0")
        // 0x08..0x0B: paramOffset (points immediately after ';;;;')
        let paramOffset = try cursor.readLength(context: "'aevt' paramOffset")
        // 0x0C..0x0F: header kind (0x00000004)
        _ = try cursor.readBE32(context: "'aevt' kind")
        // 0x10..0x13: paramCount
        let paramCount = try cursor.readBE32(context: "'aevt' paramCount")
        // 0x14..0x1F: reserved
        try cursor.skip(12, context: "'aevt' reserved1")
        // 0x20..0x23: eventClass
        let eventClass = try cursor.readFourCC(context: "'aevt' eventClass")
        // 0x24..0x27: eventID
        let eventID = try cursor.readFourCC(context: "'aevt' eventID")
        // 0x28..0x2B: returnID (low 16 bits)
        let returnIDRaw = try cursor.readBE32(context: "'aevt' returnID")
        let returnID = UInt16(truncatingIfNeeded: returnIDRaw)
        // 0x2C..0x7F: 84 bytes Classic internal/reserved
        try cursor.skip(84, context: "'aevt' reserved2")
        // 0x80..0x83: 'aevt' signature
        let signature = try cursor.readFourCC(context: "'aevt' signature")
        guard signature == AEConstants.typeAppleEvent else {
            throw AEDescCodecError.invalidAppleEventFormat(
                "signature at +0x80 was \(signature.quotedDescription), expected 'aevt'"
            )
        }
        // 0x84..0x87: wire version (0x00010001)
        let version = try cursor.readBE32(context: "'aevt' version")
        guard version == appleEventWireVersion else {
            throw AEDescCodecError.invalidAppleEventFormat(
                "unsupported wire version 0x\(String(version, radix: 16))"
            )
        }

        // Validate paramOffset lies within [0x8C, data.count].
        guard paramOffset >= appleEventHeaderLength + 4, paramOffset <= byteCount else {
            throw AEDescCodecError.invalidAppleEventFormat(
                "paramOffset \(paramOffset) out of bounds for payload size \(byteCount)"
            )
        }

        // Read attribute entries until the 4-byte ';;;;' sentinel at (paramOffset - 4).
        let attrEndOffset = paramOffset - 4
        var attributes: [AERecordField] = []
        while cursor.offset < attrEndOffset {
            attributes.append(try decodeKeyedEntry(&cursor, depth: depth + 1))
        }
        guard cursor.offset == attrEndOffset else {
            throw AEDescCodecError.invalidAppleEventFormat(
                "attribute entries overran ';;;;' sentinel (cursor \(cursor.offset) != \(attrEndOffset))"
            )
        }
        let sentinel = try cursor.readFourCC(context: "'aevt' separator")
        guard sentinel == appleEventSeparator else {
            throw AEDescCodecError.invalidAppleEventFormat(
                "expected ';;;;' separator at offset \(attrEndOffset), found \(sentinel.quotedDescription)"
            )
        }

        // Validate parameter count against remaining bytes (12 bytes minimum per entry).
        guard UInt64(paramCount) * 12 <= UInt64(cursor.remaining) else {
            throw AEDescCodecError.invalidItemCount(paramCount)
        }
        var parameters: [AERecordField] = []
        parameters.reserveCapacity(Int(paramCount))
        for _ in 0..<paramCount {
            parameters.append(try decodeKeyedEntry(&cursor, depth: depth + 1))
        }

        // Extract transactionID from attributes if present.
        var transactionID = AEConstants.anyTransactionID
        if let tranAttr = attributes.first(where: { $0.keyword == AEConstants.keyTransactionIDAttr })?.value,
           case .int32(let tid) = tranAttr {
            transactionID = tid
        }

        return AppleEvent(
            eventClass: eventClass,
            eventID: eventID,
            returnID: returnID,
            transactionID: transactionID,
            attributes: attributes,
            parameters: parameters
        )
    }

    // MARK: - Big-Endian Primitive Helpers

    internal static func appendFourCC(_ data: inout Data, _ code: AEFourCC) {
        appendBE32(&data, code.rawValue)
    }

    internal static func appendBE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    internal static func appendBE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    internal static func appendBE64(_ data: inout Data, _ value: UInt64) {
        data.append(UInt8((value >> 56) & 0xFF))
        data.append(UInt8((value >> 48) & 0xFF))
        data.append(UInt8((value >> 40) & 0xFF))
        data.append(UInt8((value >> 32) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}

/// Bounds-checked big-endian byte cursor shared across `AEDescCodec`, `AETEDecoder`, and `PPCWire`.
internal struct BinaryCursor {
    /// The buffer, shared with the cursors made by ``readCursor(count:context:)``.
    private let bytes: [UInt8]
    /// The part of `bytes` this cursor covers.
    private let start: Int
    private let end: Int
    /// Index in `bytes` of the next byte to read.
    private var position: Int

    /// Current 0-based byte offset from the start of the covered part.
    var offset: Int { position - start }

    init(data: Data) {
        self.init(bytes: Array(data), start: 0, end: data.count)
    }

    private init(bytes: [UInt8], start: Int, end: Int) {
        self.bytes = bytes
        self.start = start
        self.end = end
        self.position = start
    }

    /// Number of unread bytes remaining.
    var remaining: Int {
        end - position
    }

    /// A copy of the unread bytes, without reading them.
    var unreadData: Data {
        Data(bytes[position..<end])
    }

    /// Reads `count` bytes as a cursor of their own that shares the buffer.
    mutating func readCursor(count: Int, context: String) throws -> BinaryCursor {
        let first = position
        try skip(count, context: context)
        return BinaryCursor(bytes: bytes, start: first, end: position)
    }

    mutating func skip(_ count: Int, context: String) throws {
        guard count >= 0, count <= remaining else {
            throw AEDescCodecError.truncated(expected: count, available: remaining, context: context)
        }
        position += count
    }

    /// Align `offset` up to the next even 2-byte word boundary (`align word;` in Rez templates).
    mutating func alignWord() {
        if (offset & 1) != 0, position < end {
            position += 1
        }
    }

    mutating func readUInt8(context: String) throws -> UInt8 {
        guard remaining >= 1 else {
            throw AEDescCodecError.truncated(expected: 1, available: remaining, context: context)
        }
        let v = bytes[position]
        position += 1
        return v
    }

    mutating func readBE16(context: String) throws -> UInt16 {
        guard remaining >= 2 else {
            throw AEDescCodecError.truncated(expected: 2, available: remaining, context: context)
        }
        let v = (UInt16(bytes[position]) << 8) | UInt16(bytes[position + 1])
        position += 2
        return v
    }

    mutating func readBE32(context: String) throws -> UInt32 {
        guard remaining >= 4 else {
            throw AEDescCodecError.truncated(expected: 4, available: remaining, context: context)
        }
        let v = (UInt32(bytes[position]) << 24)
            | (UInt32(bytes[position + 1]) << 16)
            | (UInt32(bytes[position + 2]) << 8)
            | UInt32(bytes[position + 3])
        position += 4
        return v
    }

    /// Reads a 32-bit length or offset. On a 32-bit platform (wasm32), one that does not fit becomes `Int.max`:
    /// larger than any buffer, so the caller's bounds check refuses it.
    mutating func readLength(context: String) throws -> Int {
        Int(clamping: try readBE32(context: context))
    }

    mutating func readBE64(context: String) throws -> UInt64 {
        guard remaining >= 8 else {
            throw AEDescCodecError.truncated(expected: 8, available: remaining, context: context)
        }
        var v: UInt64 = 0
        for i in 0..<8 {
            v = (v << 8) | UInt64(bytes[position + i])
        }
        position += 8
        return v
    }

    mutating func readFourCC(context: String) throws -> AEFourCC {
        AEFourCC(rawValue: try readBE32(context: context))
    }

    /// Peek the next 4 bytes as an ``AEFourCC`` without advancing `offset`.
    func peekFourCC(context: String) throws -> AEFourCC {
        guard remaining >= 4 else {
            throw AEDescCodecError.truncated(expected: 4, available: remaining, context: context)
        }
        let v = (UInt32(bytes[position]) << 24)
            | (UInt32(bytes[position + 1]) << 16)
            | (UInt32(bytes[position + 2]) << 8)
            | UInt32(bytes[position + 3])
        return AEFourCC(rawValue: v)
    }

    mutating func readData(count: Int, context: String) throws -> Data {
        guard count >= 0, count <= remaining else {
            throw AEDescCodecError.truncated(expected: count, available: remaining, context: context)
        }
        let slice = Data(bytes[position..<(position + count)])
        position += count
        return slice
    }

    /// Read a Classic Mac OS length-prefixed MacRoman Pascal string (`pstring`: 1-byte length + `L` bytes).
    mutating func readPascalString(context: String) throws -> String {
        let length = Int(try readUInt8(context: "\(context) length"))
        let raw = try readData(count: length, context: "\(context) body")
        return MacRomanCodec.decode(raw) ?? String(decoding: raw, as: UTF8.self)
    }
}
