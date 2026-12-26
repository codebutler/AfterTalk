// ARAPWire.swift
// ARAPServer
//
// Pure-Swift, WASI-safe wire codecs for the AppleTalk Remote Access Protocol
// (ARAP 1.0 and ARAP 2.0): stream packet framing, version negotiation,
// DES mutual challenge-response authentication, remote configuration,
// START_INFO / ZONE_LIST, tickle/disconnect control packets, and ARAP <-> DDP
// datagram encapsulation.
//
// Authoritative Specifications:
// - Apple Computer, "Apple Remote Access Protocol (ARAP) Version 2.0 External
//   Reference Specification" (R0612LL/B, September 1994), §§3–5.
// - Apple Computer, "AppleTalk Remote Access Protocol 1.0" (1991).
// - Apple Computer, "Inside AppleTalk, Second Edition" (1990), Ch. 1 (LLAP
//   types 1 & 2), Ch. 4 (DDP headers, Figs. 4-3 & 4-4), Ch. 8 (ZIP zones).
// - IETF RFC 2869 §5.1 (ARAP-Password / ARAP-Challenge-Response 64-bit DES).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import AppleTalkCore
import Utilities

// MARK: - ARAP Wire Constants & Versions

/// Protocol versions supported by the ARAP server per Apple ARAP 2.0 ERS §4.1.
///
/// Wire encoding: 32-bit big-endian unsigned integer (`0x00010001` for ARAP 1.0,
/// `0x00010002` for ARAP 2.0 — commonly written in 24-bit hex as `0x010001` / `0x010002`).
public enum ARAPVersion: UInt32, Equatable, Comparable, Codable, Sendable {
    /// AppleTalk Remote Access Protocol 1.0 (`0x00010001` / `0x010001`).
    case v1_0 = 0x0001_0001
    /// AppleTalk Remote Access Protocol 2.0 (`0x00010002` / `0x010002`).
    case v2_0 = 0x0001_0002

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

/// Wire constants for ARAP packet framing, flags, control opcodes, and auth result codes
/// per Apple ARAP 2.0 ERS §§3–5.
public enum ARAPConstants {
    /// Flag bit 6 (`0x40`): set on ARAP internal/control packets; clear on AppleTalk data packets.
    public static let flagInternal: UInt8 = 0x40
    /// Flag bit 4 (`0x10`): set on the last (or only) fragment of an ARAP packet.
    public static let flagLast: UInt8 = 0x10
    /// Flag bit 3 (`0x08`): set when ARAP smart-buffering/token compression is applied.
    public static let flagSmartBuffered: UInt8 = 0x08

    /// Complete ARAP internal control packet flags byte (`0x50` = `flagInternal | flagLast`).
    public static let flagsInternalPacket: UInt8 = flagInternal | flagLast
    /// Complete uncompressed ARAP AppleTalk data packet flags byte (`0x10` = `flagLast`).
    public static let flagsDataPacket: UInt8 = flagLast

    /// Maximum legal ARAP packet length (flags + SRP/LAP 3 bytes + Long DDP 599 bytes + margin).
    public static let maxPacketLength: Int = 1024

    /// Default TCP listening port for WiModem232 / emulator serial-over-TCP ARAP dial-in.
    public static let defaultTCPPort: UInt16 = 2323
    /// Default serial baud rate for Classic Mac ARAP async links (57,600 bps).
    public static let defaultBaudRate: UInt32 = 57_600
    /// Default virtual AppleTalk network number assigned to ARAP dial-in clients.
    public static let defaultNetwork: UInt16 = 500
    /// Default AppleTalk zone name advertised for the ARAP dial-in network.
    public static let defaultZone: String = "Dial-In"
    /// Default ARAP server name displayed during authentication.
    public static let defaultServerName: String = "AfterTalk ARAP"

    /// Length in bytes of an ARAP DES authentication challenge or response block (64 bits).
    public static let desBlockLength: Int = 8

    /// LLAP type `0x01`: Short DDP header (5 bytes, *Inside AppleTalk* Ch. 1 Fig. 1-4 & Ch. 4 Fig. 4-3).
    public static let lapTypeShortDDP: UInt8 = 0x01
    /// LLAP type `0x02`: Long DDP header (13 bytes, *Inside AppleTalk* Ch. 1 Fig. 1-4 & Ch. 4 Fig. 4-4).
    public static let lapTypeLongDDP: UInt8 = 0x02
}

/// ARAP internal control message command identifiers (2-byte big-endian opcode immediately
/// following the `0x50` flags byte in ARAP internal packets, Apple ARAP 2.0 ERS §4).
public enum ARAPInternalCommand: UInt16, Equatable, Sendable {
    /// Server version advertisement (`SRVRVERSION`, Server → Client).
    case serverVersion = 0x0001
    /// Client chosen version (`REMOTEVERS`, Client → Server).
    case clientVersion = 0x0002
    /// Authentication challenge (`AUTH_CHALLENGE`, Server → Client).
    case authChallenge = 0x0003
    /// Authentication response (`AUTH_RESPONSE`, Client → Server).
    case authResponse = 0x0004
    /// Authentication result (`AUTH_RESULT`, Server → Client).
    case authResult = 0x0005
    /// Remote client configuration (`REMOTE_CONFIG`, Client → Server).
    case remoteConfig = 0x0006
    /// Server startup & AppleTalk address assignment (`STARTINFOFROMSERVER`, Server → Client).
    case startInfo = 0x0007
    /// AppleTalk zone list chunk (`ZONELISTINFO`, Server → Client).
    case zoneList = 0x0008
    /// Session keepalive tickle (`TICKLE`, Bidirectional).
    case tickle = 0x0009
    /// Graceful session disconnect (`DISCONNECT`, Bidirectional).
    case disconnect = 0x000A
}

/// ARAP authentication mode advertised by the server in `AUTH_CHALLENGE` (ARAP 2.0 ERS §4.2).
public enum ARAPAuthMethod: UInt16, Equatable, Sendable {
    /// Guest access only (no user credentials required).
    case guestOnly = 0x0000
    /// Registered user DES mutual challenge-response required.
    case desChallengeResponse = 0x0001
    /// Either Guest or Registered User DES challenge-response accepted.
    case guestOrRegisteredUser = 0x0002
}

/// ARAP result / error status codes returned in `AUTH_RESULT` and `DISCONNECT`
/// (following Classic Mac OS Apple Remote Access `OSErr` conventions, ARAP 2.0 ERS §4.2).
public enum ARAPResultCode: Int16, Equatable, Sendable {
    /// Operation or authentication succeeded (`noErr`).
    case ok = 0
    /// Supplied user password failed DES challenge verification.
    case invalidCredentials = -5820
    /// Guest login attempted when server policy disables guest access.
    case guestNotAllowed = -5821
    /// Username is not configured on this ARAP server.
    case userNotFound = -5822
    /// Client requested an ARAP protocol version unsupported by this server.
    case unsupportedVersion = -5823
    /// No free AppleTalk node IDs remain on the ARAP virtual network.
    case noNodeAvailable = -5824
    /// Server or administrator terminated the dial-in session.
    case serverDisconnect = -5825
}

/// Errors thrown while decoding ARAP stream packets or internal control payloads.
public enum ARAPWireError: Error, Equatable, Sendable {
    case packetTooLong(Int)
    case truncatedPacket
    case invalidFlags(UInt8)
    case unknownInternalCommand(UInt16)
    case invalidVersion(UInt32)
    case invalidChallengeLength(Int)
    case malformedDDPEnvelope
    case cryptoFailure(String)
}

// MARK: - ARAP Stream Packet Envelope & Reassembler (ARAP 2.0 ERS §3.1)

/// A framed ARAP packet carried over the reliable MNP4 `LT` byte stream.
///
/// Wire layout on the MNP4 stream (Apple ARAP 2.0 ERS §3.1):
/// ```
/// +-------------------+----------+-------------------------------------+
/// | Length (BE UInt16)| Flags(1B)| Payload (Length - 1 bytes)          |
/// +-------------------+----------+-------------------------------------+
/// ```
/// - `Flags = 0x50` (`0x40 | 0x10`): complete ARAP internal control message
/// - `Flags = 0x10`: complete AppleTalk data packet (3-byte SRP/LAP header + DDP)
public struct ARAPPacket: Equatable, Sendable {
    /// ARAP packet flags byte (`0x50` = internal, `0x10` = AppleTalk data).
    public let flags: UInt8
    /// Packet body following the 1-byte flags field.
    public let body: Data

    /// True if bit 6 (`0x40`) is set, indicating an ARAP internal control message.
    public var isInternal: Bool {
        (flags & ARAPConstants.flagInternal) != 0
    }

    /// True if bit 4 (`0x10`) is set, indicating the final/complete packet fragment.
    public var isLastFragment: Bool {
        (flags & ARAPConstants.flagLast) != 0
    }

    public init(flags: UInt8, body: Data) {
        self.flags = flags
        self.body = body
    }

    /// Encode this packet with its 2-byte big-endian length prefix for transmission over MNP4 `LT`.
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
}

/// Incremental reassembler that turns the continuous MNP4 `LT` byte stream into discrete
/// `ARAPPacket` values (handling packets split across multiple 256-byte `LT` frames as well
/// as multiple small ARAP packets coalesced into a single `LT` frame).
public struct ARAPStreamReassembler: Sendable {
    private var buffer: [UInt8] = []

    public init() {}

    /// Discard any buffered partial bytes.
    public mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    /// Append newly delivered MNP4 `LT` user bytes and extract all complete `ARAPPacket`s.
    public mutating func feed(_ chunk: Data) throws -> [ARAPPacket] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(contentsOf: chunk)

        var packets: [ARAPPacket] = []
        var cursor = 0

        while cursor + 2 <= buffer.count {
            // 2-byte big-endian length field per ARAP 2.0 ERS §3.1.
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
                // Incomplete packet — wait for next MNP4 LT chunk.
                break
            }
            let flags = buffer[cursor + 2]
            let bodyStart = cursor + 3
            let bodyEnd = cursor + 2 + declaredLen
            let body = bodyStart < bodyEnd ? Data(buffer[bodyStart..<bodyEnd]) : Data()
            packets.append(ARAPPacket(flags: flags, body: body))
            cursor = bodyEnd
        }

        if cursor > 0 {
            buffer.removeFirst(cursor)
        }
        return packets
    }
}

// MARK: - ARAP Internal Control Messages (ARAP 2.0 ERS §4)

/// Server version advertisement (`SRVRVERSION`, opcode `0x0001`).
public struct ARAPServerVersionMessage: Equatable, Sendable {
    /// Lowest ARAP protocol version accepted by this server (typically `.v1_0`).
    public let lowestVersion: ARAPVersion
    /// Highest ARAP protocol version supported by this server (`.v2_0`).
    public let highestVersion: ARAPVersion
    /// Server capability flags (bit 0 = dial-back capable, bit 1 = smart-buffering).
    public let capabilities: UInt16

    public init(
        lowestVersion: ARAPVersion = .v1_0,
        highestVersion: ARAPVersion = .v2_0,
        capabilities: UInt16 = 0
    ) {
        self.lowestVersion = lowestVersion
        self.highestVersion = highestVersion
        self.capabilities = capabilities
    }
}

/// Client version selection (`REMOTEVERS`, opcode `0x0002`).
public struct ARAPClientVersionMessage: Equatable, Sendable {
    /// Protocol version selected by the dial-in Macintosh client.
    public let chosenVersion: ARAPVersion
    /// Client capability flags.
    public let capabilities: UInt16

    public init(chosenVersion: ARAPVersion = .v2_0, capabilities: UInt16 = 0) {
        self.chosenVersion = chosenVersion
        self.capabilities = capabilities
    }
}

/// Server authentication challenge (`AUTH_CHALLENGE`, opcode `0x0003`, ARAP 2.0 ERS §4.2).
public struct ARAPAuthChallengeMessage: Equatable, Sendable {
    /// Authentication method(s) accepted by the server.
    public let authMethod: ARAPAuthMethod
    /// 8-byte random challenge block that a registered user must DES-encrypt with their password.
    public let serverChallenge: Data
    /// Human-readable server name (MacRoman Pascal string, <= 32 bytes).
    public let serverName: String
    /// Optional login banner text (MacRoman Pascal string, <= 255 bytes).
    public let banner: String

    public init(
        authMethod: ARAPAuthMethod,
        serverChallenge: Data,
        serverName: String,
        banner: String = ""
    ) {
        self.authMethod = authMethod
        self.serverChallenge = serverChallenge
        self.serverName = serverName
        self.banner = banner
    }
}

/// Client authentication response (`AUTH_RESPONSE`, opcode `0x0004`, ARAP 2.0 ERS §4.2).
public struct ARAPAuthResponseMessage: Equatable, Sendable {
    /// `true` if the client requested Guest access; `false` for Registered User DES auth.
    public let isGuest: Bool
    /// MacRoman username (empty for guest logins).
    public let username: String
    /// 8-byte client challenge for mutual server authentication (ARAP 2.0 ERS §4.2).
    public let clientChallenge: Data
    /// 8-byte DES-encrypted response to `serverChallenge` (all zeros for guest logins).
    public let clientResponse: Data

    public init(
        isGuest: Bool,
        username: String = "",
        clientChallenge: Data = Data(repeating: 0, count: ARAPConstants.desBlockLength),
        clientResponse: Data = Data(repeating: 0, count: ARAPConstants.desBlockLength)
    ) {
        self.isGuest = isGuest
        self.username = username
        self.clientChallenge = clientChallenge
        self.clientResponse = clientResponse
    }
}

/// Server authentication result (`AUTH_RESULT`, opcode `0x0005`, ARAP 2.0 ERS §4.2).
public struct ARAPAuthResultMessage: Equatable, Sendable {
    /// Status code (`ARAPResultCode.ok` = 0 on success, negative OSErr on failure).
    public let resultCode: ARAPResultCode
    /// 8-byte DES-encrypted response to `clientChallenge` (proving server knows the user's password).
    public let serverResponse: Data
    /// Optional human-readable greeting or failure message.
    public let message: String

    public init(
        resultCode: ARAPResultCode,
        serverResponse: Data = Data(repeating: 0, count: ARAPConstants.desBlockLength),
        message: String = ""
    ) {
        self.resultCode = resultCode
        self.serverResponse = serverResponse
        self.message = message
    }
}

/// Client remote configuration parameters (`REMOTE_CONFIG`, opcode `0x0006`, ARAP 2.0 ERS §4.3).
public struct ARAPRemoteConfigMessage: Equatable, Sendable {
    /// Optional preferred AppleTalk node ID requested by the client (`0` = server chooses).
    public let preferredNode: UInt8
    /// Maximum DDP packet size supported by client (default `599` bytes).
    public let maxPacketSize: UInt16
    /// Client feature flags (bit 0 = smart buffering requested, bit 1 = callback requested).
    public let flags: UInt16

    public init(preferredNode: UInt8 = 0, maxPacketSize: UInt16 = 599, flags: UInt16 = 0) {
        self.preferredNode = preferredNode
        self.maxPacketSize = maxPacketSize
        self.flags = flags
    }
}

/// Server startup information & AppleTalk node assignment (`STARTINFOFROMSERVER`,
/// opcode `0x0007`, ARAP 2.0 ERS §4.3).
public struct ARAPStartInfoMessage: Equatable, Sendable {
    /// AppleTalk network number assigned to the dial-in Macintosh client.
    public let assignedNetwork: UInt16
    /// AppleTalk node ID (`1...254`) assigned to the dial-in Macintosh client.
    public let assignedNode: UInt8
    /// AppleTalk network number of the ARAP server / router port.
    public let serverNetwork: UInt16
    /// AppleTalk node ID of the ARAP server / router port.
    public let serverNode: UInt8
    /// Start of the extended AppleTalk cable range for the dial-in network.
    public let netRangeStart: UInt16
    /// End of the extended AppleTalk cable range for the dial-in network.
    public let netRangeEnd: UInt16
    /// Default AppleTalk zone assigned to the dial-in client (MacRoman Pascal string).
    public let defaultZone: String
    /// Maximum allowed session duration in seconds (`0` = unlimited).
    public let maxConnectTimeSeconds: UInt32
    /// Operational flags (bit 0 = entire AppleTalk internet reachable, bit 1 = smart buffering active).
    public let flags: UInt16

    public init(
        assignedNetwork: UInt16,
        assignedNode: UInt8,
        serverNetwork: UInt16,
        serverNode: UInt8,
        netRangeStart: UInt16? = nil,
        netRangeEnd: UInt16? = nil,
        defaultZone: String,
        maxConnectTimeSeconds: UInt32 = 0,
        flags: UInt16 = 0x0001
    ) {
        self.assignedNetwork = assignedNetwork
        self.assignedNode = assignedNode
        self.serverNetwork = serverNetwork
        self.serverNode = serverNode
        self.netRangeStart = netRangeStart ?? assignedNetwork
        self.netRangeEnd = netRangeEnd ?? assignedNetwork
        self.defaultZone = defaultZone
        self.maxConnectTimeSeconds = maxConnectTimeSeconds
        self.flags = flags
    }
}

/// AppleTalk zone list chunk sent to the dial-in Mac (`ZONELISTINFO`, opcode `0x0008`,
/// ARAP 2.0 ERS §4.4) so the remote Chooser displays every zone on the internetwork.
public struct ARAPZoneListMessage: Equatable, Sendable {
    /// `true` if this is the final chunk of the zone list.
    public let isLast: Bool
    /// Zone names encoded as MacRoman Pascal strings (each <= 32 bytes).
    public let zones: [String]

    public init(isLast: Bool = true, zones: [String]) {
        self.isLast = isLast
        self.zones = zones
    }
}

/// Bidirectional keepalive tickle (`TICKLE`, opcode `0x0009`, ARAP 2.0 ERS §4.5).
public struct ARAPTickleMessage: Equatable, Sendable {
    /// Monotonic tickle sequence number.
    public let sequence: UInt16
    /// Elapsed idle seconds reported by sender.
    public let idleSeconds: UInt16

    public init(sequence: UInt16 = 0, idleSeconds: UInt16 = 0) {
        self.sequence = sequence
        self.idleSeconds = idleSeconds
    }
}

/// Graceful session disconnect notification (`DISCONNECT`, opcode `0x000A`, ARAP 2.0 ERS §4.6).
public struct ARAPDisconnectMessage: Equatable, Sendable {
    /// Reason code (`ARAPResultCode.ok` for normal hangup, or negative error code).
    public let reasonCode: Int16
    /// Optional diagnostic or user-facing message.
    public let message: String

    public init(reasonCode: Int16 = ARAPResultCode.ok.rawValue, message: String = "") {
        self.reasonCode = reasonCode
        self.message = message
    }
}

/// Decoded ARAP internal control message (`Flags = 0x50`, Apple ARAP 2.0 ERS §4).
public enum ARAPInternalMessage: Equatable, Sendable {
    case serverVersion(ARAPServerVersionMessage)
    case clientVersion(ARAPClientVersionMessage)
    case authChallenge(ARAPAuthChallengeMessage)
    case authResponse(ARAPAuthResponseMessage)
    case authResult(ARAPAuthResultMessage)
    case remoteConfig(ARAPRemoteConfigMessage)
    case startInfo(ARAPStartInfoMessage)
    case zoneList(ARAPZoneListMessage)
    case tickle(ARAPTickleMessage)
    case disconnect(ARAPDisconnectMessage)

    /// Encode this internal message into a complete `ARAPPacket` with `flags = 0x50`
    /// (`flagInternal | flagLast`, ARAP 2.0 ERS §§3–4).
    public func encodePacket() -> ARAPPacket {
        var body = Data()
        switch self {
        case .serverVersion(let msg):
            // [cmd: 0x0001 (2B)] [lowestVer (4B)] [highestVer (4B)] [capabilities (2B)]
            appendBE16(&body, ARAPInternalCommand.serverVersion.rawValue)
            appendBE32(&body, msg.lowestVersion.rawValue)
            appendBE32(&body, msg.highestVersion.rawValue)
            appendBE16(&body, msg.capabilities)

        case .clientVersion(let msg):
            // [cmd: 0x0002 (2B)] [chosenVer (4B)] [capabilities (2B)]
            appendBE16(&body, ARAPInternalCommand.clientVersion.rawValue)
            appendBE32(&body, msg.chosenVersion.rawValue)
            appendBE16(&body, msg.capabilities)

        case .authChallenge(let msg):
            // [cmd: 0x0003 (2B)] [authMethod (2B)] [serverChallenge (8B)] [serverName pstr] [banner pstr]
            appendBE16(&body, ARAPInternalCommand.authChallenge.rawValue)
            appendBE16(&body, msg.authMethod.rawValue)
            body.append(fixedDESBlock(msg.serverChallenge))
            appendPascalString(&body, msg.serverName, maxBytes: 32)
            appendPascalString(&body, msg.banner, maxBytes: 200)

        case .authResponse(let msg):
            // [cmd: 0x0004 (2B)] [isGuest (1B)] [reserved (1B)] [clientChallenge (8B)] [clientResponse (8B)] [username pstr]
            appendBE16(&body, ARAPInternalCommand.authResponse.rawValue)
            body.append(msg.isGuest ? 0x01 : 0x00)
            body.append(0x00)
            body.append(fixedDESBlock(msg.clientChallenge))
            body.append(fixedDESBlock(msg.clientResponse))
            appendPascalString(&body, msg.username, maxBytes: 32)

        case .authResult(let msg):
            // [cmd: 0x0005 (2B)] [resultCode (Int16 BE)] [serverResponse (8B)] [message pstr]
            appendBE16(&body, ARAPInternalCommand.authResult.rawValue)
            appendBE16(&body, UInt16(bitPattern: msg.resultCode.rawValue))
            body.append(fixedDESBlock(msg.serverResponse))
            appendPascalString(&body, msg.message, maxBytes: 200)

        case .remoteConfig(let msg):
            // [cmd: 0x0006 (2B)] [preferredNode (1B)] [reserved (1B)] [maxPacketSize (2B)] [flags (2B)]
            appendBE16(&body, ARAPInternalCommand.remoteConfig.rawValue)
            body.append(msg.preferredNode)
            body.append(0x00)
            appendBE16(&body, msg.maxPacketSize)
            appendBE16(&body, msg.flags)

        case .startInfo(let msg):
            // [cmd: 0x0007 (2B)] [assignedNet (2B)] [assignedNode (1B)] [serverNode (1B)]
            // [serverNet (2B)] [rangeStart (2B)] [rangeEnd (2B)] [maxTime (4B)] [flags (2B)] [defaultZone pstr]
            appendBE16(&body, ARAPInternalCommand.startInfo.rawValue)
            appendBE16(&body, msg.assignedNetwork)
            body.append(msg.assignedNode)
            body.append(msg.serverNode)
            appendBE16(&body, msg.serverNetwork)
            appendBE16(&body, msg.netRangeStart)
            appendBE16(&body, msg.netRangeEnd)
            appendBE32(&body, msg.maxConnectTimeSeconds)
            appendBE16(&body, msg.flags)
            appendPascalString(&body, msg.defaultZone, maxBytes: 32)

        case .zoneList(let msg):
            // [cmd: 0x0008 (2B)] [isLast (1B)] [reserved (1B)] [zoneCount (2B)] [zone pstr ...]
            appendBE16(&body, ARAPInternalCommand.zoneList.rawValue)
            body.append(msg.isLast ? 0x01 : 0x00)
            body.append(0x00)
            appendBE16(&body, UInt16(clamping: msg.zones.count))
            for zone in msg.zones {
                appendPascalString(&body, zone, maxBytes: 32)
            }

        case .tickle(let msg):
            // [cmd: 0x0009 (2B)] [sequence (2B)] [idleSeconds (2B)]
            appendBE16(&body, ARAPInternalCommand.tickle.rawValue)
            appendBE16(&body, msg.sequence)
            appendBE16(&body, msg.idleSeconds)

        case .disconnect(let msg):
            // [cmd: 0x000A (2B)] [reasonCode (Int16 BE)] [message pstr]
            appendBE16(&body, ARAPInternalCommand.disconnect.rawValue)
            appendBE16(&body, UInt16(bitPattern: msg.reasonCode))
            appendPascalString(&body, msg.message, maxBytes: 200)
        }
        return ARAPPacket(flags: ARAPConstants.flagsInternalPacket, body: body)
    }

    /// Decode an ARAP internal control message from an `ARAPPacket` whose `isInternal` flag is set.
    public static func decode(from packet: ARAPPacket) throws -> ARAPInternalMessage {
        guard packet.isInternal else {
            throw ARAPWireError.invalidFlags(packet.flags)
        }
        let bytes = Array(packet.body)
        guard bytes.count >= 2 else {
            throw ARAPWireError.truncatedPacket
        }
        let rawCmd = readBE16(bytes, at: 0)
        guard let cmd = ARAPInternalCommand(rawValue: rawCmd) else {
            throw ARAPWireError.unknownInternalCommand(rawCmd)
        }

        switch cmd {
        case .serverVersion:
            guard bytes.count >= 12 else { throw ARAPWireError.truncatedPacket }
            let lowRaw = readBE32(bytes, at: 2)
            let highRaw = readBE32(bytes, at: 6)
            guard let low = ARAPVersion(rawValue: lowRaw) else { throw ARAPWireError.invalidVersion(lowRaw) }
            guard let high = ARAPVersion(rawValue: highRaw) else { throw ARAPWireError.invalidVersion(highRaw) }
            let caps = readBE16(bytes, at: 10)
            return .serverVersion(ARAPServerVersionMessage(lowestVersion: low, highestVersion: high, capabilities: caps))

        case .clientVersion:
            guard bytes.count >= 8 else { throw ARAPWireError.truncatedPacket }
            let verRaw = readBE32(bytes, at: 2)
            guard let ver = ARAPVersion(rawValue: verRaw) else { throw ARAPWireError.invalidVersion(verRaw) }
            let caps = readBE16(bytes, at: 6)
            return .clientVersion(ARAPClientVersionMessage(chosenVersion: ver, capabilities: caps))

        case .authChallenge:
            guard bytes.count >= 12 else { throw ARAPWireError.truncatedPacket }
            let methodRaw = readBE16(bytes, at: 2)
            let method = ARAPAuthMethod(rawValue: methodRaw) ?? .desChallengeResponse
            let challenge = Data(bytes[4..<12])
            var cursor = 12
            let name = try readPascalString(bytes, cursor: &cursor)
            let banner = cursor < bytes.count ? (try readPascalString(bytes, cursor: &cursor)) : ""
            return .authChallenge(ARAPAuthChallengeMessage(
                authMethod: method,
                serverChallenge: challenge,
                serverName: name,
                banner: banner
            ))

        case .authResponse:
            guard bytes.count >= 20 else { throw ARAPWireError.truncatedPacket }
            let isGuest = bytes[2] != 0
            let clientChallenge = Data(bytes[4..<12])
            let clientResponse = Data(bytes[12..<20])
            var cursor = 20
            let username = cursor < bytes.count ? (try readPascalString(bytes, cursor: &cursor)) : ""
            return .authResponse(ARAPAuthResponseMessage(
                isGuest: isGuest,
                username: username,
                clientChallenge: clientChallenge,
                clientResponse: clientResponse
            ))

        case .authResult:
            guard bytes.count >= 12 else { throw ARAPWireError.truncatedPacket }
            let rawCode = Int16(bitPattern: readBE16(bytes, at: 2))
            let resultCode = ARAPResultCode(rawValue: rawCode) ?? .invalidCredentials
            let serverResponse = Data(bytes[4..<12])
            var cursor = 12
            let message = cursor < bytes.count ? (try readPascalString(bytes, cursor: &cursor)) : ""
            return .authResult(ARAPAuthResultMessage(
                resultCode: resultCode,
                serverResponse: serverResponse,
                message: message
            ))

        case .remoteConfig:
            guard bytes.count >= 8 else { throw ARAPWireError.truncatedPacket }
            let preferredNode = bytes[2]
            let maxPkt = readBE16(bytes, at: 4)
            let flags = readBE16(bytes, at: 6)
            return .remoteConfig(ARAPRemoteConfigMessage(
                preferredNode: preferredNode,
                maxPacketSize: maxPkt,
                flags: flags
            ))

        case .startInfo:
            guard bytes.count >= 18 else { throw ARAPWireError.truncatedPacket }
            let assignedNet = readBE16(bytes, at: 2)
            let assignedNode = bytes[4]
            let serverNode = bytes[5]
            let serverNet = readBE16(bytes, at: 6)
            let rangeStart = readBE16(bytes, at: 8)
            let rangeEnd = readBE16(bytes, at: 10)
            let maxTime = readBE32(bytes, at: 12)
            let flags = readBE16(bytes, at: 16)
            var cursor = 18
            let zone = cursor < bytes.count ? (try readPascalString(bytes, cursor: &cursor)) : ARAPConstants.defaultZone
            return .startInfo(ARAPStartInfoMessage(
                assignedNetwork: assignedNet,
                assignedNode: assignedNode,
                serverNetwork: serverNet,
                serverNode: serverNode,
                netRangeStart: rangeStart,
                netRangeEnd: rangeEnd,
                defaultZone: zone,
                maxConnectTimeSeconds: maxTime,
                flags: flags
            ))

        case .zoneList:
            guard bytes.count >= 6 else { throw ARAPWireError.truncatedPacket }
            let isLast = bytes[2] != 0
            let count = Int(readBE16(bytes, at: 4))
            var cursor = 6
            var zones: [String] = []
            zones.reserveCapacity(min(count, 64))
            for _ in 0..<count {
                guard cursor < bytes.count else { break }
                zones.append(try readPascalString(bytes, cursor: &cursor))
            }
            return .zoneList(ARAPZoneListMessage(isLast: isLast, zones: zones))

        case .tickle:
            guard bytes.count >= 6 else { throw ARAPWireError.truncatedPacket }
            return .tickle(ARAPTickleMessage(
                sequence: readBE16(bytes, at: 2),
                idleSeconds: readBE16(bytes, at: 4)
            ))

        case .disconnect:
            guard bytes.count >= 4 else { throw ARAPWireError.truncatedPacket }
            let reason = Int16(bitPattern: readBE16(bytes, at: 2))
            var cursor = 4
            let message = cursor < bytes.count ? (try readPascalString(bytes, cursor: &cursor)) : ""
            return .disconnect(ARAPDisconnectMessage(reasonCode: reason, message: message))
        }
    }
}

// MARK: - ARAP 2.0 DES Challenge-Response Authentication (ARAP 2.0 ERS §4.2 & RFC 2869 §5.1)

/// DES mutual challenge-response cryptography for ARAP 2.0 authentication, reusing
/// `DESEncryptor` and `PasswordKeyPreparer` from `AFPProtocol`.
///
/// Per Apple ARAP 2.0 ERS §4.2 & IETF RFC 2869 §5.1 ("ARAP-Password" /
/// "ARAP-Challenge-Response"):
/// 1. User passwords are up to 8 MacRoman characters, null-padded to 8 bytes (no bit-shift,
///    matching regular DES ECB key layout — unlike AFP 2-Way Randnum which left-shifts by 1 bit).
/// 2. The client proves knowledge of the password by returning `DES_ECB_Encrypt(serverChallenge, key)`.
/// 3. The server proves mutual knowledge of the password by returning `DES_ECB_Encrypt(clientChallenge, key)`.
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
    /// null-padded, no left-shift) per ARAP 2.0 ERS §4.2 & RFC 2869 §5.1.
    public static func deriveDESKey(from password: String) -> Data {
        PasswordKeyPreparer.prepareRegularKey(password)
    }

    /// Compute the 8-byte DES ECB response to an 8-byte ARAP challenge using `password`.
    public static func computeResponse(challenge: Data, password: String) throws -> Data {
        guard challenge.count == ARAPConstants.desBlockLength else {
            throw ARAPWireError.invalidChallengeLength(challenge.count)
        }
        let key = deriveDESKey(from: password)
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

// MARK: - ARAP <-> DDP Data Packet Encapsulation (ARAP 2.0 ERS §5)

/// Encapsulation and decapsulation between ARAP AppleTalk Data packets (`Flags = 0x10`)
/// and AppleTalk `DDPDatagram` values per Apple ARAP 2.0 ERS §5 and *Inside AppleTalk,
/// Second Edition* Ch. 1 (Fig. 1-4) & Ch. 4 (Figs. 4-3 & 4-4).
///
/// Wire layout of an ARAP AppleTalk data packet body (immediately after flags byte `0x10`):
/// ```
/// +------------+------------+-----------+----------------------------------------+
/// | DestNode(1)| SrcNode(1) | LAPType(1)| DDP Header (13B long / 5B short) + Data|
/// +------------+------------+-----------+----------------------------------------+
/// ```
/// - `LAPType = 0x02`: Long DDP header (13 bytes, carrying full source/destination net.node.socket).
/// - `LAPType = 0x01`: Short DDP header (5 bytes, expanded on decode using the session's
///   assigned network/node and the 3-byte LAP header's `DestNode`/`SrcNode`).
public enum ARAPDataPacket {
    /// Encode a `DDPDatagram` into a complete ARAP AppleTalk data packet (`flags = 0x10`)
    /// with a 3-byte LLAP/SRP header (`lapType = 0x02`) and Long DDP header.
    public static func encode(datagram: DDPDatagram) -> ARAPPacket {
        // Compute/preserve DDP header + payload via AppleTalkCore's DDPHelper (Inside AppleTalk Ch. 4 Fig. 4-4).
        let ddpBytes = DDPHelper.buildLongHeader(
            destination: datagram.destination,
            source: datagram.source,
            protocolType: datagram.protocolType,
            payload: datagram.payload,
            hopCount: datagram.hopCount,
            checksum: datagram.checksum
        )
        var body = Data(capacity: 3 + ddpBytes.count)
        // 3-byte SRP/LLAP envelope: destNode, srcNode, lapType = 0x02 (Long DDP).
        body.append(datagram.destination.node)
        body.append(datagram.source.node)
        body.append(ARAPConstants.lapTypeLongDDP)
        body.append(ddpBytes)
        return ARAPPacket(flags: ARAPConstants.flagsDataPacket, body: body)
    }

    /// Decode an ARAP AppleTalk data packet (`flags & 0x40 == 0`) into a `DDPDatagram`.
    ///
    /// If the remote Mac sent a Short DDP packet (`lapType == 0x01`), the missing network
    /// and node fields are populated from the 3-byte LAP header and `defaultSourceNet` /
    /// `defaultDestNet` per *Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-14.
    public static func decode(
        from packet: ARAPPacket,
        defaultSourceNet: UInt16 = 0,
        defaultDestNet: UInt16 = 0
    ) throws -> DDPDatagram {
        guard !packet.isInternal else {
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

        let ddpSlice = Data(body[(base + 3)...])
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

private func readPascalString(_ bytes: [UInt8], cursor: inout Int) throws -> String {
    guard cursor < bytes.count else { throw ARAPWireError.truncatedPacket }
    let len = Int(bytes[cursor])
    cursor += 1
    guard cursor + len <= bytes.count else { throw ARAPWireError.truncatedPacket }
    let slice = Data(bytes[cursor..<(cursor + len)])
    cursor += len
    return MacRomanCodec.decode(slice) ?? String(decoding: slice, as: UTF8.self)
}
