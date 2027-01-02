// TimbuktuTypes.swift
// TimbuktuProtocol
//
// Core protocol constants, service/auth enumerations, wire models, screen frame types,
// input events, and FlashNote structures for the Farallon / Netopia Timbuktu Pro
// wire protocol.
//
// Authoritative reverse-engineered specification:
// `docs/reverse-engineering/11-timbuktu.md` (verified against authentic Classic Mac
// Timbuktu Pro 5.0 PEF Drop-Ins and Timbuktu Pro 3.0 68k+PPC Fat live on System 7.5.5).

public import Foundation
public import AppleTalkCore
import ClassicMacFormats

// MARK: - Protocol Constants

/// Wire constants for Farallon / Netopia Timbuktu Pro over AppleTalk and TCP/IP.
///
/// Citations: `docs/reverse-engineering/11-timbuktu.md` §§2–6.
public enum TimbuktuConstants {
    /// Primary NBP entity type registered by Classic Mac Timbuktu Pro hosts
    /// (`AppleTalk_Transport_DropIn.pef @ 0x1000f159`, 13 bytes).
    public static let nbpTypeHost = "Timbuktu Host"

    /// NBP entity type registered by Windows Timbuktu Pro hosts on AppleTalk
    /// (`AppleTalk_Transport_DropIn.pef @ 0x1000f167`, 21 bytes).
    public static let nbpTypeHostWindows = "Timbuktu Host Windows"

    /// Legacy NBP entity type registered by Classic Timbuktu 4.x/5.x hosts.
    public static let nbpTypeClassic = "Timbuktu"

    /// All NBP entity types queried when discovering Timbuktu hosts on AppleTalk.
    public static let discoveryNBPTypes: [String] = [
        nbpTypeHost,
        nbpTypeHostWindows,
        nbpTypeClassic,
    ]

    /// Primary IANA UDP transaction port (`0x0197` = 407) bound by `IP_TTransactionResponder`
    /// (`pef_0_Host.TCPIPOTTransport.ppc.pef @ 0x100020dc`).
    public static let defaultUDPPort: UInt16 = 407

    /// Secondary IANA UDP transaction port (`0x058b` = 1419) bound simultaneously by
    /// `IP_TTransactionResponder` (`pef_0_Host.TCPIPOTTransport.ppc.pef @ 0x100020f8`).
    public static let alternateUDPPort: UInt16 = 1419

    /// Default TCP stream port for Screen Sharing (Control / Observe) when static ports are used.
    public static let defaultScreenTCPPort: UInt16 = 1417

    /// Default TCP stream port for Send / FlashNotes when static ports are used.
    public static let defaultSendTCPPort: UInt16 = 1418

    /// Maximum transaction datagram / ATP request payload (`0x1FC` = 508 bytes;
    /// `AppleTalk_Transport_DropIn.pef @ 0x1000a878`, `pef_0_Host.TCPIPOTTransport.ppc.pef @ 0x1000ee20`).
    public static let maxTransactionPayload = 508

    /// Modern 2-step transaction protocol version (`0x0023`, Timbuktu Pro 3.x–8.x;
    /// `pef_2_TimbuktuHost.ppc.pef @ 0x10009a70`).
    public static let modernProtocolVersion: UInt16 = 0x0023

    /// Extended 2-step transaction protocol version (`0x0024`;
    /// `pef_2_TimbuktuHost.ppc.pef @ 0x10009a70`).
    public static let extendedProtocolVersion: UInt16 = 0x0024

    /// Legacy 1-step Info Query protocol version (`0x0020`;
    /// `pef_2_TimbuktuHost.ppc.pef @ 0x1000fe94`).
    public static let legacyInfoProtocolVersion: UInt16 = 0x0020

    /// Legacy 1-step stream connect magic byte (`0x22` = `'"'`;
    /// `pef_2_TimbuktuHost.ppc.pef @ 0x100101c4`).
    public static let legacyStreamMagic: UInt8 = 0x22

    /// Maximum QDC / QDP screen-sharing protocol version supported by Timbuktu Pro 5.0
    /// (`pef_2_Host.ScreenSharingHost.ppc.pef @ 0x100036ac`, `ScreenShare_Client_DropIn.pef @ 0x1002782c`).
    public static let maxScreenShareVersion: UInt16 = 11

    /// Maximum Send / FlashNotes protocol version supported by Timbuktu Pro 5.0
    /// (`pef_0_Host.SendHost.ppc.pef @ 0x100042a0`).
    public static let maxSendVersion: UInt16 = 5

    /// Maximum Clipboard Exchange (Service 4) protocol version supported by Timbuktu Pro 3.0–5.0
    /// (`pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10000214` sets `*(short *)(self + 0x1d2) = 2`;
    /// `ScreenShare_Client_DropIn.pef @ 0x100235ec` validates `param_2 == 2`).
    public static let maxClipboardVersion: UInt16 = 2

    /// Maximum raw Scrap Manager payload bytes per Timbuktu Service 4 data chunk (`0xFD` / `0xF9`).
    ///
    /// Verified in `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x1000a8c8` (`FSRead` chunk = `0x400`)
    /// and `@ 0x1000ac70` / `ScreenShare_Client_DropIn.pef @ 0x10024050` (validates `len < 0x404`).
    public static let clipboardMaxChunkSize: Int = 0x400

    /// Client capability bit requesting color screen sharing in opcode `0x05`
    /// (`ScreenShare_Client_DropIn.pef @ 0x1001cd08`, `ScreenSharingHost @ 0x10003114`).
    public static let clientCapColor: UInt32 = 0x0200_0000

    /// Host capability bit indicating compact 10-byte keyboard events (`0x06`) are supported
    /// (`ScreenSharingHost @ 0x10003a4c`, `ScreenShare_Client @ 0x1001c428`).
    public static let hostCapCompactKeys: UInt32 = 0x0100_0000

    /// Host capability bit indicating Clipboard Exchange (Service 4) is supported.
    public static let hostCapClipboard: UInt32 = 0x0400_0000

    /// Host capability bit indicating Remote Drag-and-Drop (`0x07`) is supported.
    public static let hostCapRemoteDrag: UInt32 = 0x0800_0000

    /// Default client display name sent in `0x0023 / 0x07` and `0x22` handshakes.
    public static let defaultClientDisplayName = "AfterTalk"
}

// MARK: - Protocol Enumerations

/// The services of a Timbuktu host, such as control, observe and send.
///
/// They are named in `0x0023 / 0x00`, `0x0023 / 0x07` and `0x22` messages (`pef_2_TimbuktuHost.ppc.pef @
/// 0x10009ef4`, `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10001778`, `pef_0_Host.SendHost.ppc.pef @
/// 0x10000114`).
public enum TimbuktuServiceID: UInt8, Codable, Sendable, Hashable, CaseIterable {
    /// Control — full interactive screen sharing with keyboard & mouse injection.
    case control = 0
    /// Observe (Look) — view-only screen sharing.
    case observe = 1
    /// Send — FlashNotes instant messages and one-way Send File.
    case send = 2
    /// Exchange — bidirectional file transfer.
    case exchange = 3
    /// Clipboard — Mac Scrap Manager clipboard push/pull (`CH_TClipboardServiceHandler`).
    case clipboard = 4
    /// Text Chat / Talk.
    case chat = 5
    /// Notify / Remote Drag.
    case notify = 6
    /// Intercom / Invite.
    case intercom = 7
    /// Ask Permission / Admin.
    case ask = 8

    /// Human-readable service name.
    public var displayName: String {
        switch self {
        case .control: return "Control"
        case .observe: return "Observe"
        case .send: return "Send / FlashNote"
        case .exchange: return "Exchange"
        case .clipboard: return "Clipboard"
        case .chat: return "Chat"
        case .notify: return "Notify"
        case .intercom: return "Intercom"
        case .ask: return "Ask"
        }
    }
}

/// Timbuktu Pro authentication kind (`req[0x16]` in `0x0023 / 0x07`, `req[0x12]` in `0x22`;
/// `pef_2_TimbuktuHost.ppc.pef @ 0x1000c878`).
public enum TimbuktuAuthKind: UInt8, Codable, Sendable, Hashable {
    /// Unauthenticated Guest access.
    case guest = 0
    /// Ask Permission guest (waits for host user approval).
    case askPermission = 1
    /// Named Registered User with hashed password / DES challenge-response.
    case registeredUser = 2
    /// Legacy Timbuktu 4.x/5.x "TB2 Old Guests" single-password compatibility mode.
    case oldGuestPassword = 4
    /// Auto / Trusted Guest.
    case autoGuest = 6
}

/// Timbuktu Pro authentication wire method (`req[0x04]` in `0x0023 / 0x07`, `req[0x01]` in `0x22`;
/// `pef_2_TimbuktuHost.ppc.pef @ 0x1000c570`).
public enum TimbuktuAuthMethod: UInt8, Codable, Sendable, Hashable {
    /// Legacy XOR/LCG-scrambled Pascal password (`FUN_1000a8d8`, used in `0x0020`).
    case scrambledPassword = 1
    /// Double-pass FIPS 46-3 DES ECB challenge-response (`FUN_1000bf8c`, used in `0x0023`/`0x0024`).
    case desChallengeResponse = 3
}

/// The kind of computer at one end of a Timbuktu session.
///
/// It is in `req[0x94]` and `reply[0x06]` (`pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10004b38`,
/// `ScreenShare_Client_DropIn.pef @ 0x10002e80`).
public enum TimbuktuPlatform: UInt8, Codable, Sendable, Hashable {
    /// Classic Mac OS / macOS (`QDC` / `QDP` QuickDraw Compression stream).
    case macintosh = 0
    /// Non-Mac / Windows (skips Mac `'FOND'` font negotiation on Mac hosts, forces bitmap text).
    case windowsOrNonMac = 1
}

/// Requested screen-sharing session mode.
public enum TimbuktuScreenMode: String, Codable, Sendable, Hashable {
    /// View-only observation (Service ID `1`).
    case observe
    /// Full interactive mouse & keyboard control (Service ID `0`).
    case control

    /// Corresponding Timbuktu wire service ID.
    public var serviceID: TimbuktuServiceID {
        switch self {
        case .observe: return .observe
        case .control: return .control
        }
    }
}

/// Credentials used to authenticate to a Timbuktu Pro host.
public enum TimbuktuCredentials: Sendable, Hashable {
    /// Guest access (`authKind = 0`, no password).
    case guest
    /// Named Registered User (`authKind = 2`, hashed password + double-pass DES challenge-response).
    ///
    /// `allowReversible` lets a legacy host have the password in a form others on the network can read
    /// (see `TimbuktuError.reversiblePasswordRequired`).
    case registeredUser(username: String, password: String, allowReversible: Bool = false)
    /// Legacy Timbuktu single-password ("TB2 Old Guests", `authKind = 4`).
    case oldGuestPassword(password: String, allowReversible: Bool = false)
    /// Ask Permission (`authKind = 1`).
    case askPermission(visitorName: String)

    /// These credentials with permission to send the password in a readable form.
    public var allowingReversiblePassword: TimbuktuCredentials {
        switch self {
        case .registeredUser(let username, let password, _):
            return .registeredUser(username: username, password: password, allowReversible: true)
        case .oldGuestPassword(let password, _):
            return .oldGuestPassword(password: password, allowReversible: true)
        case .guest, .askPermission:
            return self
        }
    }
}

// MARK: - Transport & Discovery Models

/// Underlying transport address for reaching a Timbuktu host.
public enum TimbuktuTransportAddress: Codable, Sendable, Hashable {
    /// Native AppleTalk address (ATP transaction socket discovered via NBP; ADSP stream socket
    /// returned dynamically in session setup).
    case appleTalk(AppleTalkAddress)
    /// IPv4/hostname UDP transaction endpoint (default port `407`; TCP stream port returned
    /// dynamically in session setup).
    case ip(host: String, udpPort: UInt16 = TimbuktuConstants.defaultUDPPort)

    private enum CodingKeys: String, CodingKey {
        case kind, network, node, socket, host, udpPort
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        if kind == "appleTalk" {
            let net = try c.decode(UInt16.self, forKey: .network)
            let node = try c.decode(UInt8.self, forKey: .node)
            let sock = try c.decode(UInt8.self, forKey: .socket)
            self = .appleTalk(AppleTalkAddress(network: net, node: node, socket: sock))
        } else {
            let host = try c.decode(String.self, forKey: .host)
            let port = try c.decodeIfPresent(UInt16.self, forKey: .udpPort) ?? TimbuktuConstants.defaultUDPPort
            self = .ip(host: host, udpPort: port)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .appleTalk(let addr):
            try c.encode("appleTalk", forKey: .kind)
            try c.encode(addr.network, forKey: .network)
            try c.encode(addr.node, forKey: .node)
            try c.encode(addr.socket, forKey: .socket)
        case .ip(let host, let port):
            try c.encode("ip", forKey: .kind)
            try c.encode(host, forKey: .host)
            try c.encode(port, forKey: .udpPort)
        }
    }

    /// Human-readable formatted address string.
    public var displayString: String {
        switch self {
        case .appleTalk(let addr):
            return "\(addr.network).\(addr.node).\(addr.socket)"
        case .ip(let host, let port):
            return port == TimbuktuConstants.defaultUDPPort ? host : "\(host):\(port)"
        }
    }
}

/// A discovered or manually configured Timbuktu host endpoint.
public struct TimbuktuEndpoint: Identifiable, Codable, Sendable, Hashable {
    /// Stable identifier for deduplication and UI selection.
    public let id: String
    /// Host display name (NBP object name or IP/hostname).
    public let name: String
    /// NBP entity type (`"Timbuktu Host"`, `"Timbuktu Host Windows"`, `"Timbuktu"`, or `"TCP/IP"`).
    public let nbpType: String
    /// AppleTalk zone (`"*"` or named zone; empty for IP endpoints).
    public let zone: String
    /// Underlying network address.
    public let address: TimbuktuTransportAddress
    /// Originating interface spec (`"en0"`, `"udp://127.0.0.1:15620"`, `"tcp"`, etc.).
    public let interface: String

    public init(
        id: String? = nil,
        name: String,
        nbpType: String = TimbuktuConstants.nbpTypeHost,
        zone: String = "*",
        address: TimbuktuTransportAddress,
        interface: String = ""
    ) {
        self.id = id ?? "\(interface)|\(address.displayString)|\(name)"
        self.name = name
        self.nbpType = nbpType
        self.zone = zone
        self.address = address
        self.interface = interface
    }
}

/// Summary returned by Timbuktu Info Query (`0x0023 / 0x00` or legacy `0x0020 / 0x00`;
/// `pef_2_TimbuktuHost.ppc.pef @ 0x1000f45c`, `0x1000fe94`).
public struct TimbuktuHostInfo: Codable, Sendable, Equatable {
    /// Wire protocol version echoed by the host (`0x0023`, `0x0024`, or `0x0020`).
    public let protocolVersion: UInt16
    /// Host computer name (`reply+0x04`).
    public let hostName: String
    /// Host machine / owner / system description (`reply+0x26` or `reply+0x36`).
    public let machineInfo: String
    /// Host platform (`0` = Macintosh, `1` = Windows).
    public let hostPlatform: TimbuktuPlatform
    /// Advertised authentication method (`3` = DES, `1` = legacy scrambled).
    public let authMethod: TimbuktuAuthMethod
    /// 8-byte challenge nonce issued by the host (`reply+0x6A` or `reply+0x7A`).
    public let challenge: Data
    /// Service ID queried (`0x0023 / 0x00`).
    public let queriedService: TimbuktuServiceID
    /// Maximum protocol version supported by the host for `queriedService`.
    public let serviceVersion: UInt16
    /// True if Guest access is allowed for `queriedService`.
    public let guestAllowed: Bool
    /// True if authentication is required for `queriedService`.
    public let authRequired: Bool
    /// True if legacy TB2 Old Guest single-password mode is enabled.
    public let oldGuestAllowed: Bool
    /// True if Registered User authentication is enabled.
    public let registeredUserAllowed: Bool
    /// Legacy `0x0020` per-service listener sockets/ports (indexed by `TimbuktuServiceID.rawValue`).
    public let legacyServicePorts: [UInt8: UInt16]

    public init(
        protocolVersion: UInt16,
        hostName: String,
        machineInfo: String,
        hostPlatform: TimbuktuPlatform,
        authMethod: TimbuktuAuthMethod,
        challenge: Data,
        queriedService: TimbuktuServiceID,
        serviceVersion: UInt16,
        guestAllowed: Bool,
        authRequired: Bool,
        oldGuestAllowed: Bool,
        registeredUserAllowed: Bool,
        legacyServicePorts: [UInt8: UInt16] = [:]
    ) {
        self.protocolVersion = protocolVersion
        self.hostName = hostName
        self.machineInfo = machineInfo
        self.hostPlatform = hostPlatform
        self.authMethod = authMethod
        self.challenge = challenge
        self.queriedService = queriedService
        self.serviceVersion = serviceVersion
        self.guestAllowed = guestAllowed
        self.authRequired = authRequired
        self.oldGuestAllowed = oldGuestAllowed
        self.registeredUserAllowed = registeredUserAllowed
        self.legacyServicePorts = legacyServicePorts
    }
}

/// Negotiated session parameters returned by `0x0023 / 0x07` or legacy `0x22` connect.
public struct TimbuktuSessionSetupReply: Sendable, Equatable {
    /// Echoed protocol version (`0x0023` or `0x0022`).
    public let protocolVersion: UInt16
    /// Result code (`0` = success).
    public let errorCode: Int16
    /// True when the host is waiting for user approval ("Ask Permission").
    public let askPending: Bool
    /// Host platform (`0` = Mac OS, `1` = Windows).
    public let hostPlatform: TimbuktuPlatform
    /// Negotiated service ID.
    public let serviceID: TimbuktuServiceID
    /// Negotiated service protocol version.
    public let negotiatedServiceVersion: UInt16
    /// Listening stream port (TCP) or ADSP socket (AppleTalk) for 2-step bind (`0` in legacy 1-step).
    public let streamPort: UInt16
    /// 32-bit host session token for the 16-byte stream bind handshake.
    public let hostSessionToken: UInt32
    /// Granted 16-bit privilege bitmask.
    public let privilegeMask: UInt16
    /// Initial remote screen width in pixels (ScreenShare replies only).
    public let screenWidth: Int
    /// Initial remote screen height in pixels (ScreenShare replies only).
    public let screenHeight: Int
    /// Number of active host monitors (ScreenShare replies only).
    public let monitorCount: Int
    /// True if host allows color screen sharing (ScreenShare replies only).
    public let hostColorEnabled: Bool

    public init(
        protocolVersion: UInt16,
        errorCode: Int16 = 0,
        askPending: Bool = false,
        hostPlatform: TimbuktuPlatform = .macintosh,
        serviceID: TimbuktuServiceID,
        negotiatedServiceVersion: UInt16,
        streamPort: UInt16 = 0,
        hostSessionToken: UInt32 = 0,
        privilegeMask: UInt16 = 0,
        screenWidth: Int = 0,
        screenHeight: Int = 0,
        monitorCount: Int = 1,
        hostColorEnabled: Bool = true
    ) {
        self.protocolVersion = protocolVersion
        self.errorCode = errorCode
        self.askPending = askPending
        self.hostPlatform = hostPlatform
        self.serviceID = serviceID
        self.negotiatedServiceVersion = negotiatedServiceVersion
        self.streamPort = streamPort
        self.hostSessionToken = hostSessionToken
        self.privilegeMask = privilegeMask
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.monitorCount = monitorCount
        self.hostColorEnabled = hostColorEnabled
    }
}

// MARK: - Framebuffer, Cursor, Input & FlashNote Models

/// Decoded 16×16 1-bit Classic Mac cursor shape (`QDP` opcode `0x02`).
public struct TimbuktuCursor: Sendable, Equatable {
    /// 32-byte 1-bit cursor image data (16 rows × 2 bytes big-endian).
    public let imageData: Data
    /// 32-byte 1-bit cursor mask data (16 rows × 2 bytes big-endian).
    public let maskData: Data
    /// Hotspot X coordinate (`0..15`, wire byte `hotH`).
    public let hotX: Int
    /// Hotspot Y coordinate (`0..15`, wire byte `hotY`).
    public let hotY: Int
    /// True when the cursor is currently hidden (`QDP` opcode `0x04`).
    public let isHidden: Bool

    public init(imageData: Data, maskData: Data, hotX: Int, hotY: Int, isHidden: Bool = false) {
        self.imageData = imageData
        self.maskData = maskData
        self.hotX = hotX
        self.hotY = hotY
        self.isHidden = isHidden
    }
}

/// Decoded RGBA8888 framebuffer snapshot from a Timbuktu QDP screen-sharing stream.
public struct TimbuktuFrame: Sendable, Equatable {
    /// Framebuffer width in pixels.
    public let width: Int
    /// Framebuffer height in pixels.
    public let height: Int
    /// Native remote screen pixel depth (`1`, `2`, `4`, `8`, `16`, or `32` bpp).
    public let pixelDepth: Int
    /// Packed `width * height * 4` bytes in RGBA8888 row-major order.
    public let rgba: Data
    /// Monotonic update counter incremented on each decoded QDP update batch.
    public let sequenceNumber: UInt64
    /// Current remote cursor position `(x, y)` in screen coordinates.
    public let cursorX: Int
    public let cursorY: Int
    /// Latest decoded 1-bit cursor shape, if received.
    public let cursor: TimbuktuCursor?
    /// Whether the host has drawn anything yet. Until then the picture is plain white.
    public let hasPicture: Bool
    /// Whether the host has drawn every pixel. If not, white areas may be parts that are still to come.
    public let isFullyDrawn: Bool

    public init(
        width: Int,
        height: Int,
        pixelDepth: Int,
        rgba: Data,
        sequenceNumber: UInt64,
        cursorX: Int = 0,
        cursorY: Int = 0,
        cursor: TimbuktuCursor? = nil,
        hasPicture: Bool = true,
        isFullyDrawn: Bool = true
    ) {
        self.hasPicture = hasPicture
        self.isFullyDrawn = isFullyDrawn
        self.width = width
        self.height = height
        self.pixelDepth = pixelDepth
        self.rgba = rgba
        self.sequenceNumber = sequenceNumber
        self.cursorX = cursorX
        self.cursorY = cursorY
        self.cursor = cursor
    }
}

/// Classic Mac OS `EventModifiers` bitmask used in Timbuktu Control input packets
/// (`ScreenSharingHost @ 0x10002ed8`, `0x1000314c`; *Inside Macintosh: Toolbox Essentials*).
public struct TimbuktuModifiers: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    /// Mouse button state (`0x0080` = up, `0x0000` = down in Classic Mac `EventRecord.modifiers`).
    public static let buttonUp = TimbuktuModifiers(rawValue: 0x0080)
    /// Command (`⌘`) key (`cmdKey = 0x0100`).
    public static let command = TimbuktuModifiers(rawValue: 0x0100)
    /// Shift key (`shiftKey = 0x0200`).
    public static let shift = TimbuktuModifiers(rawValue: 0x0200)
    /// Caps Lock (`alphaLock = 0x0400`).
    public static let capsLock = TimbuktuModifiers(rawValue: 0x0400)
    /// Option (`⌥`) key (`optionKey = 0x0800`).
    public static let option = TimbuktuModifiers(rawValue: 0x0800)
    /// Control (`⌃`) key (`controlKey = 0x1000`).
    public static let control = TimbuktuModifiers(rawValue: 0x1000)
}

/// A mouse or keyboard event for the Mac that Timbuktu controls.
///
/// It is sent with the `ScreenSharingHost` opcodes `0x00`, `0x01`, `0x02`, `0x06` and `0x08`, or as an old
/// 4-byte mouse packet.
public enum TimbuktuInputEvent: Sendable, Equatable {
    /// Move remote cursor to `(x, y)` in remote screen coordinates.
    case mouseMove(x: Int16, y: Int16)
    /// Mouse button press (`down = true`, Mac `what = 1`) or release (`down = false`, `what = 2`).
    case mouseButton(x: Int16, y: Int16, down: Bool, modifiers: TimbuktuModifiers = [])
    /// Keyboard press/release/auto-repeat (`adbKeyCode`: 7-bit Classic Mac ADB virtual keycode;
    /// `character`: MacRoman byte; `isKeyUp`: `false` = `keyDown (3)`, `true` = `keyUp (4)`).
    case key(adbKeyCode: UInt8, character: UInt8, isKeyUp: Bool, modifiers: TimbuktuModifiers = [])
    /// Synchronize full 128-bit Classic Mac `KeyMap` (`0x02`, 16 bytes).
    case keyMapSync(Data)
}

/// A file attachment sent via Timbuktu Send File / FlashNotes (`Service ID 2`,
/// `pef_0_Host.SendHost.ppc.pef @ 0x100046cc`).
public struct TimbuktuFileAttachment: Sendable, Equatable {
    /// HFS filename (clamped to 31 MacRoman bytes on Classic Mac OS).
    public let filename: String
    /// 4-byte HFS File Type (e.g., `"TEXT"`).
    public let fileType: UInt32
    /// 4-byte HFS File Creator (e.g., `"ttxt"`).
    public let fileCreator: UInt32
    /// Finder flags (`fdFlags`, big-endian `UInt16`).
    public let finderFlags: UInt16
    /// Raw data fork bytes.
    public let dataFork: Data
    /// Raw resource fork bytes (optional).
    public let resourceFork: Data

    public init(
        filename: String,
        fileType: UInt32 = 0x5445_5854,    // 'TEXT'
        fileCreator: UInt32 = 0x7474_7874, // 'ttxt'
        finderFlags: UInt16 = 0,
        dataFork: Data,
        resourceFork: Data = Data()
    ) {
        self.filename = filename
        self.fileType = fileType
        self.fileCreator = fileCreator
        self.finderFlags = finderFlags
        self.dataFork = dataFork
        self.resourceFork = resourceFork
    }

    #if !os(WASI)
    /// Reads a local file with its resource fork, type, creator and Finder flags.
    ///
    /// A file without a type and creator is sent as a SimpleText document.
    public init(contentsOf url: URL) throws {
        let info = MetadataPreserver.getFinderInfo(at: url.path)
        let hasType = info.map { $0.fileType.value != 0 || $0.creator.value != 0 } ?? false
        self.init(
            filename: url.lastPathComponent,
            fileType: hasType ? info!.fileType.value : 0x5445_5854,    // 'TEXT'
            fileCreator: hasType ? info!.creator.value : 0x7474_7874,  // 'ttxt'
            finderFlags: info?.finderFlags.rawValue ?? 0,
            dataFork: try Data(contentsOf: url),
            resourceFork: MetadataPreserver.readResourceFork(at: url.path) ?? Data()
        )
    }
    #endif
}

/// A FlashNote instant message (with optional file attachments) delivered over Service ID `2`
/// (`pef_0_Host.SendHost.ppc.pef @ 0x100030fc`, `0x100046cc`).
public struct TimbuktuFlashNote: Sendable, Equatable {
    /// Plain-text body of the FlashNote (MacRoman-encoded, CR-delimited on the wire).
    public let message: String
    /// Optional file attachments placed in the FlashNote's attachments folder on the host.
    public let attachments: [TimbuktuFileAttachment]

    public init(message: String, attachments: [TimbuktuFileAttachment] = []) {
        self.message = message
        self.attachments = attachments
    }
}

// MARK: - Protocol Errors

/// Errors raised during Timbuktu discovery, authentication, stream framing, QDP decoding,
/// or FlashNote / Send File transfer.
public enum TimbuktuError: Error, LocalizedError, Sendable, Equatable {
    /// Wire packet or stream frame was truncated or syntactically invalid.
    case malformedPacket(String)
    /// Remote host returned a negative Timbuktu / Mac OS `OSErr` status code.
    case hostError(code: Int16, message: String)
    /// Authentication failed (unknown user, wrong password, expired password, or privilege denied).
    case authenticationFailed(code: Int16, message: String)
    /// Requested service is disabled or unavailable on the remote host (`-12103`).
    case serviceUnavailable(TimbuktuServiceID)
    /// Host is waiting for local user approval ("Ask Permission").
    case askPermissionPending
    /// Transport or handshake timed out waiting for a response.
    case timeout(String)
    /// Stream or session was closed unexpectedly.
    case sessionClosed
    /// QDP framebuffer stream encountered an unsupported or corrupt opcode/state.
    case qdpDecodeFailed(String)
    /// Transport configuration or platform capability is unavailable (e.g., TCP/IP on WASI).
    case unsupportedTransport(String)
    /// With this file, the attachments of a FlashNote are larger than Timbuktu can send.
    case attachmentsTooLarge(String)
    /// The host is too old for something this client needs.
    case unsupportedHostVersion(String)
    /// The host is an old version that takes passwords only in a form others on the network can read, and
    /// the credentials don't allow that.
    case reversiblePasswordRequired
    /// A current host asked for a readable password. Real ones never do.
    case unsupportedPasswordMethod

    public var errorDescription: String? {
        switch self {
        case .malformedPacket(let msg): return "Malformed Timbuktu packet: \(msg)"
        case .hostError(let code, let msg): return "Timbuktu host error \(code): \(msg)"
        case .authenticationFailed(let code, let msg): return "Timbuktu authentication failed (\(code)): \(msg)"
        case .serviceUnavailable(let svc): return "Timbuktu service \(svc.displayName) is unavailable on host"
        case .askPermissionPending: return "Host requires local user approval (Ask Permission)"
        case .timeout(let msg): return "Timbuktu timeout: \(msg)"
        case .sessionClosed: return "Timbuktu session closed"
        case .qdpDecodeFailed(let msg): return "Timbuktu QDP decode error: \(msg)"
        case .unsupportedTransport(let msg): return "Unsupported Timbuktu transport: \(msg)"
        case .attachmentsTooLarge(let name): return "“\(name)” does not fit. Timbuktu can send 2 GB of attachments with one FlashNote"
        case .unsupportedHostVersion(let msg): return "This Timbuktu host is too old: \(msg)"
        case .reversiblePasswordRequired: return "This Timbuktu host accepts passwords only in a form others on the network can read"
        case .unsupportedPasswordMethod: return "This host asked for the password in a form others can read, which Timbuktu hosts of its version never do. The password was not sent"
        }
    }

    /// Maps verified `pef_2_TimbuktuHost.ppc.pef` and `pef_0_Host.SendHost.ppc.pef` negative
    /// error codes to human-readable descriptions (`docs/reverse-engineering/11-timbuktu.md` §2.3).
    public static func fromHostCode(_ code: Int16, service: TimbuktuServiceID? = nil) -> TimbuktuError {
        switch code {
        case -12001:
            return .hostError(code: code, message: "Unsupported protocol version or malformed request")
        case -12101:
            return .authenticationFailed(code: code, message: "Authentication method or feature disabled on host")
        case -12103:
            if let service { return .serviceUnavailable(service) }
            return .hostError(code: code, message: "Service unavailable on host")
        case -12104:
            return .authenticationFailed(code: code, message: "Unknown username")
        case -12105:
            return .authenticationFailed(code: code, message: "Incorrect password")
        case -12106:
            return .authenticationFailed(code: code, message: "Password too short")
        case -12107:
            return .authenticationFailed(code: code, message: "Disallowed or weak password")
        case -12108:
            return .authenticationFailed(code: code, message: "Password expired")
        case -12109:
            return .authenticationFailed(code: code, message: "Password recently reused")
        case -12112:
            return .authenticationFailed(code: code, message: "Password exceeds 15 characters")
        case -12113:
            return .hostError(code: code, message: "Host has no monitor (< 64×64)")
        case -12114:
            return .hostError(code: code, message: "Invalid session token or disallowed one-shot")
        case -34:
            return .hostError(code: code, message: "Host disk full (dskFulErr)")
        case -43:
            return .hostError(code: code, message: "File or FlashNote header rejected (fnfErr)")
        default:
            return .hostError(code: code, message: "Mac OS / Timbuktu error \(code)")
        }
    }
}
