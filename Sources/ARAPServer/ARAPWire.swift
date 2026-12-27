// ARAPWire.swift
// ARAPServer
//
// Pure-Swift, WASI-safe wire codecs for the authentic Classic Mac OS
// AppleTalk Remote Access Protocol (ARAP 1.0 and ARAP 2.0):
// - 22-byte Startup Greeting (`0x0001` / `0x0002`, `0x02002008` / `0x01008000`,
//   `\x0dRemote Access`)
// - Outer flags byte (`0x10` = internal control, `0x50` = uncompressed AppleTalk data)
// - 4-byte reliable internal header (`[0x10][seqNum][opcodeHi][opcodeLo]`) +
//   mandatory 4-byte `INTERNAL_ACK` (`[0x10, seqNum, 0x00, 0x00]`)
// - Exact opcodes `0x0000..0x000D` (`SRVRVERSION`, `REMOTEVERS`, `AUTH_CHALLENGE`,
//   `AUTH_REQUEST`, `AUTH_RESULT`, `STARTINFOFROMSERVER` 100B,
//   `STARTINFOFROMREMOTE` 24B, `ZONELISTINFO`, `TICKLE`, `TIMELEFT`,
//   `TIMERESET`, `AUTH_RETRY`, `SERVER_FEATURE_INFO` 24B)
// - DES ECB mutual challenge-response with 1-bit left-shifted key (`byte << 1`)
// - AppleTalk Data Packet `[0x50, 0x00, 0x00, 0x02]` + Long DDP encapsulation.
//
// Authoritative Specifications & Verified Binary Citations:
// - Apple Open Transport Remote Access 3.1.3 (`OpenTpt Remote Access`, resource
//   `cd11` #11 `OTLib$ARAP`, `OTLib_ARAP.pef`, PowerPC PEF, SHA-256 `45f46fc6...`):
//   - 22B startup greeting: `FUN_100051f4`, `FUN_10005c4c`, `FUN_100106e4`
//   - Outer flags bit 6 (`0x40` = Data, `0x00` = Internal): `FUN_100103a8`,
//     `FUN_1000533c`, `FUN_10005820`
//   - Reliable stop-and-wait internal header & `0x0000` ACK: `FUN_10006c4c`,
//     `FUN_10006c80`, `FUN_10006f4c`, `FUN_10007120`, `FUN_10007318`
//   - Internal opcode dispatch & codecs (`0x0001..0x000D`): `FUN_10007554`,
//     `FUN_10009d9c`, `FUN_10009608`, `FUN_10008b64`, `FUN_10009e7c`,
//     `FUN_100096f4`, `FUN_10008c10`, `FUN_1000a014`, `FUN_10008228`,
//     `FUN_1000a18c`, `FUN_100084b0`, `FUN_1000a3c8`, `FUN_100085bc`,
//     `FUN_10009a30`, `FUN_10009114`, `FUN_1000a738`, `FUN_10008880`,
//     `FUN_1000a968`, `FUN_10009480`, `FUN_10007b44`, `FUN_10007c18`, `FUN_1000996c`
//   - DES key 1-bit left shift (`param_3 = 2`): `FUN_1000d4dc`, `FUN_1000de68`,
//     `FUN_1000df1c`, `FUN_1000e0ac`
// - Apple `RemoteAccessInterface.h` (`kOTARA*Err` `-5800..-5850`).
// - Apple Computer, "Inside AppleTalk, Second Edition" (1990), Ch. 1 & Ch. 4.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import AFPProtocol
public import AppleTalkCore
import Utilities

// MARK: - ARAP Wire Constants & Versions

/// Authentic Apple ARAP protocol version identifiers verified from `OTLib_ARAP.pef`
/// (`FUN_10005c4c`, `FUN_10009d9c`, `FUN_10008b64`).
///
/// Wire encoding: 32-bit big-endian unsigned integer sent in both the 22-byte Startup
/// Greeting (`+4..+7`) and `SRVRVERSION`/`REMOTEVERS` (`0x0001`/`0x0002`).
public enum ARAPVersion: UInt32, Equatable, Comparable, Codable, Sendable {
    /// AppleTalk Remote Access Protocol 1.0 (`0x01008000`, `OTLib_ARAP.pef` `FUN_10005c4c`).
    case v1_0 = 0x0100_8000
    /// AppleTalk Remote Access Protocol 2.0 (`0x02002008`, `OTLib_ARAP.pef` `FUN_10005c4c`, `FUN_10009d9c`).
    case v2_0 = 0x0200_2008

    /// Human-readable version label for logs, CLI output, and Platinum GUI.
    public var displayName: String {
        switch self {
        case .v1_0: return "ARAP 1.0"
        case .v2_0: return "ARAP 2.0"
        }
    }

    public static func < (lhs: ARAPVersion, rhs: ARAPVersion) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Wire constants for authentic Apple ARAP 1.0/2.0 packet framing, outer flags,
/// startup greeting, reliable internal retransmission, and DDP encapsulation
/// (`OTLib_ARAP.pef` & `OTLib_AR2.pef`).
public enum ARAPConstants {
    /// Outer flags bit 6 (`0x40`): **`1` = AppleTalk Data Packet**, **`0` = ARAP Internal
    /// Control Packet** (`OTLib_ARAP.pef` `FUN_100103a8`: `if (isData) flags = 0x40; *p = flags | 0x10`;
    /// `FUN_10005820`: `(pkt[0] & 0x40) == 0` dispatches to internal handler `FUN_10005c24`).
    public static let flagData: UInt8 = 0x40
    /// Outer flags bit 5 (`0x20`): Smart Buffering token reference (compressed chunk).
    public static let flagSmartBufToken: UInt8 = 0x20
    /// Outer flags bit 4 (`0x10`): Last / complete packet segment (always set on uncompressed packets).
    public static let flagLast: UInt8 = 0x10
    /// Outer flags bit 3 (`0x08`): Smart Buffering offset/length sub-range present (when bit 5 = 1).
    public static let flagSmartBufRange: UInt8 = 0x08
    /// Outer flags bit 2 (`0x04`): Smart Buffering insert current chunk into history dictionary.
    public static let flagSmartBufInsertChunk: UInt8 = 0x04
    /// Outer flags bit 1 (`0x02`): Smart Buffering insert entire packet into history dictionary.
    public static let flagSmartBufInsertPacket: UInt8 = 0x02

    /// Complete ARAP internal control packet flags byte (`0x10` = `flagLast`, bit 6 = 0;
    /// `OTLib_ARAP.pef` `FUN_10006f4c`, `FUN_10007120`, `FUN_100103a8`).
    public static let flagsInternalPacket: UInt8 = flagLast
    /// Complete uncompressed AppleTalk data packet flags byte (`0x50` = `flagData | flagLast`,
    /// bit 6 = 1; `OTLib_ARAP.pef` `FUN_1000533c`, `FUN_10005778`, `FUN_100103a8`).
    public static let flagsDataPacket: UInt8 = flagData | flagLast

    /// Maximum legal AR2 upper-layer packet length (`5000` bytes per `OTLib_AR2.pef` `FUN_10002838`).
    public static let maxPacketLength: Int = 5000
    /// Maximum AppleTalk Long DDP packet size (`599` bytes = 13B header + 586B payload,
    /// enforced by `OTLib_ARAP.pef` `FUN_10005820`).
    public static let maxDDPPacketLength: Int = 599

    /// Exact byte length of the pre-handshake Startup Greeting packet (`0x16` = 22 bytes,
    /// `OTLib_ARAP.pef` `FUN_100051f4`, `FUN_10005c4c`).
    public static let startupGreetingLength: Int = 22
    /// Exact protocol identification string carried as a 14-byte Pascal string
    /// (`0x0D "Remote Access"`) at offset `+8..+21` of the 22-byte Startup Greeting
    /// (`OTLib_ARAP.pef` `PackedData + 0x68d`, verified by `FUN_100106e4`).
    public static let startupProtocolString: String = "Remote Access"

    /// Fixed byte size of Pascal string buffers in `AUTH_REQUEST` (`+24..+57`) and
    /// `STARTINFOFROMSERVER` (`serverZone` `+24..+57`, `serverName` `+58..+91`):
    /// 1-byte length + up to 32 MacRoman chars + trailing zero padding = 34 bytes.
    public static let fixedPascalStringFieldLength: Int = 34

    /// Sentinel value (`0xFFFFFFFF`) indicating unlimited connect time in
    /// `STARTINFOFROMSERVER` (`0x0006`) and `TICKLE` (`0x0009`) (`OTLib_ARAP.pef` `FUN_1000a3c8`).
    public static let unlimitedConnectTime: UInt32 = 0xFFFF_FFFF

    /// Server `TIMELEFT` (`0x000A`) warning threshold: 141 seconds (`0x8D`, `OTLib_ARAP.pef` `FUN_1000a968`).
    public static let timeLeftWarningThresholdSeconds: UInt32 = 141

    /// Periodic `TICKLE` (`0x0009`) interval: 20,000 ms (`OTLib_ARAP.pef` `FUN_1000cc48`).
    public static let tickleIntervalMilliseconds: Int = 20_000

    /// Stop-and-wait retransmit interval for unACKed internal control commands: 2,000 ms,
    /// up to 120 (`0x78`) retries (`OTLib_ARAP.pef` `FUN_10006f4c`, `FUN_10007318`).
    public static let internalRetransmitIntervalMilliseconds: Int = 2_000
    public static let internalMaxRetries: Int = 120

    /// Default TCP listening port for WiModem232 / emulator serial-over-TCP ARAP dial-in.
    public static let defaultTCPPort: UInt16 = 2323
    /// Default serial baud rate for Classic Mac ARAP async links (57,600 bps).
    public static let defaultBaudRate: UInt32 = 57_600
    /// Default virtual AppleTalk network number assigned to ARAP dial-in clients.
    public static let defaultNetwork: UInt16 = 500
    /// Default AppleTalk zone name advertised for the ARAP dial-in network.
    public static let defaultZone: String = "Dial-In"
    /// Default ARAP server name displayed during authentication & in `STARTINFOFROMSERVER`.
    public static let defaultServerName: String = "AfterTalk ARAP"

    /// Length in bytes of an ARAP DES authentication challenge or response block (64 bits).
    public static let desBlockLength: Int = 8

    /// LLAP type `0x01`: Short DDP header (5 bytes, *Inside AppleTalk* Ch. 1 Fig. 1-4 & Ch. 4 Fig. 4-3).
    public static let lapTypeShortDDP: UInt8 = 0x01
    /// LLAP type `0x02`: Long DDP header (13 bytes, *Inside AppleTalk* Ch. 1 Fig. 1-4 & Ch. 4 Fig. 4-4;
    /// canonical LLAP type emitted by `OTLib_ARAP.pef` `FUN_1000533c`).
    public static let lapTypeLongDDP: UInt8 = 0x02
}

/// Authentic ARAP 2.0 internal control message command opcodes (bytes 2–3 BE of the
/// 4-byte `[0x10, seqNum, opcodeHi, opcodeLo]` header) recovered verbatim from
/// `OTLib_ARAP.pef` `FUN_10007554` (jump table at `PackedData + 0x6a0`).
public enum ARAPInternalCommand: UInt16, Equatable, Sendable {
    /// `INTERNAL_ACK` (`0x0000`, Bidir, 4 B) — explicit ACK `[0x10, seq, 0x00, 0x00]` (`FUN_10007120`).
    case ack = 0x0000
    /// `SRVRVERSION` (`0x0001`, S→C, 12 B) — server version range (`FUN_10009d9c`).
    case serverVersion = 0x0001
    /// `REMOTEVERS` (`0x0002`, C→S, 10 B) — client selected version + status (`FUN_10009608`, `FUN_10008b64`).
    case remoteVersion = 0x0002
    /// `AUTH_CHALLENGE` (`0x0003`, S→C, 20 B) — auth type, 8B serverRand, access flags (`FUN_10009e7c`).
    case authChallenge = 0x0003
    /// `AUTH_REQUEST` (`0x0004`, C→S, 58 B) — clientRand, DES(serverRand), guest flag, 34B userName (`FUN_100096f4`, `FUN_10008c10`).
    case authRequest = 0x0004
    /// `AUTH_RESULT` (`0x0005`, S→C, 16 B) — result, DES(clientRand), retryAction (`FUN_1000a014`, `FUN_10008228`).
    case authResult = 0x0005
    /// `STARTINFOFROMSERVER` (`0x0006`, S→C, 100 B) — buffer sizes, server/appear net+node, zone, server name (`FUN_1000a3c8`).
    case startInfoFromServer = 0x0006
    /// `STARTINFOFROMREMOTE` (`0x0007`, C→S, 24 B) — negotiated buffer sizes, client local net+node, opts (`FUN_10009a30`, `FUN_10009114`).
    case startInfoFromRemote = 0x0007
    /// `ZONELISTINFO` (`0x0008`, S→C, 5+ B) — `isLast` flag + concatenated Pascal zone strings (`FUN_1000a738`, `FUN_10008880`).
    case zoneListInfo = 0x0008
    /// `TICKLE` (`0x0009`, Bidir, 10 B) — net + remaining connect seconds (`FUN_1000a968`, `FUN_10009480`).
    case tickle = 0x0009
    /// `TIMELEFT` / `TIMED_SHUTDOWN` (`0x000A`, S→C, 8 B) — remaining seconds warning (`FUN_10007b44`).
    /// Note: ARAP has NO `0x000A` Disconnect command; clean teardown uses AR2/MNP4 `LD` (`FUN_10004b14`).
    case timeLeft = 0x000A
    /// `TIMERESET` / `CANCEL_SHUTDOWN` (`0x000B`, S→C, 8 B) — updated remaining seconds (`FUN_10007c18`).
    case timeReset = 0x000B
    /// `AUTH_RETRY` / `AUTH_CANCEL` (`0x000C`, Bidir, 6 B) — auth retry (`0`) or cancel (`1`) (`FUN_1000996c`).
    case authRetry = 0x000C
    /// `SERVER_FEATURE_INFO` (`0x000D`, S→C, 24 B) — feature flags & password policy sent right after `AUTH_RESULT` (`FUN_1000a18c`).
    case serverFeatureInfo = 0x000D
}

/// Bitmask carried in `AUTH_CHALLENGE` (`0x0003`) `serverAccessFlags` (`+16..+19`,
/// `OTLib_ARAP.pef` `FUN_10009e7c`, `FUN_10008c10`).
public struct ARAPServerAccessFlags: OptionSet, Equatable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// Bit 0 (`0x00000001`): Guest login is permitted on this server (`FUN_10008c10` checks `flags & 1`).
    public static let guestAllowed = ARAPServerAccessFlags(rawValue: 0x0000_0001)
}

/// Retry action indicator carried in `AUTH_RESULT` (`0x0005`, `+14..+15`, `u16 BE`)
/// per `OTLib_ARAP.pef` `FUN_1000a014`, `FUN_10008228`, `FUN_10008ec8`.
public enum ARAPAuthRetryAction: UInt16, Equatable, Sendable {
    /// Authentication succeeded (`0`).
    case ok = 0
    /// Fatal failure; disconnect without prompting for retry (`1`).
    case failDisconnect = 1
    /// Recoverable auth failure; client may prompt user and send `0x000C AUTH_RETRY` (`2`).
    case allowRetry = 2
}

/// Authentic Classic Mac OS Apple Remote Access `OSErr` status codes verified in
/// `OTLib_ARAP.pef` (`FUN_10008004`, `FUN_10008228`, `FUN_10008c10`, `FUN_10008ec8`,
/// `FUN_1000c170`) and Apple's `RemoteAccessInterface.h`.
public enum ARAPResultCode: Int16, Equatable, Sendable {
    /// Operation or authentication succeeded (`noErr` = `0`).
    case ok = 0
    /// Protocol version or auth-type mismatch (`-5820` = `0xE944`, `FUN_10008004`, `FUN_100080c8`).
    case versionMismatch = -5820
    /// Unknown user or fatal authentication failure (`-5821` = `0xE943`, `FUN_1000c170`, `FUN_10008228`).
    case userNotFound = -5821
    /// Bad password / DES challenge verification failed (`-5822` = `0xE942`, `FUN_10008ec8`, `FUN_10008228`).
    case invalidCredentials = -5822
    /// No free AppleTalk node IDs remain on the ARAP virtual network.
    case noNodeAvailable = -5824
    /// Server or administrator terminated the dial-in session (signaled via AR2 `LD`).
    case serverDisconnect = -5825
    /// Guest login attempted when server policy disables guest access (`-5826` = `0xE93E`, `FUN_10008c10`).
    case guestNotAllowed = -5826
    /// Password expired; client must re-authenticate (`-5850` = `0xE926`, `FUN_10008228`).
    case passwordExpired = -5850
}

/// Errors thrown while decoding ARAP startup greetings, stream packets, or internal control payloads.
public enum ARAPWireError: Error, Equatable, Sendable {
    case packetTooLong(Int)
    case truncatedPacket
    case invalidStartupGreeting(String)
    case invalidFlags(UInt8)
    case unknownInternalCommand(UInt16)
    case invalidVersion(UInt32)
    case invalidChallengeLength(Int)
    case malformedDDPEnvelope
    case cryptoFailure(String)
}

// MARK: - Phase 1: 22-Byte Startup Greeting Packet (`OTLib_ARAP.pef` `FUN_100051f4` / `FUN_10005c4c`)

/// Mandatory 22-byte (`0x16`) Startup Greeting exchanged immediately after `OTLib$AR2`
/// enters `.established`, **before** any ARAP internal control packets (`0x0001` `SRVRVERSION`,
/// etc.) are transmitted (`OTLib_ARAP.pef` `FUN_100051f4`, `FUN_10005c4c`, `FUN_100106e4`).
///
/// Transmitted directly inside the 2-byte big-endian AR2 length prefix (`0x00 0x16`) with
/// **NO ARAP outer flags byte**:
/// ```
/// +-------------------+-------------------+------------------------+----------------------------+
/// | packetType (2B BE)| result (2B BE)    | version (4B BE)        | protocolString (14B Pascal)|
/// | 0x0001 / 0x0002   | 0x0000            | 0x02002008 / 0x01008000| 0x0D "Remote Access"       |
/// +-------------------+-------------------+------------------------+----------------------------+
/// ```
public struct ARAPStartupGreeting: Equatable, Sendable {
    /// Direction/role tag at offset `+0..+1` (`FUN_100051f4` sends `0x0001`;
    /// `FUN_10005c4c` patches `0x0002` in place via `FUN_100052bc(buf, 2)`).
    public enum PacketType: UInt16, Equatable, Sendable {
        /// Client → Server initial startup greeting (`0x0001`).
        case request = 0x0001
        /// Server → Client startup greeting reply (`0x0002`).
        case reply = 0x0002
    }

    public let packetType: PacketType
    public let result: Int16
    public let version: ARAPVersion
    public let protocolString: String

    public init(
        packetType: PacketType,
        result: Int16 = 0,
        version: ARAPVersion = .v2_0,
        protocolString: String = ARAPConstants.startupProtocolString
    ) {
        self.packetType = packetType
        self.result = result
        self.version = version
        self.protocolString = protocolString
    }

    /// Encode the exact 22-byte Startup Greeting payload (without the 2-byte AR2 length prefix).
    public func encodeRaw() -> Data {
        var out = Data()
        out.reserveCapacity(ARAPConstants.startupGreetingLength)
        appendBE16(&out, packetType.rawValue)
        appendBE16(&out, UInt16(bitPattern: result))
        appendBE32(&out, version.rawValue)
        // Offset +8..+21: 14-byte Pascal string `0x0D "Remote Access"` (FUN_100051f4).
        appendFixedPascalString(&out, protocolString, totalBytes: 14)
        return out
    }

    /// Encode the Startup Greeting prefixed with its 2-byte big-endian AR2 packet length (`0x00 0x16`).
    public func encodeFramed() -> Data {
        ARAPStreamReassembler.frameRawPacket(encodeRaw())
    }

    /// Decode and validate a 22-byte Startup Greeting payload per `OTLib_ARAP.pef` `FUN_10005c4c`:
    /// verifies length == 22, `result == 0`, `version` is ARAP 1.0 (`0x01008000`) or
    /// ARAP 2.0 (`0x02002008`), and exact Pascal string equality against `"\x0dRemote Access"`.
    public static func decode(from raw: Data) throws -> ARAPStartupGreeting {
        let bytes = Array(raw)
        guard bytes.count == ARAPConstants.startupGreetingLength else {
            throw ARAPWireError.invalidStartupGreeting("Expected 22 bytes, got \(bytes.count)")
        }
        let rawType = readBE16(bytes, at: 0)
        guard let pktType = PacketType(rawValue: rawType) else {
            throw ARAPWireError.invalidStartupGreeting("Invalid packetType 0x\(String(rawType, radix: 16))")
        }
        let res = Int16(bitPattern: readBE16(bytes, at: 2))
        guard res == 0 else {
            throw ARAPWireError.invalidStartupGreeting("Non-zero startup result \(res)")
        }
        let rawVer = readBE32(bytes, at: 4)
        guard let ver = ARAPVersion(rawValue: rawVer) else {
            throw ARAPWireError.invalidVersion(rawVer)
        }
        // FUN_10005c4c -> FUN_100106e4: exact Pascal string check for 0x0D "Remote Access".
        let strLen = Int(bytes[8])
        guard strLen == 13 else {
            throw ARAPWireError.invalidStartupGreeting("Unexpected protocol string length \(strLen)")
        }
        let strData = Data(bytes[9..<22])
        let decodedStr = MacRomanCodec.decode(strData) ?? String(decoding: strData, as: UTF8.self)
        guard decodedStr == ARAPConstants.startupProtocolString else {
            throw ARAPWireError.invalidStartupGreeting("Unexpected protocol string '\(decodedStr)'")
        }
        return ARAPStartupGreeting(packetType: pktType, result: res, version: ver, protocolString: decodedStr)
    }
}

// MARK: - ARAP Stream Packet Envelope & Reassembler (`OTLib_AR2.pef` `FUN_10002838` / `OTLib_ARAP.pef` `FUN_100103a8`)

/// A framed ARAP packet carried over the reliable Apple AR2 / MNP4 `LT` byte stream
/// after the 22-byte Startup Greeting completes.
///
/// Wire layout on the AR2/MNP4 stream (`OTLib_AR2.pef` `FUN_10002838`, `OTLib_ARAP.pef` `FUN_100103a8`):
/// ```
/// +-------------------+----------+-------------------------------------+
/// | Length (BE UInt16)| Flags(1B)| Body (Length - 1 bytes)             |
/// +-------------------+----------+-------------------------------------+
/// ```
/// - `Flags = 0x10` (bit 6 = 0, bit 4 = 1): ARAP internal control packet
///   (`body = [seqNum: 1B][opcode: 2B BE][payload...]`)
/// - `Flags = 0x50` (bit 6 = 1, bit 4 = 1): uncompressed AppleTalk data packet
///   (`body = [0x00, 0x00, 0x02][Long DDP Header 13B + Payload]`)
public struct ARAPPacket: Equatable, Sendable {
    /// ARAP outer flags byte (`0x10` = internal control, `0x50` = uncompressed AppleTalk data).
    public let flags: UInt8
    /// Packet body following the 1-byte outer flags field.
    public let body: Data

    /// True if bit 6 (`0x40`) is SET, indicating an AppleTalk Data packet (`OTLib_ARAP.pef` `FUN_100103a8`).
    public var isData: Bool {
        (flags & ARAPConstants.flagData) != 0
    }

    /// True if bit 6 (`0x40`) is CLEAR, indicating an ARAP Internal Control packet (`OTLib_ARAP.pef` `FUN_10005820`).
    public var isInternal: Bool {
        (flags & ARAPConstants.flagData) == 0
    }

    /// True if bit 4 (`0x10`) is set, indicating the final/complete packet fragment.
    public var isLastFragment: Bool {
        (flags & ARAPConstants.flagLast) != 0
    }

    public init(flags: UInt8, body: Data) {
        self.flags = flags
        self.body = body
    }

    /// Encode this packet with its 2-byte big-endian AR2 length prefix for transmission over `LT`.
    public func encodeFramed() -> Data {
        // Length field covers the 1-byte flags + body (excludes the 2-byte length prefix itself).
        let totalLen = UInt16(clamping: 1 + body.count)
        var out = Data(capacity: 3 + body.count)
        out.append(UInt8((totalLen >> 8) & 0xFF))
        out.append(UInt8(totalLen & 0xFF))
        out.append(flags)
        out.append(body)
        return out
    }

    /// Reconstruct an `ARAPPacket` from raw unframed AR2 packet bytes (`[flags][body...]`).
    public static func decodeRaw(_ raw: Data) throws -> ARAPPacket {
        guard let first = raw.first else {
            throw ARAPWireError.truncatedPacket
        }
        let body = raw.count > 1 ? Data(raw[(raw.startIndex + 1)...]) : Data()
        return ARAPPacket(flags: first, body: body)
    }
}

/// Incremental reassembler that turns the continuous Apple AR2 / MNP4 `LT` byte stream
/// into discrete 2-byte length-prefixed upper-layer packets (`OTLib_AR2.pef` `FUN_10002838`,
/// max 5,000 bytes). Handles both the pre-handshake 22-byte Startup Greeting (raw bytes)
/// and post-greeting `ARAPPacket` messages.
public struct ARAPStreamReassembler: Sendable {
    private var buffer: [UInt8] = []

    public init() {}

    /// Discard any buffered partial bytes.
    public mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    /// Prefix a raw upper-layer packet (such as the 22-byte Startup Greeting) with its
    /// 2-byte big-endian AR2 packet length (`OTLib_AR2.pef` `FUN_10003bf8`).
    public static func frameRawPacket(_ payload: Data) -> Data {
        let len = UInt16(clamping: payload.count)
        var out = Data(capacity: 2 + payload.count)
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(UInt8(len & 0xFF))
        out.append(payload)
        return out
    }

    /// Append newly delivered AR2/MNP4 `LT` user bytes and extract all complete raw packets
    /// (excluding the 2-byte big-endian length prefix). Used directly for the 22-byte
    /// Startup Greeting phase before flags-prefixed `ARAPPacket` traffic begins.
    public mutating func feedRawPackets(_ chunk: Data) throws -> [Data] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(contentsOf: chunk)

        var packets: [Data] = []
        var cursor = 0

        while cursor + 2 <= buffer.count {
            // 2-byte big-endian packet length per OTLib_AR2.pef FUN_10002838 (max 5000).
            let declaredLen = (Int(buffer[cursor]) << 8) | Int(buffer[cursor + 1])
            if declaredLen == 0 {
                // Skip zero-length sync padding cleanly.
                cursor += 2
                continue
            }
            if declaredLen > ARAPConstants.maxPacketLength {
                buffer.removeAll(keepingCapacity: true)
                throw ARAPWireError.packetTooLong(declaredLen)
            }
            guard cursor + 2 + declaredLen <= buffer.count else {
                // Incomplete packet — wait for next AR2 LT chunk.
                break
            }
            let payloadStart = cursor + 2
            let payloadEnd = payloadStart + declaredLen
            packets.append(Data(buffer[payloadStart..<payloadEnd]))
            cursor = payloadEnd
        }

        if cursor > 0 {
            buffer.removeFirst(cursor)
        }
        return packets
    }

    /// Convenience wrapper that extracts complete post-greeting `ARAPPacket` values
    /// (interpreting byte 0 of each raw packet as the ARAP outer flags byte).
    public mutating func feed(_ chunk: Data) throws -> [ARAPPacket] {
        try feedRawPackets(chunk).map { try ARAPPacket.decodeRaw($0) }
    }
}

// MARK: - ARAP Internal Control Messages (`OTLib_ARAP.pef` `FUN_10007554`)

/// Server version advertisement (`SRVRVERSION`, opcode `0x0001`, 12 B total,
/// `OTLib_ARAP.pef` `FUN_10009d9c`).
///
/// Wire layout: `[0x10][seq][0x00 0x01][lowVersion: u32 BE (+4)][highVersion: u32 BE (+8)]`.
public struct ARAPServerVersionMessage: Equatable, Sendable {
    /// Lowest ARAP protocol version accepted by this server (e.g. `.v1_0` = `0x01008000` or `.v2_0` = `0x02002008`).
    public let lowestVersion: ARAPVersion
    /// Highest ARAP protocol version supported by this server (`.v2_0` = `0x02002008`).
    public let highestVersion: ARAPVersion

    public init(
        lowestVersion: ARAPVersion = .v1_0,
        highestVersion: ARAPVersion = .v2_0
    ) {
        self.lowestVersion = lowestVersion
        self.highestVersion = highestVersion
    }
}

/// Client version selection (`REMOTEVERS`, opcode `0x0002`, 10 B total,
/// `OTLib_ARAP.pef` `FUN_10009608`, `FUN_10008b64`).
///
/// Wire layout: `[0x10][seq][0x00 0x02][chosenVersion: u32 BE (+4)][result: i16 BE (+8)]`.
public struct ARAPRemoteVersionMessage: Equatable, Sendable {
    /// Protocol version selected by the dial-in Macintosh client.
    public let chosenVersion: ARAPVersion
    /// Client negotiation status (`0` = OK, `-5820` = `0xE944` version mismatch).
    public let result: Int16

    public init(chosenVersion: ARAPVersion = .v2_0, result: Int16 = 0) {
        self.chosenVersion = chosenVersion
        self.result = result
    }
}

/// Server authentication challenge (`AUTH_CHALLENGE`, opcode `0x0003`, 20 B total,
/// `OTLib_ARAP.pef` `FUN_10009e7c`, `FUN_100080c8`).
///
/// Wire layout: `[0x10][seq][0x00 0x03][authType: u32 BE = 1 (+4)][serverRand: 8B (+8..+15)][serverAccessFlags: u32 BE (+16..+19)]`.
public struct ARAPAuthChallengeMessage: Equatable, Sendable {
    /// Authentication type identifier (`1` = standard ARAP DES / Guest challenge, `FUN_10009e7c`).
    public let authType: UInt32
    /// 8-byte random challenge block that a registered user must DES-encrypt with `(password << 1)`.
    public let serverRand: Data
    /// Server access policy flags (`bit 0 = 1` permits Guest login, `FUN_10008c10`).
    public let serverAccessFlags: ARAPServerAccessFlags

    public init(
        authType: UInt32 = 1,
        serverRand: Data,
        serverAccessFlags: ARAPServerAccessFlags = .guestAllowed
    ) {
        self.authType = authType
        self.serverRand = serverRand
        self.serverAccessFlags = serverAccessFlags
    }
}

/// Client authentication request (`AUTH_REQUEST`, opcode `0x0004`, 58 B total,
/// `OTLib_ARAP.pef` `FUN_100096f4`, `FUN_10008c10`).
///
/// Wire layout:
/// `[0x10][seq][0x00 0x04][result: i16 BE (+4)][clientRand: 8B (+6..+13)][encServerRand: 8B (+14..+21)][isGuest: u16 BE (+22)][userName: 34B fixed Pascal (+24..+57)]`.
public struct ARAPAuthRequestMessage: Equatable, Sendable {
    /// Client status field (`0` = normal auth request).
    public let result: Int16
    /// 8-byte random challenge generated by the client for mutual server verification.
    public let clientRand: Data
    /// 8-byte `DES_ECB_Encrypt(pw << 1, serverRand)` response (zeros for Guest login).
    public let encryptedServerRand: Data
    /// `true` (`1`) for Guest login (`userName == "<Guest>"`), `false` (`0`) for Registered User.
    public let isGuest: Bool
    /// MacRoman username (stored in a 34-byte fixed Pascal buffer, max 32 chars).
    public let username: String

    public init(
        result: Int16 = 0,
        clientRand: Data = Data(repeating: 0, count: ARAPConstants.desBlockLength),
        encryptedServerRand: Data = Data(repeating: 0, count: ARAPConstants.desBlockLength),
        isGuest: Bool,
        username: String = ""
    ) {
        self.result = result
        self.clientRand = clientRand
        self.encryptedServerRand = encryptedServerRand
        self.isGuest = isGuest
        self.username = username
    }
}

/// Server authentication result (`AUTH_RESULT`, opcode `0x0005`, 16 B total,
/// `OTLib_ARAP.pef` `FUN_1000a014`, `FUN_10008228`, `FUN_10008ec8`).
///
/// Wire layout:
/// `[0x10][seq][0x00 0x05][result: i16 BE (+4)][encClientRand: 8B (+6..+13)][retryAction: u16 BE (+14..+15)]`.
public struct ARAPAuthResultMessage: Equatable, Sendable {
    /// Classic Mac OS ARA `OSErr` status code (`0`, `-5821`, `-5822`, `-5826`, `-5850`).
    public let resultCode: ARAPResultCode
    /// 8-byte `DES_ECB_Encrypt(pw << 1, clientRand)` proving server knows the user's password.
    public let encryptedClientRand: Data
    /// Client retry directive (`0` = ok, `1` = fatal/disconnect, `2` = allow retry via `0x000C`).
    public let retryAction: ARAPAuthRetryAction

    public init(
        resultCode: ARAPResultCode,
        encryptedClientRand: Data = Data(repeating: 0, count: ARAPConstants.desBlockLength),
        retryAction: ARAPAuthRetryAction? = nil
    ) {
        self.resultCode = resultCode
        self.encryptedClientRand = encryptedClientRand
        self.retryAction = retryAction ?? (resultCode == .ok ? .ok : .failDisconnect)
    }
}

/// Server feature & password policy advertisement (`SERVER_FEATURE_INFO`, opcode `0x000D`,
/// 24 B total, `OTLib_ARAP.pef` `FUN_1000a18c`, `FUN_100084b0`).
///
/// Sent by the server immediately after `AUTH_RESULT` (`0x0005`) and before
/// `STARTINFOFROMSERVER` (`0x0006`) on ARAP 2.0 sessions.
///
/// Wire layout:
/// `[0x10][seq][0x00 0x0D][featureFlags: u32 BE (+4)][minPWLen: u8 (+8)][pad: u8 = 0 (+9)][pwExpireDays: u16 BE (+10)][pwLastChanged: u32 BE (+12)][pwExpireInterval: u32 BE (+16)][reserved: u32 BE = 0 (+20)]`.
public struct ARAPServerFeatureInfoMessage: Equatable, Sendable {
    public let featureFlags: UInt32
    public let minPasswordLength: UInt8
    public let passwordExpireDays: UInt16
    public let passwordLastChanged: UInt32
    public let passwordExpireInterval: UInt32
    public let reserved: UInt32

    public init(
        featureFlags: UInt32 = 0,
        minPasswordLength: UInt8 = 0,
        passwordExpireDays: UInt16 = 0,
        passwordLastChanged: UInt32 = 0,
        passwordExpireInterval: UInt32 = 0,
        reserved: UInt32 = 0
    ) {
        self.featureFlags = featureFlags
        self.minPasswordLength = minPasswordLength
        self.passwordExpireDays = passwordExpireDays
        self.passwordLastChanged = passwordLastChanged
        self.passwordExpireInterval = passwordExpireInterval
        self.reserved = reserved
    }
}

/// Server startup configuration & AppleTalk address assignment (`STARTINFOFROMSERVER`,
/// opcode `0x0006`, **100 bytes total**, `OTLib_ARAP.pef` `FUN_1000a3c8`, `FUN_100085bc`
/// and `OTLib_ClientFwd.pef` `FUN_100038c8`, `FUN_10003174`, `FUN_100032bc`).
///
/// Wire layout (exact 100-byte struct):
/// - `+0..+3`: `[0x10, seq, 0x00, 0x06]`
/// - `+4..+7`: `sendBufferSize` (`u32 BE`, `0` cleanly disables Smart Buffering)
/// - `+8..+11`: `receiveBufferSize` (`u32 BE`, `0` cleanly disables Smart Buffering)
/// - `+12..+13`: `serverNetwork` (`u16 BE`, server's AppleTalk network)
/// - `+14..+15`: `serverNode` (`u16 BE`, `0x00, node` — server's AppleTalk node)
/// - `+16..+19`: `connectTimeLimitSeconds` (`u32 BE`, `0xFFFFFFFF` = unlimited)
/// - `+20..+21`: `appearNetwork` (`u16 BE`, client's assigned AppleTalk network)
/// - `+22..+23`: `appearNode` (`u16 BE`, `0x00, node` — client's assigned AppleTalk node)
/// - `+24..+57`: `serverZone` (34B fixed Pascal string; `"*"` rewritten to `""` per `FUN_1000a3c8`)
/// - `+58..+91`: `serverName` (34B fixed Pascal string)
/// - `+92..+95`: `option1` (`u32 BE = 1`)
/// - `+96..+99`: `option2` (`u32 BE = 1`)
public struct ARAPStartInfoFromServerMessage: Equatable, Sendable {
    public let sendBufferSize: UInt32
    public let receiveBufferSize: UInt32
    public let serverNetwork: UInt16
    public let serverNode: UInt16
    public let connectTimeLimitSeconds: UInt32
    public let appearNetwork: UInt16
    public let appearNode: UInt16
    public let serverZone: String
    public let serverName: String
    public let option1: UInt32
    public let option2: UInt32

    public init(
        sendBufferSize: UInt32 = 0,
        receiveBufferSize: UInt32 = 0,
        serverNetwork: UInt16,
        serverNode: UInt16,
        connectTimeLimitSeconds: UInt32 = ARAPConstants.unlimitedConnectTime,
        appearNetwork: UInt16,
        appearNode: UInt16,
        serverZone: String,
        serverName: String,
        option1: UInt32 = 1,
        option2: UInt32 = 1
    ) {
        self.sendBufferSize = sendBufferSize
        self.receiveBufferSize = receiveBufferSize
        self.serverNetwork = serverNetwork
        self.serverNode = serverNode
        self.connectTimeLimitSeconds = connectTimeLimitSeconds
        self.appearNetwork = appearNetwork
        self.appearNode = appearNode
        self.serverZone = serverZone
        self.serverName = serverName
        self.option1 = option1
        self.option2 = option2
    }
}

/// Remote client startup response (`STARTINFOFROMREMOTE`, opcode `0x0007`, **24 bytes total**,
/// `OTLib_ARAP.pef` `FUN_10009a30`, `FUN_10009114`).
///
/// Sent by the client in reply to `STARTINFOFROMSERVER` (`0x0006`). Carries the client's
/// negotiated Smart Buffering sizes (0 when server sent 0) and the client's own local
/// AppleTalk net/node (`OTLib_ClientFwd` NATs `localNet.localNode` <-> `appearNet.appearNode`).
///
/// Wire layout (24 bytes):
/// `[0x10][seq][0x00 0x07][sendBufSz: u32 (+4)][recvBufSz: u32 (+8)][clientNet: u16 (+12)][clientNode: u16 (+14)][opt1: u32 (+16)][opt2: u32 (+20)]`.
public struct ARAPStartInfoFromRemoteMessage: Equatable, Sendable {
    public let sendBufferSize: UInt32
    public let receiveBufferSize: UInt32
    public let clientNetwork: UInt16
    public let clientNode: UInt16
    public let option1: UInt32
    public let option2: UInt32

    public init(
        sendBufferSize: UInt32 = 0,
        receiveBufferSize: UInt32 = 0,
        clientNetwork: UInt16 = 0,
        clientNode: UInt16 = 0,
        option1: UInt32 = 1,
        option2: UInt32 = 1
    ) {
        self.sendBufferSize = sendBufferSize
        self.receiveBufferSize = receiveBufferSize
        self.clientNetwork = clientNetwork
        self.clientNode = clientNode
        self.option1 = option1
        self.option2 = option2
    }
}

/// AppleTalk zone list chunk (`ZONELISTINFO`, opcode `0x0008`, 5+ B total,
/// `OTLib_ARAP.pef` `FUN_1000a738`, `FUN_10008880`, `FUN_10009578`).
///
/// Wire layout: `[0x10][seq][0x00 0x08][isLast: u8 (+4: 0=more, 1=last)][concatenated Pascal zone strings...]`.
/// Note: There is **NO zone count field** and **NO padding byte** after `isLast`.
public struct ARAPZoneListMessage: Equatable, Sendable {
    /// `true` (`1`) if this is the final chunk of the zone list; `false` (`0`) if more follow.
    public let isLast: Bool
    /// Zone names encoded as consecutive MacRoman Pascal strings (each <= 32 bytes).
    public let zones: [String]

    public init(isLast: Bool = true, zones: [String]) {
        self.isLast = isLast
        self.zones = zones
    }
}

/// Bidirectional keepalive tickle (`TICKLE`, opcode `0x0009`, 10 B total,
/// `OTLib_ARAP.pef` `FUN_1000a968`, `FUN_10009480`, `FUN_1000cc48`).
///
/// Transmitted independently by each peer every 20,000 ms once connected; acknowledged via
/// the standard 4-byte `INTERNAL_ACK` (`[0x10, seq, 0x00, 0x00]`) with NO extra `TICKLE` reply.
///
/// Wire layout: `[0x10][seq][0x00 0x09][network: u16 BE (+4)][timeLeftSeconds: u32 BE (+6)]`.
public struct ARAPTickleMessage: Equatable, Sendable {
    /// Sender's AppleTalk network number (`serverNet` from server, `clientNet` from client).
    public let network: UInt16
    /// Remaining connect time in seconds (`0xFFFFFFFF` = unlimited from server; `0` from client).
    public let timeLeftSeconds: UInt32

    public init(network: UInt16 = 0, timeLeftSeconds: UInt32 = ARAPConstants.unlimitedConnectTime) {
        self.network = network
        self.timeLeftSeconds = timeLeftSeconds
    }
}

/// Remaining connect time warning (`TIMELEFT` / `TIMED_SHUTDOWN`, opcode `0x000A`, 8 B total,
/// `OTLib_ARAP.pef` `FUN_10007b44`, `FUN_1000a968`, `FUN_10008a94`).
///
/// Wire layout: `[0x10][seq][0x00 0x0A][secondsRemaining: u32 BE (+4)]`.
public struct ARAPTimeLeftMessage: Equatable, Sendable {
    public let secondsRemaining: UInt32

    public init(secondsRemaining: UInt32) {
        self.secondsRemaining = secondsRemaining
    }
}

/// Connect time reset / cancel shutdown (`TIMERESET` / `CANCEL_SHUTDOWN`, opcode `0x000B`,
/// 8 B total, `OTLib_ARAP.pef` `FUN_10007c18`, `FUN_10008afc`).
///
/// Wire layout: `[0x10][seq][0x00 0x0B][secondsRemaining: u32 BE (+4)]`.
public struct ARAPTimeResetMessage: Equatable, Sendable {
    public let secondsRemaining: UInt32

    public init(secondsRemaining: UInt32 = ARAPConstants.unlimitedConnectTime) {
        self.secondsRemaining = secondsRemaining
    }
}

/// Authentication retry or cancel request (`AUTH_RETRY` / `AUTH_CANCEL`, opcode `0x000C`,
/// 6 B total, `OTLib_ARAP.pef` `FUN_1000996c`, `FUN_1000908c`).
///
/// Wire layout: `[0x10][seq][0x00 0x0C][result: i16 BE (+4: 0=retry, 1=cancel)]`.
public struct ARAPAuthRetryMessage: Equatable, Sendable {
    public let result: Int16

    public init(result: Int16 = 0) {
        self.result = result
    }
}

/// Decoded ARAP internal control message (`Flags = 0x10`, 4-byte header
/// `[0x10][seqNum][opcodeHi][opcodeLo]`, `OTLib_ARAP.pef` `FUN_10006c80` & `FUN_10007554`).
public enum ARAPInternalMessage: Equatable, Sendable {
    /// `0x0000` — Explicit 4-byte `INTERNAL_ACK` (`[0x10, seqNum, 0x00, 0x00]`).
    case ack
    /// `0x0001` — `SRVRVERSION` (12 B).
    case serverVersion(ARAPServerVersionMessage)
    /// `0x0002` — `REMOTEVERS` (10 B).
    case remoteVersion(ARAPRemoteVersionMessage)
    /// `0x0003` — `AUTH_CHALLENGE` (20 B).
    case authChallenge(ARAPAuthChallengeMessage)
    /// `0x0004` — `AUTH_REQUEST` (58 B).
    case authRequest(ARAPAuthRequestMessage)
    /// `0x0005` — `AUTH_RESULT` (16 B).
    case authResult(ARAPAuthResultMessage)
    /// `0x0006` — `STARTINFOFROMSERVER` (100 B).
    case startInfoFromServer(ARAPStartInfoFromServerMessage)
    /// `0x0007` — `STARTINFOFROMREMOTE` (24 B).
    case startInfoFromRemote(ARAPStartInfoFromRemoteMessage)
    /// `0x0008` — `ZONELISTINFO` (5+ B).
    case zoneListInfo(ARAPZoneListMessage)
    /// `0x0009` — `TICKLE` (10 B).
    case tickle(ARAPTickleMessage)
    /// `0x000A` — `TIMELEFT` (8 B).
    case timeLeft(ARAPTimeLeftMessage)
    /// `0x000B` — `TIMERESET` (8 B).
    case timeReset(ARAPTimeResetMessage)
    /// `0x000C` — `AUTH_RETRY` / `AUTH_CANCEL` (6 B).
    case authRetry(ARAPAuthRetryMessage)
    /// `0x000D` — `SERVER_FEATURE_INFO` (24 B).
    case serverFeatureInfo(ARAPServerFeatureInfoMessage)

    /// Encode this internal message into a complete `ARAPPacket` with `flags = 0x10`
    /// and the 3-byte body prefix `[seqNum][opcodeHi][opcodeLo]` (forming the 4-byte
    /// reliable header `[0x10, seqNum, opcodeHi, opcodeLo]` per `OTLib_ARAP.pef` `FUN_10006f4c`).
    public func encodePacket(sequenceNumber: UInt8) -> ARAPPacket {
        var body = Data()
        // Byte 1 of wire packet (byte 0 of ARAPPacket.body): reliable sequence number.
        body.append(sequenceNumber)

        switch self {
        case .ack:
            // 4 bytes total: [0x10][seq][0x00 0x00] (OTLib_ARAP.pef FUN_10007120).
            appendBE16(&body, ARAPInternalCommand.ack.rawValue)

        case .serverVersion(let msg):
            // 12 bytes total: [hdr 4B][lowVer 4B][highVer 4B] (FUN_10009d9c).
            appendBE16(&body, ARAPInternalCommand.serverVersion.rawValue)
            appendBE32(&body, msg.lowestVersion.rawValue)
            appendBE32(&body, msg.highestVersion.rawValue)

        case .remoteVersion(let msg):
            // 10 bytes total: [hdr 4B][chosenVer 4B][result i16] (FUN_10009608).
            appendBE16(&body, ARAPInternalCommand.remoteVersion.rawValue)
            appendBE32(&body, msg.chosenVersion.rawValue)
            appendBE16(&body, UInt16(bitPattern: msg.result))

        case .authChallenge(let msg):
            // 20 bytes total: [hdr 4B][authType u32=1][serverRand 8B][serverAccessFlags u32] (FUN_10009e7c).
            appendBE16(&body, ARAPInternalCommand.authChallenge.rawValue)
            appendBE32(&body, msg.authType)
            body.append(fixedDESBlock(msg.serverRand))
            appendBE32(&body, msg.serverAccessFlags.rawValue)

        case .authRequest(let msg):
            // 58 bytes total: [hdr 4B][result i16][clientRand 8B][encServerRand 8B][isGuest u16][userName 34B] (FUN_100096f4).
            appendBE16(&body, ARAPInternalCommand.authRequest.rawValue)
            appendBE16(&body, UInt16(bitPattern: msg.result))
            body.append(fixedDESBlock(msg.clientRand))
            body.append(fixedDESBlock(msg.encryptedServerRand))
            appendBE16(&body, msg.isGuest ? 1 : 0)
            let wireUser = (msg.isGuest && msg.username.isEmpty) ? "<Guest>" : msg.username
            appendFixedPascalString(&body, wireUser, totalBytes: ARAPConstants.fixedPascalStringFieldLength)

        case .authResult(let msg):
            // 16 bytes total: [hdr 4B][result i16][encClientRand 8B][retryAction u16] (FUN_1000a014).
            appendBE16(&body, ARAPInternalCommand.authResult.rawValue)
            appendBE16(&body, UInt16(bitPattern: msg.resultCode.rawValue))
            body.append(fixedDESBlock(msg.encryptedClientRand))
            appendBE16(&body, msg.retryAction.rawValue)

        case .startInfoFromServer(let msg):
            // 100 bytes total (FUN_1000a3c8):
            // [hdr 4B][sendBuf 4B][recvBuf 4B][srvNet 2B][srvNode 2B][timeLimit 4B]
            // [appearNet 2B][appearNode 2B][serverZone 34B][serverName 34B][opt1 4B][opt2 4B]
            appendBE16(&body, ARAPInternalCommand.startInfoFromServer.rawValue)
            appendBE32(&body, msg.sendBufferSize)
            appendBE32(&body, msg.receiveBufferSize)
            appendBE16(&body, msg.serverNetwork)
            appendBE16(&body, msg.serverNode)
            appendBE32(&body, msg.connectTimeLimitSeconds)
            appendBE16(&body, msg.appearNetwork)
            appendBE16(&body, msg.appearNode)
            // FUN_1000a3c8 quirk: if serverZone is "*", transmit an empty Pascal string.
            let wireZone = (msg.serverZone == "*") ? "" : msg.serverZone
            appendFixedPascalString(&body, wireZone, totalBytes: ARAPConstants.fixedPascalStringFieldLength)
            appendFixedPascalString(&body, msg.serverName, totalBytes: ARAPConstants.fixedPascalStringFieldLength)
            appendBE32(&body, msg.option1)
            appendBE32(&body, msg.option2)

        case .startInfoFromRemote(let msg):
            // 24 bytes total: [hdr 4B][sendBuf 4B][recvBuf 4B][clientNet 2B][clientNode 2B][opt1 4B][opt2 4B] (FUN_10009a30).
            appendBE16(&body, ARAPInternalCommand.startInfoFromRemote.rawValue)
            appendBE32(&body, msg.sendBufferSize)
            appendBE32(&body, msg.receiveBufferSize)
            appendBE16(&body, msg.clientNetwork)
            appendBE16(&body, msg.clientNode)
            appendBE32(&body, msg.option1)
            appendBE32(&body, msg.option2)

        case .zoneListInfo(let msg):
            // 5+ bytes total: [hdr 4B][isLast u8][concatenated Pascal strings...] (FUN_1000a738).
            // NO zone count field and NO padding after isLast.
            appendBE16(&body, ARAPInternalCommand.zoneListInfo.rawValue)
            body.append(msg.isLast ? 0x01 : 0x00)
            for zone in msg.zones {
                appendPascalString(&body, zone, maxBytes: 32)
            }

        case .tickle(let msg):
            // 10 bytes total: [hdr 4B][net u16][timeLeftSeconds u32] (FUN_1000a968).
            appendBE16(&body, ARAPInternalCommand.tickle.rawValue)
            appendBE16(&body, msg.network)
            appendBE32(&body, msg.timeLeftSeconds)

        case .timeLeft(let msg):
            // 8 bytes total: [hdr 4B][secondsRemaining u32] (FUN_10007b44).
            appendBE16(&body, ARAPInternalCommand.timeLeft.rawValue)
            appendBE32(&body, msg.secondsRemaining)

        case .timeReset(let msg):
            // 8 bytes total: [hdr 4B][secondsRemaining u32] (FUN_10007c18).
            appendBE16(&body, ARAPInternalCommand.timeReset.rawValue)
            appendBE32(&body, msg.secondsRemaining)

        case .authRetry(let msg):
            // 6 bytes total: [hdr 4B][result i16] (FUN_1000996c).
            appendBE16(&body, ARAPInternalCommand.authRetry.rawValue)
            appendBE16(&body, UInt16(bitPattern: msg.result))

        case .serverFeatureInfo(let msg):
            // 24 bytes total (FUN_1000a18c):
            // [hdr 4B][featureFlags 4B][minPWLen 1B][pad 1B=0][pwExpireDays 2B]
            // [pwLastChanged 4B][pwExpireInterval 4B][reserved 4B]
            appendBE16(&body, ARAPInternalCommand.serverFeatureInfo.rawValue)
            appendBE32(&body, msg.featureFlags)
            body.append(msg.minPasswordLength)
            body.append(0x00) // +9 pad byte
            appendBE16(&body, msg.passwordExpireDays)
            appendBE32(&body, msg.passwordLastChanged)
            appendBE32(&body, msg.passwordExpireInterval)
            appendBE32(&body, msg.reserved)
        }

        return ARAPPacket(flags: ARAPConstants.flagsInternalPacket, body: body)
    }

    /// Decode an ARAP internal control message and its 1-byte sequence number from an
    /// `ARAPPacket` whose `isInternal` flag is true (`(flags & 0x40) == 0`,
    /// `OTLib_ARAP.pef` `FUN_10006c80` & `FUN_10007554`).
    public static func decode(from packet: ARAPPacket) throws -> (sequenceNumber: UInt8, message: ARAPInternalMessage) {
        guard packet.isInternal else {
            throw ARAPWireError.invalidFlags(packet.flags)
        }
        // `packet.body` starts at wire byte 1 (`seqNum`), followed by wire bytes 2..3 (`opcode`).
        let bytes = Array(packet.body)
        guard bytes.count >= 3 else {
            throw ARAPWireError.truncatedPacket
        }
        let seqNum = bytes[0]
        let rawCmd = readBE16(bytes, at: 1)
        guard let cmd = ARAPInternalCommand(rawValue: rawCmd) else {
            throw ARAPWireError.unknownInternalCommand(rawCmd)
        }

        // Note: `bytes` offsets are shifted by -1 relative to wire byte 0 (`flags`):
        // wire +4 == bytes[3], wire +6 == bytes[5], wire +8 == bytes[7], etc.
        switch cmd {
        case .ack:
            return (seqNum, .ack)

        case .serverVersion:
            // Total 12B -> body 11B (bytes[0..10])
            guard bytes.count >= 11 else { throw ARAPWireError.truncatedPacket }
            let lowRaw = readBE32(bytes, at: 3)
            let highRaw = readBE32(bytes, at: 7)
            guard let low = ARAPVersion(rawValue: lowRaw) else { throw ARAPWireError.invalidVersion(lowRaw) }
            guard let high = ARAPVersion(rawValue: highRaw) else { throw ARAPWireError.invalidVersion(highRaw) }
            return (seqNum, .serverVersion(ARAPServerVersionMessage(lowestVersion: low, highestVersion: high)))

        case .remoteVersion:
            // Total 10B -> body 9B (bytes[0..8])
            guard bytes.count >= 9 else { throw ARAPWireError.truncatedPacket }
            let verRaw = readBE32(bytes, at: 3)
            guard let ver = ARAPVersion(rawValue: verRaw) else { throw ARAPWireError.invalidVersion(verRaw) }
            let result = Int16(bitPattern: readBE16(bytes, at: 7))
            return (seqNum, .remoteVersion(ARAPRemoteVersionMessage(chosenVersion: ver, result: result)))

        case .authChallenge:
            // Total 20B -> body 19B (bytes[0..18])
            guard bytes.count >= 19 else { throw ARAPWireError.truncatedPacket }
            let authType = readBE32(bytes, at: 3)
            let serverRand = Data(bytes[7..<15])
            let accessFlags = ARAPServerAccessFlags(rawValue: readBE32(bytes, at: 15))
            return (seqNum, .authChallenge(ARAPAuthChallengeMessage(
                authType: authType,
                serverRand: serverRand,
                serverAccessFlags: accessFlags
            )))

        case .authRequest:
            // Total 58B -> body 57B (bytes[0..56])
            guard bytes.count >= 57 else { throw ARAPWireError.truncatedPacket }
            let result = Int16(bitPattern: readBE16(bytes, at: 3))
            let clientRand = Data(bytes[5..<13])
            let encServerRand = Data(bytes[13..<21])
            let isGuest = readBE16(bytes, at: 21) != 0
            let username = readFixedPascalString(bytes, at: 23, fieldLength: ARAPConstants.fixedPascalStringFieldLength)
            return (seqNum, .authRequest(ARAPAuthRequestMessage(
                result: result,
                clientRand: clientRand,
                encryptedServerRand: encServerRand,
                isGuest: isGuest,
                username: username
            )))

        case .authResult:
            // Total 16B -> body 15B (bytes[0..14])
            guard bytes.count >= 15 else { throw ARAPWireError.truncatedPacket }
            let rawCode = Int16(bitPattern: readBE16(bytes, at: 3))
            let resultCode = ARAPResultCode(rawValue: rawCode) ?? .invalidCredentials
            let encClientRand = Data(bytes[5..<13])
            let retryRaw = readBE16(bytes, at: 13)
            let retryAction = ARAPAuthRetryAction(rawValue: retryRaw) ?? .failDisconnect
            return (seqNum, .authResult(ARAPAuthResultMessage(
                resultCode: resultCode,
                encryptedClientRand: encClientRand,
                retryAction: retryAction
            )))

        case .startInfoFromServer:
            // Total 100B -> body 99B (bytes[0..98])
            guard bytes.count >= 99 else { throw ARAPWireError.truncatedPacket }
            let sendBuf = readBE32(bytes, at: 3)
            let recvBuf = readBE32(bytes, at: 7)
            let srvNet = readBE16(bytes, at: 11)
            let srvNode = readBE16(bytes, at: 13)
            let timeLimit = readBE32(bytes, at: 15)
            let appearNet = readBE16(bytes, at: 19)
            let appearNode = readBE16(bytes, at: 21)
            let srvZone = readFixedPascalString(bytes, at: 23, fieldLength: ARAPConstants.fixedPascalStringFieldLength)
            let srvName = readFixedPascalString(bytes, at: 57, fieldLength: ARAPConstants.fixedPascalStringFieldLength)
            let opt1 = readBE32(bytes, at: 91)
            let opt2 = readBE32(bytes, at: 95)
            return (seqNum, .startInfoFromServer(ARAPStartInfoFromServerMessage(
                sendBufferSize: sendBuf,
                receiveBufferSize: recvBuf,
                serverNetwork: srvNet,
                serverNode: srvNode,
                connectTimeLimitSeconds: timeLimit,
                appearNetwork: appearNet,
                appearNode: appearNode,
                serverZone: srvZone,
                serverName: srvName,
                option1: opt1,
                option2: opt2
            )))

        case .startInfoFromRemote:
            // Total 24B -> body 23B (bytes[0..22])
            guard bytes.count >= 23 else { throw ARAPWireError.truncatedPacket }
            let sendBuf = readBE32(bytes, at: 3)
            let recvBuf = readBE32(bytes, at: 7)
            let cliNet = readBE16(bytes, at: 11)
            let cliNode = readBE16(bytes, at: 13)
            let opt1 = readBE32(bytes, at: 15)
            let opt2 = readBE32(bytes, at: 19)
            return (seqNum, .startInfoFromRemote(ARAPStartInfoFromRemoteMessage(
                sendBufferSize: sendBuf,
                receiveBufferSize: recvBuf,
                clientNetwork: cliNet,
                clientNode: cliNode,
                option1: opt1,
                option2: opt2
            )))

        case .zoneListInfo:
            // Total 5+B -> body 4+B (bytes[3] = isLast, bytes[4...] = concatenated Pascal zone strings)
            guard bytes.count >= 4 else { throw ARAPWireError.truncatedPacket }
            let isLast = bytes[3] != 0
            var cursor = 4
            var zones: [String] = []
            while cursor < bytes.count {
                let z = try readPascalString(bytes, cursor: &cursor)
                if !z.isEmpty {
                    zones.append(z)
                }
            }
            return (seqNum, .zoneListInfo(ARAPZoneListMessage(isLast: isLast, zones: zones)))

        case .tickle:
            // Total 10B -> body 9B (bytes[0..8])
            guard bytes.count >= 9 else { throw ARAPWireError.truncatedPacket }
            let net = readBE16(bytes, at: 3)
            let timeLeft = readBE32(bytes, at: 5)
            return (seqNum, .tickle(ARAPTickleMessage(network: net, timeLeftSeconds: timeLeft)))

        case .timeLeft:
            // Total 8B -> body 7B (bytes[0..6])
            guard bytes.count >= 7 else { throw ARAPWireError.truncatedPacket }
            return (seqNum, .timeLeft(ARAPTimeLeftMessage(secondsRemaining: readBE32(bytes, at: 3))))

        case .timeReset:
            // Total 8B -> body 7B (bytes[0..6])
            guard bytes.count >= 7 else { throw ARAPWireError.truncatedPacket }
            return (seqNum, .timeReset(ARAPTimeResetMessage(secondsRemaining: readBE32(bytes, at: 3))))

        case .authRetry:
            // Total 6B -> body 5B (bytes[0..4])
            guard bytes.count >= 5 else { throw ARAPWireError.truncatedPacket }
            return (seqNum, .authRetry(ARAPAuthRetryMessage(result: Int16(bitPattern: readBE16(bytes, at: 3)))))

        case .serverFeatureInfo:
            // Total 24B -> body 23B (bytes[0..22])
            guard bytes.count >= 23 else { throw ARAPWireError.truncatedPacket }
            let flags = readBE32(bytes, at: 3)
            let minPW = bytes[7]
            // bytes[8] is +9 pad
            let expireDays = readBE16(bytes, at: 9)
            let lastChanged = readBE32(bytes, at: 11)
            let expireInterval = readBE32(bytes, at: 15)
            let reserved = readBE32(bytes, at: 19)
            return (seqNum, .serverFeatureInfo(ARAPServerFeatureInfoMessage(
                featureFlags: flags,
                minPasswordLength: minPW,
                passwordExpireDays: expireDays,
                passwordLastChanged: lastChanged,
                passwordExpireInterval: expireInterval,
                reserved: reserved
            )))
        }
    }
}

// MARK: - ARAP 2.0 DES Challenge-Response Authentication (`OTLib_ARAP.pef` `FUN_1000d4dc` / `FUN_1000df1c`)

/// Authentic DES ECB mutual challenge-response cryptography for ARAP 1.0/2.0 authentication,
/// verified bit-exact against `OTLib_ARAP.pef` (`FUN_1000d4dc(..., 2)`, `FUN_1000de68`,
/// `FUN_1000df1c`, `FUN_1000e0ac`).
///
/// Key derivation (`OTLib_ARAP.pef` `FUN_1000d4dc` at `0x1000d510..0x1000d54c`):
/// 1. The MacRoman password is truncated to 8 bytes and right-padded with `0x00` to 8 bytes (`FUN_1000de68`).
/// 2. Because both `FUN_1000df1c` (encrypt) and `FUN_1000e0ac` (decrypt) pass `param_3 = 2`,
///    Apple shifts the 8-byte key **left by 1 bit** (identical to 68k `LSL` / AFP 2-Way Randnum
///    `PasswordKeyPreparer.prepareTwoWayKey`: `key[i] = byte << 1`) prior to FIPS 46-3 DES PC-1.
/// 3. Mutual challenge-response uses standard FIPS 46-3 **DES ECB** over 8-byte blocks.
public enum ARAPAuthCrypto {
    /// Generate a random 8-byte (64-bit) DES challenge nonce.
    public static func generateChallenge() -> Data {
        var bytes = [UInt8](repeating: 0, count: ARAPConstants.desBlockLength)
        for i in 0..<bytes.count {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return Data(bytes)
    }

    /// Derive the 8-byte ARAP DES key from a plaintext password (MacRoman, max 8 bytes,
    /// null-padded, **shifted left 1 bit per byte** via `PasswordKeyPreparer.prepareTwoWayKey`)
    /// per `OTLib_ARAP.pef` `FUN_1000d4dc(..., 2)` & `FUN_1000df1c`.
    public static func deriveDESKey(from password: String) -> Data {
        PasswordKeyPreparer.prepareTwoWayKey(password)
    }

    /// Derive the 8-byte ARAP DES key directly from raw MacRoman password bytes
    /// (truncated/null-padded to 8 bytes, each byte shifted left 1 bit: `byte << 1`)
    /// per `OTLib_ARAP.pef` `FUN_1000de68` & `FUN_1000d4dc(..., 2)`.
    public static func deriveDESKey(fromRawPasswordBytes rawBytes: Data) -> Data {
        var keyBytes = Array(rawBytes.prefix(ARAPConstants.desBlockLength))
        while keyBytes.count < ARAPConstants.desBlockLength {
            keyBytes.append(0)
        }
        for i in 0..<keyBytes.count {
            keyBytes[i] = keyBytes[i] << 1
        }
        return Data(keyBytes)
    }

    /// Compute the 8-byte DES ECB response to an 8-byte ARAP challenge using `password`.
    public static func computeResponse(challenge: Data, password: String) throws -> Data {
        try computeResponse(challenge: challenge, key: deriveDESKey(from: password))
    }

    /// Compute the 8-byte DES ECB response to an 8-byte ARAP challenge using raw MacRoman password bytes.
    public static func computeResponse(challenge: Data, rawPasswordBytes: Data) throws -> Data {
        try computeResponse(challenge: challenge, key: deriveDESKey(fromRawPasswordBytes: rawPasswordBytes))
    }

    /// Encrypt an 8-byte challenge block under a pre-shifted 8-byte DES key.
    private static func computeResponse(challenge: Data, key: Data) throws -> Data {
        guard challenge.count == ARAPConstants.desBlockLength else {
            throw ARAPWireError.invalidChallengeLength(challenge.count)
        }
        do {
            return try DESEncryptor.encrypt(challenge, key: key)
        } catch {
            throw ARAPWireError.cryptoFailure(error.localizedDescription)
        }
    }

    /// Constant-time verification of a peer's 8-byte DES challenge response.
    public static func verifyResponse(
        _ response: Data,
        forChallenge challenge: Data,
        password: String
    ) throws -> Bool {
        guard response.count == ARAPConstants.desBlockLength else { return false }
        let expected = try computeResponse(challenge: challenge, password: password)
        guard expected.count == ARAPConstants.desBlockLength else { return false }
        var diff: UInt8 = 0
        for i in 0..<ARAPConstants.desBlockLength {
            diff |= response[response.startIndex + i] ^ expected[expected.startIndex + i]
        }
        return diff == 0
    }
}

// MARK: - ARAP <-> DDP Data Packet Encapsulation (`OTLib_ARAP.pef` `FUN_1000533c` / `FUN_10005820`)

/// Encapsulation and decapsulation between authentic ARAP AppleTalk Data packets (`Flags = 0x50`)
/// and AppleTalk `DDPDatagram` values per `OTLib_ARAP.pef` (`FUN_1000533c`, `FUN_10005778`,
/// `FUN_100057bc`, `FUN_100057d4`, `FUN_100057ec`, `FUN_10005820`) and *Inside AppleTalk,
/// Second Edition* Ch. 1 (Fig. 1-4) & Ch. 4 (Figs. 4-3 & 4-4).
///
/// Authentic uncompressed wire layout (`OTLib_ARAP.pef` `FUN_1000533c`):
/// ```
/// +------+------+------+------+----------------------------------------------+
/// | 0x50 | 0x00 | 0x00 | 0x02 | Long DDP Header (13 B) + Payload (<= 586 B)  |
/// | Flag | DstN | SrcN | Type | (max 599 B total DDP per FUN_10005820)       |
/// +------+------+------+------+----------------------------------------------+
/// ```
public enum ARAPDataPacket {
    /// Encode a `DDPDatagram` into an authentic uncompressed ARAP AppleTalk data packet:
    /// `[0x50, 0x00, 0x00, 0x02]` + Long DDP header & payload (`OTLib_ARAP.pef` `FUN_1000533c`).
    public static func encode(datagram: DDPDatagram) -> ARAPPacket {
        // Compute/preserve Long DDP header + payload via AppleTalkCore's DDPHelper (Inside AppleTalk Ch. 4 Fig. 4-4).
        let ddpBytes = DDPHelper.buildLongHeader(
            destination: datagram.destination,
            source: datagram.source,
            protocolType: datagram.protocolType,
            payload: datagram.payload,
            hopCount: datagram.hopCount,
            checksum: datagram.checksum
        )
        var body = Data(capacity: 3 + ddpBytes.count)
        // OTLib_ARAP.pef FUN_100057bc / FUN_100057d4 / FUN_100057ec:
        // Always writes fixed 3-byte LLAP prefix [0x00, 0x00, 0x02] (Long DDP).
        body.append(0x00)
        body.append(0x00)
        body.append(ARAPConstants.lapTypeLongDDP)
        body.append(ddpBytes)
        return ARAPPacket(flags: ARAPConstants.flagsDataPacket, body: body)
    }

    /// Decode an ARAP AppleTalk data packet (`flags & 0x40 != 0`) into a `DDPDatagram`
    /// (`OTLib_ARAP.pef` `FUN_10005820`).
    ///
    /// Canonical ARAP data packets carry `[0x50, 0x00, 0x00, 0x02]` + Long DDP (<= 599 bytes).
    /// Short DDP (`lapType == 0x01`) is also decoded gracefully if received from legacy peers.
    public static func decode(
        from packet: ARAPPacket,
        defaultSourceNet: UInt16 = 0,
        defaultDestNet: UInt16 = 0
    ) throws -> DDPDatagram {
        guard packet.isData else {
            throw ARAPWireError.invalidFlags(packet.flags)
        }
        let body = packet.body
        guard body.count >= 3 + DDPConstants.shortHeaderSize else {
            throw ARAPWireError.malformedDDPEnvelope
        }
        let base = body.startIndex
        let lapDestNode = body[base]
        let lapSrcNode = body[base + 1]
        let lapType = body[base + 2]
        guard lapType == ARAPConstants.lapTypeShortDDP || lapType == ARAPConstants.lapTypeLongDDP else {
            throw ARAPWireError.malformedDDPEnvelope
        }

        var ddpSlice = Data(body[(base + 3)...])
        // OTLib_ARAP.pef FUN_10005820 drops any DDP packet exceeding 599 bytes.
        guard ddpSlice.count <= ARAPConstants.maxDDPPacketLength else {
            throw ARAPWireError.malformedDDPEnvelope
        }
        // Classic Mac OS Open Transport Remote Access (`OpenTpt Remote Access 68K` / `OTLib_ARAP.pef`)
        // transmits Long DDP headers with the 10-bit DDP length field (bytes 0..1 & 0x03FF) left as
        // `0x0000`, relying on the outer AR2 2-byte BE length prefix to convey the exact DDP length
        // (`body.count - 3`). Fill in the 10-bit length from `ddpSlice.count` (preserving hop count
        // bits 13..10) before handing to `DDPHelper.parse`.
        if ddpSlice.count >= DDPConstants.shortHeaderSize {
            let lenWord = (UInt16(ddpSlice[0]) << 8) | UInt16(ddpSlice[1])
            if (lenWord & DDPConstants.lengthMask) == 0 {
                let patchedWord = (lenWord & ~DDPConstants.lengthMask)
                    | UInt16(ddpSlice.count & Int(DDPConstants.lengthMask))
                ddpSlice[0] = UInt8((patchedWord >> 8) & 0xFF)
                ddpSlice[1] = UInt8(patchedWord & 0xFF)
            }
        }
        guard let parsed = DDPHelper.parse(ddpSlice, lapType: lapType) else {
            throw ARAPWireError.malformedDDPEnvelope
        }

        if lapType == ARAPConstants.lapTypeShortDDP {
            // Expand Short DDP into a routable Long DDPDatagram using the LAP nodes and session net.
            let expandedSrc = AppleTalkAddress(
                network: defaultSourceNet,
                node: lapSrcNode,
                socket: parsed.source.socket
            )
            let expandedDst = AppleTalkAddress(
                network: defaultDestNet,
                node: lapDestNode,
                socket: parsed.destination.socket
            )
            return DDPDatagram(
                source: expandedSrc,
                destination: expandedDst,
                protocolType: parsed.protocolType,
                payload: parsed.payload,
                hopCount: 0,
                checksum: 0,
                isShortHeader: false
            )
        }

        return parsed
    }
}

// MARK: - Private Binary Encoding Helpers

private func appendBE16(_ data: inout Data, _ value: UInt16) {
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

private func appendBE32(_ data: inout Data, _ value: UInt32) {
    data.append(UInt8((value >> 24) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

private func readBE16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
    (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
}

private func readBE32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    (UInt32(bytes[offset]) << 24)
        | (UInt32(bytes[offset + 1]) << 16)
        | (UInt32(bytes[offset + 2]) << 8)
        | UInt32(bytes[offset + 3])
}

private func fixedDESBlock(_ data: Data) -> Data {
    var out = Data(repeating: 0, count: ARAPConstants.desBlockLength)
    let count = min(data.count, ARAPConstants.desBlockLength)
    for i in 0..<count {
        out[i] = data[data.startIndex + i]
    }
    return out
}

private func appendPascalString(_ data: inout Data, _ string: String, maxBytes: Int) {
    let encoded: [UInt8]
    if let macRoman = MacRomanCodec.encode(string) {
        encoded = Array(macRoman.prefix(min(255, maxBytes)))
    } else {
        encoded = Array(string.utf8.prefix(min(255, maxBytes)))
    }
    data.append(UInt8(encoded.count))
    data.append(contentsOf: encoded)
}

/// Append a fixed-width Pascal string buffer (`1B length + up to (totalBytes - 1) MacRoman bytes + 0x00 pad`)
/// matching Classic Mac OS `Str32` / 34-byte aligned Pascal fields in `OTLib_ARAP.pef`.
private func appendFixedPascalString(_ data: inout Data, _ string: String, totalBytes: Int) {
    let maxStrLen = min(32, max(0, totalBytes - 1))
    let encoded: [UInt8]
    if let macRoman = MacRomanCodec.encode(string) {
        encoded = Array(macRoman.prefix(maxStrLen))
    } else {
        encoded = Array(string.utf8.prefix(maxStrLen))
    }
    data.append(UInt8(encoded.count))
    data.append(contentsOf: encoded)
    let padCount = totalBytes - 1 - encoded.count
    if padCount > 0 {
        data.append(contentsOf: [UInt8](repeating: 0, count: padCount))
    }
}

private func readFixedPascalString(_ bytes: [UInt8], at offset: Int, fieldLength: Int) -> String {
    guard offset < bytes.count, offset + fieldLength <= bytes.count else { return "" }
    let declaredLen = Int(bytes[offset])
    let clampedLen = min(declaredLen, fieldLength - 1)
    guard clampedLen > 0 else { return "" }
    let slice = Data(bytes[(offset + 1)..<(offset + 1 + clampedLen)])
    return MacRomanCodec.decode(slice) ?? String(decoding: slice, as: UTF8.self)
}

private func readPascalString(_ bytes: [UInt8], cursor: inout Int) throws -> String {
    guard cursor < bytes.count else { throw ARAPWireError.truncatedPacket }
    let len = Int(bytes[cursor])
    cursor += 1
    guard cursor + len <= bytes.count else { throw ARAPWireError.truncatedPacket }
    let slice = Data(bytes[cursor..<(cursor + len)])
    cursor += len
    return MacRomanCodec.decode(slice) ?? String(decoding: slice, as: UTF8.self)
}
