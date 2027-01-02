// RouterConfiguration.swift
// AppleTalkRouter
//
// Configuration models, CLI port spec parser, and live snapshot types
// for AfterTalk's Phase 2 AppleTalk Internet Router.

public import Foundation
public import AppleTalkCore

/// Transport type for a router port.
///
/// Classifies each router interface as either a local interior cable port
/// (Phase 2 extended Ethernet or Phase 1 non-extended LocalTalk/ARAP) or an
/// exterior WAN/peer tunnel (RFC 1504 AURP or encrypted P2P), governing
/// RTMP/ZIP seeding and split-horizon rules per *Inside AppleTalk, Second Edition*,
/// Ch. 3 (ELAP, pp. 3-3–3-12), Ch. 5 (RTMP, pp. 5-8–5-26), and Ch. 8 (ZIP, pp. 8-4–8-22).
public enum RouterPortKind: String, Codable, CaseIterable, Sendable {
    /// Raw Ethernet Phase 2 EtherTalk (BPF / AF_PACKET / RawFrameDevice).
    case etherTalk = "ethertalk"
    /// Zero-root raw IEEE 802.3 EtherTalk Phase 2 over IPv4 UDP datagrams
    /// (`UDPEthernetDevice` / QEMU `-netdev dgram` / `l2_hub.py`).
    case udpEthernet = "udp-eth"
    /// Zero-privilege LocalTalk over UDP multicast (239.192.76.84:1954).
    case ltoUDP = "ltoudp"
    /// Native TashTalk USB serial LocalTalk (1 Mbps UART, RTS/CTS, Phase 1 LocalTalk).
    case tashTalk = "tashtalk"
    /// RFC 1504 AURP exterior-router tunnel (UDP 387).
    case aurp = "aurp"
    /// Encrypted P2P Trusted Peer tunnel (WebRTC / STUN-UDP over Trystero/Nostr).
    case p2p = "p2p"
    /// AppleTalk Remote Access Protocol (ARAP 1.0/2.0) async serial / TCP dial-in port.
    case arap = "arap"

    public var displayName: String {
        switch self {
        case .etherTalk: return "EtherTalk"
        case .udpEthernet: return "UDP Ethernet (QEMU)"
        case .ltoUDP: return "LocalTalk over UDP"
        case .tashTalk: return "TashTalk (LocalTalk)"
        case .aurp: return "AURP"
        case .p2p: return "Peer-to-Peer"
        case .arap: return "ARAP Dial-In"
        }
    }

    /// True for exterior routing ports (AURP, P2P) that sync routes/zones via
    /// exterior events rather than local-cable RTMP/ZIP seeding.
    public var isExterior: Bool {
        self == .aurp || self == .p2p
    }

    /// True for ports on which other people's computers send: the ``PacketFirewall`` checks all they send.
    var isFirewalled: Bool {
        isExterior || self == .arap
    }
}

/// Wire-level forwarding and zone-export policy for a router port.
///
/// Used to isolate P2P Trusted Peers and Public Guests cleanly at the router layer.
/// All exterior ports (`.p2p` and `.aurp`) are unconditionally isolated from exterior-to-exterior
/// transit (`.p2p <-> .p2p`, `.p2p <-> .aurp`, and `.aurp <-> .aurp`) inside `AppleTalkRouter` —
/// bridging local LAN ports <-> each exterior peer only.
public struct PortForwardingPolicy: Equatable, Codable, Sendable {
    /// When `false`, prevents forwarding and route export between this exterior port and local
    /// physical LAN ports (EtherTalk, LToUDP, TashTalk, ARAP).
    ///
    /// For `.p2p` exterior ports, even when `allowLocalLANBridge` is `true`, `AppleTalkRouter`
    /// strictly restricts bridging to directly connected local segments (`distance == 0 &&
    /// nextIR == nil` per *Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-8–5-9, Fig. 5-3) and never
    /// leaks or forwards indirect routes learned from external LAN routers (e.g., Apple Internet
    /// Router 3.0 or `jrouter` on GlobalTalk).
    public var allowLocalLANBridge: Bool
    /// Whether this port may reach local AppleShare (AFP/ASP) services.
    public var allowAppleShare: Bool
    /// Whether this port may reach local Virtual LaserWriter (PAP) services.
    public var allowPrinting: Bool
    /// Whether this port belongs to an untrusted Public Guest peer.
    public var isPublicGuest: Bool

    public static let unrestricted = PortForwardingPolicy()

    public init(
        allowLocalLANBridge: Bool = true,
        allowAppleShare: Bool = true,
        allowPrinting: Bool = true,
        isPublicGuest: Bool = false
    ) {
        self.allowLocalLANBridge = allowLocalLANBridge
        self.allowAppleShare = allowAppleShare
        self.allowPrinting = allowPrinting
        self.isPublicGuest = isPublicGuest
    }

    /// Policy for a Trusted Peer (strictly pairwise-isolated from all other exterior ports).
    public static func trustedPeer(
        allowAppleShare: Bool = true,
        allowPrinting: Bool = false,
        allowLocalLANBridge: Bool = false
    ) -> PortForwardingPolicy {
        PortForwardingPolicy(
            allowLocalLANBridge: allowLocalLANBridge,
            allowAppleShare: allowAppleShare,
            allowPrinting: allowPrinting,
            isPublicGuest: false
        )
    }

    /// Restricted policy for an untrusted Public Guest peer.
    public static func publicGuest(
        allowAppleShare: Bool = true,
        allowPrinting: Bool = false
    ) -> PortForwardingPolicy {
        PortForwardingPolicy(
            allowLocalLANBridge: false,
            allowAppleShare: allowAppleShare,
            allowPrinting: allowPrinting,
            isPublicGuest: true
        )
    }
}

/// Seeding behavior for an AppleTalk router port (Inside AppleTalk Ch. 5 & Ch. 8).
public enum RouterSeedMode: String, Codable, CaseIterable, Sendable {
    /// Authoritatively seeds the configured network range and zones.
    case seed = "seed"
    /// Learns network range via RTMP and zones via ZIP from an existing seed router.
    case nonSeed = "nonseed"
    /// Probes for an existing router first; adopts its config if found, otherwise seeds.
    case softSeed = "softseed"

    public var displayName: String {
        switch self {
        case .seed: return "Seed"
        case .nonSeed: return "Non-Seed"
        case .softSeed: return "Soft-Seed"
        }
    }
}

/// Configuration validation and CLI spec parsing errors.
///
/// Enforces Phase 2 extended vs. Phase 1 non-extended AppleTalk invariants per
/// *Inside AppleTalk, Second Edition*, Ch. 4 (pp. 4-6–4-7), Ch. 5 (p. 5-25), and Ch. 8 (p. 8-4).
public enum RouterConfigError: Error, LocalizedError, Equatable, Sendable {
    case invalidPortSpec(String)
    case invalidNetworkRange(String)
    case missingSeedRange(String)
    case missingSeedZones(String)
    case tooManyNonExtendedZones(String)
    case duplicatePortID(String)
    case overlappingRanges(String, String)

    public var errorDescription: String? {
        switch self {
        case .invalidPortSpec(let spec):
            return "Invalid router port specification '\(spec)'. Expected <iface>:<start-end>:<zone> (or <iface>:nonseed)."
        case .invalidNetworkRange(let raw):
            return "Invalid AppleTalk network range '\(raw)'. Expected <net> or <start>-<end> (1...65279)."
        case .missingSeedRange(let id):
            return "Seed port '\(id)' requires a network range."
        case .missingSeedZones(let id):
            return "Seed port '\(id)' requires at least one zone name."
        case .tooManyNonExtendedZones(let id):
            return "Non-extended LocalTalk port '\(id)' supports exactly one zone name."
        case .duplicatePortID(let id):
            return "Duplicate router port ID '\(id)'."
        case .overlappingRanges(let a, let b):
            return "Router ports '\(a)' and '\(b)' have overlapping network ranges."
        }
    }
}

/// Configuration for a single AppleTalk router port.
public struct RouterPortConfig: Identifiable, Equatable, Codable, Sendable {
    public var id: String
    public var kind: RouterPortKind
    /// Interface or endpoint identifier:
    /// - `.etherTalk`: BSD/Linux interface name (e.g. `"en0"`, `"vmenet0"`).
    /// - `.udpEthernet`: Rootless UDP raw Ethernet spec (e.g. `"udp://127.0.0.1:15000"`,
    ///   `"udp-eth://127.0.0.1:15000"`, or `"udp://127.0.0.1:15001@127.0.0.1:15000"`).
    /// - `.ltoUDP`: multicast `"group:port"` (default `"239.192.76.84:1954"`).
    /// - `.tashTalk`: serial device path (e.g. `"/dev/cu.usbserial-FT1234"`, `"/dev/ttyUSB0"`).
    /// - `.aurp`: peer `"host:port"` (default port `387`).
    public var interface: String
    public var seedMode: RouterSeedMode
    public var networkRange: AppleTalkNetworkRange?
    public var zones: [String]
    public var defaultZone: String?
    public var preferredNode: UInt8?
    /// Local UDP port for AURP peering (default 387).
    public var localPort: UInt16
    /// Passive-only listener mode for DHCP-friendly LAN AURP (e.g., BlueSCSI Wi-Fi AIR 3.0).
    public var passiveOnly: Bool
    /// Enable EtherTalk Phase 1 Ethernet II (`0x809B` DDP / `0x80F3` AARP) transition routing
    /// alongside Phase 2 802.3 LLC/SNAP on `.etherTalk` and `.udpEthernet` ports.
    ///
    /// Non-extended LocalTalk ports (`.ltoUDP`, `.tashTalk`) always serve Phase 1 non-extended
    /// RTMP/ZIP automatically regardless of this flag.
    public var phase1TransitionEnabled: Bool
    /// Enable automatic USB hotplug reconnect recovery on `.tashTalk` ports (`tashrouter #12`).
    public var tashTalkHotplugEnabled: Bool
    /// Wire-level forwarding and zone-export policy.
    public var forwardingPolicy: PortForwardingPolicy

    /// Whether this port uses Phase 2 extended addressing (EtherTalk, UDP Ethernet, AURP, P2P) or
    /// non-extended Phase 1 LocalTalk addressing (LToUDP, TashTalk).
    public var isExtended: Bool {
        kind != .ltoUDP && kind != .tashTalk
    }

    /// ``zones`` without the spaces around a name and without empty names, as this port seeds them.
    public var seedZones: [String] {
        zones.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Effective default zone (explicit `defaultZone` if present in `zones`, else first zone).
    public var effectiveDefaultZone: String? {
        if let explicit = defaultZone, !explicit.isEmpty {
            if zones.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, explicit) }) {
                return explicit
            }
        }
        return zones.first
    }

    public init(
        id: String? = nil,
        kind: RouterPortKind,
        interface: String,
        seedMode: RouterSeedMode = .seed,
        networkRange: AppleTalkNetworkRange? = nil,
        zones: [String] = [],
        defaultZone: String? = nil,
        preferredNode: UInt8? = nil,
        localPort: UInt16 = AURPConstants.defaultPort,
        passiveOnly: Bool = false,
        phase1TransitionEnabled: Bool = false,
        tashTalkHotplugEnabled: Bool = true,
        forwardingPolicy: PortForwardingPolicy = .unrestricted
    ) {
        self.id = id ?? "\(kind.rawValue):\(interface)"
        self.kind = kind
        self.interface = interface
        self.seedMode = seedMode
        self.networkRange = networkRange
        self.zones = zones
        self.defaultZone = defaultZone ?? zones.first
        self.preferredNode = preferredNode
        self.localPort = localPort
        self.passiveOnly = passiveOnly
        self.phase1TransitionEnabled = phase1TransitionEnabled
        self.tashTalkHotplugEnabled = tashTalkHotplugEnabled
        self.forwardingPolicy = forwardingPolicy
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, interface, seedMode, networkRange, zones, defaultZone
        case preferredNode, localPort, passiveOnly, phase1TransitionEnabled, tashTalkHotplugEnabled, forwardingPolicy
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.kind = try c.decode(RouterPortKind.self, forKey: .kind)
        self.interface = try c.decode(String.self, forKey: .interface)
        self.seedMode = try c.decode(RouterSeedMode.self, forKey: .seedMode)
        self.networkRange = try c.decodeIfPresent(AppleTalkNetworkRange.self, forKey: .networkRange)
        self.zones = try c.decodeIfPresent([String].self, forKey: .zones) ?? []
        self.defaultZone = try c.decodeIfPresent(String.self, forKey: .defaultZone)
        self.preferredNode = try c.decodeIfPresent(UInt8.self, forKey: .preferredNode)
        self.localPort = try c.decodeIfPresent(UInt16.self, forKey: .localPort) ?? AURPConstants.defaultPort
        self.passiveOnly = try c.decodeIfPresent(Bool.self, forKey: .passiveOnly) ?? false
        self.phase1TransitionEnabled = try c.decodeIfPresent(Bool.self, forKey: .phase1TransitionEnabled) ?? false
        self.tashTalkHotplugEnabled = try c.decodeIfPresent(Bool.self, forKey: .tashTalkHotplugEnabled) ?? true
        self.forwardingPolicy = try c.decodeIfPresent(PortForwardingPolicy.self, forKey: .forwardingPolicy) ?? .unrestricted
    }

    /// Default AppleTalk zone name seeded out of the box when no existing router is found.
    ///
    /// Multiple local ports (EtherTalk, LToUDP, TashTalk) may share the same zone name per
    /// *Inside AppleTalk, Second Edition*, Ch. 7 (p. 7-10) and Ch. 8 (pp. 8-4, 8-8, 8-18–8-20)
    /// as long as their network number ranges are disjoint.
    public static let defaultZoneName: String = "AfterTalk"

    /// Validate a single port configuration against AppleTalk Phase 2 / non-extended rules.
    ///
    /// - Extended ports (EtherTalk Phase 2): cable range `1...65279`, `1...255` zone names
    ///   (*Inside AppleTalk, Second Edition*, Ch. 4 p. 4-6; Ch. 8 p. 8-4).
    /// - Non-extended ports (LToUDP, TashTalk LocalTalk): single network number (`start == end`)
    ///   and exactly 1 zone name (*Inside AppleTalk, Second Edition*, Ch. 4 p. 4-7; Ch. 7 p. 7-10;
    ///   Ch. 8 p. 8-4).
    public func validate() throws {
        if kind.isExterior {
            return
        }
        if kind == .udpEthernet {
            guard UDPEthernetSpec.resolve(interface) != nil else {
                throw RouterConfigError.invalidPortSpec(
                    "UDP Ethernet port '\(id)' requires a valid endpoint (e.g. udp://127.0.0.1:15000 or udp://127.0.0.1:15001@127.0.0.1:15000)."
                )
            }
        }
        if kind == .tashTalk {
            let dev = TashTalkConstants.parseSpec(interface) ?? interface.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !dev.isEmpty else {
                throw RouterConfigError.invalidPortSpec("TashTalk port '\(id)' requires a serial device path or 'auto'.")
            }
        }
        switch seedMode {
        case .seed, .softSeed:
            guard let range = networkRange, range.start >= 1, range.end <= 0xFEFF else {
                throw RouterConfigError.missingSeedRange(id)
            }
            // Non-extended LocalTalk networks have exactly one network number (Inside AppleTalk Ch. 4 p. 4-7).
            if !isExtended && range.start != range.end {
                throw RouterConfigError.invalidNetworkRange("\(range.start)-\(range.end) (\(kind.displayName) is non-extended and uses a single network number)")
            }
            let nonEmptyZones = zones.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard !nonEmptyZones.isEmpty else {
                throw RouterConfigError.missingSeedZones(id)
            }
            // Non-extended LocalTalk networks can contain only 1 zone name (Inside AppleTalk Ch. 8 p. 8-4).
            if !isExtended && nonEmptyZones.count > 1 {
                throw RouterConfigError.tooManyNonExtendedZones(id)
            }
        case .nonSeed:
            break
        }
    }

    /// Parse a CLI `--port` spec into a `RouterPortConfig`.
    ///
    /// Accepted forms:
    /// - `vmenet0:100-105:Engineering` (EtherTalk seed, single zone)
    /// - `vmenet0:100-105:Engineering,QA` (EtherTalk seed, multiple zones; first is default)
    /// - `en0:nonseed` (EtherTalk non-seed)
    /// - `en0:softseed:100-105:Engineering` (EtherTalk soft-seed)
    /// - `udp://127.0.0.1:15000:100-105:ZoneA` (UDP Ethernet QEMU/hub Phase 2 seed)
    /// - `udp-eth://127.0.0.1:15000:100-105:ZoneA` (UDP Ethernet alias prefix)
    /// - `udp-eth@127.0.0.1:15000:100-105:ZoneA` (UDP Ethernet `@` prefix shorthand)
    /// - `udp://127.0.0.1:15000:nonseed` (UDP Ethernet non-seed)
    /// - `udp://127.0.0.1:15001@127.0.0.1:15000:100-105:ZoneA` (Explicit local@remote UDP Ethernet)
    /// - `ltoudp:200-200:LocalTalk` or `ltoudp:200:LocalTalk` (LToUDP default multicast group)
    /// - `ltoudp@239.192.76.84:1954:200:LocalTalk` (LToUDP custom multicast group/port)
    /// - `tashtalk@/dev/cu.usbserial-FT1234:300:LocalTalk` (TashTalk USB LocalTalk seed)
    /// - `tashtalk@/dev/ttyUSB0:nonseed` (TashTalk non-seed)
    /// - `/dev/cu.usbserial-FT1234:300:LocalTalk` (TashTalk shorthand by serial device path)
    public static func parseCLISpec(_ spec: String) throws -> RouterPortConfig {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RouterConfigError.invalidPortSpec(spec)
        }

        // Handle optional `udp://...`, `udp-eth://...`, `udp-eth@...`, `ltoudp@group:port:...`,
        // and `tashtalk@/dev/...:...` prefixes cleanly without splitting URI colons.
        var head: String
        var tailParts: [String]
        let lowerTrimmed = trimmed.lowercased()
        if lowerTrimmed.hasPrefix(UDPEthernetSpec.interfacePrefix)
            || lowerTrimmed.hasPrefix(UDPEthernetSpec.aliasPrefix)
            || lowerTrimmed.hasPrefix("udp-eth@") {
            let prefixLen: Int
            let scheme: String
            if lowerTrimmed.hasPrefix(UDPEthernetSpec.interfacePrefix) {
                prefixLen = UDPEthernetSpec.interfacePrefix.count
                scheme = String(trimmed.prefix(prefixLen))
            } else if lowerTrimmed.hasPrefix(UDPEthernetSpec.aliasPrefix) {
                prefixLen = UDPEthernetSpec.aliasPrefix.count
                scheme = String(trimmed.prefix(prefixLen))
            } else {
                prefixLen = "udp-eth@".count
                scheme = UDPEthernetSpec.interfacePrefix
            }
            let rest = String(trimmed.dropFirst(prefixLen))
            if let atIdx = rest.firstIndex(of: "@") {
                let localSegment = String(rest[..<atIdx])
                let afterAt = String(rest[rest.index(after: atIdx)...])
                let afterParts = afterAt.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                if afterParts.count >= 2, UInt16(afterParts[0]) != nil {
                    // Shorthand `udp://<localHost>:<localPort>@<remotePort>:<tail...>`
                    head = "\(scheme)\(localSegment)@\(afterParts[0])"
                    tailParts = Array(afterParts.dropFirst(1))
                } else if afterParts.count >= 3 {
                    // Full `udp://<localHost>:<localPort>@<remoteHost>:<remotePort>:<tail...>`
                    head = "\(scheme)\(localSegment)@\(afterParts[0]):\(afterParts[1])"
                    tailParts = Array(afterParts.dropFirst(2))
                } else {
                    throw RouterConfigError.invalidPortSpec(spec)
                }
            } else {
                let parts = rest.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                // Expect `<host>`, `<port>`, `<mode-or-range>`, [<zones...>]
                guard parts.count >= 3 else {
                    throw RouterConfigError.invalidPortSpec(spec)
                }
                head = "\(scheme)\(parts[0]):\(parts[1])"
                tailParts = Array(parts.dropFirst(2))
            }
            guard UDPEthernetSpec.parse(head) != nil else {
                throw RouterConfigError.invalidPortSpec(spec)
            }
        } else if lowerTrimmed.hasPrefix("ltoudp@") {
            let afterAt = String(trimmed.dropFirst("ltoudp@".count))
            let parts = afterAt.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            // Expect group, port, range/mode, [zone...]
            guard parts.count >= 3 else {
                throw RouterConfigError.invalidPortSpec(spec)
            }
            head = "ltoudp@\(parts[0]):\(parts[1])"
            tailParts = Array(parts.dropFirst(2))
        } else if trimmed.lowercased().hasPrefix("tashtalk@") {
            let afterAt = String(trimmed.dropFirst("tashtalk@".count))
            let parts = afterAt.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2, !parts[0].isEmpty else {
                throw RouterConfigError.invalidPortSpec(spec)
            }
            head = "tashtalk@\(parts[0])"
            tailParts = Array(parts.dropFirst())
        } else {
            let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else {
                throw RouterConfigError.invalidPortSpec(spec)
            }
            head = parts[0]
            tailParts = Array(parts.dropFirst())
        }

        let kind: RouterPortKind
        let iface: String
        let portID: String
        let lowerHead = head.lowercased()
        if lowerHead == "ltoudp" {
            kind = .ltoUDP
            iface = "\(LToUDPConstants.defaultMulticastGroup):\(LToUDPConstants.defaultPort)"
            portID = "ltoudp"
        } else if lowerHead.hasPrefix("ltoudp@") {
            kind = .ltoUDP
            let rest = String(head.dropFirst("ltoudp@".count))
            guard let parsed = LToUDPConstants.parseSpec(rest) else {
                throw RouterConfigError.invalidPortSpec(spec)
            }
            iface = "\(parsed.group):\(parsed.port)"
            portID = "ltoudp"
        } else if lowerHead == "tashtalk" {
            // Shorthand `tashtalk:300:LocalTalk` or `tashtalk:nonseed` -> the only USB serial port
            kind = .tashTalk
            iface = TashTalkConstants.autoDeviceToken
            portID = "tashtalk:auto"
        } else if lowerHead.hasPrefix("tashtalk@") {
            kind = .tashTalk
            let rest = String(head.dropFirst("tashtalk@".count))
            guard let devPath = TashTalkConstants.parseSpec(rest) ?? (rest.isEmpty ? nil : rest) else {
                throw RouterConfigError.invalidPortSpec(spec)
            }
            iface = devPath
            portID = "tashtalk:\(TashTalkConstants.shortDeviceName(for: devPath))"
        } else if TashTalkConstants.isSerialDevicePath(head) {
            kind = .tashTalk
            iface = head
            portID = "tashtalk:\(TashTalkConstants.shortDeviceName(for: head))"
        } else if UDPEthernetSpec.isUDPEthernetInterface(head) {
            kind = .udpEthernet
            iface = head
            portID = iface
        } else {
            kind = .etherTalk
            iface = head
            portID = iface
        }

        if tailParts.count == 1 && tailParts[0].lowercased() == "nonseed" {
            return RouterPortConfig(
                id: portID,
                kind: kind,
                interface: iface,
                seedMode: .nonSeed
            )
        }

        var mode: RouterSeedMode = .seed
        var idx = 0
        if tailParts[0].lowercased() == "softseed" {
            mode = .softSeed
            idx = 1
        } else if tailParts[0].lowercased() == "seed" {
            mode = .seed
            idx = 1
        }

        guard tailParts.count >= idx + 2 else {
            throw RouterConfigError.invalidPortSpec(spec)
        }
        let rangeRaw = tailParts[idx]
        let zonesRaw = tailParts[(idx + 1)...].joined(separator: ":")

        let range = try parseNetworkRange(rangeRaw)
        if (kind == .ltoUDP || kind == .tashTalk) && range.start != range.end {
            throw RouterConfigError.invalidNetworkRange(rangeRaw)
        }

        let zones = zonesRaw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !zones.isEmpty else {
            throw RouterConfigError.missingSeedZones(iface)
        }

        let port = RouterPortConfig(
            id: portID,
            kind: kind,
            interface: iface,
            seedMode: mode,
            networkRange: range,
            zones: zones,
            defaultZone: zones.first
        )
        try port.validate()
        return port
    }

    /// Parse a CLI `--aurp-peer <host[:port]>` specification.
    public static func parseAURPPeerSpec(
        _ spec: String,
        localPort: UInt16 = AURPConstants.defaultPort
    ) throws -> RouterPortConfig {
        guard let parsed = AURPConstants.parseSpec(spec) else {
            throw RouterConfigError.invalidPortSpec(spec)
        }
        let endpoint = "\(parsed.peerHost):\(parsed.peerPort)"
        let resolvedLocalPort = parsed.localPort != AURPConstants.defaultPort ? parsed.localPort : localPort
        return RouterPortConfig(
            id: "aurp:\(endpoint)",
            kind: .aurp,
            interface: endpoint,
            seedMode: .nonSeed,
            localPort: resolvedLocalPort
        )
    }

    /// Parse `"100-105"` or `"200"` into a validated `AppleTalkNetworkRange` (`1...65279`).
    public static func parseNetworkRange(_ raw: String) throws -> AppleTalkNetworkRange {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
        let start: UInt16
        let end: UInt16
        if parts.count == 1 {
            guard let n = UInt16(parts[0]), n >= 1, n <= 0xFEFF else {
                throw RouterConfigError.invalidNetworkRange(raw)
            }
            start = n
            end = n
        } else if parts.count == 2 {
            guard let s = UInt16(parts[0]), let e = UInt16(parts[1]),
                  s >= 1, e <= 0xFEFF, s <= e else {
                throw RouterConfigError.invalidNetworkRange(raw)
            }
            start = s
            end = e
        } else {
            throw RouterConfigError.invalidNetworkRange(raw)
        }
        return AppleTalkNetworkRange(start: start, end: end)
    }
}

/// Top-level router configuration with injectable timers for deterministic testing.
public struct AppleTalkRouterConfig: Equatable, Sendable {
    /// Canonical single-source-of-truth defaults shared across `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
    public enum Defaults {
        public static let defaultZoneName = RouterPortConfig.defaultZoneName
        public static let aurpLocalPort: UInt16 = AURPConstants.defaultPort
        public static let rtmpBroadcastInterval: Duration = .seconds(10)
        public static let rtmpValidityInterval: Duration = .seconds(20)
        public static let zipQueryInterval: Duration = .seconds(10)
        public static let softSeedProbeTimeout: Duration = .milliseconds(1200)
        /// Retry interval for non-seed Ethernet ZIP `GetNetInfo` / LocalTalk RTMP bootstrap probes (`tashrouter #6`).
        public static let nonSeedProbeInterval: Duration = .seconds(2)
        public static let phase1TransitionRouting: Bool = false
    }

    public var ports: [RouterPortConfig]
    /// RTMP Data broadcast interval (Inside AppleTalk Ch. 5: 10 seconds).
    public var rtmpBroadcastInterval: Duration
    /// RTMP validity aging timer interval (Inside AppleTalk Ch. 5: 20 seconds).
    public var rtmpValidityInterval: Duration
    /// ZIP Query retransmission interval (Inside AppleTalk Ch. 8: 10 seconds).
    public var zipQueryInterval: Duration
    /// Probe timeout before a soft-seed port asserts its own seed configuration.
    public var softSeedProbeTimeout: Duration
    /// Retry interval for non-seed port bootstrap probes (ZIP `GetNetInfo` on Ethernet, RTMP on LocalTalk; `tashrouter #6`).
    public var nonSeedProbeInterval: Duration
    /// Enable EtherTalk Phase 1 Ethernet II (`0x809B` DDP / `0x80F3` AARP) transition routing
    /// alongside Phase 2 802.3 LLC/SNAP on Ethernet router ports.
    ///
    /// LocalTalk / TashTalk / LToUDP ports serve Phase 1 non-extended RTMP/ZIP automatically
    /// regardless of this setting.
    public var phase1TransitionRouting: Bool

    public init(
        ports: [RouterPortConfig],
        rtmpBroadcastInterval: Duration = Defaults.rtmpBroadcastInterval,
        rtmpValidityInterval: Duration = Defaults.rtmpValidityInterval,
        zipQueryInterval: Duration = Defaults.zipQueryInterval,
        softSeedProbeTimeout: Duration = Defaults.softSeedProbeTimeout,
        nonSeedProbeInterval: Duration = Defaults.nonSeedProbeInterval,
        phase1TransitionRouting: Bool = Defaults.phase1TransitionRouting
    ) {
        self.ports = ports.map { port in
            if phase1TransitionRouting && (port.kind == .etherTalk || port.kind == .udpEthernet) && !port.phase1TransitionEnabled {
                var copy = port
                copy.phase1TransitionEnabled = true
                return copy
            }
            return port
        }
        self.rtmpBroadcastInterval = rtmpBroadcastInterval
        self.rtmpValidityInterval = rtmpValidityInterval
        self.zipQueryInterval = zipQueryInterval
        self.softSeedProbeTimeout = softSeedProbeTimeout
        self.nonSeedProbeInterval = nonSeedProbeInterval
        self.phase1TransitionRouting = phase1TransitionRouting
    }

    /// Build and validate an ``AppleTalkRouterConfig`` from CLI-style port specifications
    /// and/or AURP peer endpoints so CLI, GUI, and MCP share identical parsing and validation.
    public static func build(
        portSpecs: [String] = [],
        additionalPorts: [RouterPortConfig] = [],
        aurpPeers: [String] = [],
        aurpLocalPort: UInt16 = Defaults.aurpLocalPort,
        aurpPassiveOnly: Bool = false,
        rtmpBroadcastInterval: Duration = Defaults.rtmpBroadcastInterval,
        rtmpValidityInterval: Duration = Defaults.rtmpValidityInterval,
        zipQueryInterval: Duration = Defaults.zipQueryInterval,
        softSeedProbeTimeout: Duration = Defaults.softSeedProbeTimeout,
        nonSeedProbeInterval: Duration = Defaults.nonSeedProbeInterval,
        phase1TransitionRouting: Bool = Defaults.phase1TransitionRouting
    ) throws -> AppleTalkRouterConfig {
        var resolved: [RouterPortConfig] = additionalPorts
        for spec in portSpecs {
            let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            resolved.append(try RouterPortConfig.parseCLISpec(trimmed))
        }
        for peer in aurpPeers {
            let trimmed = peer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var cfg = try RouterPortConfig.parseAURPPeerSpec(trimmed, localPort: aurpLocalPort)
            cfg.passiveOnly = aurpPassiveOnly
            resolved.append(cfg)
        }
        let config = AppleTalkRouterConfig(
            ports: resolved,
            rtmpBroadcastInterval: rtmpBroadcastInterval,
            rtmpValidityInterval: rtmpValidityInterval,
            zipQueryInterval: zipQueryInterval,
            softSeedProbeTimeout: softSeedProbeTimeout,
            nonSeedProbeInterval: nonSeedProbeInterval,
            phase1TransitionRouting: phase1TransitionRouting
        )
        try config.validate()
        return config
    }

    public func validate() throws {
        var seenIDs = Set<String>()
        var seededRanges: [(id: String, range: AppleTalkNetworkRange)] = []

        for port in ports {
            guard seenIDs.insert(port.id).inserted else {
                throw RouterConfigError.duplicatePortID(port.id)
            }
            try port.validate()
            if port.kind != .aurp, port.seedMode != .nonSeed, let range = port.networkRange {
                for existing in seededRanges {
                    if range.start <= existing.range.end && existing.range.start <= range.end {
                        throw RouterConfigError.overlappingRanges(existing.id, port.id)
                    }
                }
                seededRanges.append((port.id, range))
            }
        }
    }
}

// MARK: - Live Snapshots for CLI & GUI

/// State and counters of one router port at one moment.
public struct RouterPortSnapshot: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: RouterPortKind
    public let interface: String
    public let seedMode: RouterSeedMode
    public let isExtended: Bool
    /// True when an EtherTalk port also serves Phase 1 Ethernet II (`0x809B` / `0x80F3`)
    /// transition routing alongside Phase 2 802.3 LLC/SNAP.
    public let phase1TransitionEnabled: Bool
    public let isActive: Bool
    public let isSeeded: Bool
    /// `true` when a `.nonSeed` or `.softSeed` port learned its cable range from an existing
    /// seed router on the wire via RTMP Data or ZIP `GetNetInfoReply` rather than seeding its
    /// own fallback range (*Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-16–5-18, Ch. 8 pp. 8-16–8-17).
    public let joinedExistingRouter: Bool
    public let address: AppleTalkAddress?
    public let networkRange: AppleTalkNetworkRange?
    public let zones: [String]
    public let defaultZone: String?
    public let rxPackets: UInt64
    public let txPackets: UInt64
    public let forwardedPackets: UInt64
    public let droppedPackets: UInt64
    public let localDeliveredPackets: UInt64
    /// Why the port can't reach its peer yet.
    public let problem: String?

    /// True for inherently non-extended Phase 1 ports (LocalTalk / LToUDP / TashTalk).
    public var isPhase1Port: Bool { !isExtended }

    public init(
        id: String,
        kind: RouterPortKind,
        interface: String,
        seedMode: RouterSeedMode,
        isExtended: Bool,
        phase1TransitionEnabled: Bool = false,
        isActive: Bool,
        isSeeded: Bool,
        joinedExistingRouter: Bool = false,
        address: AppleTalkAddress?,
        networkRange: AppleTalkNetworkRange?,
        zones: [String],
        defaultZone: String?,
        rxPackets: UInt64 = 0,
        txPackets: UInt64 = 0,
        forwardedPackets: UInt64 = 0,
        droppedPackets: UInt64 = 0,
        localDeliveredPackets: UInt64 = 0,
        problem: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.interface = interface
        self.seedMode = seedMode
        self.isExtended = isExtended
        self.phase1TransitionEnabled = phase1TransitionEnabled
        self.isActive = isActive
        self.isSeeded = isSeeded
        self.joinedExistingRouter = joinedExistingRouter
        self.address = address
        self.networkRange = networkRange
        self.zones = zones
        self.defaultZone = defaultZone
        self.rxPackets = rxPackets
        self.txPackets = txPackets
        self.forwardedPackets = forwardedPackets
        self.droppedPackets = droppedPackets
        self.localDeliveredPackets = localDeliveredPackets
        self.problem = problem
    }
}

/// One entry of the routing table at one moment (*Inside AppleTalk, 2nd Ed.*, Ch. 5, "Routing tables").
public struct RouteTableEntrySnapshot: Equatable, Sendable {
    public let networkRange: AppleTalkNetworkRange
    public let portID: String
    public let nextHop: AppleTalkAddress?
    public let hops: UInt8
    public let state: RouteState
    public let isExtended: Bool
    public let zones: [String]

    /// Formatted AppleTalk network number or extended cable range (`"200"` or `"100-105"`)
    /// per *Inside AppleTalk*, 2nd Ed., Ch. 5 (RTMP Routing Table, pp. 5-8–5-11).
    public var networkDisplay: String {
        networkRange.start == networkRange.end
            ? "\(networkRange.start)"
            : "\(networkRange.start)-\(networkRange.end)"
    }

    /// Formatted next-hop internet router (`NextIR`, Ch. 5 p. 5-9) address (`"net.node"`),
    /// or `"Direct"` when the network range is directly connected (`distance == 0`).
    public var nextHopDisplay: String {
        nextHop.map { "\($0.network).\($0.node)" } ?? "Direct"
    }

    public init(
        networkRange: AppleTalkNetworkRange,
        portID: String,
        nextHop: AppleTalkAddress?,
        hops: UInt8,
        state: RouteState,
        isExtended: Bool,
        zones: [String]
    ) {
        self.networkRange = networkRange
        self.portID = portID
        self.nextHop = nextHop
        self.hops = hops
        self.state = state
        self.isExtended = isExtended
        self.zones = zones
    }
}

/// One zone and the networks and ports it is on (*Inside AppleTalk, 2nd Ed.*, Ch. 8).
public struct ZoneTableEntrySnapshot: Equatable, Sendable {
    public let zoneName: String
    public let networks: [AppleTalkNetworkRange]
    public let portIDs: [String]

    public init(zoneName: String, networks: [AppleTalkNetworkRange], portIDs: [String]) {
        self.zoneName = zoneName
        self.networks = networks
        self.portIDs = portIDs
    }
}

/// Counts of datagrams the router forwarded, delivered and dropped, by reason.
public struct RouterStatsSnapshot: Equatable, Sendable {
    public let totalForwarded: UInt64
    public let totalDropped: UInt64
    public let totalLocalDelivered: UInt64
    public let hopLimitDrops: UInt64
    public let noRouteDrops: UInt64
    public let checksumDrops: UInt64
    /// Datagrams dropped for invalid source node `0x00` (including Linux 6.9+ `0.0` datagrams,
    /// `lampmerchant/tashrouter #8`) or broadcast source node `0xFF`.
    public let bogusSourceDrops: UInt64
    /// Datagrams that the ``PacketFirewall`` blocked. ``PacketFirewallLog`` has the reasons.
    public let firewallDrops: UInt64

    public init(
        totalForwarded: UInt64 = 0,
        totalDropped: UInt64 = 0,
        totalLocalDelivered: UInt64 = 0,
        hopLimitDrops: UInt64 = 0,
        noRouteDrops: UInt64 = 0,
        checksumDrops: UInt64 = 0,
        bogusSourceDrops: UInt64 = 0,
        firewallDrops: UInt64 = 0
    ) {
        self.totalForwarded = totalForwarded
        self.totalDropped = totalDropped
        self.totalLocalDelivered = totalLocalDelivered
        self.hopLimitDrops = hopLimitDrops
        self.noRouteDrops = noRouteDrops
        self.checksumDrops = checksumDrops
        self.bogusSourceDrops = bogusSourceDrops
        self.firewallDrops = firewallDrops
    }
}

/// State of the whole router at one moment.
public struct RouterSnapshot: Equatable, Sendable {
    public let isRunning: Bool
    public let startedAt: Date?
    public let phase1TransitionRouting: Bool
    public let ports: [RouterPortSnapshot]
    public let routes: [RouteTableEntrySnapshot]
    public let zones: [ZoneTableEntrySnapshot]
    public let stats: RouterStatsSnapshot

    public static let stopped = RouterSnapshot(
        isRunning: false,
        startedAt: nil,
        phase1TransitionRouting: false,
        ports: [],
        routes: [],
        zones: [],
        stats: RouterStatsSnapshot()
    )

    public init(
        isRunning: Bool,
        startedAt: Date?,
        phase1TransitionRouting: Bool = false,
        ports: [RouterPortSnapshot],
        routes: [RouteTableEntrySnapshot],
        zones: [ZoneTableEntrySnapshot],
        stats: RouterStatsSnapshot
    ) {
        self.isRunning = isRunning
        self.startedAt = startedAt
        self.phase1TransitionRouting = phase1TransitionRouting
        self.ports = ports
        self.routes = routes
        self.zones = zones
        self.stats = stats
    }
}
