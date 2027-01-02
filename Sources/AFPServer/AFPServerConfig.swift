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
        let trimmedName = serverName.trimmingWhitespace()
        let effectiveName = trimmedName.isEmpty ? Defaults.serverName : trimmedName
        let trimmedHost = tcpHost.trimmingWhitespace()
        let effectiveHost = trimmedHost.isEmpty ? Defaults.tcpHost : trimmedHost
        let trimmedInterface = interface.trimmingWhitespace()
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
            machineType: machineType.trimmingWhitespace().isEmpty ? Defaults.machineType : machineType,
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
            let trimmed = raw.trimmingWhitespace()
            if !trimmed.isEmpty {
                result.append(AFPServerUser(username: trimmed, password: password, canChangePassword: canChangePassword))
            }
        }
        for pair in additional {
            let trimmed = pair.username.trimmingWhitespace()
            if !trimmed.isEmpty && !result.contains(where: { MacRomanFastRelString.equal($0.username, trimmed) }) {
                result.append(AFPServerUser(username: trimmed, password: pair.password, canChangePassword: canChangePassword))
            }
        }
        return result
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
