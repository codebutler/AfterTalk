// ANAWire.swift
// AppleNetworkAssistant
//
// Pure-Swift, cross-platform (macOS / Linux / WASI-safe) authentic `NetCommander`
// wire-format codecs, opcodes, status codes, authentication handshakes, status/discovery
// beacons, screen-sharing control/stream/ARQ envelopes, input events, and administration
// payloads for Apple Network Assistant (ANA 3.6–4.0) and Apple Remote Desktop (ARD 1.0–1.2).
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

// MARK: - Authentication Handshake Types (`0x7D01`, `0x7D00`, `0x7D02`)

/// Supported `NetCommander` authentication tiers negotiated on `0x7D01` → `0x7D00`
/// (`Remote Desktop` `FUN_0000b08c @ 0x0000b08c`; `ARD Agent` `FUN_0000584c`; `PROC_600.bin` `FUN_10001888`).
public enum ANAAuthTier: String, Sendable, Equatable, CaseIterable, CustomStringConvertible {
    /// Tier 1 (`0x012D` / `"DHEX"`): ARD 1.2 OS X 512-bit DH + MD5 + AES-128-ECB (also encrypts `0x20` input).
    case ard12DHEX
    /// Tier 2 (`0x006E`): ARD 1.0 OS X UNIX `crypt()` + 8-byte challenge + SHA-1.
    case ard10CryptSHA1
    /// Tier 3 (`0x0001` → `100`): ANA 4.0 & Classic Mac OS 8.1–9.2 ARD 1.0–1.2 `Hash32` + `"Mike"` trailer (68 B).
    case classicANA4
    /// Tier 4 (`0x0001` → `1`): ANA 3.x `Hash32` without `"Mike"` trailer (64 B).
    case classicANA3

    public var description: String {
        switch self {
        case .ard12DHEX: return "ARD 1.2 DHEX (512-bit DH + AES-128-ECB)"
        case .ard10CryptSHA1: return "ARD 1.0 (crypt + SHA-1)"
        case .classicANA4: return "ANA 4.0 / Classic ARD (Hash32 + Mike)"
        case .classicANA3: return "ANA 3.x (Hash32)"
        }
    }
}

/// Decoded `0x7D01` authentication challenge request received by an agent
/// (`ARD Agent` `FUN_0000584c`, `PROC_600.bin` `FUN_10001888`).
public enum ANAAuthChallengeRequest: Sendable, Equatable {
    /// Tier 1 (`0x012D` `"DHEX"`, `24` bytes).
    case dhex
    /// Tier 2 (`0x006E`, `34` bytes carrying null-terminated `username`).
    case ard10(username: String)
    /// Tier 3/4 (`0x0001`, `2` bytes for Classic ANA 3.x / 4.0 / Classic ARD).
    case classic
}

/// Decoded `0x7D01` authentication challenge reply from an agent (body inside `0x0000` reply).
public enum ANAAuthChallengeReply: Sendable, Equatable {
    /// Tier 1 (`0x012D` `"DHEX"`, `88`-byte body): generator `g` (`23`) + 64-byte server DH public key `Mb`.
    case dhex(generator: UInt32, serverPublicKey: Data)
    /// Tier 2 (`0x006E`, `12`-byte body): 2-byte `crypt()` salt + 8-byte challenge.
    case ard10(salt: [UInt8], challenge: Data)
    /// Tier 3/4 (`6`-byte body): `protocolVersion` (`100` for ANA 4.0/Classic ARD or `1` for ANA 3.x) + 32-bit challenge.
    case classic(version: UInt16, challenge: UInt32)
    /// Error status (e.g. `-6411` unsupported auth tier, `-6410` locked out / no password set).
    case error(ANAStatusCode)
}

/// Decoded `0x7D00` login request payload across all 4 authentication tiers.
public enum ANAAuthLoginRequest: Sendable, Equatable {
    /// Tier 1 ARD 1.2 `"DHEX"` (`226` bytes = `0xE2`): 64 B `Ma`, 128 B AES-128-ECB(user[64]+pass[64]), 32 B Pascal admin name.
    case dhex(clientPublicKey: Data, encryptedCredentials: Data, adminName: String)
    /// Tier 2 ARD 1.0 (`100` bytes = `0x64`): Pascal user, 20 B SHA-1, Pascal admin name, AT/IP addrs.
    case ard10(username: String, sha1Digest: Data, adminName: String, adminAppleTalk: UInt32, adminIPv4: UInt32)
    /// Tier 3/4 Classic (`68` bytes with `"Mike"` or `64` bytes without): 4 candidate `Hash32` responses + admin info.
    case classic(
        candidateHashes: [UInt32],
        adminName: String,
        adminAppleTalk: UInt32,
        adminIPv4: UInt32,
        hasMikeTrailer: Bool
    )
}

/// Authentic `0x7D00` login reply payload (`56` bytes = `0x38` body inside `0x0000` reply),
/// identical across all 4 authentication tiers (`ARD Agent` `FUN_0000584c`, `PROC_600.bin` `FUN_10001888`).
public struct ANALoginReply: Sendable, Equatable {
    /// Status code (`0x0000` = OK; non-zero = rejection).
    public let status: ANAStatusCode
    /// Winning candidate `Hash32` response echoed back in Classic tiers (`0` in DHEX).
    public let matchedAuthHash: UInt32
    /// Client AppleTalk address (`network`, `node`, `socket = 0x27`; `0.0.39` on OS X IP-only).
    public let appleTalkAddress: AppleTalkAddress
    /// Client IPv4 address (`UInt32` BE).
    public let ipv4Address: UInt32
    /// Client 6-byte Ethernet MAC address.
    public let macAddress: [UInt8]
    /// Client AppleTalk zone name (Pascal `Str31`, empty on single-zone/OS X).
    public let zoneName: String
    /// Raw 16-bit capability flags (bit 0: AT/config, bit 1: IP capable, bit 2: WoL/prefs,
    /// bit 3: Power Manager, bit 4: OS X 10.2+, bits 11..15: IPv4 subnet host-bit count).
    public let capabilityFlags: UInt16

    public init(
        status: ANAStatusCode = .ok,
        matchedAuthHash: UInt32 = 0,
        appleTalkAddress: AppleTalkAddress = AppleTalkAddress(network: 0, node: 0, socket: ANAConstants.ddpSocket),
        ipv4Address: UInt32 = 0,
        macAddress: [UInt8] = [0, 0, 0, 0, 0, 0],
        zoneName: String = "",
        capabilityFlags: UInt16 = 0x0003
    ) {
        self.status = status
        self.matchedAuthHash = matchedAuthHash
        self.appleTalkAddress = appleTalkAddress
        self.ipv4Address = ipv4Address
        self.macAddress = macAddress
        self.zoneName = zoneName
        self.capabilityFlags = capabilityFlags
    }

    /// Whether the workstation reports IP/UDP capability (bit 1).
    public var supportsIP: Bool { (capabilityFlags & 0x0002) != 0 }
    /// Whether the workstation reports Power Manager / Wake support (bit 3).
    public var supportsPowerManager: Bool { (capabilityFlags & 0x0008) != 0 }
    /// Whether the workstation reports Mac OS X 10.2+ ARD 1.2 (bit 4).
    public var isMacOSX: Bool { (capabilityFlags & 0x0010) != 0 }
    /// IPv4 subnet host-bit count encoded in bits `11..15` (`capabilityFlags >> 11`).
    public var subnetHostBits: Int { Int((capabilityFlags >> 11) & 0x1F) }
}

// MARK: - Unauthenticated Discovery (`0x15` → `0x06`) & Status Beacon (`0x14` → `0x01`)

/// Authentic `0x06` IP Discovery Poll reply (`42` bytes = `0x2A`; `ARD Agent` `FUN_0000e7a8 @ 0x0000e7a8`).
public struct ANADiscoveryReply: Sendable, Equatable {
    /// Reply format tag (`0x0001`).
    public let versionTag: UInt16
    /// Agent IPv4 address (`UInt32` BE).
    public let ipv4Address: UInt32
    /// Agent IPv4 subnet mask (`UInt32` BE).
    public let subnetMask: UInt32
    /// Workstation computer name (Pascal `Str31`).
    public let computerName: String

    public init(
        versionTag: UInt16 = 1,
        ipv4Address: UInt32,
        subnetMask: UInt32 = 0xFFFF_FF00,
        computerName: String
    ) {
        self.versionTag = versionTag
        self.ipv4Address = ipv4Address
        self.subnetMask = subnetMask
        self.computerName = computerName
    }

    /// Dotted-quad IPv4 string.
    public var ipString: String { ANANetAddress.formatIPv4(ipv4Address) }
}

/// Authentic workstation activity codes reported at offset `+36..+37` of opcode `0x01`
/// (`ARD Agent` `FUN_000072fc @ 0x000072fc`).
public struct ANAMachineActivity: RawRepresentable, Sendable, Equatable, Hashable, CustomStringConvertible {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let idle = ANAMachineActivity(rawValue: 1)
    public static let applicationActive = ANAMachineActivity(rawValue: 2)
    public static let observedOrControlled = ANAMachineActivity(rawValue: 6)
    public static let receivingSharedScreen = ANAMachineActivity(rawValue: 8)
    public static let finder = ANAMachineActivity(rawValue: 10)
    public static let screenLocked = ANAMachineActivity(rawValue: 13) // 0x0D
    public static let emptyTrash = ANAMachineActivity(rawValue: 14)   // 0x0E
    public static let runningReport = ANAMachineActivity(rawValue: 15) // 0x0F
    public static let deletingItems = ANAMachineActivity(rawValue: 16) // 0x10
    public static let copyingFiles = ANAMachineActivity(rawValue: 17)  // 0x11
    public static let textChat = ANAMachineActivity(rawValue: 18)      // 0x12
    public static let scheduledTask = ANAMachineActivity(rawValue: 21) // 0x15
    public static let installingPackage = ANAMachineActivity(rawValue: 25) // 0x19

    public var description: String {
        switch self {
        case .idle: return "Available"
        case .applicationActive: return "Active"
        case .observedOrControlled: return "Observing"
        case .receivingSharedScreen: return "Shared Screen"
        case .finder: return "Finder"
        case .screenLocked: return "Screen Locked"
        case .emptyTrash: return "Emptying Trash"
        case .runningReport: return "Generating Report"
        case .deletingItems: return "Deleting Items"
        case .copyingFiles: return "Copying Files"
        case .textChat: return "Text Chat"
        case .scheduledTask: return "Scheduled Task"
        case .installingPackage: return "Installing"
        default: return "Activity \(rawValue)"
        }
    }
}

/// Authentic `0x01` Workstation Status Beacon (`226` bytes = `0xE2`; response to `0x14`,
/// verified in `ARD Agent` `FUN_000072fc @ 0x000072fc`).
public struct ANAWorkstationStatus: Sendable, Equatable {
    /// Struct version tag at `+0..+1` (`0x002E` = 46).
    public let structVersion: UInt16
    /// Current workstation activity code at `+36..+37`.
    public let activity: ANAMachineActivity
    /// Frontmost application display name (Pascal `Str31` at `+40..+71`).
    public let frontmostApplication: String
    /// Frontmost application 4-byte Mac creator OSType (`+72..+75`, e.g. `'MACS'`).
    public let frontmostCreator: UInt32
    /// Whether the workstation user requested administrator attention (`+76`).
    public let attentionRequested: Bool
    /// Whether the local admin application is running / workstation is busy (`+77`).
    public let isBusy: Bool
    /// Last status/error code (`+78..+79`; `0x0012` if requester is unauthenticated).
    public let lastError: Int16
    /// Active peer `NetAddress` (observer/sharer/chat peer, `+80..+89`).
    public let activePeer: ANANetAddress
    /// Logged-in username / owner name (Pascal `Str31` at `+90..+121`).
    public let currentUser: String
    /// Workstation computer name (Pascal `Str31` at `+122..+153`).
    public let computerName: String
    /// Workstation AppleTalk zone or info field (Pascal `Str31` at `+154..+185`).
    public let zoneName: String
    /// Granted `naprivs` bitmask (`+186..+189`).
    public let privileges: ANAPrivileges
    /// Status flags byte (`+191`: bit 1 = other admin active, bit 3 = screen sharing active, bit 5 = `0x20`).
    public let statusFlags: UInt8
    /// Echoed admin requester `NetAddress` (`+196..+205`).
    public let adminAddress: ANANetAddress
    /// Idle ticks since last user input (`+206..+209`).
    public let idleTicks: UInt32
    /// Client `vers 1` packed BCD version (`+210..+213`, e.g. `0x04038000` for 4.0.3).
    public let clientVersion: UInt32
    /// 6-byte Ethernet MAC address (`+216..+221`).
    public let macAddress: [UInt8]
    /// OS version from `Gestalt('sysv')` (`+222..+225`, e.g. `0x00000922` for Mac OS 9.2.2, `0x00001028` for OS X 10.2.8).
    public let osVersionBCD: UInt32

    public init(
        structVersion: UInt16 = 0x002E,
        activity: ANAMachineActivity = .finder,
        frontmostApplication: String = "Finder",
        frontmostCreator: UInt32 = 0x4D41_4353, // 'MACS'
        attentionRequested: Bool = false,
        isBusy: Bool = false,
        lastError: Int16 = 0,
        activePeer: ANANetAddress = .empty,
        currentUser: String = "",
        computerName: String = "",
        zoneName: String = "*",
        privileges: ANAPrivileges = .allAdmin,
        statusFlags: UInt8 = 0,
        adminAddress: ANANetAddress = .empty,
        idleTicks: UInt32 = 0,
        clientVersion: UInt32 = 0x0403_8000,
        macAddress: [UInt8] = [0, 0, 0, 0, 0, 0],
        osVersionBCD: UInt32 = 0x0000_0922
    ) {
        self.structVersion = structVersion
        self.activity = activity
        self.frontmostApplication = frontmostApplication
        self.frontmostCreator = frontmostCreator
        self.attentionRequested = attentionRequested
        self.isBusy = isBusy
        self.lastError = lastError
        self.activePeer = activePeer
        self.currentUser = currentUser
        self.computerName = computerName
        self.zoneName = zoneName
        self.privileges = privileges
        self.statusFlags = statusFlags
        self.adminAddress = adminAddress
        self.idleTicks = idleTicks
        self.clientVersion = clientVersion
        self.macAddress = macAddress
        self.osVersionBCD = osVersionBCD
    }

    /// Whether the workstation screen is currently locked (activity `0x0D`).
    public var isScreenLocked: Bool { activity == .screenLocked }

    /// Format `Gestalt('sysv')` BCD value (e.g. `0x0922` -> `"Mac OS 9.2.2"`, `0x1028` -> `"Mac OS X 10.2.8"`).
    public var formattedOSVersion: String {
        Self.formatGestaltOSVersion(osVersionBCD)
    }

    /// Format a Classic Mac `vers 1` packed BCD version (e.g. `0x04038000` -> `"4.0.3"`).
    public var formattedClientVersion: String {
        let major = (clientVersion >> 24) & 0xFF
        let minorBug = (clientVersion >> 16) & 0xFF
        let minor = (minorBug >> 4) & 0x0F
        let bug = minorBug & 0x0F
        let majorBCD = ((major >> 4) * 10) + (major & 0x0F)
        guard majorBCD > 0 else { return "NetCommander" }
        return bug == 0 ? "\(majorBCD).\(minor)" : "\(majorBCD).\(minor).\(bug)"
    }

    /// Format a 6-byte Ethernet MAC address as colon-separated uppercase hex.
    public var formattedMACAddress: String {
        guard macAddress.count == 6, macAddress.contains(where: { $0 != 0 }) else { return "" }
        return macAddress.map { $0.hex(2) }.joined(separator: ":")
    }

    /// Decode a `Gestalt('sysv')` BCD version into a human-readable Mac OS version string.
    public static func formatGestaltOSVersion(_ sysv: UInt32) -> String {
        guard sysv != 0 else { return "Classic Mac OS" }
        let majorHi = (sysv >> 12) & 0x0F
        let majorLo = (sysv >> 8) & 0x0F
        let minor = (sysv >> 4) & 0x0F
        let bug = sysv & 0x0F
        let major = majorHi * 10 + majorLo
        let prefix = major >= 10 ? "Mac OS X" : "Mac OS"
        return bug == 0 ? "\(prefix) \(major).\(minor)" : "\(prefix) \(major).\(minor).\(bug)"
    }
}

// MARK: - Inventory & Admin Command Models

/// What a workstation reports about itself: its `0x01` status, `0x17` System Information and
/// `0x3A` Hard Disk report. An empty string, an empty list or 0 means the workstation did not say.
/// No report has the Mac's model, its running applications or how long it has been on, so
/// ``machineModel`` is filled in only for the desktop app's demo Macs.
public struct ANAInventoryReport: Sendable, Equatable {
    public let computerName: String
    public let machineModel: String
    public let cpuDescription: String
    public let ramMegabytes: UInt32
    public let osVersion: String
    public let networkAssistantVersion: String
    public let appleTalkAddress: String
    public let ipAddress: String
    public let macAddress: String
    public let screenWidth: UInt16
    public let screenHeight: UInt16
    public let colorDepthBits: UInt16
    public let frontmostApplication: String
    public let mountedVolumes: [String]
    public let isScreenLocked: Bool
    public let curtainMessage: String
    public let currentUser: String

    public init(
        computerName: String,
        machineModel: String = "Power Macintosh",
        cpuDescription: String = "PowerPC",
        ramMegabytes: UInt32 = 128,
        osVersion: String = "Mac OS 9.2.2",
        networkAssistantVersion: String = "Network Assistant Client 4.0.3",
        appleTalkAddress: String = "",
        ipAddress: String = "",
        macAddress: String = "",
        screenWidth: UInt16 = 640,
        screenHeight: UInt16 = 480,
        colorDepthBits: UInt16 = 16,
        frontmostApplication: String = "Finder",
        mountedVolumes: [String] = ["Macintosh HD"],
        isScreenLocked: Bool = false,
        curtainMessage: String = "",
        currentUser: String = ""
    ) {
        self.computerName = computerName
        self.machineModel = machineModel
        self.cpuDescription = cpuDescription
        self.ramMegabytes = ramMegabytes
        self.osVersion = osVersion
        self.networkAssistantVersion = networkAssistantVersion
        self.appleTalkAddress = appleTalkAddress
        self.ipAddress = ipAddress
        self.macAddress = macAddress
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.colorDepthBits = colorDepthBits
        self.frontmostApplication = frontmostApplication
        self.mountedVolumes = mountedVolumes
        self.isScreenLocked = isScreenLocked
        self.curtainMessage = curtainMessage
        self.currentUser = currentUser
    }

    /// Combine what a workstation sent. Only its `0x01` status is always available.
    public init(
        status: ANAWorkstationStatus,
        system: ANASystemInformation? = nil,
        volumes: [ANAVolumeInformation] = [],
        screenInfo: ANAScreenShareControl? = nil,
        endpoint: ANAClientEndpoint? = nil
    ) {
        let appleTalkAddress = endpoint?.appleTalkAddress.map { "\($0.network).\($0.node).\($0.socket)" } ?? ""
        // Classic clients send a 222-byte status, which ends before the system version.
        let osVersionBCD = status.osVersionBCD != 0 ? status.osVersionBCD : UInt32(system?.systemVersion ?? 0)
        self.init(
            computerName: status.computerName.isEmpty ? (endpoint?.name ?? "Macintosh") : status.computerName,
            machineModel: "",
            cpuDescription: system?.processorName ?? "",
            ramMegabytes: (system?.memoryBytes ?? 0) >> 20,
            osVersion: ANAWorkstationStatus.formatGestaltOSVersion(osVersionBCD),
            networkAssistantVersion: "NetCommander \(status.formattedClientVersion)",
            appleTalkAddress: appleTalkAddress,
            ipAddress: endpoint?.udpEndpoint?.host ?? "",
            macAddress: status.formattedMACAddress,
            screenWidth: system?.screenWidth ?? screenInfo.map { UInt16(clamping: $0.bounds.width) } ?? 0,
            screenHeight: system?.screenHeight ?? screenInfo.map { UInt16(clamping: $0.bounds.height) } ?? 0,
            colorDepthBits: system?.colorDepth ?? screenInfo?.colorDepth ?? 0,
            frontmostApplication: status.frontmostApplication,
            mountedVolumes: volumes.map(\.name),
            isScreenLocked: status.isScreenLocked,
            curtainMessage: "",
            currentUser: status.currentUser
        )
    }
}

/// System Information report, opcode `0x17` (`380` B = `0x17C`), the answer to `0x16`.
///
/// Field offsets come from comparing the packet that client 3.6.1 sent from Mac OS 8.1 (a Quadra
/// 650 with 32 MB) with the report that Network Assistant 4.0 showed for it. Only fields whose
/// meaning that comparison settles are decoded; the client leaves garbage in some of the others.
/// - `+0x04..+0x05`: system version (`Gestalt('sysv')`, `0x0810` = 8.1)
/// - `+0x08..+0x0B`: built-in memory in bytes
/// - `+0x10..+0x13`: memory used by system software, in bytes
/// - `+0x14..+0x17`, `+0x18..+0x1B`: free and total disk space of all volumes, in KB
/// - `+0x1C..+0x1D`: processor (`Gestalt('proc')` for 68k; *Inside Macintosh: Operating System
///   Utilities*, Ch. 1)
/// - `+0x1E..+0x1F`, `+0x20..+0x21`, `+0x22..+0x23`: screen height, width and bits per pixel
/// - `+0x2E..+0x31`: AppleTalk version (`0x3C308000` = 60.3)
/// - `+0xA6..+0xA9`, `+0xAA..+0xAD`: Open Transport and TCP/IP versions
/// - `+0xAF..+0xB4`: Ethernet address
public struct ANASystemInformation: Sendable, Equatable {
    /// System version from `Gestalt('sysv')`.
    public var systemVersion: UInt16
    /// Built-in memory in bytes.
    public var memoryBytes: UInt32
    /// Processor code from `Gestalt`.
    public var processor: UInt16
    public var screenWidth: UInt16
    public var screenHeight: UInt16
    /// Bits per pixel.
    public var colorDepth: UInt16

    public init(
        systemVersion: UInt16, memoryBytes: UInt32, processor: UInt16,
        screenWidth: UInt16, screenHeight: UInt16, colorDepth: UInt16
    ) {
        self.systemVersion = systemVersion
        self.memoryBytes = memoryBytes
        self.processor = processor
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.colorDepth = colorDepth
    }

    /// Processor name for the `gestaltProcessorType` (`1...5`) and `gestaltNativeCPUtype`
    /// (`0x101...`) values in Universal Interfaces 3.4.2 `Gestalt.h`, or `nil` if unknown.
    public var processorName: String? {
        switch processor {
        case 1: "68000"
        case 2: "68010"
        case 3: "68020"
        case 4: "68030"
        case 5: "68040"
        case 0x101: "PowerPC 601"
        case 0x103: "PowerPC 603"
        case 0x104: "PowerPC 604"
        case 0x106: "PowerPC 603e"
        case 0x107: "PowerPC 603ev"
        case 0x108: "PowerPC 750 (G3)"
        case 0x109: "PowerPC 604e"
        case 0x10A: "PowerPC 604ev"
        case 0x10C: "PowerPC 7400 (G4)"
        default: nil
        }
    }
}

/// One volume of a Hard Disk report, opcode `0x3A`, the answer to `0x39`.
///
/// The report is `UInt32` 1, a `UInt16` volume count, then 80-byte records: a Pascal `Str27` name
/// at `+0x00`, and the size and free space in KB at `+0x20` and `+0x24`. Clients 3.6.1 and 4.0.3 on
/// Mac OS 8.1 sent it, and its sizes add up to the totals in their ``ANASystemInformation``.
public struct ANAVolumeInformation: Sendable, Equatable {
    public var name: String
    public var totalKilobytes: UInt32
    public var freeKilobytes: UInt32

    public init(name: String, totalKilobytes: UInt32 = 0, freeKilobytes: UInt32 = 0) {
        self.name = name
        self.totalKilobytes = totalKilobytes
        self.freeKilobytes = freeKilobytes
    }
}

/// Administrator text message for opcode `0x1E` (`Handler_0x1e @ 0x0003b8e8`,
/// requires `naprivs & 0x80000001`).
///
/// Fixed 320-byte (`0x140`) layout, captured from Network Assistant 4.0 on Mac OS 9.0.4 sending to
/// client 3.6.1 on Mac OS 8.1. The admin leaves stack garbage after each string:
/// - `+0x00..+0x1F` (32 B): Pascal `Str31` administrator user name, normally empty
/// - `+0x20..+0x3F` (32 B): Pascal `Str31` administrator computer name
/// - `+0x40..+0x13F` (256 B): Pascal `Str255` message text
///
/// The client's window is always titled "Important message for you…". Its "From:" line shows
/// `Administrator (workstation “<computer>”)`, or `Administrator (<user>)` when a user name is set.
public struct ANAMessageRequest: Sendable, Equatable {
    /// Longest message text, in MacRoman bytes (`Str255`).
    public static let maxBodyLength = 255

    /// Administrator user name. When set, it is shown instead of the computer name.
    public let senderUserName: String
    /// Name of the administrator's computer.
    public let senderComputerName: String
    /// Text shown to the workstation user.
    public let body: String

    public init(senderUserName: String = "", senderComputerName: String = "AfterTalk", body: String) {
        self.senderUserName = senderUserName
        self.senderComputerName = senderComputerName
        self.body = body
    }

    /// The sender as the classic client writes it on its "From:" line.
    public var senderDescription: String {
        "Administrator (\(senderUserName.isEmpty ? "workstation “\(senderComputerName)”" : senderUserName))"
    }
}

/// Remote Screen Curtain lock/unlock request for opcode `0x1F` (`ARD Agent` `Handler_0x1f @ 0x00014fd4`,
/// Classic `Network Assistant Startup` v4.0.3 `INIT 26` `Handler_0x1f @ 0x23ac` & curtain loop `@ 0x14c0..0x1518`;
/// requires `naprivs & 0x80000002`).
///
/// Exact 578-byte (`0x242`) big-endian wire layout verified directly from 68k `INIT 26`:
/// - `+0x000`: `UInt8` `locked` (`0x00` = unlock, `0x01` = lock)
/// - `+0x001`: `UInt8` alignment padding (`0x00`)
/// - `+0x002..+0x101` (256 B): Pascal `Str255` main/suffix curtain text (copied after `+0x102`)
/// - `+0x102..+0x201` (256 B): Pascal `Str255` prefix curtain text (copied first; used when message > 255 B)
/// - `+0x202..+0x241` (64 B): Pascal `Str63` optional PICT filename in `Preferences` folder
public struct ANAScreenLockRequest: Sendable, Equatable {
    /// `true` to engage Screen Curtain (byte `0 = 0x01`), `false` to release (byte `0 = 0x00`).
    public let locked: Bool
    /// Curtain message displayed on the locked workstation screen (up to 510 MacRoman bytes across both `Str255` slots).
    public let curtainMessage: String
    /// Optional `PICT` filename in the workstation's `Preferences` folder (empty = solid black curtain with centered text).
    public let pictureName: String

    public init(locked: Bool, curtainMessage: String = "", pictureName: String = "") {
        self.locked = locked
        self.curtainMessage = curtainMessage
        self.pictureName = pictureName
    }
}

/// Authentic Power Control actions for opcode `0x3D` (`Handler_0x3d @ 0x0002e2cc`,
/// `FUN_0000e904 @ 0x0000e904`; requires `naprivs & 0x80000080`).
///
/// Encoded as `Int16` BE at payload offset `+2..+3` of a 4-byte payload (`[0x00, 0x00, hi, lo]`).
public enum ANAPowerAction: Int16, Sendable, Equatable, CaseIterable, CustomStringConvertible {
    /// Graceful Restart (`1`).
    case restart = 1
    /// Graceful Shut Down (`2`).
    case shutDown = 2
    /// Force Restart (`3`).
    case forceRestart = 3
    /// Force Shut Down (`4`).
    case forceShutDown = 4
    /// Wake Up (`5`, requires Power Manager support).
    case wake = 5
    /// Sleep (`6`, requires Power Manager support).
    case sleep = 6

    public var description: String {
        switch self {
        case .restart: return "Restart"
        case .shutDown: return "Shut Down"
        case .forceRestart: return "Force Restart"
        case .forceShutDown: return "Force Shut Down"
        case .wake: return "Wake Up"
        case .sleep: return "Sleep"
        }
    }
}

/// Authentic `0x42` Open Application / Open Item request (`602` bytes = `0x25A`;
/// `ARD Agent` `Handler_0x42 @ 0x00029298`, `FUN_0000d8bc`, `FUN_0000da28`; requires `naprivs & 0x80000020`).
///
/// Clients 3.6.1 and 4.0.3 on Mac OS 8.1 do one of two things, chosen by the flag at `+53`. If set,
/// they open whichever application has the creator and ignore the name. If clear, they open the
/// application with the name, and the creator must be 0 or match. They answer status 3 or 4 when they
/// find nothing, and do not answer at all when the file type is 0.
public struct ANAOpenItemRequest: Sendable, Equatable {
    /// Application creator OSType (`+0..+3`, e.g. `'ttxt'` for SimpleText, `0` for any when opening by name).
    public let creator: UInt32
    /// File type OSType (`+4..+7`, e.g. `'APPL'` = `0x4150504C`, or `0` for open-item mode).
    public let fileType: UInt32
    /// Item or application name (Pascal `Str31` at `+20..+51`).
    public let itemName: String
    /// When `true` (`+52 != 0`), agent opens the exact path directly; when `false`, searches volumes.
    public let useExactPath: Bool
    /// When `true` (`+53 != 0`), find the application by ``creator``; when `false`, by ``itemName``.
    public let findsByCreator: Bool
    /// Deduplication transaction ID (`+86..+89`, must increment per request).
    public let transactionID: UInt32
    /// Full path or item string (`+90..+601`, up to 512 bytes).
    public let path: String

    public init(
        applicationName: String,
        path: String? = nil,
        creator: UInt32 = 0,
        fileType: UInt32 = 0x4150_504C, // 'APPL'
        useExactPath: Bool = false,
        findsByCreator: Bool = false,
        transactionID: UInt32 = 1
    ) {
        self.creator = creator
        self.fileType = fileType
        self.itemName = applicationName
        self.useExactPath = useExactPath
        self.findsByCreator = findsByCreator
        self.transactionID = transactionID
        self.path = path ?? applicationName
    }
}

// MARK: - QuickDraw Geometry (`Rect`, `Point`)

/// Classic QuickDraw `Rect` (`top, left, bottom, right` as 4 × `Int16` BE;
/// *Inside Macintosh: Imaging with QuickDraw*, Ch. 2).
///
/// NOTE: QuickDraw `Rect` and `Point` place vertical (`top`/`v`) BEFORE horizontal (`left`/`h`)!
public struct ANAQuickDrawRect: Sendable, Equatable, Hashable {
    public let top: Int16
    public let left: Int16
    public let bottom: Int16
    public let right: Int16

    public init(top: Int16, left: Int16, bottom: Int16, right: Int16) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
    }

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.top = Int16(clamping: y)
        self.left = Int16(clamping: x)
        self.bottom = Int16(clamping: y + height)
        self.right = Int16(clamping: x + width)
    }

    public var width: Int { max(0, Int(right) - Int(left)) }
    public var height: Int { max(0, Int(bottom) - Int(top)) }
}

/// Classic QuickDraw `Point` (`v, h` as 2 × `Int16` BE; *Inside Macintosh: Imaging with QuickDraw*, Ch. 2).
public struct ANAQuickDrawPoint: Sendable, Equatable, Hashable {
    /// Vertical coordinate (`Y`, first on the wire!).
    public let v: Int16
    /// Horizontal coordinate (`X`, second on the wire!).
    public let h: Int16

    public init(v: Int16, h: Int16) {
        self.v = v
        self.h = h
    }

    public init(x: Int16, y: Int16) {
        self.v = y
        self.h = x
    }

    public static let hidden = ANAQuickDrawPoint(v: 0, h: ANAConstants.hiddenCursorSentinel)
}

// MARK: - Screen Sharing Control (`0x23`, 542 Bytes)

/// Subcommands at offset `+14..+15` (`Int16` BE) of opcode `0x23` (`542`-byte Screen Share Control;
/// `ARD Agent` `Handler_0x23 @ 0x00012550`, `Remote Desktop` `FUN_0001a230`, `FUN_0001ae30`).
public enum ANAScreenShareSubcommand: UInt16, Sendable, Equatable {
    /// Start Observe / Control session (`sub = 1`).
    case startObserveControl = 1
    /// Admin stops Observe / Control (`sub = 3`).
    case stopSession = 3
    /// Start Share Admin Screen to Client (`sub = 4`).
    case startShareScreen = 4
    /// Agent→Observer stop or Admin→Sharer stop (`sub = 6`).
    case remoteStop = 6
    /// Observer→Agent leave (`sub = 7`).
    case observerLeave = 7
    /// Query display bounds, color depth, lock/busy state, and active viewers (`sub = 9`).
    case queryDisplay = 9
    /// Request dirty rectangle refresh (`sub = 0x0C`).
    case requestDirtyRect = 0x000C
    /// Viewer list update (`sub = 0x0D`).
    case viewerList = 0x000D
}

/// Control mode byte at offset `+16` of `0x23 sub = 1` (`FUN_0001ae30 @ 0x0001ae30`).
public enum ANAScreenControlMode: UInt8, Sendable, Equatable {
    /// Read-only observation (`0`).
    case observe = 0
    /// Interactive control sharing mouse/keyboard with local user (`1`).
    case controlShared = 1
    /// Interactive control inhibiting local input / curtain (`2`).
    case controlLocked = 2
}

/// Authentic `0x23` Screen Sharing Control packet (`542` bytes = `0x21E`;
/// `ARD Agent` `Handler_0x23 @ 0x00012550`, `Remote Desktop` `FUN_0001a230`, `FUN_0001ae30`).
public struct ANAScreenShareControl: Sendable, Equatable {
    /// Peer address at `+0..+9`.
    public var peerAddress: ANANetAddress
    /// Session identifier at `+10..+11` (e.g. `0x0032` = 50).
    public var sessionID: UInt16
    /// Client index / window flags at `+12..+13`.
    public var clientIndex: UInt16
    /// Subcommand (`+14..+15`) or current screen-share state in `sub=9` reply (`0`=idle, `1`=observing, `4`=sharing).
    public var subcommandRaw: UInt16
    /// Control mode byte at `+16` (`0`=observe, `1`=control, `2`=control+curtain).
    public var controlMode: ANAScreenControlMode
    /// Local admin running / busy flag at `+17` (non-zero in `sub=9` reply aborts observe).
    public var isBusy: Bool
    /// Initial cursor position at `+18..+21` (`Point(v, h)`).
    public var cursorPoint: ANAQuickDrawPoint
    /// Scale to thumbnail flag at `+22` (`0`=full-res, `1`=320×240 multi-observe).
    public var scaleToThumbnail: Bool
    /// Tile protocol / set-bounds flag at `+23` (`1` = use 32×32 tile protocol & apply bounds).
    public var useTileProtocol: Bool
    /// Fast / Ethernet flag at `+24`.
    public var fastNetwork: Bool
    /// Compression / color flag at `+25`.
    public var compressionFlag: Bool
    /// Hide local cursor / scale flag at `+26`.
    public var hideLocalCursor: Bool
    /// Display or dirty QuickDraw `Rect` (`top, left, bottom, right`) at `+28..+35`.
    public var bounds: ANAQuickDrawRect
    /// Display color depth at `+36..+37` (ARD 1.2 normalizes 8/16/32-bit OS X displays to `16`).
    public var colorDepth: UInt16
    /// Color device flag (`gdFlags & 1`) at `+38..+39`.
    public var isColor: Bool
    /// Active observer/viewer addresses (`+40..+41` count, `+42..+541` up to 50 × 10-byte `ANANetAddress`).
    public var observers: [ANANetAddress]

    public init(
        peerAddress: ANANetAddress = .empty,
        sessionID: UInt16 = 0x0032,
        clientIndex: UInt16 = 0,
        subcommandRaw: UInt16,
        controlMode: ANAScreenControlMode = .observe,
        isBusy: Bool = false,
        cursorPoint: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0),
        scaleToThumbnail: Bool = false,
        useTileProtocol: Bool = true,
        fastNetwork: Bool = true,
        compressionFlag: Bool = true,
        hideLocalCursor: Bool = false,
        bounds: ANAQuickDrawRect = ANAQuickDrawRect(top: 0, left: 0, bottom: 0, right: 0),
        colorDepth: UInt16 = 16,
        isColor: Bool = true,
        observers: [ANANetAddress] = []
    ) {
        self.peerAddress = peerAddress
        self.sessionID = sessionID
        self.clientIndex = clientIndex
        self.subcommandRaw = subcommandRaw
        self.controlMode = controlMode
        self.isBusy = isBusy
        self.cursorPoint = cursorPoint
        self.scaleToThumbnail = scaleToThumbnail
        self.useTileProtocol = useTileProtocol
        self.fastNetwork = fastNetwork
        self.compressionFlag = compressionFlag
        self.hideLocalCursor = hideLocalCursor
        self.bounds = bounds
        self.colorDepth = colorDepth
        self.isColor = isColor
        self.observers = observers
    }

    /// Convenience factory for `0x23 sub = 9` (Query Display Info).
    public static func queryDisplay() -> ANAScreenShareControl {
        ANAScreenShareControl(
            sessionID: 0,
            subcommandRaw: ANAScreenShareSubcommand.queryDisplay.rawValue,
            useTileProtocol: false,
            fastNetwork: false,
            compressionFlag: false,
            colorDepth: 0,
            isColor: false
        )
    }

    /// Convenience factory for `0x23 sub = 1` (Start Observe or Control).
    ///
    /// Byte semantics verified in `Remote Desktop` `FUN_0001ae30`, `ARD Agent` `FUN_0000c61c`,
    /// and Classic `Remote Desktop Startup` `PROC_501.bin` `FUN_100054a8`:
    /// - `+22` (`scaleToThumbnail`): `0` = full-resolution capture (`PROC_501.bin` `FUN_10004fbc`
    ///   32×32 tiles), `1` = scaled multi-observe thumbnail (`sub=2/3` RLE scanlines).
    /// - `+23` (`useTileProtocol` / `initBoundsFlag`): must be `1` so the agent copies `+28..+35`
    ///   capture bounds and `+22` (`scaleToThumbnail`) into the capture context (`iVar4 + 0x24 = 1`).
    /// - `+24` (`fastNetwork`): `1` for Ethernet/UDP (`useTileProtocol`), `0` for slower/DDP links.
    /// - `+25` (`compressionFlag` / `monochrome1BitFlag`): **must be `0` for color** — `PROC_501.bin`
    ///   `FUN_100054a8` reads `+25` (`*(char *)(in_r7 + 0xaf20)`) as a 1-bit B&W Floyd-Steinberg
    ///   dither override (`FUN_10008398`, `{0x0000, 0xFFFF}`)!
    /// - `+26` (`hideLocalCursor`): hide the workstation's local cursor while in Control mode.
    public static func start(
        sessionID: UInt16 = 0x0032,
        controlMode: ANAScreenControlMode = .observe,
        bounds: ANAQuickDrawRect,
        useTileProtocol: Bool = true,
        scaleToThumbnail: Bool = false,
        observerAddress: ANANetAddress = .empty
    ) -> ANAScreenShareControl {
        // Round capture width/height up to 32-pixel tile multiples per `FUN_0001ae30`.
        let roundedW = ((bounds.width + 31) / 32) * 32
        let roundedH = ((bounds.height + 31) / 32) * 32
        let aligned = ANAQuickDrawRect(
            top: bounds.top,
            left: bounds.left,
            bottom: Int16(clamping: Int(bounds.top) + roundedH),
            right: Int16(clamping: Int(bounds.left) + roundedW)
        )
        return ANAScreenShareControl(
            sessionID: sessionID,
            subcommandRaw: ANAScreenShareSubcommand.startObserveControl.rawValue,
            controlMode: controlMode,
            scaleToThumbnail: scaleToThumbnail,
            useTileProtocol: true,
            fastNetwork: useTileProtocol,
            compressionFlag: false,
            hideLocalCursor: controlMode != .observe,
            bounds: aligned,
            colorDepth: useTileProtocol ? 16 : 0,
            isColor: true,
            observers: [observerAddress]
        )
    }

    /// Convenience factory for `0x23 sub = 3` (Stop Observe / Control).
    public static func stop(sessionID: UInt16) -> ANAScreenShareControl {
        ANAScreenShareControl(
            sessionID: sessionID,
            subcommandRaw: ANAScreenShareSubcommand.stopSession.rawValue,
            useTileProtocol: false,
            fastNetwork: false,
            compressionFlag: false,
            colorDepth: 0,
            isColor: false
        )
    }

    /// Convenience factory for `0x23 sub = 0x0C` (Request Dirty Rect Refresh).
    public static func requestDirtyRect(sessionID: UInt16, rect: ANAQuickDrawRect) -> ANAScreenShareControl {
        ANAScreenShareControl(
            sessionID: sessionID,
            subcommandRaw: ANAScreenShareSubcommand.requestDirtyRect.rawValue,
            useTileProtocol: false,
            fastNetwork: false,
            compressionFlag: false,
            bounds: rect,
            colorDepth: 0,
            isColor: false
        )
    }
}

// MARK: - Screen Data Stream (`0x03`) & Selective-Repeat ARQ (`0x05`)

/// Authentic opcode `0x03` Screen Sharing Data Packet (`Handler_0x03 @ 0x00020b20`,
/// `PROC_501.bin @ 0x10002004`, `Remote Desktop @ 0x00003244`).
public enum ANAScreenPacket: Sendable, Equatable {
    /// Modern 32×32 adaptive-palette RGB555 tile packet (`sub = 0x0D` initial / `0x0E` retransmit,
    /// `28` B header + up to `1400` B tile stream; `PROC_501.bin` `FUN_10005df4` & `FUN_10007164`).
    ///
    /// Cross-packet tile splitting header fields (`FUN_10007164 @ 0x10007164`):
    /// - `+0x16..+0x17`: `tileDataLength` (`tileData.count`, `<= 1400`).
    /// - `+0x18..+0x19`: `splitContinueBytes` — number of leading bytes in `tileData` completing a
    ///   split tile that started in the preceding in-order packet (`0` if starting on a tile boundary).
    /// - `+0x1A..+0x1B`: `splitTailOffset` — `0` if `tileData` ends on a tile boundary, `> 0` for the
    ///   byte offset in `tileData` where a split tile begins, or `-1` (`0xFFFF`) when the entire
    ///   `1400`-byte `tileData` is the first fragment of a single oversized (`> 1400` B) tile.
    case tileStream(
        subType: UInt16,
        sessionID: UInt16,
        packetSeq: UInt32,
        cursor: ANAQuickDrawPoint,
        tileData: Data,
        splitContinueBytes: UInt16 = 0,
        splitTailOffset: Int16 = 0
    )
    /// Classic ANA 3.x/4.0 scanline rectangle update (`sub = 2` or `3`, `34` B header + pixel bytes).
    case legacyRect(
        subType: UInt16,
        sessionID: UInt16,
        chunkIndex: UInt16,
        isLargeMTU: Bool,
        frameSeq: UInt32,
        packetIndex: UInt16,
        lastPacketIndex: UInt16,
        rect: ANAQuickDrawRect,
        rowBytes: UInt16,
        endOfFrame: Bool,
        depthShift: UInt8,
        cursor: ANAQuickDrawPoint,
        pixelData: Data
    )
    /// End-of-update / legacy flush probe (`sub = 4`, `16` B).
    case flush(sessionID: UInt16, frameSeq: UInt32, lastPacketIndex: UInt16)
    /// Dynamic CLUT palette & bit-depth change (`sub = 5`; 8-bit splits across chunk 0 = 512 B & chunk 1 = 256 B).
    case clutUpdate(
        sessionID: UInt16,
        frameSeq: UInt32,
        chunkIndex: UInt16,
        lastChunkIndex: UInt16,
        depth: UInt16,
        isColor: Bool,
        ctSeed: UInt32,
        rgbBytes: Data
    )
    /// Screen-share keepalive (`sub = 8`, `16` B).
    case keepalive(sessionID: UInt16)
    /// 1-bit monochrome Classic Mac `Cursor` (`sub = 0x0B`: 32 B data + 32 B mask + 4 B hotSpot).
    case monoCursor(
        sessionID: UInt16,
        seq: UInt32,
        position: ANAQuickDrawPoint,
        visible: Bool,
        action: UInt8,
        cursor68Bytes: Data
    )
    /// Color cursor (`sub = 0x0C`).
    case colorCursor(
        sessionID: UInt16,
        seq: UInt32,
        position: ANAQuickDrawPoint,
        visible: Bool,
        action: UInt8,
        width: UInt8,
        height: UInt8,
        payload: Data
    )
    /// ARQ sync probe (`sub = 0x0F`, `16` B; forces immediate `0x05` ACK/NACK).
    case arqProbe(sessionID: UInt16, clientIndex: UInt16, latestSeq: UInt32)
    /// Stream stop (`sub = 0x10`, `16` B).
    case stop(sessionID: UInt16)
}

/// Authentic opcode `0x05` 32-Packet Sliding-Window Selective-Repeat ARQ status (`+16..+17` `UInt16` BE;
/// `ARD Agent` `FUN_00035ea0`, `FUN_0003d89c`).
public enum ANAARQStatus: UInt16, Sendable, Equatable {
    /// Cumulative ACK up to `seq` (`0x0010`).
    case ack = 0x0010
    /// Wait / hold (`0x0011`).
    case wait = 0x0011
    /// Selective NACK with 32-bit `missingBitmask` (`0x0012`: bit `d` = `1 << d` marks `seq - d` missing).
    case nack = 0x0012
    /// Error / abort (`0x0020`).
    case error = 0x0020
    /// Throttle / backpressure (`0x0040`).
    case throttle = 0x0040
    /// Resync window (`0x0050`).
    case resync = 0x0050
}

/// Authentic opcode `0x05` Screen Share ARQ ACK/NACK packet (`22` bytes = `0x16`;
/// verified in `ARD Agent` `FUN_00035ea0`, `FUN_00006fb4`, `FUN_0003d89c`).
///
/// Exact byte offsets:
/// - `+0..+1`: `0x0000`
/// - `+2..+3`: `sessionID` (`UInt16` BE)
/// - `+4..+5`: `backpressureFlag` (`UInt16` BE; `1` if queue lag > 50, else `0`)
/// - `+6..+7`: `clientIndex` (`UInt16` BE)
/// - `+8..+11`: `seq` (`UInt32` BE: ACK = `lastInOrderSeq`, NACK = window top `min(recvSeq, lastInOrderSeq + 32)`)
/// - `+12..+13`: `lastPacketIdx` (`UInt16` BE, `0` in tile mode)
/// - `+14..+15`: `0x0000`
/// - `+16..+17`: `status` (`ANAARQStatus`, `UInt16` BE)
/// - `+18..+21`: `missingBitmask` (`UInt32` BE: bit `d` = `1 << d` represents packet `seq - d` for `0 <= d <= 31`)
public struct ANAARQPacket: Sendable, Equatable {
    public let sessionID: UInt16
    public let backpressure: Bool
    public let clientIndex: UInt16
    public let sequence: UInt32
    public let lastPacketIndex: UInt16
    public let status: ANAARQStatus
    public let missingBitmask: UInt32

    public init(
        sessionID: UInt16,
        backpressure: Bool = false,
        clientIndex: UInt16 = 0,
        sequence: UInt32,
        lastPacketIndex: UInt16 = 0,
        status: ANAARQStatus,
        missingBitmask: UInt32 = 0
    ) {
        self.sessionID = sessionID
        self.backpressure = backpressure
        self.clientIndex = clientIndex
        self.sequence = sequence
        self.lastPacketIndex = lastPacketIndex
        self.status = status
        self.missingBitmask = missingBitmask
    }

    /// Return the exact list of missing packet sequence numbers encoded in `missingBitmask`
    /// (`bit d` = `1 << d` corresponds to `sequence - d` per `FUN_00035ea0` & `FUN_0003d89c`).
    public var missingSequences: [UInt32] {
        guard status == .nack, missingBitmask != 0 else { return [] }
        var missing: [UInt32] = []
        for d in UInt32(0)..<32 {
            if (missingBitmask & (1 << d)) != 0, sequence >= d {
                missing.append(sequence - d)
            }
        }
        return missing.sorted()
    }
}

// MARK: - Unified Mouse & Keyboard Input Events (`0x20`, 40 B / 48 B AES-128-ECB)

/// Classic Mac OS `EventRecord.what` event kinds carried at `+2..+3` of opcode `0x20`
/// (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 2 p. 2-79; `Remote Desktop` `FUN_00062de8`).
public enum ANAEventKind: UInt16, Sendable, Equatable {
    /// Null / mouse move (`0`).
    case nullOrMouseMove = 0
    /// Mouse button pressed (`1`).
    case mouseDown = 1
    /// Mouse button released (`2`).
    case mouseUp = 2
    /// Key pressed (`3`).
    case keyDown = 3
    /// Key released (`4`).
    case keyUp = 4
    /// Auto-repeat key (`5`).
    case autoKey = 5
}

/// Classic Mac OS `EventModifiers` flags (*Inside Macintosh: Macintosh Toolbox Essentials*,
/// Ch. 2 Table 2-2 p. 2-82), converted into the authentic 128-bit `GetKeys()` `ANAKeyMap`
/// on opcode `0x20`.
public struct ANAModifierFlags: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    /// Command (`⌘`) key (`cmdKey = 0x0100`, ADB keycode `0x37`).
    public static let command = ANAModifierFlags(rawValue: 0x0100)
    /// Shift key (`shiftKey = 0x0200`, ADB keycode `0x38`).
    public static let shift = ANAModifierFlags(rawValue: 0x0200)
    /// Caps Lock (`alphaLock = 0x0400`, ADB keycode `0x39`).
    public static let capsLock = ANAModifierFlags(rawValue: 0x0400)
    /// Option (`⌥`) key (`optionKey = 0x0800`, ADB keycode `0x3A`).
    public static let option = ANAModifierFlags(rawValue: 0x0800)
    /// Control (`⌃`) key (`controlKey = 0x1000`, ADB keycode `0x3B`).
    public static let control = ANAModifierFlags(rawValue: 0x1000)
}

/// Classic Macintosh 128-bit `KeyMap` (`16` bytes) as returned by `GetKeys()`
/// (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 2; carried at `+18..+33` of opcode `0x20`).
///
/// Bit `(keyCode & 7)` of byte `(keyCode >> 3)` is `1` when ADB virtual keycode `keyCode` is held.
public struct ANAKeyMap: Sendable, Equatable, Hashable {
    /// Raw 16-byte bitmap (`bytes.count == 16`).
    public var bytes: [UInt8]

    /// Empty `KeyMap` with no keys pressed.
    public init() {
        self.bytes = [UInt8](repeating: 0, count: 16)
    }

    /// Initialize from raw 16 bytes (truncated or zero-padded to 16 bytes).
    public init(bytes: [UInt8]) {
        if bytes.count == 16 {
            self.bytes = bytes
        } else if bytes.count > 16 {
            self.bytes = Array(bytes.prefix(16))
        } else {
            self.bytes = bytes + [UInt8](repeating: 0, count: 16 - bytes.count)
        }
    }

    /// Create a `KeyMap` populated with the ADB keycodes corresponding to `modifiers`
    /// and an optional held `keyCode`.
    public init(modifiers: ANAModifierFlags, pressedKeyCode: UInt8? = nil) {
        self.init()
        if modifiers.contains(.command) { setKey(0x37, down: true) }
        if modifiers.contains(.shift) { setKey(0x38, down: true) }
        if modifiers.contains(.capsLock) { setKey(0x39, down: true) }
        if modifiers.contains(.option) { setKey(0x3A, down: true) }
        if modifiers.contains(.control) { setKey(0x3B, down: true) }
        if let kc = pressedKeyCode { setKey(kc, down: true) }
    }

    /// Set or clear an ADB virtual keycode (`0x00...0x7F`) in the 128-bit bitmap.
    public mutating func setKey(_ adbKeyCode: UInt8, down: Bool) {
        let byteIdx = Int(adbKeyCode >> 3)
        guard byteIdx < 16 else { return }
        let mask = UInt8(1 << (adbKeyCode & 7))
        if down {
            bytes[byteIdx] |= mask
        } else {
            bytes[byteIdx] &= ~mask
        }
    }

    /// Check whether ADB virtual keycode `adbKeyCode` (`0x00...0x7F`) is set.
    public func isKeyDown(_ adbKeyCode: UInt8) -> Bool {
        let byteIdx = Int(adbKeyCode >> 3)
        guard byteIdx < 16 else { return false }
        return (bytes[byteIdx] & (1 << (adbKeyCode & 7))) != 0
    }

    /// Extract modifier flags from the Classic Mac modifier ADB bits (`0x37..0x3B`).
    public var modifiers: ANAModifierFlags {
        var flags: ANAModifierFlags = []
        if isKeyDown(0x37) { flags.insert(.command) }
        if isKeyDown(0x38) { flags.insert(.shift) }
        if isKeyDown(0x39) { flags.insert(.capsLock) }
        if isKeyDown(0x3A) { flags.insert(.option) }
        if isKeyDown(0x3B) { flags.insert(.control) }
        return flags
    }
}

/// Authentic opcode `0x20` unified mouse & keyboard input event
/// (`Remote Desktop` `FUN_00062de8 @ 0x00062de8`, `ARD Agent` `FUN_0001b568 @ 0x0001b568`).
///
/// Wire layout:
/// - `+0..+1`: `0x0000` reserved
/// - `+2..+3`: `what` (`ANAEventKind` `UInt16` BE)
/// - `+4..+7`: `message` (`UInt32` BE; for keys: `0x00020000 | (adbKeyCode << 8) | macRomanChar`)
/// - `+8..+9`: `where.v` (`y: Int16` BE — QuickDraw vertical first!)
/// - `+10..+11`: `where.h` (`x: Int16` BE — QuickDraw horizontal second!)
/// - `+12..+15`: `keyboardType` (`UInt32` BE, Carbon `'kbdt'`, e.g. `40` ANSI)
/// - `+16..+17`: `btnState` (`UInt16` BE: `0x0080` when mouse button UP, `0x0000` when DOWN)
/// - `+18..+33`: `keyMap` (`16` B Classic Mac `GetKeys()` bitmap)
/// - `+34..+37`: `sequence` (`UInt32` BE strictly increasing per-session counter)
/// - `+38..+39`: `controlState` (`UInt16` BE: `1` = controlling inside window, `2` = outside)
/// - `+40..+47`: zero padding **only** when encrypted as 48 B (3 × 16 B AES-128-ECB) for ARD 1.2 DHEX
public struct ANAInputEvent: Sendable, Equatable {
    public let what: ANAEventKind
    public let message: UInt32
    public let location: ANAQuickDrawPoint
    public let keyboardType: UInt32
    public let mouseButtonDown: Bool
    public let keyMap: ANAKeyMap
    public let sequence: UInt32
    public let controlState: UInt16

    public init(
        what: ANAEventKind,
        message: UInt32 = 0,
        location: ANAQuickDrawPoint,
        keyboardType: UInt32 = 40,
        mouseButtonDown: Bool = false,
        keyMap: ANAKeyMap = ANAKeyMap(),
        sequence: UInt32 = 1,
        controlState: UInt16 = 1
    ) {
        self.what = what
        self.message = message
        self.location = location
        self.keyboardType = keyboardType
        self.mouseButtonDown = mouseButtonDown
        self.keyMap = keyMap
        self.sequence = sequence
        self.controlState = controlState
    }

    /// Construct a keyboard event using authentic `(0x02 << 16) | (adbKeyCode << 8) | macRomanChar` encoding.
    public static func key(
        kind: ANAEventKind,
        adbKeyCode: UInt8,
        macRomanChar: UInt8,
        location: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0),
        modifiers: ANAModifierFlags = [],
        sequence: UInt32 = 1
    ) -> ANAInputEvent {
        let msg = UInt32(0x0002_0000) | (UInt32(adbKeyCode) << 8) | UInt32(macRomanChar)
        let keyMap = ANAKeyMap(modifiers: modifiers, pressedKeyCode: kind == .keyUp ? nil : adbKeyCode)
        return ANAInputEvent(
            what: kind,
            message: msg,
            location: location,
            mouseButtonDown: false,
            keyMap: keyMap,
            sequence: sequence,
            controlState: 1
        )
    }

    /// Extract the ADB virtual keycode (`(message >> 8) & 0xFF`) for key events.
    public var adbKeyCode: UInt8 { UInt8((message >> 8) & 0xFF) }
    /// Extract the MacRoman character code (`message & 0xFF`) for key events.
    public var macRomanChar: UInt8 { UInt8(message & 0xFF) }
}

/// High-level mouse action convenience struct translated into authentic `0x20` `ANAInputEvent`s.
public struct ANAMouseEvent: Sendable, Equatable {
    public enum Action: UInt8, Sendable, Equatable {
        case move = 0
        case buttonDown = 1
        case buttonUp = 2
    }

    public let x: UInt16
    public let y: UInt16
    public let action: Action
    public let buttonMask: UInt8
    public let modifiers: ANAModifierFlags

    public init(
        x: UInt16,
        y: UInt16,
        action: Action,
        buttonMask: UInt8 = 0,
        modifiers: ANAModifierFlags = []
    ) {
        self.x = x
        self.y = y
        self.action = action
        self.buttonMask = buttonMask
        self.modifiers = modifiers
    }

    /// Convert to the matching `0x20` `ANAInputEvent` packet.
    public func toInputEvent(sequence: UInt32) -> ANAInputEvent {
        let what: ANAEventKind
        let isDown: Bool
        switch action {
        case .move: (what, isDown) = (.nullOrMouseMove, (buttonMask & 0x01) != 0)
        case .buttonDown: (what, isDown) = (.mouseDown, true)
        case .buttonUp: (what, isDown) = (.mouseUp, false)
        }
        return ANAInputEvent(
            what: what,
            location: ANAQuickDrawPoint(x: Int16(clamping: Int(x)), y: Int16(clamping: Int(y))),
            mouseButtonDown: isDown,
            keyMap: ANAKeyMap(modifiers: modifiers),
            sequence: sequence
        )
    }
}

/// High-level Classic Mac ADB keyboard event convenience struct translated into authentic `0x20` `ANAInputEvent`s
/// (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 2 Fig. 2-10 pp. 2-43–2-44).
public struct ANAKeyEvent: Sendable, Equatable {
    public enum Action: UInt8, Sendable, Equatable {
        case keyDown = 1
        case keyUp = 2
        case autoKey = 3
    }

    /// Standard Classic Mac ADB virtual key codes (*Inside Macintosh*, Fig. 2-10).
    public enum ADBKeyCode {
        public static let returnKey: UInt8 = 0x24
        public static let tab: UInt8 = 0x30
        public static let space: UInt8 = 0x31
        public static let delete: UInt8 = 0x33
        public static let escape: UInt8 = 0x35
        public static let command: UInt8 = 0x37
        public static let shift: UInt8 = 0x38
        public static let capsLock: UInt8 = 0x39
        public static let option: UInt8 = 0x3A
        public static let control: UInt8 = 0x3B
        public static let leftArrow: UInt8 = 0x7B
        public static let rightArrow: UInt8 = 0x7C
        public static let downArrow: UInt8 = 0x7D
        public static let upArrow: UInt8 = 0x7E
    }

    public let virtualKeyCode: UInt8
    public let macRomanChar: UInt8
    public let action: Action
    public let modifiers: ANAModifierFlags

    public init(
        virtualKeyCode: UInt8,
        macRomanChar: UInt8,
        action: Action = .keyDown,
        modifiers: ANAModifierFlags = []
    ) {
        self.virtualKeyCode = virtualKeyCode
        self.macRomanChar = macRomanChar
        self.action = action
        self.modifiers = modifiers
    }

    /// Convert to an authentic `0x20` `ANAInputEvent`.
    public func toInputEvent(location: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0), sequence: UInt32) -> ANAInputEvent {
        let kind: ANAEventKind = {
            switch action {
            case .keyDown: return .keyDown
            case .keyUp: return .keyUp
            case .autoKey: return .autoKey
            }
        }()
        return ANAInputEvent.key(
            kind: kind,
            adbKeyCode: virtualKeyCode,
            macRomanChar: macRomanChar,
            location: location,
            modifiers: modifiers,
            sequence: sequence
        )
    }

    /// Map a printable US-ANSI ASCII character byte to its Classic Mac ADB virtual keycode
    /// (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 2 Fig. 2-10).
    public static func adbKeyCode(forASCII byte: UInt8) -> UInt8 {
        let lower: UInt8 = (byte >= 0x41 && byte <= 0x5A) ? (byte + 32) : byte
        switch lower {
        case UInt8(ascii: "a"): return 0x00
        case UInt8(ascii: "s"): return 0x01
        case UInt8(ascii: "d"): return 0x02
        case UInt8(ascii: "f"): return 0x03
        case UInt8(ascii: "h"): return 0x04
        case UInt8(ascii: "g"): return 0x05
        case UInt8(ascii: "z"): return 0x06
        case UInt8(ascii: "x"): return 0x07
        case UInt8(ascii: "c"): return 0x08
        case UInt8(ascii: "v"): return 0x09
        case UInt8(ascii: "b"): return 0x0B
        case UInt8(ascii: "q"): return 0x0C
        case UInt8(ascii: "w"): return 0x0D
        case UInt8(ascii: "e"): return 0x0E
        case UInt8(ascii: "r"): return 0x0F
        case UInt8(ascii: "y"): return 0x10
        case UInt8(ascii: "t"): return 0x11
        case UInt8(ascii: "1"), UInt8(ascii: "!"): return 0x12
        case UInt8(ascii: "2"), UInt8(ascii: "@"): return 0x13
        case UInt8(ascii: "3"), UInt8(ascii: "#"): return 0x14
        case UInt8(ascii: "4"), UInt8(ascii: "$"): return 0x15
        case UInt8(ascii: "6"), UInt8(ascii: "^"): return 0x16
        case UInt8(ascii: "5"), UInt8(ascii: "%"): return 0x17
        case UInt8(ascii: "="), UInt8(ascii: "+"): return 0x18
        case UInt8(ascii: "9"), UInt8(ascii: "("): return 0x19
        case UInt8(ascii: "7"), UInt8(ascii: "&"): return 0x1A
        case UInt8(ascii: "-"), UInt8(ascii: "_"): return 0x1B
        case UInt8(ascii: "8"), UInt8(ascii: "*"): return 0x1C
        case UInt8(ascii: "0"), UInt8(ascii: ")"): return 0x1D
        case UInt8(ascii: "]"), UInt8(ascii: "}"): return 0x1E
        case UInt8(ascii: "o"): return 0x1F
        case UInt8(ascii: "u"): return 0x20
        case UInt8(ascii: "["), UInt8(ascii: "{"): return 0x21
        case UInt8(ascii: "i"): return 0x22
        case UInt8(ascii: "p"): return 0x23
        case 0x0D, 0x0A: return ADBKeyCode.returnKey
        case UInt8(ascii: "l"): return 0x25
        case UInt8(ascii: "j"): return 0x26
        case UInt8(ascii: "'"), UInt8(ascii: "\""): return 0x27
        case UInt8(ascii: "k"): return 0x28
        case UInt8(ascii: ";"), UInt8(ascii: ":"): return 0x29
        case UInt8(ascii: "\\"), UInt8(ascii: "|"): return 0x2A
        case UInt8(ascii: ","), UInt8(ascii: "<"): return 0x2B
        case UInt8(ascii: "/"), UInt8(ascii: "?"): return 0x2C
        case UInt8(ascii: "n"): return 0x2D
        case UInt8(ascii: "m"): return 0x2E
        case UInt8(ascii: "."), UInt8(ascii: ">"): return 0x2F
        case 0x09: return ADBKeyCode.tab
        case 0x20: return ADBKeyCode.space
        case UInt8(ascii: "`"), UInt8(ascii: "~"): return 0x32
        case 0x08, 0x7F: return ADBKeyCode.delete
        case 0x1B: return ADBKeyCode.escape
        default: return 0x00
        }
    }
}

// MARK: - File Copy / Transfer Wire Models (`0x29`, `0x28`, `0x0F`, `0x2A`, `0x02`, `0x2B`)

/// Authentic `'TRAN'` file-transfer data/metadata block header for opcode `0x0F`
/// (`22` bytes = `0x16` header + payload; `ARD Agent` `FUN_000350ac`, `Handler_0x0f @ 0x0002ca24`).
public struct ANAFileTransferBlock: Sendable, Equatable {
    /// Subcommand (`2`=data, `3`=start/reset window, `4`=file/folder metadata, `5`=end file, `6`=NOP, `7`=fork data, `100`=space pre-check).
    public let subcommand: UInt16
    /// Transfer session identifier (`+2..+3`).
    public let sessionID: UInt16
    /// Optional checksum (`+4..+5`, `0` if disabled).
    public let checksum: UInt16
    /// End-of-file / block flag (`+6..+7`: `0x0087` normal, `0x00FF` last/EOF).
    public let flags: UInt16
    /// Absolute block sequence number (`+8..+11`, `Int32` BE).
    public let blockSequence: Int32
    /// ARQ window / transaction ID (`+12..+15`, `Int32` BE).
    public let windowID: Int32
    /// Packet index inside the current window (`+16..+17`, `0..31`).
    public let packetIndex: UInt16
    /// Maximum packet index in the current window (`+18..+19`).
    public let maxPacketIndex: UInt16
    /// Fork selector (`+20..+21`: `1` = resource fork, `2` = data fork).
    public let forkType: UInt16
    /// Payload bytes (`+22..`, up to `512` B DDP or `1400` B UDP).
    public let payload: Data

    public init(
        subcommand: UInt16,
        sessionID: UInt16,
        checksum: UInt16 = 0,
        flags: UInt16 = 0x0087,
        blockSequence: Int32,
        windowID: Int32,
        packetIndex: UInt16,
        maxPacketIndex: UInt16,
        forkType: UInt16 = 2,
        payload: Data = Data()
    ) {
        self.subcommand = subcommand
        self.sessionID = sessionID
        self.checksum = checksum
        self.flags = flags
        self.blockSequence = blockSequence
        self.windowID = windowID
        self.packetIndex = packetIndex
        self.maxPacketIndex = maxPacketIndex
        self.forkType = forkType
        self.payload = payload
    }
}

/// Authentic opcode `0x02` File Transfer ACK / NACK (`28` B) or Init Status (`34` B)
/// (`ARD Agent` `FUN_000363f8`, `FUN_000360d0`).
public struct ANAFileTransferAck: Sendable, Equatable {
    /// Subcommand (`0x003D` = 28 B ACK/NACK, `0x003E` = 34 B Init status).
    public let subcommand: UInt16
    public let sessionID: UInt16
    public let clientIndex: UInt16
    public let windowID: Int32
    /// ARQ status (`0x10`=ACK, `0x11`=Wait, `0x12`=NACK, `0x20`=Error).
    public let status: ANAARQStatus
    public let errorCode: Int16
    /// 32-bit missing-packet bitmask (`1 << idx`).
    public let missingBitmask: UInt32

    public init(
        subcommand: UInt16 = 0x003D,
        sessionID: UInt16,
        clientIndex: UInt16 = 0,
        windowID: Int32,
        status: ANAARQStatus = .ack,
        errorCode: Int16 = 0,
        missingBitmask: UInt32 = 0
    ) {
        self.subcommand = subcommand
        self.sessionID = sessionID
        self.clientIndex = clientIndex
        self.windowID = windowID
        self.status = status
        self.errorCode = errorCode
        self.missingBitmask = missingBitmask
    }
}

/// Authentic opcode `0x29` Copy Items / Package Install control packet (`506` bytes = `0x1FA`;
/// `ARD Agent` `Handler_0x29 @ 0x000347a4`, requires `naprivs & 0x80000004`).
public struct ANAFileCopyControl: Sendable, Equatable {
    public let chunkSequence: UInt16
    public let subcommand: UInt16
    public let targetCount: UInt16
    public let startIndex: UInt16
    public let endIndex: UInt16
    public let isLastChunk: Bool
    public let destinationPath: String
    public let targets: [ANANetAddress]

    public init(
        chunkSequence: UInt16 = 1,
        subcommand: UInt16,
        targetCount: UInt16 = 0,
        startIndex: UInt16 = 0,
        endIndex: UInt16 = 0,
        isLastChunk: Bool = true,
        destinationPath: String = "",
        targets: [ANANetAddress] = []
    ) {
        self.chunkSequence = chunkSequence
        self.subcommand = subcommand
        self.targetCount = targetCount
        self.startIndex = startIndex
        self.endIndex = endIndex
        self.isLastChunk = isLastChunk
        self.destinationPath = destinationPath
        self.targets = targets
    }
}

/// Authentic opcode `0x2B` File Copy / Install Progress (`572` B = `0x23C`) or Conflict (`124` B = `0x7C`)
/// (`ARD Agent` `FUN_00034228`, `FUN_00017a10`).
public struct ANAFileCopyProgress: Sendable, Equatable {
    /// `1` = progress update, `3` = conflict notification.
    public let kind: UInt16
    public let errorCode: Int16
    public let currentFileName: String
    public let itemCount: UInt32
    public let bytesCopied: UInt32

    public init(
        kind: UInt16 = 1,
        errorCode: Int16 = 0,
        currentFileName: String = "",
        itemCount: UInt32 = 0,
        bytesCopied: UInt32 = 0
    ) {
        self.kind = kind
        self.errorCode = errorCode
        self.currentFileName = currentFileName
        self.itemCount = itemCount
        self.bytesCopied = bytesCopied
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

    // MARK: - Authentication Handshake (`0x7D01` & `0x7D00`)

    /// Encode a `0x7D01` authentication challenge request for any tier
    /// (`Remote Desktop` `FUN_0000b08c @ 0x0000b08c`).
    public static func encodeAuthChallengeRequest(_ request: ANAAuthChallengeRequest) -> Data {
        switch request {
        case .dhex:
            // Tier 1 ARD 1.2: 24 B = [0x01, 0x2D] + "DHEX" + 18 zero bytes.
            var out = Data(repeating: 0, count: 24)
            out[0] = 0x01
            out[1] = 0x2D
            out.replaceSubrange(2..<6, with: ANAConstants.dhexTag)
            return out

        case .ard10(let username):
            // Tier 2 ARD 1.0: 34 B = [0x00, 0x6E] + 32 B null-padded C-string username.
            var out = Data(repeating: 0, count: 34)
            out[0] = 0x00
            out[1] = 0x6E
            writeCString(username, into: &out, at: 2, maxLength: 32)
            return out

        case .classic:
            // Tier 3/4 Classic ANA 3.x/4.0 & Classic ARD: 2 B = [0x00, 0x01].
            return Data([0x00, 0x01])
        }
    }

    /// Decode a `0x7D01` authentication challenge request payload.
    public static func decodeAuthChallengeRequest(_ payload: Data) throws -> ANAAuthChallengeRequest {
        guard payload.count >= 2 else {
            throw ANAWireError.truncatedData(expected: 2, available: payload.count)
        }
        let ver = readBE16(payload, at: 0)
        switch ver {
        case 0x012D:
            guard payload.count == 24 else {
                throw ANAWireError.truncatedData(expected: 24, available: payload.count)
            }
            return .dhex
        case 0x006E:
            guard payload.count >= 34 else {
                throw ANAWireError.truncatedData(expected: 34, available: payload.count)
            }
            let user = readCString(payload, at: 2, maxLength: 32)
            return .ard10(username: user)
        case 0x0001:
            return .classic
        default:
            throw ANAWireError.invalidField("Unsupported 0x7D01 auth version 0x\(String(ver, radix: 16))")
        }
    }

    /// Encode a `0x7D01` reply body (to be wrapped inside `0x0000` with `echoedOpcode = 0x7D01`).
    public static func encodeAuthChallengeReply(_ reply: ANAAuthChallengeReply) -> Data {
        switch reply {
        case .dhex(let generator, let serverPub):
            // 88 B body: [0x0000] + [g: BE32] + [Mb: 64 B] + [18 zero bytes].
            var out = Data(repeating: 0, count: 88)
            writeBE32(&out, at: 2, generator)
            let pubBytes = [UInt8](serverPub.prefix(64))
            let padLeft = 64 - pubBytes.count
            for i in 0..<pubBytes.count {
                out[6 + padLeft + i] = pubBytes[i]
            }
            return out

        case .ard10(let salt, let challenge):
            // 12 B body: [0x006E] + [salt: 2 B] + [challenge: 8 B].
            var out = Data(repeating: 0, count: 12)
            out[0] = 0x00
            out[1] = 0x6E
            if salt.count >= 1 { out[2] = salt[0] }
            if salt.count >= 2 { out[3] = salt[1] }
            let chBytes = [UInt8](challenge.prefix(8))
            for i in 0..<chBytes.count {
                out[4 + i] = chBytes[i]
            }
            return out

        case .classic(let version, let challenge):
            // 6 B body: [version: BE16 (100 or 1)] + [challenge: BE32].
            var out = Data(capacity: 6)
            appendBE16(&out, version)
            appendBE32(&out, challenge)
            return out

        case .error(let status):
            var out = Data(capacity: 2)
            appendBE16(&out, UInt16(bitPattern: status.rawValue))
            return out
        }
    }

    /// Decode a `0x7D01` reply body (after stripping the 2-byte `echoedOpcode` from `0x0000`).
    public static func decodeAuthChallengeReply(_ body: Data, requested: ANAAuthChallengeRequest) throws -> ANAAuthChallengeReply {
        guard body.count >= 2 else {
            throw ANAWireError.truncatedData(expected: 2, available: body.count)
        }
        let firstWord = readBE16(body, at: 0)
        let signedFirst = Int16(bitPattern: firstWord)
        if body.count == 2 || signedFirst < 0 {
            return .error(ANAStatusCode(rawValue: signedFirst))
        }

        switch requested {
        case .dhex:
            guard body.count >= 70 else {
                throw ANAWireError.truncatedData(expected: 70, available: body.count)
            }
            guard firstWord == 0 else {
                return .error(ANAStatusCode(rawValue: signedFirst))
            }
            let g = readBE32(body, at: 2)
            let pub = Data(body[(body.startIndex + 6)..<(body.startIndex + 70)])
            return .dhex(generator: g, serverPublicKey: pub)

        case .ard10:
            guard body.count >= 12 else {
                throw ANAWireError.truncatedData(expected: 12, available: body.count)
            }
            guard firstWord == 0x006E else {
                return .error(ANAStatusCode(rawValue: signedFirst))
            }
            let salt = [body[body.startIndex + 2], body[body.startIndex + 3]]
            let ch = Data(body[(body.startIndex + 4)..<(body.startIndex + 12)])
            return .ard10(salt: salt, challenge: ch)

        case .classic:
            guard body.count >= 6 else {
                throw ANAWireError.truncatedData(expected: 6, available: body.count)
            }
            guard firstWord == 100 || firstWord == 1 else {
                return .error(ANAStatusCode(rawValue: signedFirst))
            }
            let challenge = readBE32(body, at: 2)
            return .classic(version: firstWord, challenge: challenge)
        }
    }

    /// Build the 128-byte plaintext credential block (`username[64] || password[64]`, null-padded)
    /// and encrypt it in AES-128-ECB (8 × 16-byte blocks) for ARD 1.2 `0x7D00` (`FUN_0000b08c`).
    public static func encryptDHEXCredentials(
        username: String,
        password: String,
        cipher: ANACrypto.AES128ECB
    ) throws -> Data {
        var plain = Data(repeating: 0, count: 128)
        writeCString(username, into: &plain, at: 0, maxLength: 64)
        writeCString(password, into: &plain, at: 64, maxLength: 64)
        guard let encrypted = cipher.encryptECB(plain) else {
            throw ANAWireError.cryptoError("AES-128-ECB encryption of DHEX credentials failed")
        }
        return encrypted
    }

    /// Decrypt the 128-byte AES-128-ECB credential block from an ARD 1.2 `0x7D00` login request
    /// (`ARD Agent` `FUN_0000584c`, `FUN_000449d4`).
    public static func decryptDHEXCredentials(
        _ encrypted: Data,
        cipher: ANACrypto.AES128ECB
    ) throws -> (username: String, password: String) {
        guard encrypted.count == 128 else {
            throw ANAWireError.truncatedData(expected: 128, available: encrypted.count)
        }
        guard let plain = cipher.decryptECB(encrypted) else {
            throw ANAWireError.cryptoError("AES-128-ECB decryption of DHEX credentials failed")
        }
        let user = readCString(plain, at: 0, maxLength: 64)
        let pass = readCString(plain, at: 64, maxLength: 64)
        return (user, pass)
    }

    /// Encode a `0x7D00` login request across all 4 authentication tiers
    /// (`Remote Desktop` `FUN_0000b08c`, `PROC_600.bin` `FUN_10001888`).
    public static func encodeAuthLoginRequest(_ request: ANAAuthLoginRequest) -> Data {
        switch request {
        case .dhex(let clientPub, let encCreds, let adminName):
            // 226 B (`0xE2`): [0..63] Ma, [64..65] 0, [66..193] 128 B AES-128-ECB, [194..225] Str31 adminName.
            var out = Data(repeating: 0, count: 226)
            let pub = [UInt8](clientPub.prefix(64))
            let pad = 64 - pub.count
            for i in 0..<pub.count { out[pad + i] = pub[i] }
            let credBytes = [UInt8](encCreds.prefix(128))
            for i in 0..<credBytes.count { out[66 + i] = credBytes[i] }
            writePascalStr31(adminName, into: &out, at: 194)
            return out

        case .ard10(let username, let sha1Digest, let adminName, let atAddr, let ipAddr):
            // 100 B (`0x64`): [0..31] Str31 user, [32..51] 20 B SHA-1, [52..83] Str31 admin, [84..87] AT, [88..91] IP, [92..99] 0.
            var out = Data(repeating: 0, count: 100)
            writePascalStr31(username, into: &out, at: 0)
            let digestBytes = [UInt8](sha1Digest.prefix(20))
            for i in 0..<digestBytes.count { out[32 + i] = digestBytes[i] }
            writePascalStr31(adminName, into: &out, at: 52)
            writeBE32(&out, at: 84, atAddr)
            writeBE32(&out, at: 88, ipAddr)
            return out

        case .classic(let candidates, let adminName, let atAddr, let ipAddr, let hasMike):
            // 68 B (`0x44`) with "Mike" trailer for v100, or 64 B (`0x40`) for ANA 3.x v1.
            var out = Data(repeating: 0, count: hasMike ? 68 : 64)
            for i in 0..<min(4, candidates.count) {
                writeBE32(&out, at: i * 4, candidates[i])
            }
            writePascalStr31(adminName, into: &out, at: 16)
            writeBE32(&out, at: 48, atAddr)
            writeBE32(&out, at: 52, ipAddr)
            if hasMike {
                out.replaceSubrange(64..<68, with: ANAConstants.classicV100Trailer)
            }
            return out
        }
    }

    /// Decode a `0x7D00` login request payload (distinguished unambiguously by exact length:
    /// `226` B = DHEX, `100` B = ARD 1.0, `68` B = Classic v100 + `"Mike"`, `64` B = Classic v1).
    public static func decodeAuthLoginRequest(_ payload: Data) throws -> ANAAuthLoginRequest {
        switch payload.count {
        case 226:
            let ma = Data(payload[payload.startIndex..<(payload.startIndex + 64)])
            let enc = Data(payload[(payload.startIndex + 66)..<(payload.startIndex + 194)])
            let admin = readPascalStr31(payload, at: 194)
            return .dhex(clientPublicKey: ma, encryptedCredentials: enc, adminName: admin)

        case 100:
            let user = readPascalStr31(payload, at: 0)
            let sha = Data(payload[(payload.startIndex + 32)..<(payload.startIndex + 52)])
            let admin = readPascalStr31(payload, at: 52)
            let atAddr = readBE32(payload, at: 84)
            let ipAddr = readBE32(payload, at: 88)
            return .ard10(username: user, sha1Digest: sha, adminName: admin, adminAppleTalk: atAddr, adminIPv4: ipAddr)

        case 64, 68:
            var candidates: [UInt32] = []
            for i in 0..<4 {
                candidates.append(readBE32(payload, at: i * 4))
            }
            let admin = readPascalStr31(payload, at: 16)
            let atAddr = readBE32(payload, at: 48)
            let ipAddr = readBE32(payload, at: 52)
            let hasMike = payload.count == 68
                && Data(payload[(payload.startIndex + 64)..<(payload.startIndex + 68)]) == ANAConstants.classicV100Trailer
            return .classic(
                candidateHashes: candidates,
                adminName: admin,
                adminAppleTalk: atAddr,
                adminIPv4: ipAddr,
                hasMikeTrailer: hasMike
            )

        default:
            throw ANAWireError.invalidField("Unexpected 0x7D00 login payload length \(payload.count)")
        }
    }

    /// Encode the 56-byte (`0x38`) `0x7D00` login reply body (`ARD Agent @ 0x0000584c`, `PROC_600.bin @ 0x10001888`).
    public static func encodeLoginReply(_ reply: ANALoginReply) -> Data {
        var out = Data(repeating: 0, count: 56)
        writeBE16(&out, at: 0, UInt16(bitPattern: reply.status.rawValue))
        writeBE32(&out, at: 2, reply.matchedAuthHash)
        writeBE16(&out, at: 6, reply.appleTalkAddress.network)
        out[8] = reply.appleTalkAddress.node
        out[9] = reply.appleTalkAddress.socket
        writeBE32(&out, at: 10, reply.ipv4Address)
        for i in 0..<min(6, reply.macAddress.count) {
            out[14 + i] = reply.macAddress[i]
        }
        writePascalStr31(reply.zoneName, into: &out, at: 22)
        writeBE16(&out, at: 54, reply.capabilityFlags)
        return out
    }

    /// Decode the 56-byte (`0x38`) `0x7D00` login reply body (or 2-byte error status).
    public static func decodeLoginReply(_ body: Data) throws -> ANALoginReply {
        guard body.count >= 2 else {
            throw ANAWireError.truncatedData(expected: 2, available: body.count)
        }
        let status = ANAStatusCode(rawValue: Int16(bitPattern: readBE16(body, at: 0)))
        if body.count < 56 {
            return ANALoginReply(status: status)
        }
        let matched = readBE32(body, at: 2)
        let atNet = readBE16(body, at: 6)
        let atNode = body[body.startIndex + 8]
        let atSock = body[body.startIndex + 9]
        let ipv4 = readBE32(body, at: 10)
        let mac = Array(body[(body.startIndex + 14)..<(body.startIndex + 20)])
        let zone = readPascalStr31(body, at: 22)
        let caps = readBE16(body, at: 54)
        return ANALoginReply(
            status: status,
            matchedAuthHash: matched,
            appleTalkAddress: AppleTalkAddress(network: atNet, node: atNode, socket: atSock),
            ipv4Address: ipv4,
            macAddress: mac,
            zoneName: zone,
            capabilityFlags: caps
        )
    }

    // MARK: - Discovery (`0x15` → `0x06`) & Workstation Status (`0x14` → `0x01`)

    /// Encode opcode `0x15` subnet discovery probe (`1` byte: `1` = backoff broadcast, `2` = direct immediate).
    public static func encodeDiscoveryProbe(immediate: Bool = true) -> Data {
        Data([immediate ? 0x02 : 0x01])
    }

    /// Encode opcode `0x06` IP Discovery Poll reply (`42` bytes = `0x2A`; `ARD Agent` `FUN_0000e7a8`).
    public static func encodeDiscoveryReply(_ reply: ANADiscoveryReply) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.discoveryReplySize)
        writeBE16(&out, at: 0, reply.versionTag)
        writeBE32(&out, at: 2, reply.ipv4Address)
        writeBE32(&out, at: 6, reply.subnetMask)
        writePascalStr31(reply.computerName, into: &out, at: 10)
        return out
    }

    /// Decode opcode `0x06` IP Discovery Poll reply (`42` bytes = `0x2A`).
    public static func decodeDiscoveryReply(_ payload: Data) throws -> ANADiscoveryReply {
        guard payload.count >= ANAConstants.discoveryReplySize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.discoveryReplySize, available: payload.count)
        }
        return ANADiscoveryReply(
            versionTag: readBE16(payload, at: 0),
            ipv4Address: readBE32(payload, at: 2),
            subnetMask: readBE32(payload, at: 6),
            computerName: readPascalStr31(payload, at: 10)
        )
    }

    /// Encode opcode `0x14` workstation status poll (`1` byte priority `1..3`, default `3` = force reply).
    public static func encodeStatusPoll(priority: UInt8 = 3) -> Data {
        Data([max(1, min(3, priority))])
    }

    /// Encode opcode `0x01` Workstation Status Beacon (`226` bytes = `0xE2`; `ARD Agent` `FUN_000072fc`).
    public static func encodeWorkstationStatus(_ status: ANAWorkstationStatus) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.statusReplySize)
        writeBE16(&out, at: 0, status.structVersion)
        writeBE16(&out, at: 34, 0x0001)
        writeBE16(&out, at: 36, status.activity.rawValue)
        writePascalStr31(status.frontmostApplication, into: &out, at: 40)
        writeBE32(&out, at: 72, status.frontmostCreator)
        out[76] = status.attentionRequested ? 1 : 0
        out[77] = status.isBusy ? 1 : 0
        writeBE16(&out, at: 78, UInt16(bitPattern: status.lastError))
        out.replaceSubrange(80..<90, with: status.activePeer.encode())
        writePascalStr31(status.currentUser, into: &out, at: 90)
        writePascalStr31(status.computerName, into: &out, at: 122)
        writePascalStr31(status.zoneName, into: &out, at: 154)
        writeBE32(&out, at: 186, status.privileges.rawValue)
        out[190] = 0x01
        out[191] = status.statusFlags
        out.replaceSubrange(196..<206, with: status.adminAddress.encode())
        writeBE32(&out, at: 206, status.idleTicks)
        writeBE32(&out, at: 210, status.clientVersion)
        for i in 0..<min(6, status.macAddress.count) {
            out[216 + i] = status.macAddress[i]
        }
        writeBE32(&out, at: 222, status.osVersionBCD)
        return out
    }

    /// Decode opcode `0x01` Workstation Status Beacon (`222` bytes on Classic ANA 4.0.x `structVersion = 0x002C`,
    /// or `226` bytes = `0xE2` on Mac OS X ARD 1.0–1.2 `structVersion = 0x002E`).
    public static func decodeWorkstationStatus(_ payload: Data) throws -> ANAWorkstationStatus {
        guard payload.count >= ANAConstants.classicStatusReplySize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.classicStatusReplySize, available: payload.count)
        }
        let b = payload.startIndex
        return ANAWorkstationStatus(
            structVersion: readBE16(payload, at: 0),
            activity: ANAMachineActivity(rawValue: readBE16(payload, at: 36)),
            frontmostApplication: readPascalStr31(payload, at: 40),
            frontmostCreator: readBE32(payload, at: 72),
            attentionRequested: payload[b + 76] != 0,
            isBusy: payload[b + 77] != 0,
            lastError: Int16(bitPattern: readBE16(payload, at: 78)),
            activePeer: (try? ANANetAddress.decode(from: payload, at: 80)) ?? .empty,
            currentUser: readPascalStr31(payload, at: 90),
            computerName: readPascalStr31(payload, at: 122),
            zoneName: readPascalStr31(payload, at: 154),
            privileges: ANAPrivileges(rawValue: readBE32(payload, at: 186)),
            statusFlags: payload[b + 191],
            adminAddress: (try? ANANetAddress.decode(from: payload, at: 196)) ?? .empty,
            idleTicks: readBE32(payload, at: 206),
            clientVersion: readBE32(payload, at: 210),
            macAddress: Array(payload[(b + 216)..<(b + 222)]),
            osVersionBCD: payload.count >= ANAConstants.statusReplySize ? readBE32(payload, at: 222) : 0
        )
    }

    // MARK: - Admin Opcodes (`0x1E`, `0x1F`, `0x3D`, `0x16`, `0x26`, `0x41`, `0x42`, `0x0C`, `0x12`, `0x2D`, `0x1388`)

    /// Encode opcode `0x1E` Send Message payload (`320` bytes; layout in ``ANAMessageRequest``).
    ///
    /// - Throws: ``ANAWireError/invalidField(_:)`` if the text does not fit its `Str255`.
    public static func encodeSendMessage(_ request: ANAMessageRequest) throws -> Data {
        // Mac text uses CR for line breaks.
        let text = request.body.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        let body = MacRomanCodec.encodeWithReplacement(text)
        guard body.count <= ANAMessageRequest.maxBodyLength else {
            throw ANAWireError.invalidField(
                "The message is \(body.count) characters long. Network Assistant allows \(ANAMessageRequest.maxBodyLength)."
            )
        }
        var out = Data(repeating: 0, count: ANAConstants.sendMessagePacketSize)
        writePascalStr31(request.senderUserName, into: &out, at: 0)
        writePascalStr31(request.senderComputerName, into: &out, at: 32)
        out[64] = UInt8(body.count)
        out.replaceSubrange(65..<(65 + body.count), with: body)
        return out
    }

    /// Decode opcode `0x1E` Send Message payload (layout in ``ANAMessageRequest``).
    public static func decodeSendMessage(_ payload: Data) throws -> ANAMessageRequest {
        guard payload.count >= ANAConstants.sendMessagePacketSize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.sendMessagePacketSize, available: payload.count)
        }
        let start = payload.startIndex + 65
        let body = payload[start..<(start + Int(payload[start - 1]))]
        return ANAMessageRequest(
            senderUserName: readPascalStr31(payload, at: 0),
            senderComputerName: readPascalStr31(payload, at: 32),
            body: MacRomanCodec.decode(Data(body)) ?? ""
        )
    }

    /// Encode opcode `0x1F` Lock / Unlock Curtain Screen (`0x242` = `578` bytes).
    ///
    /// Wire layout verified directly from Classic Mac OS `Network Assistant Startup` v4.0.3
    /// (`INIT 26` `Handler_0x1f @ 0x23ac` and curtain display loop `@ 0x14c0..0x1518`):
    /// - `+0x000`: `0x01` (lock) or `0x00` (unlock) (`tst.b (a0)` at `0x2424`)
    /// - `+0x001`: `0x00` struct alignment padding byte (critical: omitting this byte shifts the
    ///   curtain text left by 1 byte so the first character is misinterpreted as the `Str255` length
    ///   byte at `+0x002` and truncated/corrupted with trailing receive-buffer garbage!)
    /// - `+0x002..+0x101` (`256` B): Pascal `Str255` main/suffix text (`move.b (0x2,A0),D4b`, `lea (0x3,A0),A0`)
    /// - `+0x102..+0x201` (`256` B): Pascal `Str255` prefix text (`move.b (0x102,A0),D3b`, `lea (0x103,A0),A0`)
    /// - `+0x202..+0x241` (`64` B): Pascal `Str63` PICT filename (`pea (0x202,A0)`)
    ///
    /// Zero-filling the full 578-byte struct ensures `INIT 26` never reads stale bytes from
    /// `+0x102` or `+0x202` in its reused DDP/UDP receive buffer.
    public static func encodeLockScreen(_ request: ANAScreenLockRequest) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.lockScreenPacketSize)
        out[0] = request.locked ? 0x01 : 0x00
        out[1] = 0x00 // 68k/PPC 2-byte alignment pad before Str255 at +0x002

        guard request.locked else {
            return out
        }

        // INIT 26 @ 0x14c6..0x14fc copies the prefix Str255 at +0x102 first (len D3), then appends
        // the Str255 at +0x002 (len D4). For messages <= 255 bytes we place the entire message at
        // +0x002 (leaving +0x102 empty); for 256..510 bytes we place the first 255 bytes at +0x102
        // and the remainder at +0x002 so the concatenated curtain displays in exact order.
        let encoded = Array(MacRomanCodec.encodeWithReplacement(request.curtainMessage).prefix(510))
        if encoded.count <= 255 {
            out[0x002] = UInt8(encoded.count)
            for (idx, byte) in encoded.enumerated() {
                out[0x003 + idx] = byte
            }
        } else {
            let prefixSlice = encoded.prefix(255)
            let suffixSlice = encoded.dropFirst(255)
            out[0x102] = UInt8(prefixSlice.count)
            for (idx, byte) in prefixSlice.enumerated() {
                out[0x103 + idx] = byte
            }
            out[0x002] = UInt8(suffixSlice.count)
            for (idx, byte) in suffixSlice.enumerated() {
                out[0x003 + idx] = byte
            }
        }

        // Optional Preferences-folder PICT filename (Str63 at +0x202..+0x241).
        let pictBytes = Array(MacRomanCodec.encodeWithReplacement(request.pictureName).prefix(63))
        if !pictBytes.isEmpty {
            out[0x202] = UInt8(pictBytes.count)
            for (idx, byte) in pictBytes.enumerated() {
                out[0x203 + idx] = byte
            }
        }
        return out
    }

    /// Decode opcode `0x1F` Lock / Unlock Curtain Screen payload (`0x242` = `578` bytes).
    ///
    /// Reconstructs the display message in the exact concatenation order performed by Classic
    /// `Network Assistant Startup` v4.0.3 (`INIT 26 @ 0x14c0..0x1518`): `Str255(+0x102) + Str255(+0x002)`,
    /// plus optional `Str63(+0x202)` PICT filename.
    public static func decodeLockScreen(_ payload: Data) throws -> ANAScreenLockRequest {
        guard !payload.isEmpty else {
            throw ANAWireError.truncatedData(expected: 1, available: 0)
        }
        let b = payload.startIndex
        let locked = payload[b] != 0
        guard locked else {
            return ANAScreenLockRequest(locked: false, curtainMessage: "", pictureName: "")
        }

        // Read optional prefix Str255 at +0x102 (copied first by INIT 26 @ 0x14d8..0x14e6).
        var prefixText = ""
        if payload.count > 0x102 {
            let pLen = Int(payload[b + 0x102])
            if 0x103 + pLen <= payload.count && pLen > 0 {
                prefixText = MacRomanCodec.decode(Data(payload[(b + 0x103)..<(b + 0x103 + pLen)])) ?? ""
            }
        }

        // Read primary/suffix Str255 at +0x002 (copied second by INIT 26 @ 0x14ec..0x14fa).
        var mainText = ""
        if payload.count > 0x002 {
            let mLen = Int(payload[b + 0x002])
            if 0x003 + mLen <= payload.count && mLen > 0 {
                mainText = MacRomanCodec.decode(Data(payload[(b + 0x003)..<(b + 0x003 + mLen)])) ?? ""
            }
        }

        // Read optional Str63 PICT filename at +0x202 (`INIT 26 @ 0x1506`).
        var pictName = ""
        if payload.count > 0x202 {
            let picLen = Int(payload[b + 0x202])
            if 0x203 + picLen <= payload.count && picLen > 0 {
                pictName = MacRomanCodec.decode(Data(payload[(b + 0x203)..<(b + 0x203 + picLen)])) ?? ""
            }
        }

        return ANAScreenLockRequest(locked: true, curtainMessage: prefixText + mainText, pictureName: pictName)
    }

    /// Encode opcode `0x3D` Power Control (`4` bytes: `+0..+1` zero, `+2..+3` `Int16` BE `ANAPowerAction`;
    /// `ARD Agent` `Handler_0x3d @ 0x0002e2cc`, `FUN_0000e904 @ 0x0000e904`).
    public static func encodePowerControl(_ action: ANAPowerAction) -> Data {
        var out = Data(repeating: 0, count: 4)
        writeBE16(&out, at: 2, UInt16(bitPattern: action.rawValue))
        return out
    }

    /// Decode opcode `0x3D` Power Control (`4` bytes).
    public static func decodePowerControl(_ payload: Data) throws -> ANAPowerAction {
        guard payload.count >= 4 else {
            throw ANAWireError.truncatedData(expected: 4, available: payload.count)
        }
        let raw = Int16(bitPattern: readBE16(payload, at: 2))
        guard let action = ANAPowerAction(rawValue: raw) else {
            throw ANAWireError.invalidField("Unknown 0x3D power action \(raw)")
        }
        return action
    }

    /// Encode opcode `0x16` System Information request: a `UInt32` mask of extra items to collect.
    ///
    /// Network Assistant 4.0 sends `0` for items the client already knows and `0x0F` when every
    /// item is selected. Every field that ``ANASystemInformation`` decodes is filled in for `0`.
    public static func encodeSystemInfoRequest(extraItems: UInt32 = 0) -> Data {
        var out = Data(capacity: 4)
        appendBE32(&out, extraItems)
        return out
    }

    /// Encode an opcode `0x17` System Information report (layout in ``ANASystemInformation``).
    public static func encodeSystemInformation(_ info: ANASystemInformation) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.systemInfoReplySize)
        writeBE16(&out, at: 0x04, info.systemVersion)
        writeBE32(&out, at: 0x08, info.memoryBytes)
        writeBE16(&out, at: 0x1C, info.processor)
        writeBE16(&out, at: 0x1E, info.screenHeight)
        writeBE16(&out, at: 0x20, info.screenWidth)
        writeBE16(&out, at: 0x22, info.colorDepth)
        return out
    }

    /// Decode an opcode `0x17` System Information report (layout in ``ANASystemInformation``).
    public static func decodeSystemInformation(_ payload: Data) throws -> ANASystemInformation {
        guard payload.count >= ANAConstants.systemInfoReplySize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.systemInfoReplySize, available: payload.count)
        }
        return ANASystemInformation(
            systemVersion: readBE16(payload, at: 0x04),
            memoryBytes: readBE32(payload, at: 0x08),
            processor: readBE16(payload, at: 0x1C),
            screenWidth: readBE16(payload, at: 0x20),
            screenHeight: readBE16(payload, at: 0x1E),
            colorDepth: readBE16(payload, at: 0x22)
        )
    }

    /// Encode an opcode `0x3A` Hard Disk report (layout in ``ANAVolumeInformation``).
    public static func encodeHardDiskReport(_ volumes: [ANAVolumeInformation]) -> Data {
        var out = Data()
        appendBE32(&out, 1)
        appendBE16(&out, UInt16(clamping: volumes.count))
        for volume in volumes {
            var record = Data(repeating: 0, count: ANAConstants.hardDiskRecordSize)
            writePascalStr31(String(volume.name.prefix(27)), into: &record, at: 0)
            writeBE32(&record, at: 0x20, volume.totalKilobytes)
            writeBE32(&record, at: 0x24, volume.freeKilobytes)
            out.append(record)
        }
        return out
    }

    /// Decode an opcode `0x3A` Hard Disk report (layout in ``ANAVolumeInformation``).
    public static func decodeHardDiskReport(_ payload: Data) throws -> [ANAVolumeInformation] {
        guard payload.count >= 6 else { throw ANAWireError.truncatedData(expected: 6, available: payload.count) }
        let count = Int(readBE16(payload, at: 4))
        let expected = 6 + count * ANAConstants.hardDiskRecordSize
        guard payload.count >= expected else {
            throw ANAWireError.truncatedData(expected: expected, available: payload.count)
        }
        return (0..<count).map { index in
            let start = 6 + index * ANAConstants.hardDiskRecordSize
            return ANAVolumeInformation(
                name: readPascalStr31(payload, at: start),
                totalKilobytes: readBE32(payload, at: start + 0x20),
                freeKilobytes: readBE32(payload, at: start + 0x24)
            )
        }
    }

    /// Encode opcode `0x42` Open Application / Open Item (`602` bytes = `0x25A` over UDP,
    /// clamped to `maxSize` such as `582` B over AppleTalk DDP; `ARD Agent` `Handler_0x42 @ 0x00029298`).
    public static func encodeOpenItem(_ request: ANAOpenItemRequest, maxSize: Int = ANAConstants.openItemPacketSize) -> Data {
        let totalLen = max(92, min(ANAConstants.openItemPacketSize, maxSize))
        var out = Data(repeating: 0, count: totalLen)
        writeBE32(&out, at: 0, request.creator)
        writeBE32(&out, at: 4, request.fileType)
        writePascalStr31(request.itemName, into: &out, at: 20)
        out[52] = request.useExactPath ? 1 : 0
        out[53] = request.findsByCreator ? 1 : 0
        writeBE32(&out, at: 86, request.transactionID)
        writeCString(request.path, into: &out, at: 90, maxLength: totalLen - 90)
        return out
    }

    /// Decode opcode `0x42` Open Application / Open Item (`>= 92` bytes; `602` B on UDP, `<= 582` B on DDP).
    public static func decodeOpenItem(_ payload: Data) throws -> ANAOpenItemRequest {
        guard payload.count >= 92 else {
            throw ANAWireError.truncatedData(expected: 92, available: payload.count)
        }
        let b = payload.startIndex
        return ANAOpenItemRequest(
            applicationName: readPascalStr31(payload, at: 20),
            path: readCString(payload, at: 90, maxLength: min(512, payload.count - 90)),
            creator: readBE32(payload, at: 0),
            fileType: readBE32(payload, at: 4),
            useExactPath: payload[b + 52] != 0,
            findsByCreator: payload[b + 53] != 0,
            transactionID: readBE32(payload, at: 86)
        )
    }

    /// Encode opcode `0x0C` Rename Workstation (`32` bytes Pascal `Str31`; `Handler_0x0c @ 0x0002d504`).
    public static func encodeRename(_ newName: String) -> Data {
        var out = Data(repeating: 0, count: 32)
        writePascalStr31(newName, into: &out, at: 0)
        return out
    }

    /// Decode opcode `0x0C` Rename Workstation (`32` bytes Pascal `Str31`).
    public static func decodeRename(_ payload: Data) throws -> String {
        guard payload.count >= 32 else {
            throw ANAWireError.truncatedData(expected: 32, available: payload.count)
        }
        return readPascalStr31(payload, at: 0)
    }

    /// Encode opcode `0x2D` Ping Request (`20` bytes for AppleTalk DDP: ICMP-like header with
    /// ID `0x029A` (666), `"ANA "` signature, and 8-byte timestamp; `PROC_600.bin` `FUN_10005608`).
    public static func encodePingRequest(sequence: UInt16, timestampMicroseconds: UInt64) -> Data {
        var out = Data(capacity: 20)
        out.append(0x08) // Echo request type
        out.append(0x00) // Code 0
        appendBE16(&out, 0x0000) // Checksum placeholder
        appendBE16(&out, 0x029A) // ANA ping ID = 666
        appendBE16(&out, sequence)
        out.append(contentsOf: [0x41, 0x4E, 0x41, 0x20]) // "ANA "
        appendBE32(&out, UInt32((timestampMicroseconds >> 32) & 0xFFFF_FFFF))
        appendBE32(&out, UInt32(timestampMicroseconds & 0xFFFF_FFFF))
        return out
    }

    /// Encode opcode `0x1388` (`5000`) Wake-on-LAN Magic Packet (`106` bytes = `0x6A` over UDP 3283;
    /// `Remote Desktop` `FUN_000145f4`: 4-byte header + 102-byte AMD Magic Packet `6×0xFF + 16×MAC`).
    public static func encodeWakeOnLAN(macAddress: [UInt8]) throws -> Data {
        guard macAddress.count == 6 else {
            throw ANAWireError.invalidField("Wake-on-LAN requires a 6-byte Ethernet MAC address")
        }
        var out = Data(capacity: ANAConstants.wakeOnLANPacketSize)
        out.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        out.append(contentsOf: repeatElement(UInt8(0xFF), count: 6))
        for _ in 0..<16 {
            out.append(contentsOf: macAddress)
        }
        return out
    }

    // MARK: - Screen Sharing Control (`0x23`), Data (`0x03`), ARQ (`0x05`) & Input (`0x20`)

    /// Encode opcode `0x23` Screen Sharing Control (`542` bytes = `0x21E`;
    /// `ARD Agent` `Handler_0x23 @ 0x00012550`, `Remote Desktop` `FUN_0001ae30`).
    public static func encodeScreenControl(_ ctrl: ANAScreenShareControl) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.screenControlPacketSize)
        out.replaceSubrange(0..<10, with: ctrl.peerAddress.encode())
        writeBE16(&out, at: 10, ctrl.sessionID)
        writeBE16(&out, at: 12, ctrl.clientIndex)
        writeBE16(&out, at: 14, ctrl.subcommandRaw)
        out[16] = ctrl.controlMode.rawValue
        out[17] = ctrl.isBusy ? 1 : 0
        writeBE16(&out, at: 18, UInt16(bitPattern: ctrl.cursorPoint.v))
        writeBE16(&out, at: 20, UInt16(bitPattern: ctrl.cursorPoint.h))
        out[22] = ctrl.scaleToThumbnail ? 1 : 0
        out[23] = ctrl.useTileProtocol ? 1 : 0
        out[24] = ctrl.fastNetwork ? 1 : 0
        out[25] = ctrl.compressionFlag ? 1 : 0
        out[26] = ctrl.hideLocalCursor ? 1 : 0
        writeBE16(&out, at: 28, UInt16(bitPattern: ctrl.bounds.top))
        writeBE16(&out, at: 30, UInt16(bitPattern: ctrl.bounds.left))
        writeBE16(&out, at: 32, UInt16(bitPattern: ctrl.bounds.bottom))
        writeBE16(&out, at: 34, UInt16(bitPattern: ctrl.bounds.right))
        writeBE16(&out, at: 36, ctrl.colorDepth)
        writeBE16(&out, at: 38, ctrl.isColor ? 1 : 0)
        let cappedObservers = Array(ctrl.observers.prefix(50))
        writeBE16(&out, at: 40, UInt16(cappedObservers.count))
        for (i, obs) in cappedObservers.enumerated() {
            let off = 42 + i * 10
            out.replaceSubrange(off..<(off + 10), with: obs.encode())
        }
        return out
    }

    /// Decode opcode `0x23` Screen Sharing Control (`542` bytes = `0x21E`).
    public static func decodeScreenControl(_ payload: Data) throws -> ANAScreenShareControl {
        guard payload.count >= ANAConstants.screenControlPacketSize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.screenControlPacketSize, available: payload.count)
        }
        let b = payload.startIndex
        let obsCount = min(50, Int(readBE16(payload, at: 40)))
        var observers: [ANANetAddress] = []
        observers.reserveCapacity(obsCount)
        for i in 0..<obsCount {
            if let addr = try? ANANetAddress.decode(from: payload, at: 42 + i * 10) {
                observers.append(addr)
            }
        }
        return ANAScreenShareControl(
            peerAddress: (try? ANANetAddress.decode(from: payload, at: 0)) ?? .empty,
            sessionID: readBE16(payload, at: 10),
            clientIndex: readBE16(payload, at: 12),
            subcommandRaw: readBE16(payload, at: 14),
            controlMode: ANAScreenControlMode(rawValue: payload[b + 16]) ?? .observe,
            isBusy: payload[b + 17] != 0,
            cursorPoint: ANAQuickDrawPoint(
                v: Int16(bitPattern: readBE16(payload, at: 18)),
                h: Int16(bitPattern: readBE16(payload, at: 20))
            ),
            scaleToThumbnail: payload[b + 22] != 0,
            useTileProtocol: payload[b + 23] != 0,
            fastNetwork: payload[b + 24] != 0,
            compressionFlag: payload[b + 25] != 0,
            hideLocalCursor: payload[b + 26] != 0,
            bounds: ANAQuickDrawRect(
                top: Int16(bitPattern: readBE16(payload, at: 28)),
                left: Int16(bitPattern: readBE16(payload, at: 30)),
                bottom: Int16(bitPattern: readBE16(payload, at: 32)),
                right: Int16(bitPattern: readBE16(payload, at: 34))
            ),
            colorDepth: readBE16(payload, at: 36),
            isColor: readBE16(payload, at: 38) != 0,
            observers: observers
        )
    }

    /// Encode opcode `0x03` Screen Sharing Data Packet (`Handler_0x03 @ 0x00020b20`,
    /// `PROC_501.bin @ 0x10002004`).
    public static func encodeScreenPacket(_ packet: ANAScreenPacket) -> Data {
        switch packet {
        case .tileStream(let subType, let sessionID, let seq, let cursor, let tileData, let splitContinueBytes, let splitTailOffset):
            // 28-byte header (`0x1C`) + tile stream records (`PROC_501.bin` `FUN_10007164 @ 0x10007164`):
            // `+0x16` = tileDataLength, `+0x18` = splitContinueBytes, `+0x1A` = splitTailOffset.
            var out = Data(repeating: 0, count: 28)
            writeBE16(&out, at: 0, subType)
            writeBE16(&out, at: 2, sessionID)
            writeBE32(&out, at: 8, seq)
            writeBE16(&out, at: 18, UInt16(bitPattern: cursor.v))
            writeBE16(&out, at: 20, UInt16(bitPattern: cursor.h))
            writeBE16(&out, at: 22, UInt16(clamping: tileData.count))
            writeBE16(&out, at: 24, splitContinueBytes)
            writeBE16(&out, at: 26, UInt16(bitPattern: splitTailOffset))
            out.append(tileData)
            return out

        case .legacyRect(
            let subType, let sessionID, let chunkIdx, let isLargeMTU,
            let frameSeq, let pktIdx, let lastPktIdx, let rect,
            let rowBytes, let endOfFrame, let depthShift, let cursor, let pixels
        ):
            // 34-byte header (`0x22`) + raw pixel bytes (`PROC_501.bin @ 0x10002004`).
            var out = Data(repeating: 0, count: 34)
            writeBE16(&out, at: 0, subType)
            writeBE16(&out, at: 2, sessionID)
            writeBE16(&out, at: 4, chunkIdx)
            writeBE16(&out, at: 6, isLargeMTU ? 0xFFFF : 0x0000)
            writeBE32(&out, at: 8, frameSeq)
            writeBE16(&out, at: 12, pktIdx)
            writeBE16(&out, at: 14, lastPktIdx)
            writeBE16(&out, at: 16, UInt16(bitPattern: rect.top))
            writeBE16(&out, at: 18, UInt16(bitPattern: rect.left))
            writeBE16(&out, at: 20, UInt16(bitPattern: rect.bottom))
            writeBE16(&out, at: 22, UInt16(bitPattern: rect.right))
            writeBE16(&out, at: 24, rowBytes)
            out[26] = endOfFrame ? 1 : 0
            out[27] = depthShift
            writeBE16(&out, at: 28, UInt16(bitPattern: cursor.v))
            writeBE16(&out, at: 30, UInt16(bitPattern: cursor.h))
            writeBE16(&out, at: 32, UInt16(clamping: pixels.count))
            out.append(pixels)
            return out

        case .flush(let sessionID, let frameSeq, let lastPktIdx):
            var out = Data(repeating: 0, count: 16)
            writeBE16(&out, at: 0, 0x0004)
            writeBE16(&out, at: 2, sessionID)
            writeBE32(&out, at: 8, frameSeq)
            writeBE16(&out, at: 12, lastPktIdx)
            return out

        case .clutUpdate(let sessionID, let frameSeq, let chunkIdx, let lastChunkIdx, let depth, let isColor, let ctSeed, let rgbBytes):
            var out = Data(repeating: 0, count: 24)
            writeBE16(&out, at: 0, 0x0005)
            writeBE16(&out, at: 2, sessionID)
            writeBE32(&out, at: 8, frameSeq)
            writeBE16(&out, at: 12, chunkIdx)
            writeBE16(&out, at: 14, lastChunkIdx)
            writeBE16(&out, at: 16, depth)
            writeBE16(&out, at: 18, isColor ? 1 : 0)
            writeBE32(&out, at: 20, ctSeed)
            out.append(rgbBytes)
            return out

        case .keepalive(let sessionID):
            var out = Data(repeating: 0, count: 16)
            writeBE16(&out, at: 0, 0x0008)
            writeBE16(&out, at: 2, sessionID)
            return out

        case .monoCursor(let sessionID, let seq, let pos, let visible, let action, let cursor68):
            var out = Data(repeating: 0, count: 22)
            writeBE16(&out, at: 0, 0x000B)
            writeBE16(&out, at: 2, sessionID)
            writeBE32(&out, at: 8, seq)
            writeBE16(&out, at: 16, UInt16(bitPattern: pos.v))
            writeBE16(&out, at: 18, UInt16(bitPattern: pos.h))
            out[20] = visible ? 1 : 0
            out[21] = action
            if !cursor68.isEmpty {
                out.append(cursor68.prefix(68))
            }
            return out

        case .colorCursor(let sessionID, let seq, let pos, let visible, let action, let width, let height, let body):
            var out = Data(repeating: 0, count: 26)
            writeBE16(&out, at: 0, 0x000C)
            writeBE16(&out, at: 2, sessionID)
            writeBE32(&out, at: 8, seq)
            writeBE16(&out, at: 16, UInt16(bitPattern: pos.v))
            writeBE16(&out, at: 18, UInt16(bitPattern: pos.h))
            out[20] = visible ? 1 : 0
            out[21] = action
            out[22] = height
            out[23] = width
            out.append(body)
            return out

        case .arqProbe(let sessionID, let clientIndex, let latestSeq):
            var out = Data(repeating: 0, count: 16)
            writeBE16(&out, at: 0, 0x000F)
            writeBE16(&out, at: 2, sessionID)
            writeBE16(&out, at: 6, clientIndex)
            writeBE32(&out, at: 8, latestSeq)
            writeBE16(&out, at: 12, 0x002F)
            writeBE16(&out, at: 14, 0x002F)
            return out

        case .stop(let sessionID):
            var out = Data(repeating: 0, count: 16)
            writeBE16(&out, at: 0, 0x0010)
            writeBE16(&out, at: 2, sessionID)
            return out
        }
    }

    /// Decode opcode `0x03` Screen Sharing Data Packet.
    public static func decodeScreenPacket(_ payload: Data) throws -> ANAScreenPacket {
        guard payload.count >= 4 else {
            throw ANAWireError.truncatedData(expected: 4, available: payload.count)
        }
        let b = payload.startIndex
        let sub = readBE16(payload, at: 0)
        let sessionID = readBE16(payload, at: 2)

        switch sub {
        case 0x000D, 0x000E:
            guard payload.count >= 28 else {
                throw ANAWireError.truncatedData(expected: 28, available: payload.count)
            }
            let seq = readBE32(payload, at: 8)
            let curV = Int16(bitPattern: readBE16(payload, at: 18))
            let curH = Int16(bitPattern: readBE16(payload, at: 20))
            // Cross-packet tile-splitting header (`PROC_501.bin` `FUN_10007164 @ 0x10007164`):
            // `+0x16..+0x17` = tileDataLength, `+0x18..+0x19` = splitContinueBytes,
            // `+0x1A..+0x1B` = splitTailOffset (`0` = none, `>0` = offset, `-1` = entire payload).
            let tileDataLength = Int(readBE16(payload, at: 22))
            let splitContinueBytes = readBE16(payload, at: 24)
            let splitTailOffset = Int16(bitPattern: readBE16(payload, at: 26))
            let avail = payload.count - 28
            let effectiveLen: Int
            if tileDataLength > 0 {
                effectiveLen = min(tileDataLength, avail)
            } else if splitContinueBytes == 0 && splitTailOffset == 0 {
                effectiveLen = avail
            } else {
                effectiveLen = 0
            }
            let tileBytes = Data(payload[(b + 28)..<(b + 28 + effectiveLen)])
            return .tileStream(
                subType: sub,
                sessionID: sessionID,
                packetSeq: seq,
                cursor: ANAQuickDrawPoint(v: curV, h: curH),
                tileData: tileBytes,
                splitContinueBytes: splitContinueBytes,
                splitTailOffset: splitTailOffset
            )

        case 2, 3:
            guard payload.count >= 34 else {
                throw ANAWireError.truncatedData(expected: 34, available: payload.count)
            }
            let byteCount = Int(readBE16(payload, at: 32))
            let avail = payload.count - 34
            let pixelLen = min(byteCount == 0 ? avail : byteCount, avail)
            return .legacyRect(
                subType: sub,
                sessionID: sessionID,
                chunkIndex: readBE16(payload, at: 4),
                isLargeMTU: readBE16(payload, at: 6) != 0,
                frameSeq: readBE32(payload, at: 8),
                packetIndex: readBE16(payload, at: 12),
                lastPacketIndex: readBE16(payload, at: 14),
                rect: ANAQuickDrawRect(
                    top: Int16(bitPattern: readBE16(payload, at: 16)),
                    left: Int16(bitPattern: readBE16(payload, at: 18)),
                    bottom: Int16(bitPattern: readBE16(payload, at: 20)),
                    right: Int16(bitPattern: readBE16(payload, at: 22))
                ),
                rowBytes: readBE16(payload, at: 24),
                endOfFrame: payload[b + 26] != 0,
                depthShift: payload[b + 27],
                cursor: ANAQuickDrawPoint(
                    v: Int16(bitPattern: readBE16(payload, at: 28)),
                    h: Int16(bitPattern: readBE16(payload, at: 30))
                ),
                pixelData: Data(payload[(b + 34)..<(b + 34 + pixelLen)])
            )

        case 4:
            guard payload.count >= 14 else {
                throw ANAWireError.truncatedData(expected: 14, available: payload.count)
            }
            return .flush(
                sessionID: sessionID,
                frameSeq: readBE32(payload, at: 8),
                lastPacketIndex: readBE16(payload, at: 12)
            )

        case 5:
            guard payload.count >= 24 else {
                throw ANAWireError.truncatedData(expected: 24, available: payload.count)
            }
            return .clutUpdate(
                sessionID: sessionID,
                frameSeq: readBE32(payload, at: 8),
                chunkIndex: readBE16(payload, at: 12),
                lastChunkIndex: readBE16(payload, at: 14),
                depth: readBE16(payload, at: 16),
                isColor: readBE16(payload, at: 18) != 0,
                ctSeed: readBE32(payload, at: 20),
                rgbBytes: Data(payload[(b + 24)...])
            )

        case 8:
            return .keepalive(sessionID: sessionID)

        case 0x000B:
            guard payload.count >= 22 else {
                throw ANAWireError.truncatedData(expected: 22, available: payload.count)
            }
            return .monoCursor(
                sessionID: sessionID,
                seq: readBE32(payload, at: 8),
                position: ANAQuickDrawPoint(
                    v: Int16(bitPattern: readBE16(payload, at: 16)),
                    h: Int16(bitPattern: readBE16(payload, at: 18))
                ),
                visible: payload[b + 20] != 0,
                action: payload[b + 21],
                cursor68Bytes: Data(payload[(b + 22)...])
            )

        case 0x000C:
            guard payload.count >= 26 else {
                throw ANAWireError.truncatedData(expected: 26, available: payload.count)
            }
            return .colorCursor(
                sessionID: sessionID,
                seq: readBE32(payload, at: 8),
                position: ANAQuickDrawPoint(
                    v: Int16(bitPattern: readBE16(payload, at: 16)),
                    h: Int16(bitPattern: readBE16(payload, at: 18))
                ),
                visible: payload[b + 20] != 0,
                action: payload[b + 21],
                width: payload[b + 23],
                height: payload[b + 22],
                payload: Data(payload[(b + 26)...])
            )

        case 0x000F:
            guard payload.count >= 12 else {
                throw ANAWireError.truncatedData(expected: 12, available: payload.count)
            }
            return .arqProbe(
                sessionID: sessionID,
                clientIndex: readBE16(payload, at: 6),
                latestSeq: readBE32(payload, at: 8)
            )

        case 0x0010:
            return .stop(sessionID: sessionID)

        default:
            throw ANAWireError.invalidField("Unknown 0x03 screen packet subtype 0x\(String(sub, radix: 16))")
        }
    }

    /// Encode opcode `0x05` Screen Share ARQ ACK/NACK packet (`22` bytes = `0x16`;
    /// `ARD Agent` `FUN_00035ea0`, `FUN_0003d89c`).
    public static func encodeARQPacket(_ pkt: ANAARQPacket) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.arqPacketSize)
        writeBE16(&out, at: 2, pkt.sessionID)
        writeBE16(&out, at: 4, pkt.backpressure ? 1 : 0)
        writeBE16(&out, at: 6, pkt.clientIndex)
        writeBE32(&out, at: 8, pkt.sequence)
        writeBE16(&out, at: 12, pkt.lastPacketIndex)
        writeBE16(&out, at: 16, pkt.status.rawValue)
        writeBE32(&out, at: 18, pkt.missingBitmask)
        return out
    }

    /// Decode opcode `0x05` Screen Share ARQ ACK/NACK packet (`22` bytes = `0x16`).
    public static func decodeARQPacket(_ payload: Data) throws -> ANAARQPacket {
        guard payload.count >= ANAConstants.arqPacketSize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.arqPacketSize, available: payload.count)
        }
        let statusRaw = readBE16(payload, at: 16)
        guard let status = ANAARQStatus(rawValue: statusRaw) else {
            throw ANAWireError.invalidField("Unknown 0x05 ARQ status 0x\(String(statusRaw, radix: 16))")
        }
        return ANAARQPacket(
            sessionID: readBE16(payload, at: 2),
            backpressure: readBE16(payload, at: 4) != 0,
            clientIndex: readBE16(payload, at: 6),
            sequence: readBE32(payload, at: 8),
            lastPacketIndex: readBE16(payload, at: 12),
            status: status,
            missingBitmask: readBE32(payload, at: 18)
        )
    }

    /// Encode opcode `0x20` Input Event (`40` B cleartext when `cipher == nil`, or `48` B
    /// AES-128-ECB when `cipher != nil` for ARD 1.2 DHEX sessions; `Remote Desktop @ 0x00062de8`).
    public static func encodeInputEvent(
        _ event: ANAInputEvent,
        cipher: ANACrypto.AES128ECB? = nil
    ) throws -> Data {
        let size = (cipher != nil) ? ANAConstants.encryptedInputEventSize : ANAConstants.cleartextInputEventSize
        var out = Data(repeating: 0, count: size)
        writeBE16(&out, at: 2, event.what.rawValue)
        writeBE32(&out, at: 4, event.message)
        // QuickDraw Point: v (Y) at +8..+9, h (X) at +10..+11.
        writeBE16(&out, at: 8, UInt16(bitPattern: event.location.v))
        writeBE16(&out, at: 10, UInt16(bitPattern: event.location.h))
        writeBE32(&out, at: 12, event.keyboardType)
        // Mac EventModifiers `btnState` (0x0080) is SET when mouse button is UP, CLEAR when DOWN.
        writeBE16(&out, at: 16, event.mouseButtonDown ? 0x0000 : 0x0080)
        out.replaceSubrange(18..<34, with: event.keyMap.bytes)
        writeBE32(&out, at: 34, event.sequence)
        writeBE16(&out, at: 38, event.controlState)

        if let cipher {
            guard let encrypted = cipher.encryptECB(out) else {
                throw ANAWireError.cryptoError("AES-128-ECB encryption of 0x20 input event failed")
            }
            return encrypted
        }
        return out
    }

    /// Decode opcode `0x20` Input Event (`40` B cleartext or `48` B AES-128-ECB when `cipher != nil`;
    /// `ARD Agent` `FUN_0001b568 @ 0x0001b568`).
    public static func decodeInputEvent(
        _ payload: Data,
        cipher: ANACrypto.AES128ECB? = nil
    ) throws -> ANAInputEvent {
        let plain: Data
        if let cipher, payload.count == ANAConstants.encryptedInputEventSize {
            guard let decrypted = cipher.decryptECB(payload) else {
                throw ANAWireError.cryptoError("AES-128-ECB decryption of 0x20 input event failed")
            }
            plain = decrypted
        } else {
            guard payload.count >= ANAConstants.cleartextInputEventSize else {
                throw ANAWireError.truncatedData(expected: ANAConstants.cleartextInputEventSize, available: payload.count)
            }
            plain = payload
        }

        let b = plain.startIndex
        let whatRaw = readBE16(plain, at: 2)
        guard let what = ANAEventKind(rawValue: whatRaw) else {
            throw ANAWireError.invalidField("Unknown 0x20 EventRecord.what \(whatRaw)")
        }
        let message = readBE32(plain, at: 4)
        let v = Int16(bitPattern: readBE16(plain, at: 8))
        let h = Int16(bitPattern: readBE16(plain, at: 10))
        let kbType = readBE32(plain, at: 12)
        let btnState = readBE16(plain, at: 16)
        let keyMap = ANAKeyMap(bytes: Array(plain[(b + 18)..<(b + 34)]))
        let seq = readBE32(plain, at: 34)
        let ctrlState = readBE16(plain, at: 38)
        return ANAInputEvent(
            what: what,
            message: message,
            location: ANAQuickDrawPoint(v: v, h: h),
            keyboardType: kbType,
            mouseButtonDown: (btnState & 0x0080) == 0,
            keyMap: keyMap,
            sequence: seq,
            controlState: ctrlState
        )
    }

    // MARK: - File Copy / Transfer Codecs (`0x29`, `0x28`, `0x0F`, `0x2A`, `0x02`, `0x2B`)

    /// Encode opcode `0x29` File Copy Control (`506` bytes = `0x1FA`; `Handler_0x29 @ 0x000347a4`).
    public static func encodeFileCopyControl(_ ctrl: ANAFileCopyControl) -> Data {
        var out = Data(repeating: 0, count: 506)
        writeBE16(&out, at: 0, ctrl.chunkSequence)
        writeBE16(&out, at: 2, ctrl.subcommand)
        writeBE16(&out, at: 4, ctrl.targetCount)
        writeBE16(&out, at: 6, ctrl.startIndex)
        writeBE16(&out, at: 8, ctrl.endIndex)
        out[10] = ctrl.isLastChunk ? 1 : 0
        if ctrl.subcommand == 8 {
            let pathBytes = MacRomanCodec.encodeWithReplacement(ctrl.destinationPath).prefix(490)
            writeBE16(&out, at: 12, UInt16(pathBytes.count))
            for (i, byte) in pathBytes.enumerated() { out[14 + i] = byte }
        } else {
            let listStart = ctrl.chunkSequence == 1 ? 66 : 12
            let maxTargets = (506 - listStart) / ANANetAddress.wireSize
            for (i, target) in ctrl.targets.prefix(maxTargets).enumerated() {
                let off = listStart + i * ANANetAddress.wireSize
                out.replaceSubrange(off..<(off + ANANetAddress.wireSize), with: target.encode())
            }
        }
        return out
    }

    /// Decode opcode `0x29` File Copy Control (`506` bytes = `0x1FA`).
    public static func decodeFileCopyControl(_ payload: Data) throws -> ANAFileCopyControl {
        guard payload.count >= 506 else {
            throw ANAWireError.truncatedData(expected: 506, available: payload.count)
        }
        let b = payload.startIndex
        let chunkSeq = readBE16(payload, at: 0)
        let sub = readBE16(payload, at: 2)
        let targetCount = readBE16(payload, at: 4)
        let startIdx = readBE16(payload, at: 6)
        let endIdx = readBE16(payload, at: 8)
        let last = payload[b + 10] != 0
        var destPath = ""
        var targets: [ANANetAddress] = []
        if sub == 8 {
            let len = min(492, Int(readBE16(payload, at: 12)))
            destPath = MacRomanCodec.decode(Data(payload[(b + 14)..<(b + 14 + len)])) ?? ""
        } else {
            let listStart = chunkSeq == 1 ? 66 : 12
            var off = listStart
            while off + ANANetAddress.wireSize <= 506 {
                if let addr = try? ANANetAddress.decode(from: payload, at: off), addr != .empty {
                    targets.append(addr)
                }
                off += ANANetAddress.wireSize
            }
        }
        return ANAFileCopyControl(
            chunkSequence: chunkSeq,
            subcommand: sub,
            targetCount: targetCount,
            startIndex: startIdx,
            endIndex: endIdx,
            isLastChunk: last,
            destinationPath: destPath,
            targets: targets
        )
    }

    /// Encode opcode `0x28` File Transfer Session Start (`1098` bytes = `0x44A`; `Handler_0x28 @ 0x0003821c`).
    public static func encodeFileTransferStart(sessionID: UInt16, clientIndex: UInt16) -> Data {
        var out = Data(repeating: 0, count: 1098)
        writeBE16(&out, at: 2, sessionID)
        writeBE16(&out, at: 4, clientIndex)
        return out
    }

    /// Encode opcode `0x0F` File Transfer Data/Metadata Block (`22`-byte header + payload; `Handler_0x0f @ 0x0002ca24`).
    public static func encodeFileTransferBlock(_ block: ANAFileTransferBlock) -> Data {
        var out = Data(repeating: 0, count: 22)
        writeBE16(&out, at: 0, block.subcommand)
        writeBE16(&out, at: 2, block.sessionID)
        writeBE16(&out, at: 4, block.checksum)
        writeBE16(&out, at: 6, block.flags)
        writeBE32(&out, at: 8, UInt32(bitPattern: block.blockSequence))
        writeBE32(&out, at: 12, UInt32(bitPattern: block.windowID))
        writeBE16(&out, at: 16, block.packetIndex)
        writeBE16(&out, at: 18, block.maxPacketIndex)
        writeBE16(&out, at: 20, block.forkType)
        out.append(block.payload)
        return out
    }

    /// Decode opcode `0x0F` File Transfer Data/Metadata Block.
    public static func decodeFileTransferBlock(_ payload: Data) throws -> ANAFileTransferBlock {
        guard payload.count >= 22 else {
            throw ANAWireError.truncatedData(expected: 22, available: payload.count)
        }
        return ANAFileTransferBlock(
            subcommand: readBE16(payload, at: 0),
            sessionID: readBE16(payload, at: 2),
            checksum: readBE16(payload, at: 4),
            flags: readBE16(payload, at: 6),
            blockSequence: Int32(bitPattern: readBE32(payload, at: 8)),
            windowID: Int32(bitPattern: readBE32(payload, at: 12)),
            packetIndex: readBE16(payload, at: 16),
            maxPacketIndex: readBE16(payload, at: 18),
            forkType: readBE16(payload, at: 20),
            payload: Data(payload[(payload.startIndex + 22)...])
        )
    }

    /// Encode opcode `0x2A` File Transfer Probe (`20` bytes = `0x14`; `FUN_00036660`).
    public static func encodeFileTransferProbe(sessionID: UInt16, windowID: Int32, maxPacketIndex: UInt16) -> Data {
        var out = Data(repeating: 0, count: 20)
        writeBE16(&out, at: 0, 0x003C)
        writeBE16(&out, at: 2, sessionID)
        writeBE32(&out, at: 12, UInt32(bitPattern: windowID))
        writeBE16(&out, at: 16, maxPacketIndex)
        writeBE16(&out, at: 18, maxPacketIndex)
        return out
    }

    /// Encode opcode `0x02` File Transfer ACK/NACK (`28` B for `0x003D` or `34` B for `0x003E`; `FUN_000363f8`).
    public static func encodeFileTransferAck(_ ack: ANAFileTransferAck) -> Data {
        let len = (ack.subcommand == 0x003E) ? 34 : 28
        var out = Data(repeating: 0, count: len)
        writeBE16(&out, at: 0, ack.subcommand)
        writeBE16(&out, at: 2, ack.sessionID)
        writeBE16(&out, at: 4, ack.clientIndex)
        writeBE32(&out, at: 12, UInt32(bitPattern: ack.windowID))
        writeBE16(&out, at: 16, 0xFFFF)
        writeBE16(&out, at: 20, ack.status.rawValue)
        writeBE16(&out, at: 22, UInt16(bitPattern: ack.errorCode))
        writeBE32(&out, at: 24, ack.missingBitmask)
        return out
    }

    /// Decode opcode `0x02` File Transfer ACK/NACK.
    public static func decodeFileTransferAck(_ payload: Data) throws -> ANAFileTransferAck {
        guard payload.count >= 28 else {
            throw ANAWireError.truncatedData(expected: 28, available: payload.count)
        }
        let statusRaw = readBE16(payload, at: 20)
        guard let status = ANAARQStatus(rawValue: statusRaw) else {
            throw ANAWireError.invalidField("Unknown 0x02 file transfer ACK status 0x\(String(statusRaw, radix: 16))")
        }
        return ANAFileTransferAck(
            subcommand: readBE16(payload, at: 0),
            sessionID: readBE16(payload, at: 2),
            clientIndex: readBE16(payload, at: 4),
            windowID: Int32(bitPattern: readBE32(payload, at: 12)),
            status: status,
            errorCode: Int16(bitPattern: readBE16(payload, at: 22)),
            missingBitmask: readBE32(payload, at: 24)
        )
    }

    /// Encode opcode `0x2B` File Copy Progress (`572` B for `kind = 1` or `124` B for `kind = 3`; `FUN_00034228`).
    public static func encodeFileCopyProgress(_ progress: ANAFileCopyProgress) -> Data {
        let len = (progress.kind == 3) ? 124 : 572
        var out = Data(repeating: 0, count: len)
        writeBE16(&out, at: 0, progress.kind)
        writeBE16(&out, at: 2, UInt16(bitPattern: progress.errorCode))
        writePascalStr31(progress.currentFileName, into: &out, at: 8)
        writeBE32(&out, at: 40, progress.itemCount)
        writeBE32(&out, at: 44, progress.bytesCopied)
        return out
    }

    /// Decode opcode `0x2B` File Copy Progress / Conflict.
    public static func decodeFileCopyProgress(_ payload: Data) throws -> ANAFileCopyProgress {
        guard payload.count >= 48 else {
            throw ANAWireError.truncatedData(expected: 48, available: payload.count)
        }
        return ANAFileCopyProgress(
            kind: readBE16(payload, at: 0),
            errorCode: Int16(bitPattern: readBE16(payload, at: 2)),
            currentFileName: readPascalStr31(payload, at: 8),
            itemCount: readBE32(payload, at: 40),
            bytesCopied: readBE32(payload, at: 44)
        )
    }

    // MARK: - Low-Level Big-Endian & MacRoman String Helpers

    @inline(__always)
    internal static func appendBE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    @inline(__always)
    internal static func appendBE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    @inline(__always)
    internal static func writeBE16(_ data: inout Data, at offset: Int, _ value: UInt16) {
        data[offset] = UInt8((value >> 8) & 0xFF)
        data[offset + 1] = UInt8(value & 0xFF)
    }

    @inline(__always)
    internal static func writeBE32(_ data: inout Data, at offset: Int, _ value: UInt32) {
        data[offset] = UInt8((value >> 24) & 0xFF)
        data[offset + 1] = UInt8((value >> 16) & 0xFF)
        data[offset + 2] = UInt8((value >> 8) & 0xFF)
        data[offset + 3] = UInt8(value & 0xFF)
    }

    @inline(__always)
    internal static func readBE16(_ data: Data, at offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
    }

    @inline(__always)
    internal static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }

    /// Write a Classic Mac Pascal `Str31` (`1` length byte `0...31` + up to `31` MacRoman bytes)
    /// into a fixed 32-byte slot starting at `offset`.
    internal static func writePascalStr31(_ string: String, into data: inout Data, at offset: Int) {
        let bytes = MacRomanCodec.encodeWithReplacement(string).prefix(31)
        data[offset] = UInt8(bytes.count)
        for (i, b) in bytes.enumerated() {
            data[offset + 1 + i] = b
        }
    }

    /// Read a Classic Mac Pascal `Str31` from a fixed 32-byte slot starting at `offset`.
    internal static func readPascalStr31(_ data: Data, at offset: Int) -> String {
        guard offset >= 0, offset < data.count else { return "" }
        let b = data.startIndex + offset
        let len = min(31, Int(data[b]), data.count - offset - 1)
        guard len > 0 else { return "" }
        return MacRomanCodec.decode(Data(data[(b + 1)..<(b + 1 + len)])) ?? ""
    }

    /// Write a null-terminated MacRoman/UTF-8 C-string into a fixed `maxLength` slot.
    internal static func writeCString(_ string: String, into data: inout Data, at offset: Int, maxLength: Int) {
        guard maxLength > 1 else { return }
        let bytes = Array(string.utf8.prefix(maxLength - 1))
        for (i, b) in bytes.enumerated() {
            data[offset + i] = b
        }
        data[offset + bytes.count] = 0
    }

    /// Read a null-terminated C-string from a fixed `maxLength` slot.
    internal static func readCString(_ data: Data, at offset: Int, maxLength: Int) -> String {
        guard offset >= 0, offset < data.count else { return "" }
        let b = data.startIndex + offset
        let limit = min(maxLength, data.count - offset)
        var end = 0
        while end < limit && data[b + end] != 0 {
            end += 1
        }
        guard end > 0 else { return "" }
        let slice = Data(data[b..<(b + end)])
        return String(data: slice, encoding: .utf8) ?? MacRomanCodec.decode(slice) ?? ""
    }
}
