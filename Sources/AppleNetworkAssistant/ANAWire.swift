// ANAWire.swift
// AppleNetworkAssistant
//
// Pure-Swift, cross-platform (macOS / Linux / WASI-safe) authentic `NetCommander` wire format
// for Apple Network Assistant (ANA 3.6–4.0) and Apple Remote Desktop (ARD 1.0–1.2).
//
// This file holds the shared parts: constants, errors, addresses, opcodes, status codes and the
// datagram envelope. The packets are in `ANAWire+Login`, `+Admin`, `+Screen`, `+Input` and
// `+FileCopy`. What only a workstation sends or reads is in the tests, in
// `Tests/TestSupport/ANAWireCodec+Workstation.swift`.
//
// Authoritative reverse-engineered specifications (`docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`):
// - Classic Client (`Remote Desktop Startup` / `Network Assistant Startup` `INIT`/`mcp `):
//   - `PROC` ID `600` (PPC PEF `Joy!peff`): `entry @ 0x10000000`, dispatcher `FUN_10001888`,
//     OT DDP/NBP init `FUN_100027a0`, raw DDP send `FUN_100032dc`, DDP recv `FUN_10004450`,
//     UDP send `FUN_10004a6c`, ICMP/DDP Ping `FUN_10005608`, `Hash32` `FUN_10006554`
//   - `PROC` ID `501` (PPC PEF): screen capture/encoder `0x1000034c`, sender `0x10002004`, ARQ `0x10002448`
//   - `STR# 160` = `["MLS 2.0", "*", ...]`; `UDP 128` = `0x0CD3` (3283)
// - Mac OS X ARD 1.2 Agent (`ARD Agent.app/Contents/MacOS/ARD Agent`, PPC Mach-O):
//   - Dispatcher `FUN_0000584c`, UDP send `FUN_00006374`, `AddHandler` `FUN_0000b200`,
//     Status `FUN_000072fc`, Discovery `FUN_0000e7a8`, Power `FUN_0000e904`,
//     Handlers `0x03..0x45` (`Handler_0x03 @ 0x00020b20` .. `Handler_0x45`)
// - Mac OS X ARD 1.2 Admin (`Remote Desktop.app/Contents/MacOS/Remote Desktop`, PPC Mach-O):
//   - 4-tier auth `FUN_0000b08c`, Tile decoder `FUN_00003244`, Input `FUN_00062de8`,
//     Wake-on-LAN `FUN_000145f4`, NBP `FUN_00046c7c`
// - Supporting Apple Specifications:
//   - *Inside AppleTalk, Second Edition* (1990): Ch. 4 (DDP), Ch. 7 (NBP), Ch. 8 (ZIP), App. D (Table D-2)
//   - *Inside Macintosh: Imaging with QuickDraw* (1994): Ch. 4 (RGB555, CLUT, QuickDraw `Rect`/`Point (v,h)`)
//   - *Inside Macintosh: Macintosh Toolbox Essentials* (1992): Ch. 2 (`EventRecord`, `GetKeys` 128-bit `KeyMap`,
//     Fig. 2-10 ADB virtual keycodes, Table 2-2 `EventModifiers`)

public import Foundation
public import AppleTalkCore
import Utilities

// MARK: - Authentic NetCommander Protocol Constants

/// Wire-level protocol constants verified directly from authentic ANA 3.6.1, ANA 4.0.x,
/// ARD 1.0, and ARD 1.2 Classic & Mac OS X binaries (`docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`).
public enum ANAConstants {
    /// Authentic AppleTalk NBP entity type registered by all ANA 3.6–4.0 and Classic ARD 1.0–1.2
    /// clients (`STR# 160` index 1 in `Network Assistant Startup` & `Remote Desktop Startup`;
    /// `STR# 1020` index 1 in `Network Assistant 4.0.1` Admin).
    ///
    /// *"MLS"* stands for *Macintosh Lab Services*, the internal predecessor name of ANA.
    public static let primaryNBPType = "MLS 2.0"

    /// Default AppleTalk NBP zone (`"*"` = local zone; `STR# 160` index 2).
    public static let defaultNBPZone = "*"

    /// Recognized NBP entity types for ANA/ARD discovery (`"MLS 2.0"` primary).
    public static let knownNBPTypes: [String] = [
        "MLS 2.0",
    ]

    /// Static AppleTalk DDP socket number `0x27` (`39`) used by both ANA/ARD Classic client
    /// and admin (`PROC_600.bin` `FUN_100027a0 @ 0x100027a0`: `OTInitDDPAddress(addr, 0, 0, 0x27, 0)`).
    public static let ddpSocket: UInt8 = 0x27

    /// Raw AppleTalk DDP protocol type `0xAF` (`175`) carrying NetCommander datagrams
    /// (`PROC_600.bin` `FUN_100012dc @ 0x100012dc` -> `FUN_100032dc @ 0x100032dc` byte 12 = `0xAF`).
    public static let ddpProtocolType: UInt8 = 0xAF

    /// UDP port `3283` (`0x0CD3`, `'UDP '` resource ID `128` on Classic; hardcoded `0x0C, 0xD3`
    /// in OS X `ARD Agent` `FUN_00006374 @ 0x00006374`; IANA `net-assistant`).
    ///
    /// ANA 3.6–4.0 and ARD 1.0–1.2 use **UDP 3283 only** (TCP 3283 and RFB 5900 were added in ARD 2.0).
    public static let udpPort: UInt16 = 3283

    /// Fixed 4-byte big-endian NetCommander datagram header (`[handlerID: UInt16][payloadLength: UInt16]`),
    /// identical over DDP (`0xAF`) and UDP (`3283`) (`PROC_600.bin @ 0x10001888`, `ARD Agent @ 0x0000584c`).
    public static let datagramHeaderSize: Int = 4

    /// Maximum NetCommander payload bytes over AppleTalk DDP (`586 - 4 = 582` bytes;
    /// *Inside AppleTalk* Ch. 4 p. 4-13 max DDP data = 586 bytes).
    public static let maxDDPPayloadSize: Int = 582

    /// Maximum NetCommander payload bytes over IPv4 UDP (`0x5AA` = `1450` bytes;
    /// `ARD Agent` `FUN_00006374`: `if (param_4 < 0x5ab)` -> max UDP datagram `1454` bytes).
    public static let maxUDPPayloadSize: Int = 1450

    /// Default screen/file payload chunk size over AppleTalk DDP (`0x200` = `512` bytes;
    /// `PROC_501.bin @ 0x1000034c`).
    public static let ddpDefaultChunkSize: Int = 512

    /// Default screen/file payload chunk size over UDP (`0x578` = `1400` bytes;
    /// `PROC_501.bin @ 0x1000034c`).
    public static let udpDefaultChunkSize: Int = 1400

    /// Authentic Classic Mac OS / OS X admin session idle timeout (`0x78` = `120` seconds;
    /// `PROC_600.bin` `FUN_1000398c @ 0x1000398c`, `ARD Agent` `FUN_0000871c @ 0x0000871c`).
    public static let sessionIdleTimeoutSeconds: Int = 120

    /// Maximum concurrent admin sessions supported by a single workstation agent (`8`).
    public static let maxConcurrentAdminSessions: Int = 8

    /// Maximum administrator password slots on Classic ANA/ARD clients (`5`; `PROC_600.bin`).
    public static let maxClassicPasswordSlots: Int = 5

    /// Fixed payload size of opcode `0x0035 sub=1` Text Chat Open (`0x102` = `258` bytes;
    /// `Remote Desktop` `FUN_000639e0 @ 0x000639e0`, `ARD Agent` `FUN_0000ec88 @ 0x0000ec88`).
    public static let textChatOpenPacketSize: Int = 258

    /// Fixed payload size of opcode `0x0035`/`0x0036` Text Chat control packets (`sub=2` close,
    /// `sub=4` keepalive = `2` bytes; `FUN_000639e0`, `FUN_0000ec88`).
    public static let textChatControlPacketSize: Int = 2

    /// Maximum MacRoman byte length of a single opcode `0x0035`/`0x0036 sub=3` Pascal `Str255`
    /// Text Chat line (`255` bytes; `FUN_000639e0`, `FUN_0000ec88`).
    public static let textChatMaxLineLength: Int = 255

    /// Authentic Text Chat keepalive send interval (`300` ticks at `60` Hz = `5` seconds;
    /// `Remote Desktop` `FUN_000639e0` & `ARD Agent` `FUN_0000ec88`: `iVar + 300U < TickCount()`).
    public static let textChatKeepaliveInterval: Duration = .seconds(5)

    /// Authentic Text Chat peer inactivity timeout (`0x708` = `1800` ticks at `60` Hz = `30` seconds;
    /// `Remote Desktop` `FUN_000639e0` & `ARD Agent` `FUN_0000ec88`: `lastTick + 0x708U < TickCount()`).
    public static let textChatPeerTimeout: Duration = .seconds(30)

    /// 4-byte ASCII `"Mike"` (`0x4D 0x69 0x6B 0x65`) trailer appended to `0x7D00` Classic
    /// ANA 4.0 / Classic ARD 1.0–1.2 login packets (`68` bytes total when `0x7D01` replied `100`;
    /// `Remote Desktop` `FUN_0000b08c`, `PROC_600.bin` `FUN_10001888`).
    public static let classicV100Trailer = Data([0x4D, 0x69, 0x6B, 0x65]) // "Mike"

    /// 4-byte ASCII `"DHEX"` (`0x44 0x48 0x45 0x58`) tag inside ARD 1.2 `0x7D01` (`0x012D`)
    /// Diffie-Hellman negotiation request (`Remote Desktop` `FUN_0000b08c`).
    public static let dhexTag = Data([0x44, 0x48, 0x45, 0x58]) // "DHEX"

    /// Fixed byte length of opcode `0x23` Screen Share Control packets (`0x21E` = `542` bytes;
    /// `ARD Agent` `Handler_0x23 @ 0x00012550`).
    public static let screenControlPacketSize: Int = 542
    /// Opcode `0x1E` Send Message payload size (`0x140` = `320` bytes; ``ANAMessageRequest``).
    public static let sendMessagePacketSize: Int = 320
    /// Opcode `0x17` System Information report size (`0x17C` = `380` bytes; ``ANASystemInformation``).
    public static let systemInfoReplySize: Int = 380
    /// Size of one volume record in an opcode `0x3A` Hard Disk report (``ANAVolumeInformation``).
    public static let hardDiskRecordSize: Int = 80

    /// Fixed byte length of opcode `0x05` Screen Share ARQ ACK/NACK packets (`0x16` = `22` bytes;
    /// `ARD Agent` `FUN_00035ea0`).
    public static let arqPacketSize: Int = 22

    /// Fixed byte length of opcode `0x01` Workstation Status reply on Mac OS X ARD 1.0–1.2 (`0xE2` = `226` bytes;
    /// `ARD Agent` `FUN_000072fc @ 0x000072fc`).
    public static let statusReplySize: Int = 226
    /// Fixed byte length of opcode `0x01` Workstation Status reply on Classic Mac OS ANA 4.0.x (`0xDE` = `222` bytes,
    /// `structVersion = 0x002C`; omits the trailing 4-byte OS X `osVersionBCD` field at `+222..+225`, verified
    /// live against Mac OS 8.1 `Network Assistant Startup` v4.0.3).
    public static let classicStatusReplySize: Int = 222

    /// Fixed byte length of opcode `0x06` IP Discovery Poll reply (`0x2A` = `42` bytes;
    /// `ARD Agent` `FUN_0000e7a8 @ 0x0000e7a8`).
    public static let discoveryReplySize: Int = 42

    /// Fixed byte length of cleartext opcode `0x20` Input Event (`0x28` = `40` bytes;
    /// `Remote Desktop` `FUN_00062de8 @ 0x00062de8`).
    public static let cleartextInputEventSize: Int = 40

    /// Fixed byte length of AES-128-ECB encrypted opcode `0x20` Input Event (`0x30` = `48` bytes;
    /// 3 × 16-byte AES blocks, `Remote Desktop` `FUN_00062de8` & `ARD Agent` `FUN_0001b568`).
    public static let encryptedInputEventSize: Int = 48

    /// Fixed byte length of opcode `0x1F` Lock / Unlock Screen Curtain payload (`0x242` = `578` bytes;
    /// fits within the `582`-byte DDP payload MTU). Verified from `Network Assistant Startup` v4.0.3
    /// 68k `INIT 26` (`Handler_0x1f @ 0x23ac` and curtain display loop `@ 0x14c0..0x1518`):
    /// - `+0x000`: `UInt8` `locked` (`0x00` = unlock, non-zero `0x01` = lock)
    /// - `+0x001`: `UInt8` alignment padding (`0x00`, 68k/PPC 2-byte struct alignment)
    /// - `+0x002..+0x101` (256 B): Pascal `Str255` primary/suffix curtain message (`D4 = payload[0x002]`, bytes at `+0x003`)
    /// - `+0x102..+0x201` (256 B): Pascal `Str255` optional prefix curtain message (`D3 = payload[0x102]`, copied before `+0x002`)
    /// - `+0x202..+0x241` (64 B): Pascal `Str63` optional PICT filename in Preferences folder (`0x00` = black text-only curtain)
    public static let lockScreenPacketSize: Int = 578

    /// Fixed byte length of opcode `0x42` Open Application / Item request (`0x25A` = `602` bytes;
    /// `ARD Agent` `Handler_0x42 @ 0x00029298`).
    public static let openItemPacketSize: Int = 602

    /// Fixed byte length of opcode `0x1388` Wake-on-LAN packet (`0x6A` = `106` bytes;
    /// `Remote Desktop` `FUN_000145f4`).
    public static let wakeOnLANPacketSize: Int = 106

    /// Tile dimension in pixels (`32×32`, `Remote Desktop` `FUN_00003244 @ 0x00003244`).
    public static let tileDimension: Int = 32

    /// Number of tile cache slots (`0...4000` inclusive = `4001` slots, each up to `32*32*2 = 2048` B;
    /// `Remote Desktop` `FUN_00003244`).
    public static let tileCacheSlotCount: Int = 4001

    /// Mandatory 16-bit trailer terminating every 32×32 tile record (`0xFFFF`, `FUN_00003244`).
    public static let tileRecordTrailer: UInt16 = 0xFFFF

    /// Sliding-window size for opcode `0x05` selective-repeat ARQ (`32` packets; `FUN_0003d89c`).
    public static let arqWindowSize: Int = 32

    /// Sentinel cursor X coordinate (`-10000` = `0xD8F0`) indicating unchanged/hidden cursor
    /// (`Handler_0x03`, `PROC_501.bin @ 0x10002004`).
    public static let hiddenCursorSentinel: Int16 = -10000

    /// Maximum supported remote display width or height in pixels (`4096`).
    public static let maxScreenDimension: Int = 4096

    /// Maximum total pixels permitted in a single remote display (`4096 * 4096`).
    public static let maxScreenPixels: Int = 4096 * 4096

    /// Default out-of-box Classic ANA/ARD client password (`"xyzzy"`).
    public static let defaultClassicPassword = "xyzzy"
}

// MARK: - Wire Errors

/// Errors raised when decoding, validating, or encrypting `NetCommander` wire datagrams,
/// tile streams, or framebuffer updates.
public enum ANAWireError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Input buffer ended before a required fixed field or declared payload length completed.
    case truncatedData(expected: Int, available: Int)
    /// Datagram `payloadLength` exceeded the transport MTU (`582` B DDP or `1450` B UDP).
    case payloadTooLarge(Int)
    /// Wire enum value, magic tag, or structural field was invalid.
    case invalidField(String)
    /// AES-128-ECB encryption or decryption failed (missing key or non-16-byte-multiple block).
    case cryptoError(String)
    /// Tile record was missing its mandatory `0xFFFF` trailer (`Remote Desktop` `FUN_00003244`).
    case missingTileTrailer(UInt16)
    /// Tile coordinate, cache slot (`0...4000`), or pixel payload length was out of bounds.
    case invalidTileBounds(String)

    public var description: String {
        switch self {
        case .truncatedData(let expected, let available):
            return "Truncated NetCommander wire data (expected \(expected) bytes, got \(available))"
        case .payloadTooLarge(let len):
            return "NetCommander payload length \(len) exceeds transport maximum"
        case .invalidField(let msg):
            return "Invalid NetCommander wire field: \(msg)"
        case .cryptoError(let msg):
            return "NetCommander crypto error: \(msg)"
        case .missingTileTrailer(let got):
            return "Missing 0xFFFF tile trailer (got 0x\(String(got, radix: 16, uppercase: true)))"
        case .invalidTileBounds(let msg):
            return "Invalid tile bounds: \(msg)"
        }
    }
}

// MARK: - Transport Address & Endpoint

/// Transport family used to reach an ANA / ARD workstation.
public enum ANATransportKind: String, Sendable, Equatable, Hashable, CustomStringConvertible {
    /// Native AppleTalk DDP on static socket `0x27` (39) with DDP protocol type `0xAF` (175).
    case appleTalkDDP = "ethertalk"
    /// IPv4 UDP on port `3283` (`0x0CD3`).
    case udpIPv4 = "udp"

    public var description: String {
        switch self {
        case .appleTalkDDP: return "AppleTalk DDP (socket 0x27)"
        case .udpIPv4: return "UDP/IP (port 3283)"
        }
    }
}

/// Discovered or explicitly configured ANA / ARD workstation endpoint, supporting both
/// native AppleTalk DDP (`MLS 2.0`, socket `0x27`) and IPv4 UDP (`port 3283`).
public struct ANAClientEndpoint: Identifiable, Equatable, Hashable, Sendable {
    /// Concrete transport endpoint address.
    public enum TransportAddress: Equatable, Hashable, Sendable {
        /// AppleTalk DDP internet socket address (typically static socket `0x27` = 39).
        case appleTalk(AppleTalkAddress)
        /// IPv4 host/IP and UDP port (default `3283`).
        case udp(host: String, port: UInt16)
    }

    /// Stable unique identifier combining transport, interface, name, and address.
    public let id: String
    /// Workstation display name (NBP object name or computer name from `0x06`/`0x01` beacon).
    public let name: String
    /// NBP entity type (`"MLS 2.0"` for AppleTalk, or `"UDP/3283"` for IP discovery).
    public let nbpType: String
    /// AppleTalk zone name (`"*"` on routerless AppleTalk or `"IP"` on UDP-only networks).
    public let zone: String
    /// Concrete transport address (AppleTalk DDP or IPv4 UDP).
    public let transportAddress: TransportAddress
    /// Local capture interface or transport spec (e.g., `"vmenet0"`, `"ltoudp"`, `"udp"`).
    public let interface: String

    /// Create an AppleTalk DDP endpoint (defaulting to authentic NBP type `"MLS 2.0"`).
    public init(
        name: String,
        nbpType: String = ANAConstants.primaryNBPType,
        zone: String = ANAConstants.defaultNBPZone,
        address: AppleTalkAddress,
        interface: String = ""
    ) {
        let normalizedZone = zone.isEmpty ? "*" : zone
        let prefix = interface.isEmpty ? "" : "\(interface)|"
        self.id = "\(prefix)\(name):\(nbpType):\(normalizedZone)@\(address.network).\(address.node).\(address.socket)"
        self.name = name
        self.nbpType = nbpType
        self.zone = normalizedZone
        self.transportAddress = .appleTalk(address)
        self.interface = interface
    }

    /// Create an IPv4 UDP port 3283 endpoint.
    public init(
        name: String,
        host: String,
        port: UInt16 = ANAConstants.udpPort,
        zone: String = "IP",
        interface: String = "udp"
    ) {
        let displayName = name.isEmpty ? host : name
        self.id = "udp|\(displayName)@\(host):\(port)"
        self.name = displayName
        self.nbpType = "UDP/\(port)"
        self.zone = zone.isEmpty ? "IP" : zone
        self.transportAddress = .udp(host: host, port: port)
        self.interface = interface
    }

    /// Create an AppleTalk `ANAClientEndpoint` from a discovered `NBPZoneEntity`.
    public init(entity: NBPZoneEntity) {
        self.init(
            name: entity.object,
            nbpType: entity.type,
            zone: entity.zone,
            address: entity.address,
            interface: entity.interface
        )
    }

    /// Transport family for this endpoint.
    public var transportKind: ANATransportKind {
        switch transportAddress {
        case .appleTalk: return .appleTalkDDP
        case .udp: return .udpIPv4
        }
    }

    /// Underlying AppleTalk DDP address when using AppleTalk transport, or `nil` for UDP.
    public var appleTalkAddress: AppleTalkAddress? {
        if case .appleTalk(let addr) = transportAddress { return addr }
        return nil
    }

    /// Underlying UDP host & port when using IPv4 UDP transport, or `nil` for AppleTalk.
    public var udpEndpoint: (host: String, port: UInt16)? {
        if case .udp(let host, let port) = transportAddress { return (host, port) }
        return nil
    }

    /// Human-readable address string (`"net.node.socket"` for DDP or `"host:port"` for UDP).
    public var addressString: String {
        switch transportAddress {
        case .appleTalk(let addr):
            return "\(addr.network).\(addr.node).\(addr.socket)"
        case .udp(let host, let port):
            return port == ANAConstants.udpPort ? host : "\(host):\(port)"
        }
    }

    /// Canonical NBP `object:type@zone` string (or `name@host:port` for UDP).
    public var nbpName: String {
        switch transportAddress {
        case .appleTalk:
            return "\(name):\(nbpType)@\(zone)"
        case .udp(let host, let port):
            return "\(name)@\(host):\(port)"
        }
    }

    /// Returns `true` if `rawType` matches the authentic ANA/ARD NBP entity type `"MLS 2.0"`
    /// using MacRoman Appendix D Table D-2 case-insensitive matching.
    public static func isANAType(_ rawType: String) -> Bool {
        for known in ANAConstants.knownNBPTypes {
            if AppleTalkNameCodec.equalsCaseInsensitive(rawType, known) {
                return true
            }
        }
        return false
    }
}

// MARK: - Authentic NetCommander Opcodes (Handler IDs)

/// Complete `NetCommander` handler ID / opcode table carried in bytes `0..1` (big-endian `UInt16`)
/// of every DDP (`0xAF`) and UDP (`3283`) datagram.
///
/// Verified against `ARD Agent` (`FUN_0000b200` registrations at `0x0000c61c`, `Handler_0x03..0x45`),
/// `Remote Desktop` (`ard12_admin_send_summary.txt`), and `PROC_600.bin` (`FUN_10001888`).
public enum ANAOpcodes {
    /// Generic synchronous RPC reply envelope (`[0x0000][len][echoedReqOpcode][replyBody]`).
    public static let rpcReply: UInt16 = 0x0000
    /// Agent → Admin: Workstation status reply (`226` bytes = `0xE2`; response to `0x14`).
    public static let statusReply: UInt16 = 0x0001
    /// Agent → Admin: File transfer ACK/NACK (`28` B) or init status (`34` B).
    public static let fileTransferAck: UInt16 = 0x0002
    /// Both: Screen sharing data stream (32×32 tiles `0x0D`/`0x0E`, Classic rect `2`/`3`, CLUT `5`, cursor `0x0B`/`0x0C`, ARQ probe `0x0F`).
    public static let screenData: UInt16 = 0x0003
    /// Agent → Admin: Screen sharing error / busy reply (`22` bytes).
    public static let screenError: UInt16 = 0x0004
    /// Both: Screen sharing 32-packet sliding-window selective-repeat ARQ ACK (`0x10`) / NACK (`0x12`) (`22` bytes).
    public static let screenARQ: UInt16 = 0x0005
    /// Agent → Admin: IP subnet discovery poll reply (`42` bytes = `0x2A`; response to `0x15`).
    public static let discoveryReply: UInt16 = 0x0006
    /// Admin → Agent: Rename workstation (`32` B Pascal `Str31`; `naprivs & 0x80000040`).
    public static let renameWorkstation: UInt16 = 0x000C
    /// Admin/Sender → Receiver: File transfer data/metadata block (`22` B header + payload; `'TRAN'`).
    public static let fileTransferData: UInt16 = 0x000F
    /// Admin → Agent: Query granted admin privileges (`naprivs` `UInt32` BE reply).
    public static let getPrivileges: UInt16 = 0x0012
    /// Admin → Agent: Unauthenticated workstation status poll (`1` B priority `1..3` → replies `0x01`).
    public static let statusPoll: UInt16 = 0x0014
    /// Admin → Agent: Unauthenticated IP-range/subnet discovery probe (`1` B mode `1`/`2` → replies `0x06`/`0x00`).
    public static let discoveryProbe: UInt16 = 0x0015
    /// Admin → Agent: System Information / Inventory report (`naprivs & 0x80000010`).
    public static let systemInfoReport: UInt16 = 0x0016
    /// Client → Admin: System Information report (`380` B; ``ANASystemInformation``). The client
    /// repeats it until the admin acknowledges it.
    public static let systemInfoReportReply: UInt16 = 0x0017
    /// Admin → Client: Hard Disk report request.
    public static let hardDiskReport: UInt16 = 0x0039
    /// Client → Admin: Hard Disk report (``ANAVolumeInformation`` records), repeated until acknowledged.
    public static let hardDiskReportReply: UInt16 = 0x003A
    /// Admin → Agent: Software Version report (`naprivs & 0x80000010`).
    public static let softwareVersionReport: UInt16 = 0x0018
    /// Admin → Agent: File Search report (`naprivs & 0x80000010`).
    public static let fileSearchReport: UInt16 = 0x001A
    /// Admin → Agent: Extended / custom report query (`naprivs & 0x80000010`).
    public static let customReport: UInt16 = 0x001C
    /// Admin → Agent: Display administrator text message dialog (`naprivs & 0x80000001`).
    public static let sendMessage: UInt16 = 0x001E
    /// Admin → Agent: Lock (`byte[0] != 0`) or unlock (`0`) Screen Curtain (`naprivs & 0x80000002`).
    public static let lockScreen: UInt16 = 0x001F
    /// Admin → Agent: Unified mouse & keyboard input event (`40` B cleartext Classic / `48` B AES-128-ECB ARD 1.2).
    public static let inputEvent: UInt16 = 0x0020
    /// Both: Screen sharing session control (`542` bytes = `0x21E`; `sub=9` query, `1` start, `3`/`6`/`7` stop, `4` share, `0x0C` dirty rect).
    public static let screenControl: UInt16 = 0x0023
    /// Admin → Agent: Delete items / file operations (`naprivs & 0x80000008`).
    public static let deleteItems: UInt16 = 0x0024
    /// Agent → Admin: Delete items / space pre-check progress (`12` bytes).
    public static let deleteProgress: UInt16 = 0x0025
    /// Admin → Agent: Empty Trash (`naprivs & 0x80000040`).
    public static let emptyTrash: UInt16 = 0x0026
    /// Admin → Agent: Set workstation control/lock flag (`2` bytes).
    public static let setControlFlag: UInt16 = 0x0027
    /// Sender → Receiver: File transfer session init (`1098` bytes = `0x44A`).
    public static let fileTransferStart: UInt16 = 0x0028
    /// Admin → Sender: Copy items / package install control (`506` bytes = `0x1FA`; `naprivs & 0x80000004`).
    public static let fileCopyControl: UInt16 = 0x0029
    /// Both: File transfer probe/status/cancel (`20` B or `1098` B).
    public static let fileTransferStatus: UInt16 = 0x002A
    /// Sender → Admin: File copy / install progress (`572` B) or conflict (`124` B).
    public static let fileCopyProgress: UInt16 = 0x002B
    /// Admin → Agent: Session keepalive touch (`1` byte, fire-and-forget; refreshes 120s idle timer).
    public static let keepalive: UInt16 = 0x002C
    /// Admin → Agent: AppleTalk/UDP ping echo request (`20` B DDP / `512` B UDP → replies `0x2E`).
    public static let pingRequest: UInt16 = 0x002D
    /// Agent → Admin: Ping echo reply (echoes `0x2D` payload verbatim).
    public static let pingReply: UInt16 = 0x002E
    /// Admin → Agent: Scheduled tasks config (`918` B; `naprivs & 0x80000040`).
    public static let scheduledTask: UInt16 = 0x002F
    /// Admin → Agent: Enumerate NetBoot BSDP images (`naprivs & 0x80000040`).
    public static let netBootEnumerate: UInt16 = 0x0030
    /// Agent → Admin: NetBoot BSDP image entry (`516` B).
    public static let netBootEntry: UInt16 = 0x0031
    /// Both: Audio Announce / Talk session control (`516` B = `0x204`; `1`=startReceive/Announce, `2`=startTalk, `3`=startSend, `4`=stop, `8`=queryStatus; `naprivs & 0x80000001`; Classic `PROc 1001` `FUN_00004936`).
    public static let audioControl: UInt16 = 0x0032
    /// Both: Audio data stream (raw audio payload `<= 512` B: 8-bit unsigned PCM `'NONE'`, MACE 3:1 `'MAC3'`, or MACE 6:1 `'MAC6'`; Classic `PROc 1001` `FUN_00004bf2` / `FUN_00005cee`).
    public static let audioData: UInt16 = 0x0033
    /// Admin → Agent: Verify disk / Disk First Aid (`naprivs & 0x80000040`).
    public static let verifyDisk: UInt16 = 0x0034
    /// Admin → Agent: Text chat (`naprivs & 0x80000001`).
    public static let textChatAdmin: UInt16 = 0x0035
    /// Agent → Admin: Text chat.
    public static let textChatClient: UInt16 = 0x0036
    /// Admin → Agent: Software differences / network performance report (`naprivs & 0x80000010`).
    public static let softwareDiffReport: UInt16 = 0x0037
    /// Admin → Agent: Storage usage report (`naprivs & 0x80000010`).
    public static let diskUsageReport: UInt16 = 0x0039
    /// Admin → Agent: Set startup disk / NetBoot image (`518` B; `naprivs & 0x80000040`).
    public static let setStartupDisk: UInt16 = 0x003B
    /// Admin → Agent: Clear attention request.
    public static let clearAttention: UInt16 = 0x003C
    /// Admin → Agent: Power control (`4` B, offset `+2` `Int16` BE `1..6`; `naprivs & 0x80000080`).
    public static let powerControl: UInt16 = 0x003D
    /// Admin → Agent: Clear/set last error code (`2` B).
    public static let setLastError: UInt16 = 0x003E
    /// Agent → Admin: Attention / event notification (`2` B).
    public static let attentionNotice: UInt16 = 0x003F
    /// Admin → Agent: Log out current user (`'aevt'/'rlgo'`; `naprivs & 0x80000020`).
    public static let logoutUser: UInt16 = 0x0041
    /// Admin → Agent: Open application or item (`602` B = `0x25A`; `naprivs & 0x80000020`).
    public static let openApplication: UInt16 = 0x0042
    /// Admin → Agent: Set admin text fields / info.
    public static let setAdminInfo: UInt16 = 0x0044
    /// Admin → Agent: Change system settings (`naprivs & 0x80000040`).
    public static let changeSettings: UInt16 = 0x0045
    /// Self: Local DDP loopback self-test (`PROC_600.bin @ 0x100027a0`).
    public static let ddpLoopbackTest: UInt16 = 0x03E8
    /// Admin → Broadcast/Target: Wake-on-LAN Magic Packet (`106` B = `0x6A` over UDP 3283; `Remote Desktop @ 0x000145f4`).
    public static let wakeOnLAN: UInt16 = 0x1388
    /// Admin → Agent: Authentication Login Request (replies on `0x0000` with `56` B session info).
    public static let authLogin: UInt16 = 0x7D00
    /// Admin → Agent: Authentication Challenge / Negotiation Request (replies on `0x0000`).
    public static let authChallenge: UInt16 = 0x7D01
    /// Admin → Agent: Logout / Close Admin Session (`0` B payload, one-way).
    public static let authLogout: UInt16 = 0x7D02
}

// MARK: - Authentic Int16 Status / Error Codes

/// Authentic big-endian `Int16` status and error codes returned inside `0x0000` RPC replies
/// (`ARD Agent` `FUN_0000584c`, `Handler_0x1e..0x42`; `PROC_600.bin` `FUN_10001888`).
public struct ANAStatusCode: RawRepresentable, Sendable, Equatable, Hashable, CustomStringConvertible {
    public let rawValue: Int16

    public init(rawValue: Int16) {
        self.rawValue = rawValue
    }

    /// Operation completed successfully (`0x0000`).
    public static let ok = ANAStatusCode(rawValue: 0)
    /// General error (`1`, e.g. `0x42` open item failure).
    public static let generalError = ANAStatusCode(rawValue: 1)
    /// Item or application not found (`3` from `Handler_0x42`).
    public static let notFound = ANAStatusCode(rawValue: 3)
    /// The workstation could not take over the screen because a dialog is waiting for its user
    /// (`0x000E` = 14, from clients 3.6.1 and 4.0.3 on Mac OS 8.1). A `0x1E` message is not refused:
    /// up to three more were seen to wait for the one on screen.
    public static let dialogOpen = ANAStatusCode(rawValue: 0x000E)
    /// Invalid path, or no application with the name asked for (`4` from `Handler_0x42`).
    public static let badPath = ANAStatusCode(rawValue: 4)
    /// Workstation sound input/output hardware is already in use (`7`; `STR# 1250` #7, `PROc 1001` `FUN_0000543c`).
    public static let soundHardwareInUse = ANAStatusCode(rawValue: 7)
    /// Authenticated user lacks required `naprivs` bit (`0x0013` = 19).
    public static let noPrivileges = ANAStatusCode(rawValue: 0x0013)
    /// Client workstation is busy or local admin app is running (`0x0014` = 20).
    public static let busy = ANAStatusCode(rawValue: 0x0014)
    /// Workstation does not support two-way Talk (no full-duplex mic or PowerBook Duo; `0x0015` = 21, `STR# 1250` #21, `PROc 1001` `FUN_00004936`).
    public static let talkNotSupported = ANAStatusCode(rawValue: 0x0015)
    /// Operation blocked because screen sharing is currently active (`0x0018` = 24).
    public static let screenSharingActive = ANAStatusCode(rawValue: 0x0018)
    /// Operation disallowed or resource busy (`0x001D` = 29).
    public static let disallowed = ANAStatusCode(rawValue: 0x001D)
    /// Operation blocked because the workstation screen is locked (`0x001E` = 30).
    public static let screenLocked = ANAStatusCode(rawValue: 0x001E)
    /// Resource or session is currently in use (`0x0020` = 32).
    public static let inUse = ANAStatusCode(rawValue: 0x0020)
    /// Sleep is not supported by this Mac's Power Manager (`0x0021` = 33).
    public static let sleepUnsupported = ANAStatusCode(rawValue: 0x0021)
    /// Wake is not supported by this Mac's Power Manager (`0x0022` = 34).
    public static let wakeUnsupported = ANAStatusCode(rawValue: 0x0022)
    /// Caller is not authenticated (`-6409` = `0xE6F7`; `FUN_0000584c`, `FUN_10001888`).
    public static let unauthenticated = ANAStatusCode(rawValue: -6409)
    /// All Classic admin password slots are disabled or locked out (`-6410` = `0xE6F6`; `PROC_600.bin`).
    public static let lockedOut = ANAStatusCode(rawValue: -6410)
    /// Requested authentication version / protocol tier is unsupported (`-6411` = `0xE6F5`).
    public static let unsupportedVersion = ANAStatusCode(rawValue: -6411)

    public var description: String {
        switch self {
        case .ok: return "OK"
        case .generalError: return "Error (1)"
        case .notFound: return "Not found (3)"
        case .badPath: return "No such application or path (4)"
        case .dialogOpen: return "A dialog is open on the workstation (0xE)"
        case .soundHardwareInUse: return "Sound hardware in use (7)"
        case .noPrivileges: return "Insufficient privileges (0x13)"
        case .busy: return "Client busy / local admin running (0x14)"
        case .talkNotSupported: return "Talk not supported by workstation (0x15)"
        case .screenSharingActive: return "Screen sharing active (0x18)"
        case .disallowed: return "Operation disallowed (0x1D)"
        case .screenLocked: return "Screen is locked (0x1E)"
        case .inUse: return "In use (0x20)"
        case .sleepUnsupported: return "Sleep unsupported (0x21)"
        case .wakeUnsupported: return "Wake unsupported (0x22)"
        case .unauthenticated: return "Unauthenticated (-6409)"
        case .lockedOut: return "No password set or locked out (-6410)"
        case .unsupportedVersion: return "Unsupported auth version (-6411)"
        default: return "Status \(rawValue) (0x\(String(UInt16(bitPattern: rawValue), radix: 16, uppercase: true)))"
        }
    }
}

// MARK: - Admin Privileges (`naprivs` Bitmask)

/// Authentic `naprivs` 32-bit privilege bitmask returned by opcode `0x12` and `0x01` status beacons
/// (`ARD Agent` `Handler_0x0c..0x45`, NetInfo / OpenDirectory `naprivs` attribute).
public struct ANAPrivileges: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// Master ARD/ANA administrator flag (bit 31, `0x80000000`).
    public static let enabled = ANAPrivileges(rawValue: 0x8000_0000)
    /// Send text messages (`0x1E`) and text chat (`0x35`) (`0x00000001`).
    public static let sendMessages = ANAPrivileges(rawValue: 0x0000_0001)
    /// Observe, control (`0x23`), and lock screen (`0x1F`) (`0x00000002`).
    public static let observeControlLock = ANAPrivileges(rawValue: 0x0000_0002)
    /// Copy items and install packages (`0x29`/`0x28`/`0x0F`) (`0x00000004`).
    public static let copyInstall = ANAPrivileges(rawValue: 0x0000_0004)
    /// Delete items (`0x24`) (`0x00000008`).
    public static let deleteItems = ANAPrivileges(rawValue: 0x0000_0008)
    /// Generate hardware/software/file reports (`0x16`/`0x18`/`0x1A`/`0x37`/`0x39`) (`0x00000010`).
    public static let generateReports = ANAPrivileges(rawValue: 0x0000_0010)
    /// Open applications/items (`0x42`) and log out users (`0x41`) (`0x00000020`).
    public static let openQuitLogout = ANAPrivileges(rawValue: 0x0000_0020)
    /// Change settings (`0x45`), rename (`0x0C`), empty trash (`0x26`), verify disk (`0x34`), NetBoot (`0x30`/`0x3B`) (`0x00000040`).
    public static let changeSettings = ANAPrivileges(rawValue: 0x0000_0040)
    /// Restart, shut down, sleep, and wake (`0x3D`) (`0x00000080`).
    public static let powerControl = ANAPrivileges(rawValue: 0x0000_0080)

    /// Full administrator privileges (`0x800000FF`).
    public static let allAdmin = ANAPrivileges(rawValue: 0x8000_00FF)
}

// MARK: - 4-Byte NetCommander Datagram Envelope & 0x0000 RPC Reply

/// Authentic `NetCommander` wire datagram (`4`-byte big-endian header + payload) shared
/// identically across AppleTalk DDP (`socket 0x27`, `type 0xAF`) and IPv4 UDP (`port 3283`).
///
/// Wire layout (`PROC_600.bin` `FUN_100032dc` / `FUN_10004a6c`; `ARD Agent` `FUN_00006374`):
/// - `+0..+1`: `UInt16` BE `handlerID`
/// - `+2..+3`: `UInt16` BE `payloadLength`
/// - `+4..+(4+N-1)`: `payload` bytes
public struct ANADatagram: Sendable, Equatable {
    /// 16-bit big-endian handler ID / opcode (`ANAOpcodes`).
    public let handlerID: UInt16
    /// Opcode-specific big-endian payload bytes.
    public let payload: Data

    public init(handlerID: UInt16, payload: Data = Data()) {
        self.handlerID = handlerID
        self.payload = payload
    }
}

/// Decoded synchronous RPC reply envelope carried on `handlerID == 0x0000`
/// (`PROC_600.bin` `FUN_10001888 @ 0x10001888`; `ARD Agent` `FUN_0000584c @ 0x0000584c`).
///
/// Payload layout inside `0x0000`:
/// - `+0..+1`: `UInt16` BE `echoedOpcode` (original request `handlerID`)
/// - `+2..`: `body` (commonly a 2-byte `Int16` BE `ANAStatusCode` or command reply struct)
public struct ANARPCReply: Sendable, Equatable {
    /// Original request opcode echoed by the responder.
    public let echoedOpcode: UInt16
    /// Reply body immediately following `echoedOpcode`.
    public let body: Data

    public init(echoedOpcode: UInt16, body: Data = Data()) {
        self.echoedOpcode = echoedOpcode
        self.body = body
    }

    /// Interpret the leading 2 bytes of `body` as a big-endian `ANAStatusCode`, if present.
    public var statusCode: ANAStatusCode? {
        guard body.count >= 2 else { return nil }
        let raw = Int16(bitPattern: (UInt16(body[body.startIndex]) << 8) | UInt16(body[body.startIndex + 1]))
        return ANAStatusCode(rawValue: raw)
    }
}

// MARK: - 10-Byte Internal `NetAddress` Struct

/// Authentic 10-byte `NetAddress` wire struct embedded inside `0x01` status beacons,
/// `0x23` screen-share control packets, and `0x29` file-copy target lists
/// (`docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`).
///
/// Wire layout (10 bytes):
/// - `+0`: `type` (`0`=empty, `1`=AppleTalk DDP, `2`=IPv4 UDP, `3`=Ethernet MAC)
/// - `+1`: `flags` (`0`)
/// - `+2..+7`: address bytes
/// - `+8..+9`: reserved (`0x0000`)
public enum ANANetAddress: Sendable, Equatable, Hashable {
    case empty
    case appleTalk(AppleTalkAddress)
    case ipv4(address: UInt32, port: UInt16)
    case ethernet([UInt8])

    /// Fixed encoded size in bytes (`10`).
    public static let wireSize: Int = 10

    /// Encode this address into its exact 10-byte big-endian wire form.
    public func encode() -> Data {
        var out = Data(repeating: 0, count: Self.wireSize)
        switch self {
        case .empty:
            break
        case .appleTalk(let addr):
            out[0] = 1
            out[2] = UInt8((addr.network >> 8) & 0xFF)
            out[3] = UInt8(addr.network & 0xFF)
            out[4] = addr.node
            out[5] = addr.socket
        case .ipv4(let ip, let port):
            out[0] = 2
            out[2] = UInt8((ip >> 24) & 0xFF)
            out[3] = UInt8((ip >> 16) & 0xFF)
            out[4] = UInt8((ip >> 8) & 0xFF)
            out[5] = UInt8(ip & 0xFF)
            out[6] = UInt8((port >> 8) & 0xFF)
            out[7] = UInt8(port & 0xFF)
        case .ethernet(let mac):
            out[0] = 3
            for i in 0..<min(6, mac.count) {
                out[2 + i] = mac[i]
            }
        }
        return out
    }

    /// Decode a 10-byte `ANANetAddress` starting at `offset` in `data`.
    public static func decode(from data: Data, at offset: Int) throws -> ANANetAddress {
        guard offset >= 0, offset + wireSize <= data.count else {
            throw ANAWireError.truncatedData(expected: offset + wireSize, available: data.count)
        }
        let b = data.startIndex + offset
        switch data[b] {
        case 0:
            return .empty
        case 1:
            let net = (UInt16(data[b + 2]) << 8) | UInt16(data[b + 3])
            let node = data[b + 4]
            let sock = data[b + 5]
            return .appleTalk(AppleTalkAddress(network: net, node: node, socket: sock))
        case 2:
            let ip = (UInt32(data[b + 2]) << 24)
                | (UInt32(data[b + 3]) << 16)
                | (UInt32(data[b + 4]) << 8)
                | UInt32(data[b + 5])
            let port = (UInt16(data[b + 6]) << 8) | UInt16(data[b + 7])
            return .ipv4(address: ip, port: port)
        case 3:
            return .ethernet(Array(data[(b + 2)..<(b + 8)]))
        default:
            return .empty
        }
    }

    /// Format a big-endian IPv4 `UInt32` as dotted-quad ASCII (e.g. `"192.168.1.10"`).
    public static func formatIPv4(_ ip: UInt32) -> String {
        guard ip != 0 else { return "" }
        return "\((ip >> 24) & 0xFF).\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).\(ip & 0xFF)"
    }

    /// Parse a dotted-quad IPv4 string into a big-endian `UInt32`, or `nil` if invalid.
    public static func parseIPv4(_ str: String) -> UInt32? {
        let parts = str.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var out: UInt32 = 0
        for part in parts {
            guard let byte = UInt8(part) else { return nil }
            out = (out << 8) | UInt32(byte)
        }
        return out
    }
}

// MARK: - Complete NetCommander Wire Codec

/// Stateless big-endian wire encoders and decoders for every `NetCommander` packet type.
public enum ANAWireCodec {

    // MARK: - 4-Byte Datagram Envelope & 0x0000 RPC Reply

    /// Encode an `ANADatagram` into its authentic 4-byte big-endian header + payload
    /// (`PROC_600.bin` `FUN_100032dc` / `FUN_10004a6c`; `ARD Agent` `FUN_00006374`).
    public static func encodeDatagram(
        _ datagram: ANADatagram,
        maxPayloadSize: Int = ANAConstants.maxUDPPayloadSize
    ) throws -> Data {
        guard datagram.payload.count <= maxPayloadSize, datagram.payload.count <= Int(UInt16.max) else {
            throw ANAWireError.payloadTooLarge(datagram.payload.count)
        }
        var out = Data(capacity: ANAConstants.datagramHeaderSize + datagram.payload.count)
        appendBE16(&out, datagram.handlerID)
        appendBE16(&out, UInt16(datagram.payload.count))
        out.append(datagram.payload)
        return out
    }

    /// Decode a raw DDP (`0xAF`) or UDP (`3283`) datagram payload into an `ANADatagram`.
    public static func decodeDatagram(_ data: Data) throws -> ANADatagram {
        guard data.count >= ANAConstants.datagramHeaderSize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.datagramHeaderSize, available: data.count)
        }
        let handlerID = readBE16(data, at: 0)
        let payloadLen = Int(readBE16(data, at: 2))
        guard payloadLen <= ANAConstants.maxUDPPayloadSize else {
            throw ANAWireError.payloadTooLarge(payloadLen)
        }
        guard data.count >= ANAConstants.datagramHeaderSize + payloadLen else {
            throw ANAWireError.truncatedData(
                expected: ANAConstants.datagramHeaderSize + payloadLen,
                available: data.count
            )
        }
        let start = data.startIndex + ANAConstants.datagramHeaderSize
        let payload = Data(data[start..<(start + payloadLen)])
        return ANADatagram(handlerID: handlerID, payload: payload)
    }

    /// Wrap an RPC reply body inside `handlerID = 0x0000` with the 2-byte `echoedOpcode` prefix
    /// (`PROC_600.bin` `FUN_10001888`; `ARD Agent` `FUN_0000584c`).
    public static func makeRPCReplyDatagram(echoedOpcode: UInt16, body: Data) -> ANADatagram {
        var payload = Data(capacity: 2 + body.count)
        appendBE16(&payload, echoedOpcode)
        payload.append(body)
        return ANADatagram(handlerID: ANAOpcodes.rpcReply, payload: payload)
    }

    /// Wrap a 2-byte `Int16` BE `ANAStatusCode` inside a `0x0000` RPC reply datagram.
    public static func makeStatusReplyDatagram(echoedOpcode: UInt16, status: ANAStatusCode) -> ANADatagram {
        var body = Data(capacity: 2)
        appendBE16(&body, UInt16(bitPattern: status.rawValue))
        return makeRPCReplyDatagram(echoedOpcode: echoedOpcode, body: body)
    }

    /// Decode the payload of a `handlerID == 0x0000` RPC reply datagram.
    public static func decodeRPCReply(_ payload: Data) throws -> ANARPCReply {
        guard payload.count >= 2 else {
            throw ANAWireError.truncatedData(expected: 2, available: payload.count)
        }
        let echoed = readBE16(payload, at: 0)
        let body = Data(payload.dropFirst(2))
        return ANARPCReply(echoedOpcode: echoed, body: body)
    }

    // MARK: - Low-Level Big-Endian & MacRoman String Helpers

    @inline(__always)
    public static func appendBE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    @inline(__always)
    public static func appendBE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    @inline(__always)
    public static func writeBE16(_ data: inout Data, at offset: Int, _ value: UInt16) {
        data[offset] = UInt8((value >> 8) & 0xFF)
        data[offset + 1] = UInt8(value & 0xFF)
    }

    @inline(__always)
    public static func writeBE32(_ data: inout Data, at offset: Int, _ value: UInt32) {
        data[offset] = UInt8((value >> 24) & 0xFF)
        data[offset + 1] = UInt8((value >> 16) & 0xFF)
        data[offset + 2] = UInt8((value >> 8) & 0xFF)
        data[offset + 3] = UInt8(value & 0xFF)
    }

    @inline(__always)
    public static func readBE16(_ data: Data, at offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
    }

    @inline(__always)
    public static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }

    /// Write a Classic Mac Pascal `Str31` (`1` length byte `0...31` + up to `31` MacRoman bytes)
    /// into a fixed 32-byte slot starting at `offset`.
    public static func writePascalStr31(_ string: String, into data: inout Data, at offset: Int) {
        let bytes = MacRomanCodec.encodeWithReplacement(string).prefix(31)
        data[offset] = UInt8(bytes.count)
        for (i, b) in bytes.enumerated() {
            data[offset + 1 + i] = b
        }
    }

    /// Read a Classic Mac Pascal `Str31` from a fixed 32-byte slot starting at `offset`.
    public static func readPascalStr31(_ data: Data, at offset: Int) -> String {
        guard offset >= 0, offset < data.count else { return "" }
        let b = data.startIndex + offset
        let len = min(31, Int(data[b]), data.count - offset - 1)
        guard len > 0 else { return "" }
        return MacRomanCodec.decode(Data(data[(b + 1)..<(b + 1 + len)])) ?? ""
    }

    /// Write a null-terminated MacRoman/UTF-8 C-string into a fixed `maxLength` slot.
    public static func writeCString(_ string: String, into data: inout Data, at offset: Int, maxLength: Int) {
        guard maxLength > 1 else { return }
        let bytes = Array(string.utf8.prefix(maxLength - 1))
        for (i, b) in bytes.enumerated() {
            data[offset + i] = b
        }
        data[offset + bytes.count] = 0
    }
}
