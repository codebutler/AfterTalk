// PPCWire.swift
// PPCToolbox
//
// Wire codecs, data structures, COBS-ZPE framing, and authentication primitives
// for Apple's Program-to-Program Communications (PPC) Toolbox over ADSP and
// Mac OS 9 Remote Apple Events over TCP/IP (`eppc://`, port 3031).
//
// Authoritative references:
// - *Inside Macintosh: Interapplication Communication* (1993), Chapter 11
//   ("Program-to-Program Communications Toolbox", pp. 11-1–11-78):
//   `PPCPortRec` (72 B), `PortInfoRec` (74 B), `LocationNameRec` (104 B),
//   `IPCListPorts`, `PPCStart`, `PPCWrite`, `PPCRead`, `PPCEnd`.
// - *Inside Macintosh: Macintosh Toolbox Essentials* (1992), Chapter 2
//   ("Event Manager", pp. 2-70–2-78): `HighLevelEventMsg` (36 B), `EventRecord`,
//   `kHighLevelEvent = 23`, posting options (`nAttnMsg`, `nReturnReceipt`).
// - Apple `AEServer` (`CoreServices/.../AE.framework/Support/AEServer`) verified
//   wire protocol for `'PPCT'` TCP port 3031: 12-byte version handshake, Stuart
//   Cheshire's COBS-ZPE (`0x00`-terminated) framing, `'LPRT'`/`'SREQ'`/`'ACNT'`/
//   `'ARSP'`/`'ASEC'`/`'SAPT'`/`'SREJ'`/`'UREJ'` messages, PBKDF2-HMAC-SHA1 + DES
//   challenge-response, and chained 20-byte HMAC-SHA1 integrity trailer.
// - RFC 3174 (SHA-1), RFC 2104 (HMAC), RFC 2898 (PBKDF2).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import Utilities

// MARK: - Constants & Errors

/// Wire constants for Classic Mac OS PPC Toolbox over ADSP and Mac OS 9 `eppc://` (TCP 3031).
public enum PPCConstants {
    /// NBP entity type registered by Classic Mac OS Program Linking (`*Inside Macintosh: IAC*, Ch. 11`).
    public static let nbpType = "PPCToolBox"
    /// Default TCP port for Mac OS 9 / macOS Remote Apple Events (`eppc://`).
    public static let defaultEPPCPort: UInt16 = 3031

    /// 4-byte `eppc://` TCP handshake magic (`'PPCT'` = `50 50 43 54`).
    public static let protocolMagic: AEFourCC = "PPCT"
    /// `eppc://` protocol version 0 (Mac OS 9 compatible: PBKDF2-DES auth + chained HMAC-SHA1).
    public static let eppcVersion0: UInt32 = 0
    /// `eppc://` protocol version 1 (macOS TLS-encrypted session).
    public static let eppcVersion1: UInt32 = 1

    /// Opcode: `IPCListPorts` request (`'LPRT'`, min 114 bytes).
    public static let opcodeListPorts: AEFourCC = "LPRT"
    /// Opcode: `PPCStart` session start request (`'SREQ'`, min 290 bytes).
    public static let opcodeSessionRequest: AEFourCC = "SREQ"
    /// Opcode: Auth Continue challenge from responder (`'ACNT'`, 12 bytes).
    public static let opcodeAuthContinue: AEFourCC = "ACNT"
    /// Opcode: DES challenge response from client (`'ARSP'`, 12 bytes).
    public static let opcodeAuthResponse: AEFourCC = "ARSP"
    /// Opcode: TLS plaintext auth response (`'ASEC'`).
    public static let opcodeAuthSecure: AEFourCC = "ASEC"
    /// Opcode: Session Accepted (`'SAPT'` + `BE32 0`, 8 bytes).
    public static let opcodeSessionAccept: AEFourCC = "SAPT"
    /// Opcode: Session Rejected (`'SREJ'` + `BE32 reason`, 8 bytes).
    public static let opcodeSessionReject: AEFourCC = "SREJ"
    /// Opcode: User / Auth Rejected (`'UREJ'` + `BE32 reason`, 8 bytes).
    public static let opcodeUserReject: AEFourCC = "UREJ"
    /// Opcode: `PPCWrite` / `PPCRead` typed data block over ADSP (`'PBLK'`).
    public static let opcodeDataBlock: AEFourCC = "PBLK"
    /// Opcode: `PPCEnd` graceful session termination (`'PEND'`, 8 bytes).
    public static let opcodeSessionEnd: AEFourCC = "PEND"

    /// Default `blockCreator` and `blockType` used by Apple Event Manager over PPC
    /// (*Inside Macintosh: IAC*, Ch. 11 & *Macintosh Toolbox Essentials*, Ch. 2).
    public static let appleEventBlockCreator: AEFourCC = "aevt"
    public static let appleEventBlockType: AEFourCC = "aevt"

    /// ADSP Attention code (`0x0001`) signaling out-of-band `PPCEnd` / session abort.
    public static let attentionEndSession: UInt16 = 0x0001

    /// `HighLevelEventMsg` `what` field value (`kHighLevelEvent = 23`, *Macintosh Toolbox Essentials* p. 2-71).
    public static let highLevelEventWhat: UInt16 = 23
}

/// Errors returned by PPC Toolbox wire codecs, authentication, and sessions.
public enum PPCError: Error, Equatable, Sendable, LocalizedError {
    /// Incoming PPC frame or structure was shorter than required.
    case truncated(expected: Int, available: Int, context: String)
    /// Unexpected opcode or wire framing error.
    case protocolError(String)
    /// COBS-ZPE frame contained an invalid control code (`0xD1`, `0xD2`, `0xFF`) or truncated run.
    case invalidCOBSFrame(String)
    /// Remote `PPCToolBox` host rejected the session (`'SREJ'`, e.g. target app not running or not linkable).
    case sessionRejected(code: UInt32)
    /// Remote `PPCToolBox` host rejected authentication (`'UREJ'`: `3` = user not permitted, `4` = bad password).
    case authenticationRejected(code: UInt32)
    /// Remote host requires Users & Groups authentication (`authRequired == true`) but Guest was requested.
    case authenticationRequired
    /// HMAC-SHA1 verification failed on an `eppc://` v0 frame.
    case integrityCheckFailed
    /// Remote Apple Event reply carried a non-zero `'errn'` error number.
    case appleEventError(code: Int32, message: String?)
    /// Remote peer closed the ADSP/TCP session unexpectedly.
    case sessionClosed
    /// Operation exceeded its timeout.
    case timedOut
    /// Invalid `eppc://` URL syntax.
    case invalidEPPCURL(String)

    public var errorDescription: String? {
        switch self {
        case .truncated(let expected, let available, let context):
            return "Truncated PPC message (\(context)): expected \(expected) bytes, got \(available)"
        case .protocolError(let detail):
            return "PPC protocol error: \(detail)"
        case .invalidCOBSFrame(let detail):
            return "Invalid COBS-ZPE frame: \(detail)"
        case .sessionRejected(let code):
            return "PPC session rejected by remote host (code \(code))"
        case .authenticationRejected(let code):
            if code == 3 {
                return "Program Linking user is not permitted to link to this application (code 3)"
            } else if code == 4 {
                return "Program Linking authentication failed: incorrect password (code 4)"
            }
            return "Program Linking authentication rejected (code \(code))"
        case .authenticationRequired:
            return "Remote application requires Users & Groups authentication"
        case .integrityCheckFailed:
            return "EPPC HMAC-SHA1 message integrity check failed"
        case .appleEventError(let code, let message):
            if let message, !message.isEmpty {
                return "Apple Event error \(code): \(message)"
            }
            return "Apple Event error \(code)"
        case .sessionClosed:
            return "PPC session closed by remote peer"
        case .timedOut:
            return "PPC operation timed out"
        case .invalidEPPCURL(let detail):
            return "Invalid eppc:// URL: \(detail)"
        }
    }
}

// MARK: - Classic Mac OS PPC Toolbox Structures (Inside Macintosh: IAC, Ch. 11)

/// Port kind discriminant (`PPCPortKinds`, *Inside Macintosh: IAC*, Ch. 11 p. 11-48; `PPCToolbox.h`).
public enum PPCPortKind: Equatable, Sendable {
    /// `ppcByCreatorAndType = 1`: 4-byte creator + 4-byte type (e.g. Finder = `'MACS'` / `'ep01'`).
    case creatorAndType(creator: AEFourCC, type: AEFourCC)
    /// `ppcByString = 2`: `Str32` port type string (e.g. `"ep01"` or macOS `"uid=501 pid=123"`).
    case string(String)
    /// macOS `AEServer` extension (`3`): 32-bit process ID (`BE32`).
    case pid(UInt32)
    /// macOS `AEServer` extension (`4`): 32-bit opaque token (`BE32`).
    case token(UInt32)
    /// `ppcByInvalidType = 0` or unknown selector with raw 34-byte union payload.
    case raw(selector: UInt16, data: Data)

    /// 16-bit big-endian `portKindSelector` written at offset `0x24` of `PPCPortRec`.
    public var selector: UInt16 {
        switch self {
        case .creatorAndType: return 1
        case .string: return 2
        case .pid: return 3
        case .token: return 4
        case .raw(let sel, _): return sel
        }
    }

    /// Human-readable summary of the port's creator/type or string identifier.
    public var summary: String {
        switch self {
        case .creatorAndType(let creator, let type):
            return "\(creator.quotedDescription)/\(type.quotedDescription)"
        case .string(let s):
            return s.isEmpty ? "(any)" : s
        case .pid(let pid):
            return "pid=\(pid)"
        case .token(let tok):
            return "token=0x\(String(tok, radix: 16))"
        case .raw(let sel, _):
            return "kind(\(sel))"
        }
    }

    /// Application creator FourCC when `portKindSelector == 1`, or `nil` otherwise.
    public var creatorCode: AEFourCC? {
        if case .creatorAndType(let creator, _) = self { return creator }
        return nil
    }
}

/// Classic Mac OS `PPCPortRec` (72 bytes / `0x48`, 68k 2-byte aligned; *Inside Macintosh: IAC*,
/// Ch. 11 p. 11-48; `PPCToolbox.h`).
///
/// Wire layout (72 bytes):
/// - `0x00..0x01`: `nameScript` (`ScriptCode`, `BE16`, `0` = `smRoman`)
/// - `0x02..0x23`: `name` (`Str32`: 1-byte length `0...32` + up to 32 MacRoman bytes + 1 pad = 34 bytes)
/// - `0x24..0x25`: `portKindSelector` (`BE16`: `1`=creator+type, `2`=string, `3`=pid, `4`=token)
/// - `0x26..0x47`: `u` (34-byte union: `creator(4B)+type(4B)+26B pad`, or `Str32`, or `BE32+30B pad`)
public struct PPCPortRec: Equatable, Sendable {
    /// Fixed wire size of `PPCPortRec` (`0x48` = 72 bytes).
    public static let wireSize = 72

    /// Script Manager script code for `name` (`0` = `smRoman`).
    public let nameScript: Int16
    /// Application or port name (`<= 32` MacRoman bytes; `"="` acts as wildcard in `IPCListPorts`).
    public let name: String
    /// Port type union (`creatorAndType`, `string`, `pid`, or `token`).
    public let kind: PPCPortKind

    /// Create a `PPCPortRec`.
    public init(name: String, kind: PPCPortKind = .string("="), nameScript: Int16 = 0) {
        self.nameScript = nameScript
        self.name = name
        self.kind = kind
    }

    /// Wildcard match template (`name = "="`, `portTypeStr = "="`) for `IPCListPorts`
    /// (*Inside Macintosh: IAC*, Ch. 11 p. 11-26).
    public static let matchAll = PPCPortRec(name: "=", kind: .string("="), nameScript: 0)

    /// Encode this `PPCPortRec` into exactly 72 big-endian bytes.
    public func encode() -> Data {
        var out = Data()
        out.reserveCapacity(Self.wireSize)
        // 0x00..0x01: nameScript (BE16)
        AEDescCodec.appendBE16(&out, UInt16(bitPattern: nameScript))
        // 0x02..0x23: name (Str32 padded to 34 bytes)
        appendStr32Padded(&out, name)
        // 0x24..0x25: portKindSelector (BE16)
        AEDescCodec.appendBE16(&out, kind.selector)
        // 0x26..0x47: 34-byte union
        switch kind {
        case .creatorAndType(let creator, let type):
            AEDescCodec.appendFourCC(&out, creator)
            AEDescCodec.appendFourCC(&out, type)
            out.append(contentsOf: repeatElement(UInt8(0), count: 26))
        case .string(let s):
            appendStr32Padded(&out, s)
        case .pid(let pid):
            AEDescCodec.appendBE32(&out, pid)
            out.append(contentsOf: repeatElement(UInt8(0), count: 30))
        case .token(let tok):
            AEDescCodec.appendBE32(&out, tok)
            out.append(contentsOf: repeatElement(UInt8(0), count: 30))
        case .raw(_, let rawData):
            let clipped = rawData.prefix(34)
            out.append(clipped)
            if clipped.count < 34 {
                out.append(contentsOf: repeatElement(UInt8(0), count: 34 - clipped.count))
            }
        }
        return out
    }

    /// Decode a 72-byte `PPCPortRec` from `data`.
    public static func decode(_ data: Data) throws -> PPCPortRec {
        guard data.count >= wireSize else {
            throw PPCError.truncated(expected: wireSize, available: data.count, context: "PPCPortRec")
        }
        var cursor = BinaryCursor(data: data)
        let script = Int16(bitPattern: try cursor.readBE16(context: "PPCPortRec.nameScript"))
        let name = try readStr32Padded(&cursor, context: "PPCPortRec.name")
        let selector = try cursor.readBE16(context: "PPCPortRec.portKindSelector")
        let unionBytes = try cursor.readData(count: 34, context: "PPCPortRec.u")

        let kind: PPCPortKind
        switch selector {
        case 1:
            var uCur = BinaryCursor(data: unionBytes)
            let creator = try uCur.readFourCC(context: "PPCPortRec.creator")
            let type = try uCur.readFourCC(context: "PPCPortRec.type")
            kind = .creatorAndType(creator: creator, type: type)
        case 2:
            var uCur = BinaryCursor(data: unionBytes)
            let str = try readStr32Padded(&uCur, context: "PPCPortRec.portTypeStr")
            kind = .string(str)
        case 3:
            var uCur = BinaryCursor(data: unionBytes)
            kind = .pid(try uCur.readBE32(context: "PPCPortRec.pid"))
        case 4:
            var uCur = BinaryCursor(data: unionBytes)
            kind = .token(try uCur.readBE32(context: "PPCPortRec.token"))
        default:
            kind = .raw(selector: selector, data: unionBytes)
        }
        return PPCPortRec(name: name, kind: kind, nameScript: script)
    }

    /// Check whether this port matches an `IPCListPorts` filter template (supports `"="` wildcard).
    public func matches(template: PPCPortRec) -> Bool {
        if template.name != "=" && template.name.lowercased() != name.lowercased() {
            return false
        }
        switch template.kind {
        case .string(let s) where s == "=" || s.isEmpty:
            return true
        case .string(let s):
            if case .string(let mine) = kind {
                return mine.lowercased() == s.lowercased()
            }
            return false
        case .creatorAndType(let tCreator, let tType):
            if case .creatorAndType(let mCreator, let mType) = kind {
                let creatorOK = (tCreator == "****" || tCreator == mCreator)
                let typeOK = (tType == "****" || tType == mType)
                return creatorOK && typeOK
            }
            return false
        default:
            return template.kind == kind
        }
    }
}

/// Classic Mac OS `PortInfoRec` (74 bytes / `0x4A`, *Inside Macintosh: IAC*, Ch. 11 p. 11-50):
/// returned in arrays by `IPCListPorts` (`'LPRT'`).
///
/// Wire layout (74 bytes):
/// - `0x00`: `filler1` (`UInt8`, `0x00`)
/// - `0x01`: `authRequired` (`Boolean`: `0` = guest allowed, `1` = Users & Groups auth required)
/// - `0x02..0x49`: `port` (`PPCPortRec`, 72 bytes)
public struct PortInfoRec: Equatable, Sendable, Identifiable {
    /// Fixed wire size of `PortInfoRec` (`0x4A` = 74 bytes).
    public static let wireSize = 74

    /// True if the target Mac requires Users & Groups credentials to start a session with this port.
    public let authRequired: Bool
    /// The advertised PPC port record (name, script, creator/type or string).
    public let port: PPCPortRec

    public var id: String {
        "\(port.name)|\(port.kind.summary)|\(authRequired ? 1 : 0)"
    }

    public init(authRequired: Bool, port: PPCPortRec) {
        self.authRequired = authRequired
        self.port = port
    }

    /// Encode this `PortInfoRec` into exactly 74 bytes.
    public func encode() -> Data {
        var out = Data()
        out.reserveCapacity(Self.wireSize)
        out.append(0x00) // filler1
        out.append(authRequired ? 0x01 : 0x00) // authRequired
        out.append(port.encode()) // 72B PPCPortRec
        return out
    }

    /// Decode a 74-byte `PortInfoRec`.
    public static func decode(_ data: Data) throws -> PortInfoRec {
        guard data.count >= wireSize else {
            throw PPCError.truncated(expected: wireSize, available: data.count, context: "PortInfoRec")
        }
        let s = data.startIndex
        let authRequired = data[s + 1] != 0
        let port = try PPCPortRec.decode(Data(data[(s + 2)..<(s + wireSize)]))
        return PortInfoRec(authRequired: authRequired, port: port)
    }
}

/// Classic Mac OS `LocationNameRec` (104 bytes / `0x68`, 68k 2-byte aligned;
/// *Inside Macintosh: IAC*, Ch. 11 p. 11-49; `PPCToolbox.h`).
///
/// Wire layout (104 bytes):
/// - `0x00..0x01`: `locationKindSelector` (`BE16`: `0`=`ppcNoLocation`, `1`=`ppcNBPLocation`, `2`=`ppcNBPTypeLocation`)
/// - `0x02..0x23`: `objStr` (`Str32`, 34 bytes)
/// - `0x24..0x45`: `typeStr` (`Str32`, 34 bytes)
/// - `0x46..0x67`: `zoneStr` (`Str32`, 34 bytes)
public struct LocationNameRec: Equatable, Sendable {
    /// Fixed wire size of `LocationNameRec` (`0x68` = 104 bytes).
    public static let wireSize = 104

    public let kindSelector: UInt16
    public let object: String
    public let type: String
    public let zone: String

    public init(
        kindSelector: UInt16 = 1,
        object: String = "AfterTalk",
        type: String = PPCConstants.nbpType,
        zone: String = "*"
    ) {
        self.kindSelector = kindSelector
        self.object = object
        self.type = type
        self.zone = zone
    }

    /// Encode this `LocationNameRec` into exactly 104 big-endian bytes.
    public func encode() -> Data {
        var out = Data()
        out.reserveCapacity(Self.wireSize)
        AEDescCodec.appendBE16(&out, kindSelector)
        appendStr32Padded(&out, object)
        appendStr32Padded(&out, type)
        appendStr32Padded(&out, zone)
        return out
    }

    /// Decode a 104-byte `LocationNameRec`.
    public static func decode(_ data: Data) throws -> LocationNameRec {
        guard data.count >= wireSize else {
            throw PPCError.truncated(expected: wireSize, available: data.count, context: "LocationNameRec")
        }
        var cursor = BinaryCursor(data: data)
        let selector = try cursor.readBE16(context: "LocationNameRec.selector")
        let obj = try readStr32Padded(&cursor, context: "LocationNameRec.objStr")
        let type = try readStr32Padded(&cursor, context: "LocationNameRec.typeStr")
        let zone = try readStr32Padded(&cursor, context: "LocationNameRec.zoneStr")
        return LocationNameRec(kindSelector: selector, object: obj, type: type, zone: zone)
    }
}

/// Classic Mac OS `HighLevelEventMsg` (36 bytes / `0x24`, *Inside Macintosh: Macintosh
/// Toolbox Essentials*, Ch. 2 p. 2-71), carrying the `EventRecord` header (`what = 23`,
/// `message = eventClass`, `where = eventID`) alongside `userRefCon`, `postingOptions`,
/// and `msgLength`.
public struct HighLevelEventMsg: Equatable, Sendable {
    /// Fixed wire header size (`0x24` = 36 bytes).
    public static let wireSize = 36

    public let version: UInt16
    public let eventClass: AEFourCC
    public let eventID: AEFourCC
    public let when: UInt32
    public let modifiers: UInt16
    public let userRefCon: UInt32
    public let postingOptions: UInt32
    public let messageLength: UInt32

    public init(
        eventClass: AEFourCC,
        eventID: AEFourCC,
        when: UInt32 = 0,
        modifiers: UInt16 = 0,
        userRefCon: UInt32 = 0,
        postingOptions: UInt32 = 0,
        messageLength: UInt32 = 0,
        version: UInt16 = 1
    ) {
        self.version = version
        self.eventClass = eventClass
        self.eventID = eventID
        self.when = when
        self.modifiers = modifiers
        self.userRefCon = userRefCon
        self.postingOptions = postingOptions
        self.messageLength = messageLength
    }

    /// Encode this `HighLevelEventMsg` into 36 big-endian bytes (*Macintosh Toolbox Essentials* p. 2-71).
    public func encode() -> Data {
        var out = Data()
        out.reserveCapacity(Self.wireSize)
        // 0x00..0x01: HighLevelEventMsgHeaderLength (36)
        AEDescCodec.appendBE16(&out, UInt16(Self.wireSize))
        // 0x02..0x03: version (1)
        AEDescCodec.appendBE16(&out, version)
        // 0x04..0x07: reserved1 (0)
        AEDescCodec.appendBE32(&out, 0)
        // 0x08..0x17: EventRecord (16B): what=23, message=eventClass, when, where=eventID, modifiers
        AEDescCodec.appendBE16(&out, PPCConstants.highLevelEventWhat)
        AEDescCodec.appendFourCC(&out, eventClass)
        AEDescCodec.appendBE32(&out, when)
        AEDescCodec.appendFourCC(&out, eventID)
        AEDescCodec.appendBE16(&out, modifiers)
        // 0x18..0x1B: userRefCon
        AEDescCodec.appendBE32(&out, userRefCon)
        // 0x1C..0x1F: postingOptions
        AEDescCodec.appendBE32(&out, postingOptions)
        // 0x20..0x23: msgLength
        AEDescCodec.appendBE32(&out, messageLength)
        return out
    }

    /// Decode a 36-byte `HighLevelEventMsg`.
    public static func decode(_ data: Data) throws -> HighLevelEventMsg {
        guard data.count >= wireSize else {
            throw PPCError.truncated(expected: wireSize, available: data.count, context: "HighLevelEventMsg")
        }
        var cursor = BinaryCursor(data: data)
        _ = try cursor.readBE16(context: "HighLevelEventMsg.headerLength")
        let version = try cursor.readBE16(context: "HighLevelEventMsg.version")
        _ = try cursor.readBE32(context: "HighLevelEventMsg.reserved1")
        _ = try cursor.readBE16(context: "HighLevelEventMsg.what")
        let eventClass = try cursor.readFourCC(context: "HighLevelEventMsg.eventClass")
        let when = try cursor.readBE32(context: "HighLevelEventMsg.when")
        let eventID = try cursor.readFourCC(context: "HighLevelEventMsg.eventID")
        let modifiers = try cursor.readBE16(context: "HighLevelEventMsg.modifiers")
        let userRefCon = try cursor.readBE32(context: "HighLevelEventMsg.userRefCon")
        let postingOptions = try cursor.readBE32(context: "HighLevelEventMsg.postingOptions")
        let msgLen = try cursor.readBE32(context: "HighLevelEventMsg.msgLength")
        return HighLevelEventMsg(
            eventClass: eventClass,
            eventID: eventID,
            when: when,
            modifiers: modifiers,
            userRefCon: userRefCon,
            postingOptions: postingOptions,
            messageLength: msgLen,
            version: version
        )
    }
}

// MARK: - PPC Typed Message Block (PPCWrite / PPCRead)

/// A typed message block transmitted via `PPCWrite` and received via `PPCRead`
/// (*Inside Macintosh: IAC*, Ch. 11 pp. 11-36–11-40).
///
/// Apple Event Manager messages use `blockCreator = 'aevt'` and `blockType = 'aevt'`.
/// Over ADSP, each block is framed with a 24-byte header (`'PBLK'` + `blockCreator` +
/// `blockType` + `userData` + `flags` (`bit 0 = more`) + `payloadLength`) followed by
/// `payloadLength` payload bytes in an ADSP EOM message.
public struct PPCMessageBlock: Equatable, Sendable {
    /// Fixed ADSP block header length (24 bytes).
    public static let headerSize = 24

    /// 4-byte block creator (`'aevt'` for Apple Events).
    public let blockCreator: AEFourCC
    /// 4-byte block type (`'aevt'` for Apple Events).
    public let blockType: AEFourCC
    /// Application-defined 32-bit `userData` tag (passed through `PPCWrite`/`PPCRead`).
    public let userData: UInt32
    /// True if additional blocks belong to the same logical PPC message (`more == true`).
    public let more: Bool
    /// Block payload bytes.
    public let data: Data

    public init(
        blockCreator: AEFourCC = PPCConstants.appleEventBlockCreator,
        blockType: AEFourCC = PPCConstants.appleEventBlockType,
        userData: UInt32 = 0,
        more: Bool = false,
        data: Data
    ) {
        self.blockCreator = blockCreator
        self.blockType = blockType
        self.userData = userData
        self.more = more
        self.data = data
    }

    /// Encode this block into its wire representation (`'PBLK'` + header + payload).
    public func encode() -> Data {
        var out = Data()
        out.reserveCapacity(Self.headerSize + data.count)
        // 0x00..0x03: 'PBLK' opcode
        AEDescCodec.appendFourCC(&out, PPCConstants.opcodeDataBlock)
        // 0x04..0x07: blockCreator
        AEDescCodec.appendFourCC(&out, blockCreator)
        // 0x08..0x0B: blockType
        AEDescCodec.appendFourCC(&out, blockType)
        // 0x0C..0x0F: userData
        AEDescCodec.appendBE32(&out, userData)
        // 0x10..0x13: flags (bit 0 = more)
        AEDescCodec.appendBE32(&out, more ? 1 : 0)
        // 0x14..0x17: payload length
        AEDescCodec.appendBE32(&out, UInt32(data.count))
        // 0x18..: payload bytes
        out.append(data)
        return out
    }

    /// Decode a `'PBLK'` wire frame into a ``PPCMessageBlock``.
    public static func decode(_ frame: Data) throws -> PPCMessageBlock {
        guard frame.count >= headerSize else {
            throw PPCError.truncated(expected: headerSize, available: frame.count, context: "PPCMessageBlock")
        }
        var cursor = BinaryCursor(data: frame)
        let op = try cursor.readFourCC(context: "PPCMessageBlock.opcode")
        guard op == PPCConstants.opcodeDataBlock else {
            throw PPCError.protocolError("Expected 'PBLK' block opcode, got \(op.quotedDescription)")
        }
        let creator = try cursor.readFourCC(context: "PPCMessageBlock.blockCreator")
        let type = try cursor.readFourCC(context: "PPCMessageBlock.blockType")
        let userData = try cursor.readBE32(context: "PPCMessageBlock.userData")
        let flags = try cursor.readBE32(context: "PPCMessageBlock.flags")
        let length = Int(try cursor.readBE32(context: "PPCMessageBlock.length"))
        let payload = try cursor.readData(count: length, context: "PPCMessageBlock.payload")
        return PPCMessageBlock(
            blockCreator: creator,
            blockType: type,
            userData: userData,
            more: (flags & 1) != 0,
            data: payload
        )
    }
}

// MARK: - PPC Session Control Messages ('LPRT', 'SREQ', 'ACNT', 'ARSP', 'SAPT', 'SREJ', 'UREJ', 'PEND')

/// Structured PPC Toolbox session control messages shared across ADSP and `eppc://`
/// (verified byte-for-byte against Apple's `AEServer` binary and *Inside Macintosh: IAC*, Ch. 11).
public enum PPCControlMessage: Equatable, Sendable {
    /// `IPCListPorts` request (`'LPRT'`, 114 bytes).
    case listPorts(startIndex: UInt16, requestCount: UInt16, matchPort: PPCPortRec, userName: String)
    /// `PPCStart` session start request (`'SREQ'` / `BE_IPCStartBlk`, 290 bytes).
    case sessionStart(
        userData: UInt32,
        sourcePort: PPCPortRec,
        destinationPort: PPCPortRec,
        sourceLocation: LocationNameRec,
        userName: String
    )
    /// Authentication Continue challenge from host (`'ACNT'`, 12 bytes: 4B op + 8B randomSeed).
    case authContinue(challenge: Data)
    /// Authentication Response from client (`'ARSP'`, 12 bytes: 4B op + 8B DES-encrypted challenge).
    case authResponse(encryptedChallenge: Data)
    /// Session Accepted (`'SAPT'` + `BE32 0`, 8 bytes).
    case sessionAccept(sessionRefNum: UInt32)
    /// Session Rejected (`'SREJ'` + `BE32 code`, 8 bytes).
    case sessionReject(code: UInt32)
    /// User / Auth Rejected (`'UREJ'` + `BE32 code`, 8 bytes).
    case userReject(code: UInt32)
    /// Graceful `PPCEnd` notification (`'PEND'` + `BE32 sessionRefNum`, 8 bytes).
    case sessionEnd(sessionRefNum: UInt32)

    /// Encode this control message into its wire payload.
    public func encode() -> Data {
        var out = Data()
        switch self {
        case .listPorts(let startIndex, let requestCount, let matchPort, let userName):
            // 0x00..0x03: 'LPRT'
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeListPorts)
            // 0x04..0x05: startIndex (BE16)
            AEDescCodec.appendBE16(&out, startIndex)
            // 0x06..0x07: reqCount (BE16)
            AEDescCodec.appendBE16(&out, requestCount)
            // 0x08..0x4F: PPCPortRec match template (72B)
            out.append(matchPort.encode())
            // 0x50..0x71: 34B Str32 user/padding (total = 114 bytes / 0x72)
            appendStr32Padded(&out, userName)

        case .sessionStart(let userData, let srcPort, let dstPort, let srcLoc, let userName):
            // Verified against Apple AEServer BE_IPCStartBlk (290 bytes / 0x122):
            // 0x00..0x03: 'SREQ'
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeSessionRequest)
            // 0x04..0x07: userData / flags
            AEDescCodec.appendBE32(&out, userData)
            // 0x08..0x4F: srcPortName (72B)
            out.append(srcPort.encode())
            // 0x50..0x97: destPortName (72B; portKindSelector at 0x74)
            out.append(dstPort.encode())
            // 0x98..0xFF: srcLocation (104B LocationNameRec)
            out.append(srcLoc.encode())
            // 0x100..0x121: userName (34B Str32; empty string requests Guest)
            appendStr32Padded(&out, userName)

        case .authContinue(let challenge):
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeAuthContinue)
            var fixed = Data(challenge.prefix(8))
            if fixed.count < 8 { fixed.append(contentsOf: repeatElement(UInt8(0), count: 8 - fixed.count)) }
            out.append(fixed)

        case .authResponse(let encrypted):
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeAuthResponse)
            var fixed = Data(encrypted.prefix(8))
            if fixed.count < 8 { fixed.append(contentsOf: repeatElement(UInt8(0), count: 8 - fixed.count)) }
            out.append(fixed)

        case .sessionAccept(let refNum):
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeSessionAccept)
            AEDescCodec.appendBE32(&out, refNum)

        case .sessionReject(let code):
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeSessionReject)
            AEDescCodec.appendBE32(&out, code)

        case .userReject(let code):
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeUserReject)
            AEDescCodec.appendBE32(&out, code)

        case .sessionEnd(let refNum):
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeSessionEnd)
            AEDescCodec.appendBE32(&out, refNum)
        }
        return out
    }

    /// Decode a PPC session control message from its wire payload.
    public static func decode(_ data: Data) throws -> PPCControlMessage {
        guard data.count >= 4 else {
            throw PPCError.truncated(expected: 4, available: data.count, context: "PPCControlMessage.opcode")
        }
        var cursor = BinaryCursor(data: data)
        let opcode = try cursor.readFourCC(context: "PPCControlMessage.opcode")

        switch opcode {
        case PPCConstants.opcodeListPorts:
            guard data.count >= 0x72 else {
                throw PPCError.truncated(expected: 0x72, available: data.count, context: "'LPRT'")
            }
            let startIndex = try cursor.readBE16(context: "'LPRT'.startIndex")
            let reqCount = try cursor.readBE16(context: "'LPRT'.reqCount")
            let portBytes = try cursor.readData(count: PPCPortRec.wireSize, context: "'LPRT'.matchPort")
            let matchPort = try PPCPortRec.decode(portBytes)
            let userName = try readStr32Padded(&cursor, context: "'LPRT'.userName")
            return .listPorts(startIndex: startIndex, requestCount: reqCount, matchPort: matchPort, userName: userName)

        case PPCConstants.opcodeSessionRequest:
            guard data.count >= 0x122 else {
                throw PPCError.truncated(expected: 0x122, available: data.count, context: "'SREQ'")
            }
            let userData = try cursor.readBE32(context: "'SREQ'.userData")
            let srcPort = try PPCPortRec.decode(try cursor.readData(count: PPCPortRec.wireSize, context: "'SREQ'.srcPort"))
            let dstPort = try PPCPortRec.decode(try cursor.readData(count: PPCPortRec.wireSize, context: "'SREQ'.dstPort"))
            let srcLoc = try LocationNameRec.decode(try cursor.readData(count: LocationNameRec.wireSize, context: "'SREQ'.srcLoc"))
            let userName = try readStr32Padded(&cursor, context: "'SREQ'.userName")
            return .sessionStart(
                userData: userData,
                sourcePort: srcPort,
                destinationPort: dstPort,
                sourceLocation: srcLoc,
                userName: userName
            )

        case PPCConstants.opcodeAuthContinue:
            let challenge = try cursor.readData(count: 8, context: "'ACNT'.challenge")
            return .authContinue(challenge: challenge)

        case PPCConstants.opcodeAuthResponse:
            let response = try cursor.readData(count: 8, context: "'ARSP'.encryptedChallenge")
            return .authResponse(encryptedChallenge: response)

        case PPCConstants.opcodeSessionAccept:
            let refNum = try cursor.readBE32(context: "'SAPT'.sessionRefNum")
            return .sessionAccept(sessionRefNum: refNum)

        case PPCConstants.opcodeSessionReject:
            let code = try cursor.readBE32(context: "'SREJ'.code")
            return .sessionReject(code: code)

        case PPCConstants.opcodeUserReject:
            let code = try cursor.readBE32(context: "'UREJ'.code")
            return .userReject(code: code)

        case PPCConstants.opcodeSessionEnd:
            let refNum = try cursor.readBE32(context: "'PEND'.sessionRefNum")
            return .sessionEnd(sessionRefNum: refNum)

        default:
            throw PPCError.protocolError("Unknown PPC control opcode \(opcode.quotedDescription)")
        }
    }

    /// Encode an `IPCListPorts` response body (concatenation of 74-byte `PortInfoRec` entries).
    public static func encodePortInfoList(_ ports: [PortInfoRec]) -> Data {
        var out = Data()
        out.reserveCapacity(ports.count * PortInfoRec.wireSize)
        for port in ports {
            out.append(port.encode())
        }
        return out
    }

    /// Decode an `IPCListPorts` response body into `[PortInfoRec]`.
    /// Per Apple's `AEServer`, an empty response payload represents zero matching ports.
    public static func decodePortInfoList(_ data: Data) throws -> [PortInfoRec] {
        guard !data.isEmpty else { return [] }
        guard data.count % PortInfoRec.wireSize == 0 else {
            throw PPCError.protocolError(
                "IPCListPorts response length \(data.count) is not a multiple of PortInfoRec (\(PortInfoRec.wireSize))"
            )
        }
        let count = data.count / PortInfoRec.wireSize
        var ports: [PortInfoRec] = []
        ports.reserveCapacity(count)
        let base = data.startIndex
        for i in 0..<count {
            let start = base + i * PortInfoRec.wireSize
            let slice = Data(data[start..<(start + PortInfoRec.wireSize)])
            ports.append(try PortInfoRec.decode(slice))
        }
        return ports
    }
}

// MARK: - EPPC 12-Byte Version Handshake & COBS-ZPE Framing

/// 12-byte unframed TCP handshake exchanged at the start of every `eppc://` (port 3031)
/// connection (verified against Apple `AEServer`):
/// - Client -> Server: `'PPCT'` + `BE32 minVersion` + `BE32 maxVersion`
/// - Server -> Client: `'PPCT'` + `BE32 1` + `BE32 selectedVersion` (`0xFFFFFFFF` on error)
public struct EPPCHandshake: Equatable, Sendable {
    public static let wireSize = 12
    public static let versionError: UInt32 = 0xFFFF_FFFF

    public let firstValue: UInt32
    public let secondValue: UInt32

    public init(firstValue: UInt32, secondValue: UInt32) {
        self.firstValue = firstValue
        self.secondValue = secondValue
    }

    /// Build a client version-offer handshake (`minVersion...maxVersion`).
    public static func clientOffer(minVersion: UInt32 = PPCConstants.eppcVersion0, maxVersion: UInt32 = PPCConstants.eppcVersion0) -> EPPCHandshake {
        EPPCHandshake(firstValue: minVersion, secondValue: maxVersion)
    }

    /// Build a server version-selection handshake (`1`, `selectedVersion`).
    public static func serverSelect(version: UInt32) -> EPPCHandshake {
        EPPCHandshake(firstValue: 1, secondValue: version)
    }

    /// Encode into 12 big-endian bytes (`'PPCT'` + `firstValue` + `secondValue`).
    public func encode() -> Data {
        var out = Data()
        out.reserveCapacity(Self.wireSize)
        AEDescCodec.appendFourCC(&out, PPCConstants.protocolMagic)
        AEDescCodec.appendBE32(&out, firstValue)
        AEDescCodec.appendBE32(&out, secondValue)
        return out
    }

    /// Decode a 12-byte `'PPCT'` handshake.
    public static func decode(_ data: Data) throws -> EPPCHandshake {
        guard data.count >= wireSize else {
            throw PPCError.truncated(expected: wireSize, available: data.count, context: "EPPCHandshake")
        }
        var cursor = BinaryCursor(data: data)
        let magic = try cursor.readFourCC(context: "EPPCHandshake.magic")
        guard magic == PPCConstants.protocolMagic else {
            throw PPCError.protocolError("Invalid EPPC magic \(magic.quotedDescription), expected 'PPCT'")
        }
        let v1 = try cursor.readBE32(context: "EPPCHandshake.first")
        let v2 = try cursor.readBE32(context: "EPPCHandshake.second")
        return EPPCHandshake(firstValue: v1, secondValue: v2)
    }
}

/// Stuart Cheshire's **Consistent Overhead Byte Stuffing with Zero Pair Elimination (COBS-ZPE)**,
/// used as the `0x00`-delimited message framing layer in Mac OS 9 & macOS `eppc://` (port 3031)
/// (verified against Apple's `AEServer` binary; Cheshire & Baker, IEEE/ACM ToN 1999).
///
/// Code byte table (never emits `0x00` inside an encoded body; `0x00` strictly terminates frames):
/// - `0x01...0xCF`: copy `(code - 1)` non-zero literal bytes, followed by one implicit `0x00`
///   (suppressed if this run is the last run before the `0x00` frame delimiter).
/// - `0xD0`: copy `0xCF` (207) non-zero literal bytes, NO implicit zero.
/// - `0xD1`, `0xD2`, `0xFF`: reserved / invalid.
/// - `0xD3...0xDF`: emit `(code & 0x0F)` zero bytes (`3...15` zeros); no literal bytes follow.
/// - `0xE0...0xFE`: copy `(code & 0x1F)` (`0...30`) non-zero literal bytes, followed by an
///   implicit zero pair (`0x00, 0x00`).
public enum COBSZPE {
    /// Encode `input` into a zero-free COBS-ZPE body (without the trailing `0x00` delimiter).
    /// Append `0x00` on the stream to delimit the frame.
    public static func encode(_ input: Data) -> Data {
        let bytes = Array(input)
        var out = Data()
        out.reserveCapacity(bytes.count + bytes.count / 207 + 2)

        var i = 0
        while i < bytes.count {
            // Check for runs of 3..15 consecutive zeros first -> emit 0xD3..0xDF directly.
            if bytes[i] == 0 {
                var zeroCount = 0
                while i + zeroCount < bytes.count && bytes[i + zeroCount] == 0 && zeroCount < 15 {
                    zeroCount += 1
                }
                if zeroCount >= 3 {
                    out.append(UInt8(0xD0 | zeroCount))
                    i += zeroCount
                    continue
                }
            }

            // Collect up to 207 consecutive non-zero literal bytes.
            let litStart = i
            while i < bytes.count && bytes[i] != 0 && (i - litStart) < 0xCF {
                i += 1
            }
            let litLen = i - litStart

            if litLen == 0xCF {
                // Full 207-byte literal block (0xD0) with no implicit zero.
                out.append(0xD0)
                out.append(contentsOf: bytes[litStart..<i])
            } else if i + 1 < bytes.count && bytes[i] == 0 && bytes[i + 1] == 0 && litLen <= 30 {
                // Literal run (0..30 bytes) terminated by a zero pair -> 0xE0..0xFE.
                out.append(UInt8(0xE0 | litLen))
                if litLen > 0 {
                    out.append(contentsOf: bytes[litStart..<i])
                }
                i += 2
            } else if i < bytes.count && bytes[i] == 0 {
                // Literal run (0..206 bytes) terminated by a single zero -> 0x01..0xCF.
                out.append(UInt8(litLen + 1))
                if litLen > 0 {
                    out.append(contentsOf: bytes[litStart..<i])
                }
                i += 1
                // If that zero was the very last byte of `input`, we must emit a trailing 0x01
                // so the decoder does not suppress the final implicit zero before the delimiter!
                if i == bytes.count {
                    out.append(0x01)
                }
            } else {
                // Final literal run at end of input (no trailing zero).
                out.append(UInt8(litLen + 1))
                if litLen > 0 {
                    out.append(contentsOf: bytes[litStart..<i])
                }
            }
        }
        return out
    }

    /// Encode `input` and append the terminating `0x00` frame delimiter byte.
    public static func encodeFrame(_ input: Data) -> Data {
        var framed = encode(input)
        framed.append(0x00)
        return framed
    }

    /// Decode a COBS-ZPE body (excluding any trailing `0x00` frame delimiter).
    public static func decode(_ encoded: Data) throws -> Data {
        let bytes = Array(encoded)
        var out = Data()
        out.reserveCapacity(bytes.count)

        var i = 0
        while i < bytes.count {
            let code = bytes[i]
            i += 1

            if code == 0x00 {
                throw PPCError.invalidCOBSFrame("Unexpected 0x00 delimiter inside COBS-ZPE body")
            } else if code <= 0xCF {
                // Copy (code - 1) literal non-zero bytes; emit trailing 0x00 unless at end of frame.
                let litLen = Int(code) - 1
                guard i + litLen <= bytes.count else {
                    throw PPCError.invalidCOBSFrame("Truncated literal run of \(litLen) bytes")
                }
                if litLen > 0 {
                    out.append(contentsOf: bytes[i..<(i + litLen)])
                    i += litLen
                }
                if i < bytes.count {
                    out.append(0x00)
                }
            } else if code == 0xD0 {
                // Copy 207 literal non-zero bytes, NO implicit zero.
                let litLen = 0xCF
                guard i + litLen <= bytes.count else {
                    throw PPCError.invalidCOBSFrame("Truncated 0xD0 literal run")
                }
                out.append(contentsOf: bytes[i..<(i + litLen)])
                i += litLen
            } else if code >= 0xD3 && code <= 0xDF {
                // Run of (code & 0x0F) zero bytes (3..15 zeros).
                let zeroCount = Int(code & 0x0F)
                out.append(contentsOf: repeatElement(UInt8(0), count: zeroCount))
            } else if code >= 0xE0 && code <= 0xFE {
                // Copy (code & 0x1F) literal non-zero bytes followed by two zero bytes.
                let litLen = Int(code & 0x1F)
                guard i + litLen <= bytes.count else {
                    throw PPCError.invalidCOBSFrame("Truncated ZPE literal run of \(litLen) bytes")
                }
                if litLen > 0 {
                    out.append(contentsOf: bytes[i..<(i + litLen)])
                    i += litLen
                }
                out.append(0x00)
                out.append(0x00)
            } else {
                // 0xD1, 0xD2, 0xFF are invalid control codes in COBS-ZPE.
                throw PPCError.invalidCOBSFrame("Invalid COBS-ZPE code byte 0x\(String(code, radix: 16))")
            }
        }
        return out
    }
}

// MARK: - Pure-Swift WASI-Safe Cryptography (SHA-1, HMAC-SHA1, PBKDF2-HMAC-SHA1, DES-Randnum)

/// Pure-Swift, WASI-safe cryptographic primitives for PPC Toolbox Users & Groups
/// authentication and Mac OS 9 `eppc://` v0 integrity framing:
/// - Classic Mac OS Users & Groups DES-ECB challenge-response (zero-padded 8-byte password key).
/// - `eppc://` v0 key derivation: `PBKDF2-HMAC-SHA1(password_8B_zero_padded, salt_8B, 1000, 20)`
///   where `key[0..<8]` encrypts the 8-byte `'ACNT'` challenge via DES-ECB and `key[0..<20]`
///   authenticates subsequent COBS frames via chained `HMAC-SHA1(key, msg || prevDigest)`.
/// - Standard algorithms per RFC 3174 (SHA-1), RFC 2104 (HMAC), RFC 2898 (PBKDF2).
public enum PPCCrypto {
    /// Compute the 20-byte SHA-1 digest of `data` (RFC 3174).
    public static func sha1(_ data: Data) -> Data {
        var h0: UInt32 = 0x6745_2301
        var h1: UInt32 = 0xEFCD_AB89
        var h2: UInt32 = 0x98BA_DCFE
        var h3: UInt32 = 0x1032_5476
        var h4: UInt32 = 0xC3D2_E1F0

        var message = Array(data)
        let bitLen = UInt64(message.count) &* 8
        message.append(0x80)
        while (message.count % 64) != 56 {
            message.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLen >> shift) & 0xFF))
        }

        var w = [UInt32](repeating: 0, count: 80)
        var chunkStart = 0
        while chunkStart < message.count {
            for i in 0..<16 {
                let b = chunkStart + i * 4
                w[i] = (UInt32(message[b]) << 24)
                    | (UInt32(message[b + 1]) << 16)
                    | (UInt32(message[b + 2]) << 8)
                    | UInt32(message[b + 3])
            }
            for i in 16..<80 {
                let x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
                w[i] = (x << 1) | (x >> 31)
            }

            var a = h0, b = h1, c = h2, d = h3, e = h4
            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                if i < 20 {
                    f = (b & c) | ((~b) & d)
                    k = 0x5A82_7999
                } else if i < 40 {
                    f = b ^ c ^ d
                    k = 0x6ED9_EBA1
                } else if i < 60 {
                    f = (b & c) | (b & d) | (c & d)
                    k = 0x8F1B_BCDC
                } else {
                    f = b ^ c ^ d
                    k = 0xCA62_C1D6
                }
                let temp = ((a << 5) | (a >> 27)) &+ f &+ e &+ k &+ w[i]
                e = d
                d = c
                c = (b << 30) | (b >> 2)
                b = a
                a = temp
            }

            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
            chunkStart += 64
        }

        var digest = Data()
        digest.reserveCapacity(20)
        AEDescCodec.appendBE32(&digest, h0)
        AEDescCodec.appendBE32(&digest, h1)
        AEDescCodec.appendBE32(&digest, h2)
        AEDescCodec.appendBE32(&digest, h3)
        AEDescCodec.appendBE32(&digest, h4)
        return digest
    }

    /// Compute the 20-byte HMAC-SHA1 tag of `message` using `key` (RFC 2104).
    public static func hmacSHA1(key: Data, message: Data) -> Data {
        let blockSize = 64
        var keyBytes = Array(key)
        if keyBytes.count > blockSize {
            keyBytes = Array(sha1(key))
        }
        if keyBytes.count < blockSize {
            keyBytes.append(contentsOf: repeatElement(UInt8(0), count: blockSize - keyBytes.count))
        }

        var oKeyPad = Data(capacity: blockSize + 20)
        var iKeyPad = Data(capacity: blockSize + message.count)
        for byte in keyBytes {
            oKeyPad.append(byte ^ 0x5C)
            iKeyPad.append(byte ^ 0x36)
        }
        iKeyPad.append(message)
        let innerHash = sha1(iKeyPad)
        oKeyPad.append(innerHash)
        return sha1(oKeyPad)
    }

    /// Derive `keyLength` bytes using PBKDF2-HMAC-SHA1 (RFC 2898 §5.2).
    public static func pbkdf2HMACSHA1(
        password: Data,
        salt: Data,
        iterations: Int,
        keyLength: Int
    ) -> Data {
        guard iterations > 0, keyLength > 0 else { return Data() }
        let blockCount = (keyLength + 19) / 20
        var derived = Data()
        derived.reserveCapacity(blockCount * 20)

        for blockIndex in 1...blockCount {
            var saltPlusIndex = salt
            AEDescCodec.appendBE32(&saltPlusIndex, UInt32(blockIndex))
            var u = hmacSHA1(key: password, message: saltPlusIndex)
            var t = Array(u)
            if iterations > 1 {
                for _ in 2...iterations {
                    u = hmacSHA1(key: password, message: u)
                    let uBytes = Array(u)
                    for j in 0..<20 {
                        t[j] ^= uBytes[j]
                    }
                }
            }
            derived.append(contentsOf: t)
        }
        return Data(derived.prefix(keyLength))
    }

    /// Prepare an 8-byte Classic Mac OS zero-padded MacRoman password block (max 8 bytes).
    public static func classicPasswordBlock(_ password: String) -> Data {
        let encoded = MacRomanCodec.encodeWithReplacement(password)
        var block = Data(encoded.prefix(8))
        if block.count < 8 {
            block.append(contentsOf: repeatElement(UInt8(0), count: 8 - block.count))
        }
        return block
    }

    /// Classic PPC Users & Groups DES-ECB challenge response: encrypts the 8-byte challenge
    /// with the 8-byte zero-padded password key.
    public static func classicDESResponse(challenge: Data, password: String) throws -> Data {
        guard challenge.count == 8 else {
            throw PPCError.protocolError("Auth challenge must be exactly 8 bytes")
        }
        let key = classicPasswordBlock(password)
        return try DESEncryptor.encrypt(challenge, key: key)
    }

    /// Mac OS 9 `eppc://` v0 key derivation & challenge response (verified against Apple `AEServer`):
    /// - Derives a 20-byte session key via `PBKDF2-HMAC-SHA1(password_8B, challenge_8B, 1000, 20)`.
    /// - Encrypts `challenge_8B` with DES-ECB using `derivedKey[0..<8]` to produce the 8-byte `'ARSP'` body.
    public static func eppcV0Auth(
        challenge: Data,
        password: String
    ) throws -> (response: Data, sessionKey: Data) {
        guard challenge.count == 8 else {
            throw PPCError.protocolError("EPPC challenge must be exactly 8 bytes")
        }
        let pwBlock = classicPasswordBlock(password)
        let sessionKey = pbkdf2HMACSHA1(password: pwBlock, salt: challenge, iterations: 1000, keyLength: 20)
        let desKey = Data(sessionKey.prefix(8))
        let encrypted = try DESEncryptor.encrypt(challenge, key: desKey)
        return (response: encrypted, sessionKey: sessionKey)
    }

    /// Compute the chained 20-byte HMAC-SHA1 trailer used on `eppc://` v0 frames after `'SAPT'`:
    /// `HMAC_SHA1(sessionKey20, message || previousDigest20)`.
    public static func eppcV0ChainedMAC(
        sessionKey: Data,
        message: Data,
        previousDigest: Data
    ) -> Data {
        var input = Data(capacity: message.count + previousDigest.count)
        input.append(message)
        input.append(previousDigest)
        return hmacSHA1(key: sessionKey, message: input)
    }

    /// Generate 8 random non-zero bytes for a PPC `'ACNT'` challenge.
    public static func randomChallenge() -> Data {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 8)
        for i in 0..<8 {
            var b = UInt8.random(in: 1...255, using: &rng)
            if b == 0 { b = 1 }
            bytes[i] = b
        }
        return Data(bytes)
    }

    /// Constant-time comparison of two equal-length byte buffers (for MAC / auth checks).
    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }
}

// MARK: - EPPC URL Parser (Zero Regex, RFC 3986 Compliant)

/// Parsed representation of a Mac OS 9 / macOS Remote Apple Events URL
/// (`eppc://[user[:password]@]host[:port][/AppName]`).
///
/// Parsed with a deterministic character scanner and percent-decoder (zero regexes).
public struct EPPCURL: Equatable, Sendable {
    public let host: String
    public let port: UInt16
    public let username: String?
    public let password: String?
    public let applicationName: String?

    public init(
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort,
        username: String? = nil,
        password: String? = nil,
        applicationName: String? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.applicationName = applicationName
    }

    /// Parse an `eppc://[user[:pass]@]host[:port][/AppName]` URL string.
    public static func parse(_ raw: String) throws -> EPPCURL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "eppc://"
        guard trimmed.count > prefix.count,
              trimmed.prefix(prefix.count).lowercased() == prefix else {
            throw PPCError.invalidEPPCURL("URL must begin with 'eppc://'")
        }
        let remainder = Substring(trimmed.dropFirst(prefix.count))

        // Split authority from optional /AppName path at the first '/'.
        let authority: Substring
        let appName: String?
        if let slashIdx = remainder.firstIndex(of: "/") {
            authority = remainder[..<slashIdx]
            let rawPath = String(remainder[remainder.index(after: slashIdx)...])
            let decoded = percentDecode(rawPath)
            appName = decoded.isEmpty ? nil : decoded
        } else {
            authority = remainder
            appName = nil
        }

        // Split optional userinfo@hostport at the LAST '@' (passwords may contain '@').
        let hostPort: Substring
        let username: String?
        let password: String?
        if let atIdx = authority.lastIndex(of: "@") {
            let userInfo = authority[..<atIdx]
            hostPort = authority[authority.index(after: atIdx)...]
            if let colonIdx = userInfo.firstIndex(of: ":") {
                username = percentDecode(String(userInfo[..<colonIdx]))
                password = percentDecode(String(userInfo[userInfo.index(after: colonIdx)...]))
            } else {
                username = percentDecode(String(userInfo))
                password = nil
            }
        } else {
            hostPort = authority
            username = nil
            password = nil
        }

        // Parse host and optional :port (supporting bracketed IPv6 literals [::1]:3031).
        let host: String
        let port: UInt16
        if hostPort.hasPrefix("[") {
            guard let closeIdx = hostPort.firstIndex(of: "]") else {
                throw PPCError.invalidEPPCURL("Unclosed IPv6 bracket in host")
            }
            host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<closeIdx])
            let afterBracket = hostPort[hostPort.index(after: closeIdx)...]
            if afterBracket.isEmpty {
                port = PPCConstants.defaultEPPCPort
            } else if afterBracket.hasPrefix(":") {
                let portStr = String(afterBracket.dropFirst())
                guard let parsed = UInt16(portStr), parsed > 0 else {
                    throw PPCError.invalidEPPCURL("Invalid port '\(portStr)'")
                }
                port = parsed
            } else {
                throw PPCError.invalidEPPCURL("Unexpected characters after IPv6 host")
            }
        } else if let colonIdx = hostPort.lastIndex(of: ":") {
            host = String(hostPort[..<colonIdx])
            let portStr = String(hostPort[hostPort.index(after: colonIdx)...])
            guard let parsed = UInt16(portStr), parsed > 0 else {
                throw PPCError.invalidEPPCURL("Invalid port '\(portStr)'")
            }
            port = parsed
        } else {
            host = String(hostPort)
            port = PPCConstants.defaultEPPCPort
        }

        guard !host.isEmpty else {
            throw PPCError.invalidEPPCURL("Host cannot be empty")
        }

        return EPPCURL(
            host: host,
            port: port,
            username: username,
            password: password,
            applicationName: appName
        )
    }

    /// RFC 3986 percent-decoding without Foundation ICU/NSString regex dependencies.
    private static func percentDecode(_ input: String) -> String {
        let bytes = Array(input.utf8)
        var decoded: [UInt8] = []
        decoded.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25, i + 2 < bytes.count,
               let hi = hexVal(bytes[i + 1]), let lo = hexVal(bytes[i + 2]) {
                decoded.append((hi << 4) | lo)
                i += 3
            } else {
                decoded.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: decoded, as: UTF8.self)
    }

    private static func hexVal(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}

// MARK: - Internal Str32 Helpers (68k 2-Byte Aligned, 34 Bytes Fixed)

/// Append a Classic Mac OS `Str32` field padded to exactly 34 bytes
/// (1-byte MacRoman length `0...32` + string bytes + trailing zero padding to 34 bytes).
internal func appendStr32Padded(_ out: inout Data, _ string: String) {
    let encoded = MacRomanCodec.encodeWithReplacement(string).prefix(32)
    out.append(UInt8(encoded.count))
    out.append(encoded)
    let padCount = 33 - encoded.count
    if padCount > 0 {
        out.append(contentsOf: repeatElement(UInt8(0), count: padCount))
    }
}

/// Read a 34-byte padded Classic Mac OS `Str32` field from `cursor`.
internal func readStr32Padded(_ cursor: inout BinaryCursor, context: String) throws -> String {
    let raw = try cursor.readData(count: 34, context: context)
    let len = min(32, Int(raw[raw.startIndex]))
    let body = Data(raw[(raw.startIndex + 1)..<(raw.startIndex + 1 + len)])
    return MacRomanCodec.decode(body) ?? String(decoding: body, as: UTF8.self)
}
