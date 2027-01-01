// AFPServerConfig.swift
// AFPServer
//
// Configuration types for the AFP server.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore
import AFPProtocol
public import Utilities

/// Configuration for an AFP server
public struct AFPServerConfig: Sendable {
    /// Server name (visible in Chooser)
    public var serverName: String

    /// Network interface, for a server without `AppleTalkNetworks`
    public var interface: String

    /// Local node address, for a server without `AppleTalkNetworks`
    public var localNode: UInt8

    /// Network number, for a server without `AppleTalkNetworks`
    public var network: UInt16

    /// Whether to serve over AppleTalk
    public var enableAppleTalk: Bool

    /// Whether to serve over AFP-over-TCP (DSI, default port 548)
    public var enableTCP: Bool

    /// Bind host for TCP/DSI listener (default `"0.0.0.0"`)
    public var tcpHost: String

    /// TCP/DSI listening port (default `548`; `0` picks an ephemeral port)
    public var tcpPort: UInt16

    /// Explicit IPv4 addresses to advertise in FPGetSrvrInfo (empty = auto-detect local IPv4s)
    public var advertisedTCPAddresses: [String]

    /// Publish `_afpovertcp._tcp` via Bonjour on macOS when `enableTCP` is true
    public var enableBonjour: Bool

    /// Advertise `service:afpovertcp://` via SLP (UDP port 427, RFC 2165/2608) when `enableTCP` is true
    public var enableSLP: Bool

    /// UDP port for the SLP Service Agent (default `427`; `0` picks an ephemeral port for testing)
    public var slpPort: UInt16

    /// Machine type string
    public var machineType: String

    /// Supported AFP versions
    public var supportedVersions: [String]

    /// Supported UAMs (User Authentication Methods)
    public var supportedUAMs: [String]

    /// Per-transport UAM policy allowing e.g. Guest/Cleartext/2-Way Randnum on LocalTalk/EtherTalk
    /// while requiring DHX2 on TCP/IP (`Netatalk #3280`). Defaults to `.uniform`.
    public var transportUAMPolicy: AFPTransportUAMPolicy = .uniform

    /// Classic Mac script encoding used for AFP 1.1–2.x filenames (`.macRoman` default, or `.shiftJIS`
    /// for KanjiTalk / Japanese Mac OS 7.5–9.2).
    public var macEncoding: MacScriptEncoding = .macRoman

    /// Unicode canonical normalization mode applied to AFP host filenames (`.nfc` default,
    /// `.nfd` for HFS+/decomposed storage, or `.preserve`).
    public var unicodeNormalization: AFPUnicodeNormalization = .nfc

    /// Server flags
    public var serverFlags: UInt16

    /// Whether to allow guest access
    public var allowGuest: Bool

    /// Registered users (`"DHCAST128"`, `"2-Way Randnum exchange"`, `"Randnum Exchange"`,
    /// and `"Cleartxt Passwrd"` are offered when users or a `userStore` are present).
    public var users: [AFPServerUser]

    /// Optional mutable user/password store enabling `FPChangePassword` (`0x24`) and
    /// `AFPServerFlags.supportsChangePassword` (`0x0002`) in `FPGetSrvrInfo`.
    /// When `nil`, `users` is used directly (read-only unless `passwordChangeHandler` is set).
    public var userStore: (any AFPServerUserStore)?

    /// Optional callback invoked when a client changes their password via `FPChangePassword` (`0x24`).
    /// Providing either `passwordChangeHandler` or `userStore` enables `FPChangePassword` and
    /// advertises `AFPServerFlags.supportsChangePassword` (`0x0002`) in `FPGetSrvrInfo`.
    /// When `passwordChangeHandler` succeeds, the server also updates its live in-memory user
    /// table so subsequent logins verify the new password immediately.
    public var passwordChangeHandler: (@Sendable (_ username: String, _ newPasswordBytes: [UInt8]) async throws -> Void)?

    /// Minimum password length in bytes enforced on `FPChangePassword` (returns `-5041 kFPPwdTooShortErr`)
    /// and checked during login (`-5041` enters restricted password-change state per AFP 2.1 p. 9).
    /// `0` imposes no minimum length.
    public var minimumPasswordLength: Int = 0

    /// When `true`, `FPChangePassword` rejects a new password identical to the old password with
    /// `-5040 kFPPwdSameErr` (per AFP 2.1 pp. 9–10 & ASIP 6.2.0 `ChangePassword__6FPUser @ 10103fe4`).
    /// Also automatically enforced whenever a user logs in with `passwordExpired` or `passwordNeedsChange`.
    public var disallowSamePassword: Bool = false

    /// ASP session maintenance (tickles, the session timeout).
    public var sessionTiming: ASPServerTiming

    /// Optional login greeting returned by `FPGetSrvrMsg(type: .login)`.
    public var loginMessage: String

    /// Per-volume access, by volume ID. A volume not listed: guests may read, users may write
    /// unless the volume is read-only, no volume password.
    public var volumeAccess: [UInt16: AFPVolumeAccess] = [:]

    /// Optional dynamic per-session volume access resolver evaluated live on each
    /// FPGetSrvrParms / FPOpenVol / write check so P2P peer ACL edits take effect immediately.
    public var dynamicAccessResolver: (@Sendable (UInt16, AFPSessionOrigin, String?, Bool) -> AFPShareAccessLevel?)?
    /// Optional dynamic origin resolver mapping an ASP workstation address (e.g. a P2P peer's
    /// virtual or remapped AppleTalk network) to `.p2pTrusted` or `.p2pPublicGuest`.
    public var sessionOriginResolver: (@Sendable (AppleTalkAddress?) -> AFPSessionOrigin)?
    /// Whether the peer's own link has just delivered this ASP `OpenSess`. ``sessionOriginResolver`` goes by the network
    /// number, which any computer on the local network can write into its packets, so an `OpenSess` from a peer's
    /// network that arrives another way gets no more access than both a local client and the peer have.
    public var peerLinkVerifier: (@Sendable (AFPSessionOpening) -> Bool)?

    /// Directory where shared folders keep their file IDs, AFP attributes, dates, ProDOS
    /// info and Desktop database between runs (``AFPVolumeStateStore/defaultDirectory``). It is
    /// private to the user, and hidden from clients when it lies inside a shared folder. Nil keeps them in memory: they
    /// are lost when the server stops, and aliases on client Macs stop working.
    public var volumeStateDirectory: URL?

    public func access(for volumeID: UInt16) -> AFPVolumeAccess {
        volumeAccess[volumeID] ?? AFPVolumeAccess()
    }

    public init(
        serverName: String,
        interface: String = "",
        localNode: UInt8 = 0,
        network: UInt16 = 0xFF00,
        enableAppleTalk: Bool = true,
        enableTCP: Bool = false,
        tcpHost: String = "0.0.0.0",
        tcpPort: UInt16 = 548,
        advertisedTCPAddresses: [String] = [],
        enableBonjour: Bool = true,
        enableSLP: Bool = true,
        slpPort: UInt16 = SLPConstants.port,
        machineType: String = "AfterTalk",
        supportedVersions: [String] = ["AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"],
        supportedUAMs: [String] = ["No User Authent"],
        transportUAMPolicy: AFPTransportUAMPolicy = .uniform,
        macEncoding: MacScriptEncoding = .macRoman,
        unicodeNormalization: AFPUnicodeNormalization = .nfc,
        serverFlags: UInt16 = AFPServerFlags.supportsCopyFile | AFPServerFlags.supportsServerMessages,
        allowGuest: Bool = true,
        users: [AFPServerUser] = [],
        userStore: (any AFPServerUserStore)? = nil,
        passwordChangeHandler: (@Sendable (_ username: String, _ newPasswordBytes: [UInt8]) async throws -> Void)? = nil,
        minimumPasswordLength: Int = 0,
        disallowSamePassword: Bool = false,
        sessionTiming: ASPServerTiming = .standard,
        loginMessage: String = "",
        volumeAccess: [UInt16: AFPVolumeAccess] = [:]
    ) {
        self.serverName = serverName
        self.interface = interface
        self.localNode = localNode
        self.network = network
        self.enableAppleTalk = enableAppleTalk
        self.enableTCP = enableTCP
        self.tcpHost = tcpHost
        self.tcpPort = tcpPort
        self.advertisedTCPAddresses = advertisedTCPAddresses
        self.enableBonjour = enableBonjour
        self.enableSLP = enableSLP
        self.slpPort = slpPort
        self.machineType = machineType
        self.supportedVersions = supportedVersions
        self.supportedUAMs = supportedUAMs
        self.transportUAMPolicy = transportUAMPolicy
        self.macEncoding = macEncoding
        self.unicodeNormalization = unicodeNormalization
        self.serverFlags = serverFlags
        self.allowGuest = allowGuest
        self.users = users
        self.userStore = userStore
        self.passwordChangeHandler = passwordChangeHandler
        self.minimumPasswordLength = minimumPasswordLength
        self.disallowSamePassword = disallowSamePassword
        self.sessionTiming = sessionTiming
        self.loginMessage = loginMessage
        self.volumeAccess = volumeAccess
    }

    /// True when the server is backed by a mutable user store or password-change callback,
    /// enabling `FPChangePassword` (`0x24`) and advertising `SupportsChgPwd` (`0x0002`).
    public var supportsPasswordChange: Bool {
        userStore != nil || (passwordChangeHandler != nil && !users.isEmpty)
    }

    /// Canonical single-source-of-truth default values shared by `AfterTalkCLI`,
    /// `AfterTalkGUI`, and `AfterTalkMCP` (`StandaloneMCPBackend` and `GUIMCPBackend`).
    public enum Defaults {
        public static var serverName: String { ComputerName.system }
        public static let localNode: UInt8 = 0
        public static let network: UInt16 = 0xFF00
        public static let enableAppleTalk = true
        public static let enableTCP = false
        public static let tcpHost = "0.0.0.0"
        public static let tcpPort: UInt16 = 548
        public static let enableBonjour = true
        public static let enableSLP = true
        public static let slpPort: UInt16 = SLPConstants.port
        public static let machineType = "AfterTalk"
        public static let supportedVersions = ["AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"]
        public static let allowGuest = true
        public static let allowChangePassword = true
        public static let minimumPasswordLength = 0
        public static let disallowSamePassword = false
        public static let loginMessage = ""
        public static let transportUAMPolicy: AFPTransportUAMPolicy = .uniform
        public static let macEncoding: MacScriptEncoding = .macRoman
        public static let unicodeNormalization: AFPUnicodeNormalization = .nfc
        public static let legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none
        public static let autoRestoreTypeCreator: Bool = false
    }

    /// Build an ``AFPServerConfig`` from normalized frontend options so `AfterTalkCLI`,
    /// `AfterTalkGUI`, and `AfterTalkMCP` share identical defaults, UAM derivation,
    /// `FPChangePassword` wiring (`SupportsChgPwd` `0x0002`, AFP 2.1 p. 9), and
    /// Phase 1 LocalTalk (`LToUDP`/`TashTalk`) network normalization.
    ///
    /// - Parameters:
    ///   - serverName: Chooser / Bonjour / SLP server display name (defaults to ``Defaults/serverName`` when empty).
    ///   - interface: AppleTalk interface or transport spec (`"en0"`, `"ltoudp:..."`, `"tashtalk:..."`).
    ///   - localNode: Preferred AppleTalk node (`0` = dynamic AARP acquisition per *Inside AppleTalk* Ch. 2).
    ///   - network: Startup AppleTalk network number (automatically normalized to `0` for Phase 1 LToUDP/TashTalk).
    ///   - enableAppleTalk: Enable AppleTalk ASP/DDP serving.
    ///   - enableTCP: Enable AFP-over-TCP/DSI serving.
    ///   - tcpHost: Local TCP bind host (defaults to `"0.0.0.0"` when empty).
    ///   - tcpPort: Local TCP/DSI port (default `548`; `0` for OS-assigned ephemeral port).
    ///   - advertisedTCPAddresses: Explicit IPv4 addresses advertised in `FPGetSrvrInfo`.
    ///   - enableBonjour: Advertise `_afpovertcp._tcp` via Bonjour when `enableTCP` is `true`.
    ///   - enableSLP: Advertise `service:afpovertcp://` via SLP UDP 427 when `enableTCP` is `true`.
    ///   - slpPort: UDP port for SLP Service Agent (default `427`).
    ///   - machineType: Machine type string returned in `FPGetSrvrInfo`.
    ///   - supportedVersions: AFP version strings advertised in `FPGetSrvrInfo`.
    ///   - allowGuest: Allow `"No User Authent"` logins.
    ///   - users: Registered user accounts.
    ///   - allowChangePassword: Offer `FPChangePassword` (`0x24`, flag `SupportsChgPwd` `0x0002`) to the
    ///     users whose `canChangePassword` is set. Needs `savePassword`.
    ///   - savePassword: Keeps a new password (Mac Roman bytes) where the next start finds it. If it
    ///     throws, the change fails. Without it nobody can change a password, because the old one would
    ///     come back with the next start.
    ///   - minimumPasswordLength: Minimum password byte length for `FPChangePassword` (`0` = unlimited).
    ///   - disallowSamePassword: Reject changing to the identical password with `-5040`.
    ///   - loginMessage: Optional `FPGetSrvrMsg(type: .login)` greeting string.
    ///   - volumeAccess: Per-volume access overrides keyed by volume ID.
    ///   - volumeStateDirectory: See ``volumeStateDirectory``.
    public static func build(
        serverName: String = Defaults.serverName,
        interface: String = "",
        localNode: UInt8 = Defaults.localNode,
        network: UInt16 = Defaults.network,
        enableAppleTalk: Bool = Defaults.enableAppleTalk,
        enableTCP: Bool = Defaults.enableTCP,
        tcpHost: String = Defaults.tcpHost,
        tcpPort: UInt16 = Defaults.tcpPort,
        advertisedTCPAddresses: [String] = [],
        enableBonjour: Bool = Defaults.enableBonjour,
        enableSLP: Bool = Defaults.enableSLP,
        slpPort: UInt16 = Defaults.slpPort,
        machineType: String = Defaults.machineType,
        supportedVersions: [String] = Defaults.supportedVersions,
        supportedUAMs: [String]? = nil,
        transportUAMPolicy: AFPTransportUAMPolicy = Defaults.transportUAMPolicy,
        macEncoding: MacScriptEncoding = Defaults.macEncoding,
        unicodeNormalization: AFPUnicodeNormalization = Defaults.unicodeNormalization,
        allowGuest: Bool = Defaults.allowGuest,
        users: [AFPServerUser] = [],
        allowChangePassword: Bool = Defaults.allowChangePassword,
        savePassword: InMemoryAFPUserStore.Save? = nil,
        minimumPasswordLength: Int = Defaults.minimumPasswordLength,
        disallowSamePassword: Bool = Defaults.disallowSamePassword,
        sessionTiming: ASPServerTiming = .standard,
        loginMessage: String = Defaults.loginMessage,
        volumeAccess: [UInt16: AFPVolumeAccess] = [:],
        volumeStateDirectory: URL? = nil
    ) -> AFPServerConfig {
        let trimmedName = trimWhitespace(serverName)
        let effectiveName = trimmedName.isEmpty ? Defaults.serverName : trimmedName
        let trimmedHost = trimWhitespace(tcpHost)
        let effectiveHost = trimmedHost.isEmpty ? Defaults.tcpHost : trimmedHost
        let trimmedInterface = trimWhitespace(interface)
        let effectiveInterface = enableAppleTalk ? trimmedInterface : ""

        // Phase 1 LocalTalk transports (LToUDP, TashTalk) use network 0 unless a router seeds them.
        let isLocalTalkTransport = LToUDPConstants.parseSpec(effectiveInterface) != nil
            || TashTalkConstants.parseSpec(effectiveInterface) != nil
        let effectiveNetwork: UInt16 = isLocalTalkTransport ? 0 : network

        var userStore: (any AFPServerUserStore)?
        if allowChangePassword, let savePassword, users.contains(where: \.canChangePassword) {
            userStore = InMemoryAFPUserStore(users: users, save: savePassword)
        }
        let effectiveUAMs = supportedUAMs ?? (users.isEmpty ? [AFPServerUAM.guest.rawValue] : AFPServerUAM.allNames)

        var config = AFPServerConfig(
            serverName: effectiveName,
            interface: effectiveInterface,
            localNode: localNode,
            network: effectiveNetwork,
            enableAppleTalk: enableAppleTalk,
            enableTCP: enableTCP,
            tcpHost: effectiveHost,
            tcpPort: tcpPort,
            advertisedTCPAddresses: advertisedTCPAddresses,
            enableBonjour: enableBonjour,
            enableSLP: enableSLP,
            slpPort: slpPort,
            machineType: trimWhitespace(machineType).isEmpty ? Defaults.machineType : machineType,
            supportedVersions: supportedVersions.isEmpty ? Defaults.supportedVersions : supportedVersions,
            supportedUAMs: effectiveUAMs,
            transportUAMPolicy: transportUAMPolicy,
            macEncoding: macEncoding,
            unicodeNormalization: unicodeNormalization,
            allowGuest: allowGuest,
            users: users,
            userStore: userStore,
            minimumPasswordLength: max(0, minimumPasswordLength),
            disallowSamePassword: disallowSamePassword,
            sessionTiming: sessionTiming,
            loginMessage: loginMessage
        )
        config.volumeAccess = volumeAccess
        config.volumeStateDirectory = volumeStateDirectory
        return config
    }

    /// Build a normalized list of ``AFPServerUser`` entries from an optional single
    /// username/password pair plus an optional array of additional `(username, password)` tuples.
    public static func makeUsers(
        username: String? = nil,
        password: String = "",
        additional: [(username: String, password: String)] = [],
        canChangePassword: Bool = Defaults.allowChangePassword
    ) -> [AFPServerUser] {
        var result: [AFPServerUser] = []
        if let raw = username {
            let trimmed = trimWhitespace(raw)
            if !trimmed.isEmpty {
                result.append(AFPServerUser(username: trimmed, password: password, canChangePassword: canChangePassword))
            }
        }
        for pair in additional {
            let trimmed = trimWhitespace(pair.username)
            if !trimmed.isEmpty && !result.contains(where: { MacRomanFastRelString.equal($0.username, trimmed) }) {
                result.append(AFPServerUser(username: trimmed, password: pair.password, canChangePassword: canChangePassword))
            }
        }
        return result
    }

    private static func trimWhitespace(_ value: String) -> String {
        let trimmedScalars = value.unicodeScalars
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
            .drop(while: { $0.properties.isWhitespace })
            .reversed()
        return String(String.UnicodeScalarView(trimmedScalars))
    }

    /// The UAMs the server answers to and advertises on local LAN / TCP sessions:
    /// of `supportedUAMs`, the ones it implements and can use (guest only when
    /// `allowGuest == true`, password UAMs only when there are users or a `userStore`).
    ///
    /// Per *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-28–13-29 and 13-95, omitting
    /// `"No User Authent"` prevents local LAN Chooser clients from attempting Guest
    /// login, and `FPLogin` rejects unlisted UAMs with `kFPBadUAM (-5002)`.
    public var advertisedUAMs: [String] {
        let hasUsers = !users.isEmpty || userStore != nil
        return supportedUAMs.filter { uam in
            switch AFPServerUAM(name: uam) {
            case .guest: allowGuest
            case .cleartext, .randnum, .twoWayRandnum, .dhcast128, .dhx2: hasUsers
            case nil: false
            }
        }
    }

    /// The UAMs advertised in `FPGetSrvrInfo` (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-95)
    /// and accepted in `FPLogin` / `FPLoginExt` (pp. 13-104–13-105) for a specific session
    /// origin and wire transport (`Netatalk #3280`).
    ///
    /// - Evaluates ``transportUAMPolicy`` for `transport` (`.localTalk`, `.etherTalk`, or `.tcp`),
    ///   falling back to `supportedUAMs` when no per-transport override is set.
    /// - Filters each UAM against server capabilities (`allowGuest` for `"No User Authent"`,
    ///   registered users / `userStore` for password UAMs).
    /// - Preserves the verified P2P peer Guest (`"No User Authent"`) bypass so disabling Guest
    ///   or tightening TCP UAMs never locks out cryptographically verified P2P peers.
    public func advertisedUAMs(for origin: AFPSessionOrigin, transport: AFPTransportKind = .etherTalk) -> [String] {
        let hasUsers = !users.isEmpty || userStore != nil
        let candidates = transportUAMPolicy.candidateUAMs(for: transport, fallback: supportedUAMs)
        var uams = candidates.filter { uam in
            switch AFPServerUAM(name: uam) {
            case .guest: allowGuest
            case .cleartext, .randnum, .twoWayRandnum, .dhcast128, .dhx2: hasUsers
            case nil: false
            }
        }
        // Verified P2P peers always receive Guest ("No User Authent") bypass regardless of LAN allowGuest.
        if origin.isVerifiedP2PPeer && !uams.contains(where: { AFPServerUAM(name: $0) == .guest }) {
            uams.insert(AFPServerUAM.guest.rawValue, at: 0)
        }
        return uams
    }
}

/// What identifies one ASP `OpenSess` request (*Inside AppleTalk, 2nd Ed.*, Ch. 11 Fig. 11-10).
public struct AFPSessionOpening: Hashable, Sendable {
    /// Where the request came from.
    public var source: AppleTalkAddress
    /// Its ATP transaction ID (Ch. 9).
    public var transactionID: UInt16
    /// Its ATP user bytes: the function, the workstation session socket and the ASP version.
    public var userBytes: UInt32

    public init(source: AppleTalkAddress, transactionID: UInt16, userBytes: UInt32) {
        self.source = source
        self.transactionID = transactionID
        self.userBytes = userBytes
    }
}

/// Effective access level for a shared folder for a given session/peer/user.
public enum AFPShareAccessLevel: String, Codable, CaseIterable, Sendable {
    /// Omitted from FPGetSrvrParms and refused in FPOpenVol.
    case hidden = "hidden"
    /// Visible and browsable; writes, deletes, and renames are refused.
    case readOnly = "read_only"
    /// Full read/write access (unless the underlying volume itself is read-only).
    case readWrite = "read_write"

    func lesser(_ other: AFPShareAccessLevel) -> AFPShareAccessLevel {
        switch (self, other) {
        case (.hidden, _), (_, .hidden): .hidden
        case (.readOnly, _), (_, .readOnly): .readOnly
        case (.readWrite, .readWrite): .readWrite
        }
    }

    public var displayLabel: String {
        switch self {
        case .hidden: return "Hidden"
        case .readOnly: return "Read-Only"
        case .readWrite: return "Read & Write"
        }
    }
}

/// Default P2P audience for a shared folder (overridable per Trusted Peer).
public enum AFPP2PAudience: String, Codable, CaseIterable, Sendable {
    case localLANOnly = "local_only"
    case trustedReadOnly = "trusted_ro"
    case trustedReadWrite = "trusted_rw"
    case publicReadOnly = "public_ro"

    public var displayLabel: String {
        switch self {
        case .localLANOnly: return "Local LAN only"
        case .trustedReadOnly: return "Trusted Peers (Read-only)"
        case .trustedReadWrite: return "Trusted Peers (Read & Write)"
        case .publicReadOnly: return "Public & Trusted (Read-Only)"
        }
    }
}

/// Backing storage kind for a configured AFP shared volume.
///
/// - `folder`: Standard host filesystem directory (``LocalFilesystemVolume``), supporting
///   optional read-only mode, Time Machine `_adisk._tcp.` advertisement, and quota caps.
/// - `diskImage`: Read-only classic Mac HFS disk image (``DiskImageVolume``) parsed from
///   `.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`, or NDIF containers. Always read-only
///   (`kReadOnly` / `kFPVolLocked` `-5031`) and never a Time Machine target.
/// - `remoteAFP`: Live AFP-over-TCP (DSI) proxy volume (``RemoteAFPProxyVolume``) bridging
///   an upstream TCP-only AFP server (Mac OS X 10.6+, Netatalk, NAS) with zero host OS mounting.
public enum AFPSharedVolumeKind: String, Codable, CaseIterable, Sendable {
    case folder = "folder"
    case diskImage = "disk_image"
    case remoteAFP = "remote_afp"

    public var displayLabel: String {
        switch self {
        case .folder: return "Folder"
        case .diskImage: return "Disk Image"
        case .remoteAFP: return "Remote AFP (TCP)"
        }
    }
}

/// Persisted per-share volume configuration shared across frontends (`AfterTalkGUI`,
/// `AfterTalkCLI`, `AfterTalkMCP`), including read-only classic disk image shares,
/// bridged AFP-over-TCP proxy shares, native Time Machine AFP target status (`_adisk._tcp.`),
/// and optional volume quota cap in megabytes.
public struct AFPSharedVolumeConfig: Identifiable, Codable, Equatable, Sendable {
    /// Megabytes per gigabyte (`1024 MiB = 1 GiB`, matching binary AFP/Time Machine byte math).
    public static let megabytesPerGigabyte: UInt64 = 1024

    public let id: UUID
    public var name: String
    public var path: String
    public var kind: AFPSharedVolumeKind
    public var p2pAudience: AFPP2PAudience
    public var isReadOnly: Bool
    /// When `true` (and volume is a writable folder), advertise this share via Bonjour `_adisk._tcp.`.
    public var isTimeMachineTarget: Bool
    /// Optional volume size cap in megabytes (`nil` = unlimited; ignored for read-only disk images and remote AFP proxies).
    public var quotaMegabytes: UInt64?
    /// Per-volume legacy 2 GB / 4 GB free-space cap for System 7 / Mac OS 8–9 (`Netatalk #3038`).
    public var legacyVolumeSizeCap: AFPLegacyVolumeSizeCap
    /// Optional Fix-a-Fork automatic HFS Type/Creator restoration for host files lacking FinderInfo.
    public var autoRestoreTypeCreator: Bool
    /// Upstream AFP-over-TCP proxy settings when `kind == .remoteAFP` (secrets stripped before disk persistence).
    public var remoteAFPConfig: RemoteAFPProxyConfig?
    /// Guests may read but not change files (the default), while signed-in users keep the
    /// volume's own access.
    public var guestReadOnly: Bool

    /// Convenience predicate returning `true` when this share is backed by a classic Mac disk image.
    public var isDiskImage: Bool {
        kind == .diskImage
    }

    /// Convenience predicate returning `true` when this share bridges an upstream AFP-over-TCP volume.
    public var isRemoteAFP: Bool {
        kind == .remoteAFP
    }

    public init(
        id: UUID = UUID(),
        name: String,
        path: String,
        kind: AFPSharedVolumeKind = .folder,
        p2pAudience: AFPP2PAudience = .localLANOnly,
        isReadOnly: Bool = false,
        isTimeMachineTarget: Bool = false,
        quotaMegabytes: UInt64? = nil,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none,
        autoRestoreTypeCreator: Bool = false,
        remoteAFPConfig: RemoteAFPProxyConfig? = nil,
        guestReadOnly: Bool = true
    ) {
        self.guestReadOnly = guestReadOnly
        self.id = id
        self.name = name
        self.path = path
        self.kind = kind
        self.p2pAudience = p2pAudience
        self.isReadOnly = (kind == .diskImage) ? true : isReadOnly
        self.isTimeMachineTarget = (kind != .folder) ? false : isTimeMachineTarget
        self.quotaMegabytes = (kind != .folder) ? nil : ((quotaMegabytes ?? 0) > 0 ? quotaMegabytes : nil)
        self.legacyVolumeSizeCap = legacyVolumeSizeCap
        self.autoRestoreTypeCreator = (kind != .folder) ? false : autoRestoreTypeCreator
        self.remoteAFPConfig = (kind == .remoteAFP) ? remoteAFPConfig : nil
    }

    /// Who may open the volume, and whether guests may change files on it.
    ///
    /// - Parameter serverReadOnly: Whether the server allows no changes on any volume.
    public func access(allowGuest: Bool, serverReadOnly: Bool = false) -> AFPVolumeAccess {
        AFPVolumeAccess(
            guestAllowed: allowGuest,
            guestReadOnly: serverReadOnly || isReadOnly || isDiskImage || guestReadOnly,
            p2pAudience: p2pAudience
        )
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        let decodedKind = try c.decodeIfPresent(AFPSharedVolumeKind.self, forKey: .kind) ?? .folder
        kind = decodedKind
        p2pAudience = try c.decodeIfPresent(AFPP2PAudience.self, forKey: .p2pAudience) ?? .localLANOnly
        let decodedRO = try c.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? false
        isReadOnly = (decodedKind == .diskImage) ? true : decodedRO
        let decodedTM = try c.decodeIfPresent(Bool.self, forKey: .isTimeMachineTarget) ?? false
        isTimeMachineTarget = (decodedKind != .folder) ? false : decodedTM
        let decodedQuota = try c.decodeIfPresent(UInt64.self, forKey: .quotaMegabytes)
        quotaMegabytes = (decodedKind != .folder) ? nil : ((decodedQuota ?? 0) > 0 ? decodedQuota : nil)
        legacyVolumeSizeCap = try c.decodeIfPresent(AFPLegacyVolumeSizeCap.self, forKey: .legacyVolumeSizeCap) ?? .none
        let decodedFixAFork = try c.decodeIfPresent(Bool.self, forKey: .autoRestoreTypeCreator) ?? false
        autoRestoreTypeCreator = (decodedKind != .folder) ? false : decodedFixAFork
        remoteAFPConfig = (decodedKind == .remoteAFP)
            ? try c.decodeIfPresent(RemoteAFPProxyConfig.self, forKey: .remoteAFPConfig)?.withoutSecrets()
            : nil
        guestReadOnly = try c.decodeIfPresent(Bool.self, forKey: .guestReadOnly) ?? true
    }

    /// Editable gigabytes string for Settings → AppleShare `Max Size (GB)` input fields.
    /// Empty string represents unlimited (`quotaMegabytes == nil`).
    public var quotaGigabytesText: String {
        guard let mb = quotaMegabytes, mb > 0 else { return "" }
        let gb = max(1, (mb + Self.megabytesPerGigabyte / 2) / Self.megabytesPerGigabyte)
        return "\(gb)"
    }

    /// Concise human-readable quota label (e.g., `"500 GB"`, `"1.5 GB"`, or `"512 MB"`),
    /// or `nil` when unlimited. Pure integer arithmetic (100% WASI-safe).
    public var quotaDisplayLabel: String? {
        guard let mb = quotaMegabytes, mb > 0 else { return nil }
        if mb >= Self.megabytesPerGigabyte && mb % Self.megabytesPerGigabyte == 0 {
            return "\(mb / Self.megabytesPerGigabyte) GB"
        }
        if mb >= Self.megabytesPerGigabyte {
            let tenths = (mb &* 10 &+ Self.megabytesPerGigabyte / 2) / Self.megabytesPerGigabyte
            let whole = tenths / 10
            let frac = tenths % 10
            return frac == 0 ? "\(whole) GB" : "\(whole).\(frac) GB"
        }
        return "\(mb) MB"
    }

    /// Parse a user-entered gigabytes string (empty or `0` → `nil` = unlimited) into megabytes.
    public static func quotaMegabytes(fromGigabytesText text: String) -> UInt64? {
        let digits = text.filter(\.isNumber)
        guard !digits.isEmpty, let gb = UInt64(digits), gb > 0 else { return nil }
        let (mb, overflow) = gb.multipliedReportingOverflow(by: megabytesPerGigabyte)
        return overflow ? UInt64.max : mb
    }
}

/// Who may open a volume, and how.
public struct AFPVolumeAccess: Sendable, Equatable {
    /// Guests may open the volume (on local LAN).
    public var guestAllowed: Bool
    /// Guests may open it, but not change it (on local LAN). The default: a guest is anyone who
    /// can reach the server.
    public var guestReadOnly: Bool
    /// The volume password (FPOpenVol; at most 8 bytes, compared exactly).
    public var password: [UInt8]?
    /// Whether this volume contains Apple II ProDOS / GS/OS configuration info (`HasConfigInfo`,
    /// bit 0 `0x01` of the volume flags byte in `FPGetSrvrParms` under AFP 2.0+;
    /// *Inside AppleTalk, Second Edition* Ch. 13 pp. 13-98–13-99).
    public var hasConfigInfo: Bool
    /// Default P2P audience when no per-peer override is configured.
    public var p2pAudience: AFPP2PAudience
    /// Per-peer overrides keyed by peer ID (hex).
    public var peerOverrides: [String: AFPShareAccessLevel]
    /// Per-user overrides keyed by lowercase AFP username.
    public var userOverrides: [String: AFPShareAccessLevel]

    public init(
        guestAllowed: Bool = true,
        guestReadOnly: Bool = true,
        password: [UInt8]? = nil,
        hasConfigInfo: Bool = false,
        p2pAudience: AFPP2PAudience = .localLANOnly,
        peerOverrides: [String: AFPShareAccessLevel] = [:],
        userOverrides: [String: AFPShareAccessLevel] = [:]
    ) {
        self.guestAllowed = guestAllowed
        self.guestReadOnly = guestReadOnly
        self.password = password.map { Array($0.prefix(8)) }
        self.hasConfigInfo = hasConfigInfo
        self.p2pAudience = p2pAudience
        self.peerOverrides = peerOverrides
        self.userOverrides = userOverrides
    }

    /// Resolve effective access for a session on this volume.
    public func effectiveAccess(
        origin: AFPSessionOrigin,
        username: String?,
        isGuest: Bool,
        volumeReadOnly: Bool
    ) -> AFPShareAccessLevel {
        let base: AFPShareAccessLevel
        switch origin {
        case .localLAN:
            if !isGuest, let name = username,
               let override = userOverrides.first(where: { MacRomanFastRelString.equal($0.key, name) })?.value {
                base = override
            } else if isGuest {
                if !guestAllowed {
                    return .hidden
                }
                base = guestReadOnly ? .readOnly : .readWrite
            } else {
                base = .readWrite
            }

        case .p2pTrusted(let peerID, _):
            if let override = peerOverrides[peerID] {
                base = override
            } else {
                switch p2pAudience {
                case .localLANOnly: base = .hidden
                case .trustedReadOnly, .publicReadOnly: base = .readOnly
                case .trustedReadWrite: base = .readWrite
                }
            }

        case .p2pPublicGuest(let peerID, _):
            if let override = peerOverrides[peerID] {
                base = override == .readWrite ? .readOnly : override
            } else {
                base = (p2pAudience == .publicReadOnly) ? .readOnly : .hidden
            }
        }

        if base == .readWrite && volumeReadOnly {
            return .readOnly
        }
        return base
    }
}

/// GetSrvrInfo Flags word bits (AFP 2.1 / 2.2 / 3.0–3.2; *Apple Filing Protocol Reference* `FPGetSrvrInfo`).
public enum AFPServerFlags {
    public static let supportsCopyFile: UInt16 = 1 << 0
    public static let supportsChangePassword: UInt16 = 1 << 1
    public static let dontAllowSavePassword: UInt16 = 1 << 2
    public static let supportsServerMessages: UInt16 = 1 << 3
    public static let supportsServerSignature: UInt16 = 1 << 4
    public static let supportsTCP: UInt16 = 1 << 5
    public static let supportsServerNotifications: UInt16 = 1 << 6
    public static let supportsReconnect: UInt16 = 1 << 7
    public static let supportsOpenDirectory: UInt16 = 1 << 8
    public static let supportsUTF8ServerName: UInt16 = 1 << 9
}

/// `FPGetVolParms` / `FPOpenVol` Volume Attributes bitmap (`VOLPBIT_ATTR_*`).
///
/// Authoritative references:
/// - *Inside AppleTalk, Second Edition* (1990), Ch. 13, pp. 13-102–13-103 (bit 0 `ReadOnly`)
/// - *AppleTalk Filing Protocol Version 2.1*, p. 8 (bits 1–4)
/// - *Apple Filing Protocol Reference* (AFP 3.0–3.2, `FPGetVolParms` Volume Attributes; bits 5–13)
/// - Netatalk `include/atalk/volume.h` (`VOLPBIT_ATTR_*`)
public enum AFPVolumeAttributes {
    /// Bit 0 (`0x0001`): Volume is read-only (`kReadOnly`).
    public static let readOnly: UInt16 = 1 << 0
    /// Bit 1 (`0x0002`): Volume requires a volume password (`kHasVolumePassword`).
    public static let hasVolumePassword: UInt16 = 1 << 1
    /// Bit 2 (`0x0004`): Volume supports persistent file IDs (`kSupportsFileIDs`).
    public static let supportsFileIDs: UInt16 = 1 << 2
    /// Bit 3 (`0x0008`): Volume supports `FPCatSearch` (`kSupportsCatSearch`).
    public static let supportsCatSearch: UInt16 = 1 << 3
    /// Bit 4 (`0x0010`): Volume supports blank access privileges (`kSupportsBlankAccessPrivs`).
    public static let supportsBlankAccessPrivs: UInt16 = 1 << 4
    /// Bit 5 (`0x0020`): Volume supports AFP 3.0+ UNIX privileges (`kSupportsUnixPrivs`).
    public static let supportsUnixPrivs: UInt16 = 1 << 5
    /// Bit 6 (`0x0040`): Volume supports AFP 3.0+ UTF-8 names (`kSupportsUTF8Names`).
    public static let supportsUTF8Names: UInt16 = 1 << 6
    /// Bit 7 (`0x0080`): Volume does not support network user IDs (`kNoNetworkUserIDs`).
    public static let noNetworkUserIDs: UInt16 = 1 << 7
    /// Bit 8 (`0x0100`): Default POSIX privileges inherited from parent (`kDefaultPrivsFromParent`).
    public static let defaultPrivsFromParent: UInt16 = 1 << 8
    /// Bit 9 (`0x0200`): Volume does not implement `FPExchangeFiles` (`kNoExchangeFiles`).
    public static let noExchangeFiles: UInt16 = 1 << 9
    /// Bit 10 (`0x0400`): Volume supports AFP 3.2 extended attributes (`kSupportsExtAttrs`).
    public static let supportsExtAttrs: UInt16 = 1 << 10
    /// Bit 11 (`0x0800`): Volume supports AFP 3.2 ACLs / UUIDs (`kSupportsACLs`).
    public static let supportsACLs: UInt16 = 1 << 11
    /// Bit 12 (`0x1000`): Volume names are case-sensitive (`kCaseSensitive`).
    public static let caseSensitive: UInt16 = 1 << 12
    /// Bit 13 (`0x2000`): Volume supports AFP 3.2+ Time Machine lock stealing (`kSupportsTMLockSteal`).
    public static let supportsTMLockSteal: UInt16 = 1 << 13
}

/// The user authentication methods this server implements.
///
/// Verified against AppleShare Client 3.8.8/3.9.4 (`AppleShareClientAPI :: AFPGetBestAccessMethod @ 10000ebc`,
/// preference order `DHCAST128 > 2-Way Randnum > Randnum > Cleartxt > Guest`), AppleShare IP 6.2.0
/// (`Login__10AFPRequest @ 1007f708` passthrough for pluggable UAMs), and *Apple Filing Protocol Reference*
/// (AFP 3.1+ `"DHX2"` UAM).
public enum AFPServerUAM: String, CaseIterable, Sendable {
    case guest = "No User Authent"
    case cleartext = "Cleartxt Passwrd"
    case randnum = "Randnum Exchange"
    case twoWayRandnum = "2-Way Randnum exchange"
    case dhcast128 = "DHCAST128"
    case dhx2 = "DHX2"

    /// UAM names compare case-insensitively per *Inside AppleTalk* p. 13-28 and ASIP 6.2.0
    /// (`Login__10AFPRequest @ 1007f708` using `FastRelString`).
    public init?(name: String) {
        guard let match = Self.allCases.first(where: { MacRomanFastRelString.equal($0.rawValue, name) }) else { return nil }
        self = match
    }

    /// Every UAM, in the order a server lists them.
    public static let allNames = allCases.map(\.rawValue)
}

/// A registered user. The password is the bytes the client's UAM sends
/// (at most 8 bytes for Cleartext / Randnum / 2-Way Randnum; up to 64 bytes
/// for DHCAST128; AFP compares user names via MacRoman `FastRelString` and
/// passwords byte-for-byte). Never logged.
public struct AFPServerUser: Sendable, Hashable, CustomStringConvertible {
    public let username: String
    public let passwordBytes: [UInt8]
    /// Whether this user is permitted to call `FPChangePassword` (`0x24`).
    /// When `false`, `FPChangePassword` returns `kFPAccessDenied (-5000)` per ASIP 6.2.0 `10103fe4`.
    public var canChangePassword: Bool
    /// When `true`, login authenticates into restricted password-change state and returns
    /// `kFPPwdExpiredErr (-5042)` (AFP 2.1 p. 9; AppleShare 3.8.8 `PACK -4096 @ 0x0c62`).
    public var passwordExpired: Bool
    /// When `true`, login authenticates into restricted password-change state and returns
    /// `kFPPwdNeedsChangeErr (-5045)` (AFP 2.1 p. 9; AppleShare 3.8.8 `PACK -4096 @ 0x0c62`).
    public var passwordNeedsChange: Bool

    /// A password given as text is its MacRoman bytes.
    public init(
        username: String,
        password: String,
        canChangePassword: Bool = true,
        passwordExpired: Bool = false,
        passwordNeedsChange: Bool = false
    ) {
        self.username = username
        self.passwordBytes = Array(MacRomanCodec.encode(password) ?? Data(password.utf8))
        self.canChangePassword = canChangePassword
        self.passwordExpired = passwordExpired
        self.passwordNeedsChange = passwordNeedsChange
    }

    public init(
        username: String,
        passwordBytes: [UInt8],
        canChangePassword: Bool = true,
        passwordExpired: Bool = false,
        passwordNeedsChange: Bool = false
    ) {
        self.username = username
        self.passwordBytes = passwordBytes
        self.canChangePassword = canChangePassword
        self.passwordExpired = passwordExpired
        self.passwordNeedsChange = passwordNeedsChange
    }

    public var password: String { MacRomanCodec.decode(Data(passwordBytes)) ?? "" }

    /// The user name only: a password never reaches a log line.
    public var description: String { "AFPServerUser(\(username))" }
}

/// Mutable user/password backing store for `AFPServer`, enabling `FPChangePassword` (`0x24`).
///
/// Implementing this protocol (or supplying `AFPServerConfig.passwordChangeHandler`) opts the
/// server into advertising `AFPServerFlags.supportsChangePassword` (`0x0002`) in `FPGetSrvrInfo`
/// while preserving read-only compatibility for servers configured with only `AFPServerConfig.users`.
public protocol AFPServerUserStore: Sendable {
    /// Look up a user by MacRoman username bytes using ASIP 6.2.0 `FastRelString` equality.
    func findUser(macRomanName: [UInt8]) async -> AFPServerUser?
    /// Return all registered users (for `FPMapID` / `FPMapName` and user ID assignment).
    func allUsers() async -> [AFPServerUser]
    /// Persist a verified password change for `username`, clearing any expired/needs-change flags.
    func updatePassword(username: String, newPasswordBytes: [UInt8]) async throws
}

/// The users of a running server. A new password also goes to `save`, if there is one.
public actor InMemoryAFPUserStore: AFPServerUserStore {
    /// Keeps a new password (Mac Roman bytes, never empty) for the next start.
    public typealias Save = @Sendable (_ username: String, _ password: [UInt8]) async throws -> Void

    private var users: [AFPServerUser]
    private let save: Save?
    private var lastChange: Task<Void, any Error>?

    public init(users: [AFPServerUser], save: Save? = nil) {
        self.users = users
        self.save = save
    }

    public func findUser(macRomanName: [UInt8]) -> AFPServerUser? {
        let wanted = MacRomanCodec.decode(macRomanName) ?? String(decoding: macRomanName, as: UTF8.self)
        return users.first { MacRomanFastRelString.equal($0.username, wanted) }
    }

    public func allUsers() -> [AFPServerUser] {
        users
    }

    /// Changes follow one another, so that the last one saved is also the one that counts here.
    public func updatePassword(username: String, newPasswordBytes: [UInt8]) async throws {
        let change = Task { [lastChange] in
            _ = await lastChange?.result
            try await saveAndSet(username: username, newPasswordBytes: newPasswordBytes)
        }
        lastChange = change
        try await change.value
    }

    private func saveAndSet(username: String, newPasswordBytes: [UInt8]) async throws {
        if let save {
            // The UAMs pad a password with zeros. Accounts without a password are refused at the next start.
            let end = newPasswordBytes.lastIndex { $0 != 0 }.map { $0 + 1 } ?? 0
            guard end > 0 else { throw AFPVolumeError(.pwdTooShortErr, "empty password") }
            try await save(username, Array(newPasswordBytes[..<end]))
        }
        guard let index = users.firstIndex(where: { MacRomanFastRelString.equal($0.username, username) }) else {
            throw AFPVolumeError(.paramErr, "unknown user")
        }
        let existing = users[index]
        users[index] = AFPServerUser(
            username: existing.username,
            passwordBytes: newPasswordBytes,
            canChangePassword: existing.canChangePassword,
            passwordExpired: false,
            passwordNeedsChange: false
        )
    }
}
