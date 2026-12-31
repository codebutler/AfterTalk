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
// - System 7.6.1 & Mac OS 8.1 `System` -> `lpch` ID `31` (m68k PPC Toolbox state machine,
//   byte-identical 6,912 B protocol engine: `FUN_000031fe` `'SAPT'`, `FUN_0000322a` `'UREJ'`,
//   `FUN_00003580` `'SREQ'`/`'LPRT'`, `FUN_000037c6` `'ACNT'`/`'SAPT'`/`'SREJ'`/`'UREJ'`,
//   `FUN_00003ab2`/`454a` `'LRSP'`, `FUN_00004700`/`495a` 12-byte `PPCWrite`/`PPCRead`,
//   `0x27cae`/`0x27d3c` FIPS-46 DES with zero key shift).
// - Mac OS 9.2.2 `System` -> `nlib` ID `-20987` (`PPCToolbox`, PowerPC PEF `Joy!peff`):
//   `FUN_10006b54`/`6c20`/`6e7c` symmetric 12-byte `'PPCT'` handshake (`0x100101a8`),
//   `FUN_1000bf9c`/`c10c` COBS-ZPE framing with trailing-zero suppression across all
//   zero-emitting codes, `FUN_100029fc`/`2c9c`/`2df0` mandatory 20-byte COBS frame trailer,
//   `FUN_1000c41c @ 0x1000c4a0` (`li r5, 0x10`) authentic 16-byte inner SHA-1 HMAC quirk,
//   `FUN_100022c8`/`236c`/`e378`/`e4a0` PBKDF2-HMAC-SHA1, `FUN_10008d70`/`8e80`/`8288`
//   two-message `'LPRT'`/`'LRSP'`, `FUN_10009044`/`9304` 12-byte `PPCWrite`/`PPCRead`,
//   `FUN_100073fc`/`28c8` direct `PPCEnd` close, `FUN_100087ec @ 0x100088c8` TCP guest reject.
// - RFC 3174 (SHA-1), RFC 2104 (HMAC), RFC 2898 (PBKDF2).

public import Foundation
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

    /// Opcode: `IPCListPorts` request (`'LPRT'`, 114 bytes / `0x72`).
    public static let opcodeListPorts: AEFourCC = "LPRT"
    /// Opcode: `IPCListPorts` second-message trailer (`'LRSP'` + `BE16 actualCount`, 6 bytes;
    /// verified in System 7.6.1 `lpch 31` `FUN_00003ab2`/`454a` & Mac OS 9.2.2 `nlib -20987`
    /// `FUN_10008288`/`8e80`).
    public static let opcodeListPortsResponse: AEFourCC = "LRSP"
    /// Opcode: `PPCStart` session start request (`'SREQ'`, 290 bytes / `0x122`).
    public static let opcodeSessionRequest: AEFourCC = "SREQ"
    /// Opcode: Auth Continue challenge from responder (`'ACNT'`, 12 bytes).
    public static let opcodeAuthContinue: AEFourCC = "ACNT"
    /// Opcode: DES challenge response from client (`'ARSP'`, 12 bytes).
    public static let opcodeAuthResponse: AEFourCC = "ARSP"
    /// Opcode: TLS plaintext auth response (`'ASEC'`, macOS v1 only; not in Mac OS 9.2.2).
    public static let opcodeAuthSecure: AEFourCC = "ASEC"
    /// Opcode: Session Accepted (`'SAPT'` + `BE32(0)`, 8 bytes; verified in `lpch 31`
    /// `FUN_000031fe` and `nlib -20987` `FUN_10007670`/`7aa4`).
    public static let opcodeSessionAccept: AEFourCC = "SAPT"
    /// Opcode: System / Auth Session Rejected (`'SREJ'` + `BE32 reasonCode`, 8 bytes;
    /// codes `1..7`, verified in `lpch 31` `FUN_000037c6` & `nlib -20987` `FUN_10008518`–`8a6c`).
    public static let opcodeSessionReject: AEFourCC = "SREJ"
    /// Opcode: Application-level `PPCReject(rejectInfo)` (`'UREJ'` + `BE32 rejectInfo`, 8 bytes;
    /// maps to `userRejectErr = -912`, verified in `lpch 31` `FUN_0000322a` & `nlib -20987` `FUN_100076a4`).
    public static let opcodeUserReject: AEFourCC = "UREJ"

    /// Maximum `PortInfoRec` entries written per ADSP chunk in `IPCListPorts`
    /// (`7 * 74 = 518` bytes; verified in Mac OS 9.2.2 `nlib -20987` `FUN_10008d70`).
    public static let listPortsChunkCount = 7

    /// Mandatory 20-byte trailer appended to EVERY Mac OS 9.2.2 `eppc://` COBS-ZPE frame
    /// (20 zero bytes prior to `'SAPT'`, 20-byte chained Mac OS 9 HMAC-SHA1 after `'SAPT'`;
    /// verified in `nlib -20987` `FUN_100029fc @ 0x10002ac8` and `FUN_10002df0 @ 0x10002e90`).
    public static let eppcTrailerLength = 20

    /// Local limit for one inbound PPC message or `eppc://` frame. Neither ADSP (*Inside AppleTalk*,
    /// Ch. 12 p. 12-9) nor COBS-ZPE framing carries a length, so the receiver must bound it.
    public static let maxInboundMessageBytes = 32 * 1024 * 1024

    /// Default local deadline for one client phase: the `'PPCT'` handshake, `IPCListPorts`
    /// (`'LPRT'`/`'LRSP'`), or `PPCStart` (`'SREQ'` through `'SAPT'`). Matches the default Apple
    /// Event reply timeout; the PPC Toolbox itself defines none.
    public static let phaseTimeout: Duration = .seconds(30)

    /// `HighLevelEventMsg` `what` field value (`kHighLevelEvent = 23`, *Macintosh Toolbox Essentials* p. 2-71).
    public static let highLevelEventWhat: UInt16 = 23

    /// `HighLevelEventMsg.postingOptions` receiver-ID mask for remote requests (`receiverIDisTargetID = 0x5000`,
    /// `EPPC.h`; verified in System 7.6.1 / Mac OS 8.1 `PACK 8` `FUN_000042e0 @ 0x42f4..0x434a`).
    public static let postingReceiverIDIsTargetID: UInt32 = 0x0000_5000

    /// `HighLevelEventMsg.postingOptions` receiver-ID mask for `'aevt'/'ansr'` replies (`receiverIDisSessionID = 0x6000`,
    /// `EPPC.h`; verified in System 7.6.1 / Mac OS 8.1 `PACK 8` `FUN_000042e0 @ 0x42f4..0x434a`).
    public static let postingReceiverIDIsSessionID: UInt32 = 0x0000_6000
}

/// Authentic Classic Mac OS `'SREJ'` session/authentication rejection codes returned in the
/// 4-byte payload of `'SREJ'` (`'SREJ'` + `BE32 code`, 8 bytes).
///
/// Verified in System 7.6.1/8.1 `lpch 31` (`FUN_000037c6`) and Mac OS 9.2.2 `nlib -20987`
/// (`FUN_10008518`, `FUN_100087ec`, `FUN_100089ac`, `FUN_10008a6c`).
public enum PPCSessionRejectCode: UInt32, Equatable, Sendable {
    /// `1` -> `destPortErr` (`-906`): destination port exists but is not network-visible.
    case destPortNotVisible = 1
    /// `2` -> `destPortErr` (`-906`): destination port does not exist on server.
    case destPortNotFound = 2
    /// `3` -> `noUserNameErr` (`-911`): unknown username or Users & Groups not active.
    case noUserName = 3
    /// `4` -> `authFailErr` (`-927`): `'ARSP'` DES challenge response mismatch.
    case authFail = 4
    /// `5` -> `noInformErr` (`-926`): target port had no pending `PPCInform` request.
    case noInform = 5
    /// `6` -> `guestNotAllowedErr` (`-932`): guest access disabled or guest attempted over TCP 3031.
    case guestNotAllowed = 6
    /// `7` -> `userRejectErr` (`-912`): user exists but lacks Program Linking privilege (`bit 0` at `+0x66`).
    case userNotPermitted = 7

    /// Corresponding Classic Mac OS `OSErr` (`PPCToolbox.h`).
    public var classicOSErr: Int16 {
        switch self {
        case .destPortNotVisible, .destPortNotFound: return -906 // destPortErr
        case .noUserName: return -911                             // noUserNameErr
        case .authFail: return -927                               // authFailErr
        case .noInform: return -926                               // noInformErr
        case .guestNotAllowed: return -932                        // guestNotAllowedErr
        case .userNotPermitted: return -912                       // userRejectErr
        }
    }
}

/// Errors returned by PPC Toolbox wire codecs, authentication, and sessions.
public enum PPCError: Error, Equatable, Sendable, LocalizedError {
    /// Incoming PPC frame or structure was shorter than required.
    case truncated(expected: Int, available: Int, context: String)
    /// Unexpected opcode or wire framing error.
    case protocolError(String)
    /// COBS-ZPE frame contained an invalid control code (`0xD1`, `0xD2`, `0xFF`) or truncated run.
    case invalidCOBSFrame(String)
    /// Remote `PPCToolBox` host rejected the session or authentication via `'SREJ'`
    /// (`1,2`=`-906` `destPortErr`, `3`=`-911` `noUserNameErr`, `4`=`-927` `authFailErr`,
    /// `5`=`-926` `noInformErr`, `6`=`-932` `guestNotAllowedErr`, `7`=`-912` `userRejectErr`).
    case sessionRejected(code: UInt32)
    /// Remote target application explicitly rejected the session via `PPCReject(rejectInfo)`
    /// (`'UREJ'` -> `userRejectErr = -912`, carrying app-defined `rejectInfo`).
    case userRejected(rejectInfo: UInt32)
    /// Remote host requires Users & Groups authentication (`authRequired == true`) but Guest was requested.
    case authenticationRequired
    /// HMAC-SHA1 verification failed on an `eppc://` v0 frame (`networkErr = -925` in Mac OS 9.2.2).
    case integrityCheckFailed
    /// Remote Apple Event reply carried a non-zero `'errn'` error number.
    case appleEventError(code: Int32, message: String?)
    /// Remote peer closed the ADSP/TCP session unexpectedly.
    case sessionClosed
    /// Operation exceeded its timeout.
    case timedOut
    /// Invalid `eppc://` URL syntax.
    case invalidEPPCURL(String)

    /// Classic Mac OS `OSErr` value when this error maps directly to a PPC Toolbox status code.
    public var classicOSErr: Int16? {
        switch self {
        case .sessionRejected(let code):
            return PPCSessionRejectCode(rawValue: code)?.classicOSErr
        case .userRejected:
            return -912 // userRejectErr
        case .integrityCheckFailed:
            return -925 // networkErr (FUN_10002df0 @ 0x10003084)
        default:
            return nil
        }
    }

    public var errorDescription: String? {
        switch self {
        case .truncated(let expected, let available, let context):
            return "Truncated PPC message (\(context)): expected \(expected) bytes, got \(available)"
        case .protocolError(let detail):
            return "PPC protocol error: \(detail)"
        case .invalidCOBSFrame(let detail):
            return "Invalid COBS-ZPE frame: \(detail)"
        case .sessionRejected(let code):
            switch PPCSessionRejectCode(rawValue: code) {
            case .destPortNotVisible:
                return "PPC destination port is not network-visible ('SREJ' code 1, destPortErr -906)"
            case .destPortNotFound:
                return "PPC destination port not found ('SREJ' code 2, destPortErr -906)"
            case .noUserName:
                return "Program Linking user name not found ('SREJ' code 3, noUserNameErr -911)"
            case .authFail:
                return "Program Linking authentication failed: incorrect password ('SREJ' code 4, authFailErr -927)"
            case .noInform:
                return "PPC target port is not accepting sessions ('SREJ' code 5, noInformErr -926)"
            case .guestNotAllowed:
                return "Program Linking guest access is not allowed ('SREJ' code 6, guestNotAllowedErr -932)"
            case .userNotPermitted:
                return "User does not have Program Linking privilege ('SREJ' code 7, userRejectErr -912)"
            case nil:
                return "PPC session rejected by remote host ('SREJ' code \(code))"
            }
        case .userRejected(let rejectInfo):
            return "PPC session rejected by remote application via PPCReject ('UREJ', rejectInfo=\(rejectInfo), userRejectErr -912)"
        case .authenticationRequired:
            return "Remote application requires Users & Groups authentication"
        case .integrityCheckFailed:
            return "EPPC HMAC-SHA1 message integrity check failed (networkErr -925)"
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
    ///
    /// Per Mac OS 9.2.2 `nlib -20987` (`FUN_10009ec4`), Classic PPC Toolbox compares port names
    /// and string port types using case-sensitive byte comparison (`memcmp`).
    public func matches(template: PPCPortRec) -> Bool {
        if template.name != "=" && template.name != name {
            return false
        }
        switch template.kind {
        case .string(let s) where s == "=" || s.isEmpty:
            return true
        case .string(let s):
            if case .string(let mine) = kind {
                return mine == s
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
/// *Inside Macintosh: IAC*, Ch. 11 p. 11-49; `PPCToolbox.h`; Mac OS 9.2.2 `nlib -20987`
/// `FUN_10009990`).
///
/// Wire layout (104 bytes):
/// - `0x00..0x01`: `locationKindSelector` (`BE16`: `0`=`ppcNoLocation`, `1`=`ppcNBPLocation`,
///   `2`=`ppcNBPTypeLocation`, `3`=`ppcXTIAddrLocation` for Mac OS 9 TCP/IP `eppc://`)
/// - When `1` (`ppcNBPLocation`): `EntityName` = `objStr` (34B) + `typeStr` (34B) + `zoneStr` (34B).
/// - When `3` (`ppcXTIAddrLocation`): `PPCAddrRec` = `Reserved[3]` (`+0x02..0x04` = `0`),
///   `xtiAddrLen` (`+0x05` = `2 + addr.count`), `fAddressType` (`+0x06..0x07`: `2`=`kINETAddrType`
///   or `42`=`kDNSAddrType`), `fAddress` (`+0x08..`: 4-byte IPv4 or NUL-terminated DNS string),
///   zero-padded to 104 bytes total.
public struct LocationNameRec: Equatable, Sendable {
    /// Fixed wire size of `LocationNameRec` (`0x68` = 104 bytes).
    public static let wireSize = 104
    /// `ppcNBPLocation = 1` (AppleTalk NBP entity name).
    public static let kindNBPLocation: UInt16 = 1
    /// `ppcXTIAddrLocation = 3` (Mac OS 9 Open Transport XTI TCP/IP address).
    public static let kindXTIAddrLocation: UInt16 = 3
    /// Open Transport `kINETAddrType = 2` (4-byte IPv4 address).
    public static let xtiTypeIPv4: UInt16 = 2
    /// Open Transport `kDNSAddrType = 42` (NUL-terminated DNS hostname).
    public static let xtiTypeDNS: UInt16 = 42

    public let kindSelector: UInt16
    public let object: String
    public let type: String
    public let zone: String
    /// XTI `fAddressType` when `kindSelector == 3` (`ppcXTIAddrLocation`).
    public let xtiAddressType: UInt16?
    /// XTI `fAddress` bytes when `kindSelector == 3` (4-byte IPv4 or NUL-terminated DNS name).
    public let xtiAddress: Data?

    public init(
        kindSelector: UInt16 = 1,
        object: String = "AfterTalk",
        type: String = PPCConstants.nbpType,
        zone: String = "*",
        xtiAddressType: UInt16? = nil,
        xtiAddress: Data? = nil
    ) {
        self.kindSelector = kindSelector
        self.object = object
        self.type = type
        self.zone = zone
        self.xtiAddressType = xtiAddressType
        self.xtiAddress = xtiAddress
    }

    /// Construct a Mac OS 9 `ppcXTIAddrLocation` (`kindSelector = 3`) carrying a 4-byte IPv4 address
    /// (`fAddressType = 2` `kINETAddrType`, `xtiAddrLen = 6`).
    public static func xtiIPv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> LocationNameRec {
        LocationNameRec(
            kindSelector: kindXTIAddrLocation,
            object: "",
            type: "",
            zone: "",
            xtiAddressType: xtiTypeIPv4,
            xtiAddress: Data([a, b, c, d])
        )
    }

    /// Construct a Mac OS 9 `ppcXTIAddrLocation` (`kindSelector = 3`) carrying a NUL-terminated
    /// DNS hostname (`fAddressType = 42` `kDNSAddrType`).
    public static func xtiDNS(_ hostName: String) -> LocationNameRec {
        var bytes = Data(hostName.utf8.prefix(95))
        bytes.append(0x00)
        return LocationNameRec(
            kindSelector: kindXTIAddrLocation,
            object: "",
            type: "",
            zone: "",
            xtiAddressType: xtiTypeDNS,
            xtiAddress: bytes
        )
    }

    /// Encode this `LocationNameRec` into exactly 104 big-endian bytes.
    public func encode() -> Data {
        var out = Data()
        out.reserveCapacity(Self.wireSize)
        AEDescCodec.appendBE16(&out, kindSelector)
        if kindSelector == Self.kindXTIAddrLocation {
            // PPCAddrRec (Mac OS 9 nlib -20987 FUN_10009990):
            // +0x02..0x04: Reserved[3] = 0
            // +0x05: xtiAddrLen = 2 (fAddressType) + addr.count
            // +0x06..0x07: fAddressType (BE16: 2 = kINETAddrType, 42 = kDNSAddrType)
            // +0x08..: fAddress (zero-padded to 104 bytes total)
            let addrType = xtiAddressType ?? Self.xtiTypeIPv4
            let addrBytes = Data((xtiAddress ?? Data([127, 0, 0, 1])).prefix(96))
            out.append(contentsOf: [0x00, 0x00, 0x00])
            out.append(UInt8(min(255, 2 + addrBytes.count)))
            AEDescCodec.appendBE16(&out, addrType)
            out.append(addrBytes)
            if out.count < Self.wireSize {
                out.append(contentsOf: repeatElement(UInt8(0), count: Self.wireSize - out.count))
            }
            return out
        }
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
        if selector == kindXTIAddrLocation {
            try cursor.skip(3, context: "LocationNameRec.xtiReserved")
            let xtiLen = Int(try cursor.readUInt8(context: "LocationNameRec.xtiAddrLen"))
            let addrType = try cursor.readBE16(context: "LocationNameRec.fAddressType")
            let payloadLen = max(0, min(96, xtiLen - 2))
            let addr = try cursor.readData(count: payloadLen, context: "LocationNameRec.fAddress")
            return LocationNameRec(
                kindSelector: selector,
                object: "",
                type: "",
                zone: "",
                xtiAddressType: addrType,
                xtiAddress: addr
            )
        }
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
/// Verified against System 7.6.1/8.1 `lpch 31` (`FUN_00004700`, `FUN_0000495a`) and
/// Mac OS 9.2.2 `nlib -20987` (`FUN_10009044`, `FUN_10009304`) for **both** ADSP and TCP 3031:
/// - There is NO `'PBLK'` opcode, NO flags word, and NO wire length field.
/// - Each logical PPC message begins with a **12-byte (`0x0C`) header** written ONLY on the
///   first chunk of the message (`atMessageStart == true`):
///   - `+0x00..0x03`: `blockCreator` (`OSType`, 4 bytes — e.g. `eventClass` for Apple Events)
///   - `+0x04..0x07`: `blockType` (`OSType`, 4 bytes — e.g. `eventID` for Apple Events)
///   - `+0x08..0x0B`: `userData` (`UInt32 BE`, 4 bytes — `0` for Apple Events)
/// - Message end (`more == false`) is signaled exclusively by transport framing: ADSP `EOM`
///   over AppleTalk or COBS-ZPE `0x00` delimiter over TCP 3031.
/// - Continuation `PPCWrite` calls while `more == true` transmit raw payload bytes directly
///   without repeating the 12-byte header.
public struct PPCMessageBlock: Equatable, Sendable {
    /// Authentic Classic Mac OS PPC block header size (`0x0C` = 12 bytes: `blockCreator` +
    /// `blockType` + `userData`; verified in `lpch 31` `FUN_00004700` & `nlib -20987` `FUN_10009044`).
    public static let headerSize = 12

    /// 4-byte block creator (for Apple Events: `eventClass`, e.g. `'aevt'`, `'fndr'`, `'core'`, `'ascr'`).
    public let blockCreator: AEFourCC
    /// 4-byte block type (for Apple Events: `eventID`, e.g. `'oapp'`, `'rest'`, `'snoz'`, `'getd'`, `'ansr'`).
    public let blockType: AEFourCC
    /// Application-defined 32-bit `userData` tag (`0` for Apple Events per `scod -16463 @ 0x83f0`).
    public let userData: UInt32
    /// True if additional continuation chunks follow before EOM (`more == true`).
    public let more: Bool
    /// Block payload bytes (for Apple Events: 36-byte `HighLevelEventMsg` + Classic wire `'aevt'` body).
    public let data: Data

    public init(
        blockCreator: AEFourCC,
        blockType: AEFourCC,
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

    /// Encode only the 12-byte Classic PPC block header (`blockCreator` + `blockType` + `userData`).
    public func encodeHeader() -> Data {
        var out = Data()
        out.reserveCapacity(Self.headerSize)
        // +0x00..0x03: blockCreator
        AEDescCodec.appendFourCC(&out, blockCreator)
        // +0x04..0x07: blockType
        AEDescCodec.appendFourCC(&out, blockType)
        // +0x08..0x0B: userData (BE32)
        AEDescCodec.appendBE32(&out, userData)
        return out
    }

    /// Encode the first (or complete) PPC message block: 12-byte header immediately followed by `data`.
    public func encode() -> Data {
        var out = encodeHeader()
        out.reserveCapacity(Self.headerSize + data.count)
        out.append(data)
        return out
    }

    /// Decode a complete EOM/COBS-delimited PPC message (`12-byte header + payload`) into a ``PPCMessageBlock``.
    public static func decode(_ frame: Data, more: Bool = false) throws -> PPCMessageBlock {
        guard frame.count >= headerSize else {
            throw PPCError.truncated(expected: headerSize, available: frame.count, context: "PPCMessageBlock")
        }
        var cursor = BinaryCursor(data: frame)
        let creator = try cursor.readFourCC(context: "PPCMessageBlock.blockCreator")
        let type = try cursor.readFourCC(context: "PPCMessageBlock.blockType")
        let userData = try cursor.readBE32(context: "PPCMessageBlock.userData")
        let payload = try cursor.readData(count: cursor.remaining, context: "PPCMessageBlock.payload")
        return PPCMessageBlock(
            blockCreator: creator,
            blockType: type,
            userData: userData,
            more: more,
            data: payload
        )
    }
}

// MARK: - PPC Session Control Messages ('LPRT', 'LRSP', 'SREQ', 'ACNT', 'ARSP', 'SAPT', 'SREJ', 'UREJ')

/// Structured PPC Toolbox session control messages shared across Classic ADSP and Mac OS 9.2.2
/// `eppc://` TCP 3031 (verified byte-for-byte against System 7.6.1/8.1 `lpch 31`, Mac OS 9.2.2
/// `nlib -20987`, and *Inside Macintosh: IAC*, Ch. 11).
///
/// Note: `PPCEnd` has NO wire control message (`FUN_100073fc` / `FUN_100028c8`) — it closes
/// the underlying ADSP/TCP connection directly.
public enum PPCControlMessage: Equatable, Sendable {
    /// `IPCListPorts` request (`'LPRT'`, 114 bytes / `0x72`).
    case listPorts(startIndex: UInt16, requestCount: UInt16, matchPort: PPCPortRec, userName: String)
    /// `IPCListPorts` second-message completion trailer (`'LRSP'` + `BE16 actualCount`, 6 bytes;
    /// verified in `lpch 31` `FUN_00003ab2`/`454a` and `nlib -20987` `FUN_10008288`/`8e80`).
    case listPortsResponse(actualCount: UInt16)
    /// `PPCStart` session start request (`'SREQ'` / `BE_IPCStartBlk`, 290 bytes / `0x122`).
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
    /// Session Accepted (`'SAPT'` + `BE32(0)`, 8 bytes; no wire `sessionRefNum` — both peers
    /// allocate their own local `PPCSessRefNum` via `FUN_1000a13c`).
    case sessionAccept
    /// System or authentication rejection (`'SREJ'` + `BE32 reasonCode`, 8 bytes; codes `1..7`).
    case sessionReject(code: UInt32)
    /// Application-level `PPCReject(rejectInfo)` (`'UREJ'` + `BE32 rejectInfo`, 8 bytes -> `-912`).
    case userReject(rejectInfo: UInt32)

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
            // 0x50..0x71: 34B padding/Str32 (server zeroes +0x50 in FUN_10008518; total = 114 B / 0x72)
            appendStr32Padded(&out, userName)

        case .listPortsResponse(let actualCount):
            // 6-byte 'LRSP' trailer (nlib -20987 FUN_10008e80 / lpch 31 FUN_0000454a):
            // 0x00..0x03: 'LRSP'
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeListPortsResponse)
            // 0x04..0x05: actualCount (BE16)
            AEDescCodec.appendBE16(&out, actualCount)

        case .sessionStart(let userData, let srcPort, let dstPort, let srcLoc, let userName):
            // Verified against lpch 31 FUN_00003580 & nlib -20987 FUN_10007c7c (290 bytes / 0x122):
            // 0x00..0x03: 'SREQ'
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeSessionRequest)
            // 0x04..0x07: userData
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

        case .sessionAccept:
            // Verified in lpch 31 FUN_000031fe & nlib -20987 FUN_10007670/7aa4:
            // 'SAPT' + BE32(0) (8 bytes, no wire sessionRefNum).
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeSessionAccept)
            AEDescCodec.appendBE32(&out, 0)

        case .sessionReject(let code):
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeSessionReject)
            AEDescCodec.appendBE32(&out, code)

        case .userReject(let rejectInfo):
            AEDescCodec.appendFourCC(&out, PPCConstants.opcodeUserReject)
            AEDescCodec.appendBE32(&out, rejectInfo)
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

        case PPCConstants.opcodeListPortsResponse:
            guard data.count >= 6 else {
                throw PPCError.truncated(expected: 6, available: data.count, context: "'LRSP'")
            }
            let actualCount = try cursor.readBE16(context: "'LRSP'.actualCount")
            return .listPortsResponse(actualCount: actualCount)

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
            _ = try cursor.readBE32(context: "'SAPT'.reserved")
            return .sessionAccept

        case PPCConstants.opcodeSessionReject:
            let code = try cursor.readBE32(context: "'SREJ'.code")
            return .sessionReject(code: code)

        case PPCConstants.opcodeUserReject:
            let rejectInfo = try cursor.readBE32(context: "'UREJ'.rejectInfo")
            return .userReject(rejectInfo: rejectInfo)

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

// MARK: - EPPC 12-Byte Symmetric Version Handshake & COBS-ZPE Framing

/// Symmetric 12-byte unframed TCP handshake exchanged at the start of every Mac OS 9.2.2
/// `eppc://` (port 3031) connection (verified in `nlib -20987 PPCToolbox`: `PackedData @
/// 0x100101a8`, `FUN_10006c20` client, `FUN_10006e7c` server, `FUN_10006b54` validator):
/// - **Client -> Server**: `'PPCT'` + `BE32(minVersion=0)` + `BE32(maxVersion=0)`
/// - **Server -> Client**: `'PPCT'` + `BE32(minVersion=0)` + `BE32(maxVersion=0)`
/// - **Both sides validate (`FUN_10006b54`)**:
///   `magic == 'PPCT' && peerMin <= myMax && myMin <= peerMax`, negotiating
///   `min(peerMax, myMax)`.
public struct EPPCHandshake: Equatable, Sendable {
    public static let wireSize = 12
    public static let versionError: UInt32 = 0xFFFF_FFFF

    /// Minimum supported protocol version (`0` on Mac OS 9.2.2).
    public let minVersion: UInt32
    /// Maximum supported protocol version (`0` on Mac OS 9.2.2).
    public let maxVersion: UInt32

    public init(minVersion: UInt32, maxVersion: UInt32) {
        self.minVersion = minVersion
        self.maxVersion = maxVersion
    }

    /// Standard Mac OS 9.2.2 symmetric handshake constant (`50 50 43 54 00 00 00 00 00 00 00 00`,
    /// `nlib -20987` `PackedData @ 0x100101a8`).
    public static let macOS9 = EPPCHandshake(
        minVersion: PPCConstants.eppcVersion0,
        maxVersion: PPCConstants.eppcVersion0
    )

    /// Build a symmetric version-range handshake (`minVersion...maxVersion`).
    public static func offer(
        minVersion: UInt32 = PPCConstants.eppcVersion0,
        maxVersion: UInt32 = PPCConstants.eppcVersion0
    ) -> EPPCHandshake {
        EPPCHandshake(minVersion: minVersion, maxVersion: maxVersion)
    }

    /// Negotiate a protocol version against `peer` using Mac OS 9.2.2's symmetric range-overlap
    /// check (`nlib -20987` `FUN_10006b54`).
    ///
    /// Returns `min(peer.maxVersion, self.maxVersion)` when `peer.minVersion <= self.maxVersion`
    /// and `self.minVersion <= peer.maxVersion` (and neither side sent `versionError`), or `nil`
    /// when version ranges do not overlap.
    public func negotiate(with peer: EPPCHandshake) -> UInt32? {
        guard peer.minVersion != Self.versionError,
              peer.maxVersion != Self.versionError,
              peer.minVersion <= maxVersion,
              minVersion <= peer.maxVersion else {
            return nil
        }
        return min(peer.maxVersion, maxVersion)
    }

    /// Encode into 12 big-endian bytes (`'PPCT'` + `minVersion` + `maxVersion`).
    public func encode() -> Data {
        var out = Data()
        out.reserveCapacity(Self.wireSize)
        AEDescCodec.appendFourCC(&out, PPCConstants.protocolMagic)
        AEDescCodec.appendBE32(&out, minVersion)
        AEDescCodec.appendBE32(&out, maxVersion)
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
        let minV = try cursor.readBE32(context: "EPPCHandshake.minVersion")
        let maxV = try cursor.readBE32(context: "EPPCHandshake.maxVersion")
        return EPPCHandshake(minVersion: minV, maxVersion: maxV)
    }
}

/// Stuart Cheshire's **Consistent Overhead Byte Stuffing with Zero Pair Elimination (COBS-ZPE)**,
/// used as the `0x00`-delimited message framing layer in Mac OS 9.2.2 `eppc://` (port 3031)
/// (verified instruction-for-instruction against Mac OS 9.2.2 `nlib -20987 PPCToolbox`:
/// `FUN_1000bf9c` encoder and `FUN_1000c10c` decoder; Cheshire & Baker, IEEE/ACM ToN 1999).
///
/// Code byte table (never emits `0x00` inside an encoded body; `0x00` strictly terminates frames):
/// - `0x01...0xCF`: copy `(code - 1)` (`0..206`) non-zero literals + `1` trailing zero
///   (suppressed to `0` zeros immediately before `0x00` frame delimiter).
/// - `0xD0`: copy `207` (`0xCF`) non-zero literals + `0` trailing zeros.
/// - `0xD1`, `0xD2`, `0xFF`: invalid (decoder aborts).
/// - `0xD3...0xDF`: `0` literals + `(code & 0x0F)` (`3..15`) trailing zeros
///   (suppressed by `1` to `(code & 0x0F) - 1` (`2..14`) zeros immediately before `0x00`!).
/// - `0xE0...0xFE`: copy `(code & 0x1F)` (`0..30`) non-zero literals + `2` trailing zeros
///   (suppressed by `1` to `1` zero immediately before `0x00`!).
///
/// **Verified Mac OS 9.2.2 examples (`FUN_1000bf9c` / `FUN_1000c10c`):**
/// - Empty payload `""` -> `01 00`
/// - `[0x00]` -> `e0 00`
/// - `[0x00, 0x00]` -> `d3 00`
/// - 20 zero bytes -> `df d6 00` (`15 + (6 - 1) = 20`)
/// - `'SAPT' + BE32(0) + 20 zero trailer` (28 B) -> `e4 53 41 50 54 df d8 00`
public enum COBSZPE {
    /// Encode `input` into a zero-free COBS-ZPE body (without the trailing `0x00` delimiter),
    /// matching Mac OS 9.2.2 `nlib -20987` `FUN_1000bf9c` byte-for-byte.
    public static func encode(_ input: Data) -> Data {
        let bytes = Array(input)
        // Reserve initial code byte slot (`out[codeIdx]`) and track pending code byte `code`.
        // Note: empty input commits `code = 0x01`, producing `01` (+ `00` delimiter = `01 00`).
        var out: [UInt8] = [0x01]
        out.reserveCapacity(bytes.count + bytes.count / 207 + 2)
        var codeIdx = 0
        var code: UInt8 = 0x01

        for byte in bytes {
            if byte == 0x00 {
                // Zero byte transitions (`FUN_1000bf9c` @ 0x1000bff4..0x1000c044):
                // - 0xD3..0xDE: grow zero run up to 0xDF (15 zeros; 14 if at EOF)
                // - 0xE0 (0 lits + 1 zero seen, waiting for EOF): promote to 0xD3 (2 zeros at EOF)
                // - 0x01..0x1F (0..30 lits + 0 zeros): promote via `code &- 0x21` -> 0xE0..0xFE
                // - otherwise (0x20..0xCF, 0xDF, 0xE1..0xFE): commit `code` and start new 0x01 block
                if (code & 0xF0) == 0xD0 && code < 0xDF {
                    code &+= 1
                } else if code == 0xE0 {
                    code = 0xD3
                } else if code < 0x20 {
                    code = code &- 0x21
                } else {
                    out[codeIdx] = code
                    codeIdx = out.count
                    out.append(0x01)
                    code = 0x01
                }
            } else {
                // Non-zero literal transitions (`FUN_1000bf9c` @ 0x1000c048..0x1000c0e4):
                // If `code` was tentatively holding trailing zeros for EOF suppression,
                // convert it to its non-EOF equivalent (emitting 1 fewer trailing zero since
                // the next block is NOT `0x00`) and begin a fresh literal block!
                var currentCode = code
                if (code & 0xE0) == 0xE0 {
                    // 0xE0..0xFE -> 0x01..0x1F (same literal count, 1 trailing zero instead of 2)
                    out[codeIdx] = code &+ 0x21
                    codeIdx = out.count
                    out.append(0x01)
                    currentCode = 0x01
                } else if code == 0xD3 {
                    // 2 zeros followed by non-zero -> 0xE0 (0 lits + 2 zeros when not at EOF)
                    out[codeIdx] = 0xE0
                    codeIdx = out.count
                    out.append(0x01)
                    currentCode = 0x01
                } else if (code & 0xF0) == 0xD0 {
                    // 0xD4..0xDF (3..14 zeros followed by non-zero) -> 0xD3..0xDE
                    out[codeIdx] = code &- 1
                    codeIdx = out.count
                    out.append(0x01)
                    currentCode = 0x01
                }

                out.append(byte)
                code = currentCode &+ 1
                // Full 207-literal block (0xD0 = 207 literals, 0 trailing zeros): commit & open new slot.
                if currentCode == 0xCF {
                    out[codeIdx] = code // 0xD0
                    codeIdx = out.count
                    out.append(0x01)
                    code = 0x01
                }
            }
        }

        out[codeIdx] = code
        return Data(out)
    }

    /// Encode `input` and append the terminating `0x00` frame delimiter byte.
    public static func encodeFrame(_ input: Data) -> Data {
        var framed = encode(input)
        framed.append(0x00)
        return framed
    }

    /// Decode a COBS-ZPE body (excluding the terminating `0x00` frame delimiter),
    /// matching Mac OS 9.2.2 `nlib -20987` `FUN_1000c10c` byte-for-byte.
    ///
    /// Per `FUN_1000c10c @ 0x1000c194..0x1000c20c`, EVERY zero-emitting code (`0x01..0xCF`,
    /// `0xD3..0xDF`, and `0xE0..0xFE`) emits `zeros - 1` zero bytes unconditionally, and emits
    /// the final zero byte ONLY when followed by another non-zero code byte (i.e. NOT at end
    /// of frame immediately before the `0x00` delimiter).
    public static func decode(_ encoded: Data) throws -> Data {
        let bytes = Array(encoded)
        var out = Data()
        out.reserveCapacity(bytes.count)

        var i = 0
        while i < bytes.count {
            let code = bytes[i]
            i += 1

            let litLen: Int
            let trailingZeros: Int

            if code == 0x00 {
                throw PPCError.invalidCOBSFrame("Unexpected 0x00 delimiter inside COBS-ZPE body")
            } else if code == 0xD1 || code == 0xD2 || code == 0xFF {
                // Invalid control codes (`FUN_1000c10c @ 0x1000c1e8`: returns NULL pointer).
                throw PPCError.invalidCOBSFrame("Invalid COBS-ZPE code byte 0x\(String(code, radix: 16))")
            } else if code == 0xD0 {
                // 207 literal non-zero bytes, 0 trailing zeros.
                litLen = 0xCF
                trailingZeros = 0
            } else if (code & 0xF0) == 0xD0 {
                // 0xD3..0xDF: 0 literals + (code & 0x0F) zeros (3..15; 2..14 at end of frame).
                litLen = 0
                trailingZeros = Int(code & 0x0F)
            } else if (code & 0xE0) == 0xE0 {
                // 0xE0..0xFE: (code & 0x1F) literals (0..30) + 2 zeros (1 at end of frame).
                litLen = Int(code & 0x1F)
                trailingZeros = 2
            } else {
                // 0x01..0xCF: (code - 1) literals (0..206) + 1 zero (0 at end of frame).
                litLen = Int(code) - 1
                trailingZeros = 1
            }

            guard i + litLen <= bytes.count else {
                throw PPCError.invalidCOBSFrame("Truncated COBS-ZPE literal run of \(litLen) bytes")
            }
            if litLen > 0 {
                out.append(contentsOf: bytes[i..<(i + litLen)])
                i += litLen
            }

            if trailingZeros > 0 {
                // Emit `trailingZeros - 1` zeros unconditionally; emit the last zero ONLY if
                // more code bytes follow (not immediately before the `0x00` frame delimiter).
                let zerosToEmit = (i < bytes.count) ? trailingZeros : (trailingZeros - 1)
                if zerosToEmit > 0 {
                    out.append(contentsOf: repeatElement(UInt8(0), count: zerosToEmit))
                }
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

    /// Compute the 20-byte HMAC-SHA1 tag of `message` using `key` (standard RFC 2104).
    public static func hmacSHA1(key: Data, message: Data) -> Data {
        hmacSHA1Internal(key: key, message: message, innerDigestLength: 20)
    }

    /// Compute Mac OS 9.2.2's authentic truncated-inner HMAC-SHA1 (`nlib -20987 PPCToolbox`
    /// `FUN_1000c41c @ 0x1000c4a0`: `li r5, 0x10`!).
    ///
    /// Authentic Apple bug verified directly from PowerPC disassembly of Mac OS 9.2.2 `System`
    /// -> `nlib` ID `-20987` (`PPCToolbox`, PEF `Joy!peff`):
    /// ```
    /// 1000c488  addi  r4, r29, 0x40   ; k_opad (64 bytes)
    /// 1000c48c  li    r5, 0x40
    /// 1000c490  bl    0x1000e108      ; SHA1_Update(ctx, k_opad, 64)
    /// 1000c49c  or    r4, r30, r30    ; inner SHA-1 digest (20 bytes)
    /// 1000c4a0  li    r5, 0x10        ; <--- 16 BYTES (0x10), NOT 20 (0x14)!!
    /// 1000c4a4  bl    0x1000e108      ; SHA1_Update(ctx, inner_digest, 16)
    /// 1000c4b4  bl    0x1000e208      ; SHA1_Final(out_digest_20B, ctx)
    /// ```
    /// `HMAC_MacOS9(key, msg) = SHA1((key ^ 0x5c*64) || SHA1((key ^ 0x36*64) || msg)[0..<16])`,
    /// outputting the full 20-byte outer SHA-1 digest. Used by Mac OS 9.2.2 in **both**
    /// `PBKDF2` key derivation (`FUN_100022c8` -> `FUN_1000c41c`) and post-`'SAPT'` chained
    /// COBS frame MACs (`FUN_10002c9c`/`FUN_10002df0` -> `FUN_1000c41c`).
    public static func macOS9HMACSHA1(key: Data, message: Data) -> Data {
        hmacSHA1Internal(key: key, message: message, innerDigestLength: 16)
    }

    private static func hmacSHA1Internal(key: Data, message: Data, innerDigestLength: Int) -> Data {
        let blockSize = 64
        var keyBytes = Array(key)
        if keyBytes.count > blockSize {
            keyBytes = Array(sha1(key))
        }
        if keyBytes.count < blockSize {
            keyBytes.append(contentsOf: repeatElement(UInt8(0), count: blockSize - keyBytes.count))
        }

        var oKeyPad = Data(capacity: blockSize + innerDigestLength)
        var iKeyPad = Data(capacity: blockSize + message.count)
        for byte in keyBytes {
            oKeyPad.append(byte ^ 0x5C)
            iKeyPad.append(byte ^ 0x36)
        }
        iKeyPad.append(message)
        let innerHash = sha1(iKeyPad)
        // Standard RFC 2104 feeds all 20 bytes; Mac OS 9.2.2 FUN_1000c41c feeds only 16 bytes!
        oKeyPad.append(innerHash.prefix(innerDigestLength))
        return sha1(oKeyPad)
    }

    /// Derive `keyLength` bytes using standard PBKDF2-HMAC-SHA1 (RFC 2898 §5.2).
    public static func pbkdf2HMACSHA1(
        password: Data,
        salt: Data,
        iterations: Int,
        keyLength: Int
    ) -> Data {
        pbkdf2Internal(
            password: password,
            salt: salt,
            iterations: iterations,
            keyLength: keyLength,
            prf: hmacSHA1
        )
    }

    /// Derive `keyLength` bytes using Mac OS 9.2.2's authentic PBKDF2 (`nlib -20987`
    /// `FUN_1000236c` -> `FUN_1000e4a0` -> `FUN_1000e378` -> `FUN_100022c8` -> `FUN_1000c41c`),
    /// which uses ``macOS9HMACSHA1(key:message:)`` (16-byte inner SHA-1 digest truncation) as its PRF.
    public static func macOS9PBKDF2HMACSHA1(
        password: Data,
        salt: Data,
        iterations: Int,
        keyLength: Int
    ) -> Data {
        pbkdf2Internal(
            password: password,
            salt: salt,
            iterations: iterations,
            keyLength: keyLength,
            prf: macOS9HMACSHA1
        )
    }

    private static func pbkdf2Internal(
        password: Data,
        salt: Data,
        iterations: Int,
        keyLength: Int,
        prf: (Data, Data) -> Data
    ) -> Data {
        guard iterations > 0, keyLength > 0 else { return Data() }
        let blockCount = (keyLength + 19) / 20
        var derived = Data()
        derived.reserveCapacity(blockCount * 20)

        for blockIndex in 1...blockCount {
            var saltPlusIndex = salt
            AEDescCodec.appendBE32(&saltPlusIndex, UInt32(blockIndex))
            var u = prf(password, saltPlusIndex)
            var t = Array(u)
            if iterations > 1 {
                for _ in 2...iterations {
                    u = prf(password, u)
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
    /// with the 8-byte zero-padded password key (standard FIPS-46 DES, NO 1-bit key shift;
    /// verified in System 7.6.1 `lpch 31 @ 0x27d3c` and Mac OS 9.2.2 `nlib -20987` `FUN_100005e8`
    /// with `mode = 1`).
    public static func classicDESResponse(challenge: Data, password: String) throws -> Data {
        guard challenge.count == 8 else {
            throw PPCError.protocolError("Auth challenge must be exactly 8 bytes")
        }
        let key = classicPasswordBlock(password)
        return try DESEncryptor.encrypt(challenge, key: key)
    }

    /// Mac OS 9.2.2 `eppc://` v0 key derivation & challenge response (`nlib -20987` `FUN_10001384`,
    /// `FUN_100014d0`, `FUN_1000236c`, `FUN_1000c41c @ 0x1000c4a0`):
    /// - Derives a 20-byte session key via `PBKDF2_HMAC_MacOS9(password_8B, challenge_8B, 1000, 20)`
    ///   (using Mac OS 9.2.2's authentic 16-byte inner SHA-1 truncation quirk!).
    /// - Encrypts `challenge_8B` with standard DES-ECB (`mode = 1`, no key shift) using
    ///   `derivedKey[0..<8]` to produce the 8-byte `'ARSP'` payload.
    public static func eppcV0Auth(
        challenge: Data,
        password: String
    ) throws -> (response: Data, sessionKey: Data) {
        guard challenge.count == 8 else {
            throw PPCError.protocolError("EPPC challenge must be exactly 8 bytes")
        }
        let pwBlock = classicPasswordBlock(password)
        let sessionKey = macOS9PBKDF2HMACSHA1(password: pwBlock, salt: challenge, iterations: 1000, keyLength: 20)
        let desKey = Data(sessionKey.prefix(8))
        let encrypted = try DESEncryptor.encrypt(challenge, key: desKey)
        return (response: encrypted, sessionKey: sessionKey)
    }

    /// Compute the chained 20-byte Mac OS 9.2.2 HMAC-SHA1 trailer used on `eppc://` v0 frames
    /// after `'SAPT'` (`nlib -20987` `FUN_10002c9c`, `FUN_10002df0`, `FUN_1000c41c @ 0x1000c4a0`):
    /// `HMAC_MacOS9(sessionKey20, message || previousDigest20)` where `MAC_0 = 20 zero bytes`.
    public static func eppcV0ChainedMAC(
        sessionKey: Data,
        message: Data,
        previousDigest: Data
    ) -> Data {
        var input = Data(capacity: message.count + previousDigest.count)
        input.append(message)
        input.append(previousDigest)
        return macOS9HMACSHA1(key: sessionKey, message: input)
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

    /// `raw` without the password of an `eppc://` address, for logs and labels. Text that isn't such an
    /// address comes back unchanged. The user name and password are split the way `parse(_:)` splits them,
    /// but nothing is rejected, so an address that doesn't parse is safe to show as well.
    public static func redactingPassword(in raw: String) -> String {
        let prefix = "eppc://"
        guard let start = raw.firstIndex(where: { !$0.isWhitespace }),
              raw[start...].prefix(prefix.count).lowercased() == prefix else { return raw }
        let authorityStart = raw.index(start, offsetBy: prefix.count)
        let authorityEnd = raw[authorityStart...].firstIndex(of: "/") ?? raw.endIndex
        let authority = raw[authorityStart..<authorityEnd]
        guard let at = authority.lastIndex(of: "@"),
              let colon = authority[..<at].firstIndex(of: ":") else { return raw }
        return String(raw[..<colon]) + String(raw[at...])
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
