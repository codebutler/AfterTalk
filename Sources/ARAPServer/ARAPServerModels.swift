// ARAPServerModels.swift
// ARAPServer
//
// Cross-platform configuration, errors, and live snapshot models for ARAP & PPP Dial-In.

public import Foundation
public import MacIPGateway

// MARK: - Server Configuration & Live Snapshot

/// Configuration for running `ARAPServer` (ARAP & PPP Dial-In Server) over serial and/or TCP transports.
public struct ARAPServerConfiguration: Equatable, Sendable {
    /// Dial-in framing protocol mode (`auto`, `arap`, or `ppp`).
    public var protocolMode: DialInProtocolMode
    /// Optional POSIX serial device path (e.g. `"/dev/cu.usbserial-FT1234"` or `"/dev/ttyUSB0"`).
    public var serialDevicePath: String?
    /// Serial baud rate (default `57600`).
    public var serialBaudRate: UInt32
    /// Enable RTS/CTS hardware flow control on the serial port (disable for 3-wire null-modem).
    public var serialHardwareFlowControl: Bool
    /// Optional TCP listener bind host (default `"127.0.0.1"`).
    public var tcpBindHost: String
    /// Optional TCP listener port (e.g. `2323` for WiModem232 / emulator serial-over-TCP; `nil` disables TCP).
    public var tcpPort: UInt16?
    /// AT modem responder mode (`nullModemEmulator`, `physicalModemAnswer`, or `directRawMNP4`).
    public var modemMode: ATModemMode
    /// Custom AT init string for `.physicalModemAnswer` mode (default `"ATZ\r"`).
    public var physicalModemInit: String
    /// Virtual AppleTalk network number seeded for ARAP dial-in Macs (default `500`).
    public var network: UInt16
    /// AppleTalk zone name advertised for the ARAP virtual network (default `"Dial-In"`).
    public var zone: String
    /// Server display name advertised during ARAP login and PPP CHAP challenges.
    public var serverName: String
    /// Optional greeting banner sent during ARAP authentication.
    public var banner: String
    /// Guest and registered user authentication policy shared by ARAP (DES) and PPP (PAP/CHAP).
    public var authPolicy: ARAPAuthPolicy
    /// Maximum allowed connection duration in seconds (`0` = unlimited).
    public var maxConnectTimeSeconds: UInt32

    // MARK: PPP IPv4 & NAT Settings

    /// IPv4 CIDR subnet used for PPP dial-in clients (default `192.168.200.0/24`).
    public var pppSubnet: IPv4Subnet
    /// Local PPP gateway IPv4 address advertised via IPCP Option 3 (default `.1` in `pppSubnet`).
    public var pppGatewayIP: IPv4Address
    /// Inclusive dynamic IPv4 address pool range for PPP dial-in clients.
    public var pppPoolRange: ClosedRange<IPv4Address>
    /// Primary DNS server advertised via IPCP Option 129 (RFC 1877 §1.1, default `1.1.1.1`).
    public var pppPrimaryDNS: IPv4Address
    /// Optional Secondary DNS server advertised via IPCP Option 131 (RFC 1877 §1.3, default `8.8.8.8`).
    public var pppSecondaryDNS: IPv4Address?
    /// PPP authentication mode preference (`auto`, `pap`, `chap`, `none`).
    public var pppAuthMode: PPPAuthMode
    /// Local PPP Maximum-Receive-Unit in octets (default `1500` per RFC 1661 §6.1).
    public var pppMRU: UInt16
    /// Enable rootless ICMP echo proxy in `UserspaceNATEngine` for PPP clients.
    public var pppEnableICMPProxy: Bool
    /// Ports on this computer that PPP clients may reach through the gateway address besides
    /// ``NATHostServices/standard``, over TCP and UDP.
    public var pppAdditionalHostPorts: [UInt16]
    /// The same for ports on which AfterTalk itself serves something over TCP, such as Retro Proxy
    /// on a port other than its default.
    public var pppServiceTCPPorts: [UInt16]

    // MARK: Limits

    /// Maximum simultaneous TCP sessions.
    public var maxSessions: Int
    /// Seconds a caller has to complete login after the modem connects.
    public var loginTimeoutSeconds: UInt32

    public init(
        protocolMode: DialInProtocolMode = Defaults.protocolMode,
        serialDevicePath: String? = nil,
        serialBaudRate: UInt32 = ARAPConstants.defaultBaudRate,
        serialHardwareFlowControl: Bool = true,
        tcpBindHost: String = Defaults.tcpBindHost,
        tcpPort: UInt16? = ARAPConstants.defaultTCPPort,
        modemMode: ATModemMode = .nullModemEmulator,
        physicalModemInit: String = "ATZ\r",
        network: UInt16 = ARAPConstants.defaultNetwork,
        zone: String = ARAPConstants.defaultZone,
        serverName: String = ARAPConstants.defaultServerName,
        banner: String = "",
        authPolicy: ARAPAuthPolicy = ARAPAuthPolicy(),
        maxConnectTimeSeconds: UInt32 = 0,
        pppSubnet: IPv4Subnet = PPPIPAddressPool.defaultSubnet,
        pppGatewayIP: IPv4Address? = nil,
        pppPoolRange: ClosedRange<IPv4Address>? = nil,
        pppPrimaryDNS: IPv4Address = Defaults.pppPrimaryDNS,
        pppSecondaryDNS: IPv4Address? = Defaults.pppSecondaryDNS,
        pppAuthMode: PPPAuthMode = Defaults.pppAuthMode,
        pppMRU: UInt16 = Defaults.pppMRU,
        pppEnableICMPProxy: Bool = Defaults.pppEnableICMPProxy,
        pppAdditionalHostPorts: [UInt16] = [],
        pppServiceTCPPorts: [UInt16] = [],
        maxSessions: Int = Defaults.maxSessions,
        loginTimeoutSeconds: UInt32 = Defaults.loginTimeoutSeconds
    ) {
        self.maxSessions = max(1, maxSessions)
        self.loginTimeoutSeconds = max(1, loginTimeoutSeconds)
        self.protocolMode = protocolMode
        self.serialDevicePath = serialDevicePath
        self.serialBaudRate = serialBaudRate
        self.serialHardwareFlowControl = serialHardwareFlowControl
        self.tcpBindHost = tcpBindHost
        self.tcpPort = tcpPort
        self.modemMode = modemMode
        self.physicalModemInit = physicalModemInit
        self.network = network
        self.zone = zone
        self.serverName = serverName
        self.banner = banner
        self.authPolicy = authPolicy
        self.maxConnectTimeSeconds = maxConnectTimeSeconds
        self.pppSubnet = pppSubnet
        self.pppGatewayIP = pppGatewayIP ?? pppSubnet.defaultGateway
        self.pppPoolRange = pppPoolRange ?? pppSubnet.defaultDynamicPool
        self.pppPrimaryDNS = pppPrimaryDNS
        self.pppSecondaryDNS = pppSecondaryDNS
        self.pppAuthMode = pppAuthMode
        self.pppMRU = max(PPPConstants.minimumMRU, pppMRU)
        self.pppEnableICMPProxy = pppEnableICMPProxy
        self.pppAdditionalHostPorts = pppAdditionalHostPorts
        self.pppServiceTCPPorts = pppServiceTCPPorts
    }

    /// Canonical single-source-of-truth defaults shared across `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
    public enum Defaults {
        public static let protocolMode: DialInProtocolMode = .auto
        public static let serialBaudRate: UInt32 = ARAPConstants.defaultBaudRate
        public static let serialHardwareFlowControl = true
        /// Loopback only: the listener gives callers a route into the local network, so making
        /// it reachable from other computers has to be a choice.
        public static let tcpBindHost = "127.0.0.1"
        public static let maxSessions = 32
        public static let loginTimeoutSeconds: UInt32 = 120
        public static let tcpPort: UInt16 = ARAPConstants.defaultTCPPort
        public static let modemMode: ATModemMode = .nullModemEmulator
        public static let physicalModemInit = "ATZ\r"
        public static let network: UInt16 = ARAPConstants.defaultNetwork
        public static let zone = ARAPConstants.defaultZone
        public static var serverName: String { ARAPConstants.defaultServerName }
        public static let banner = ""
        /// Guest access when no user accounts exist. With accounts it is off unless requested;
        /// pass `nil` to `build` for that.
        public static let allowGuest = true
        public static let maxConnectTimeSeconds: UInt32 = 0
        public static let pppSubnetCIDR = "192.168.200.0/24"
        public static let pppPrimaryDNS: IPv4Address = .cloudflareDNS
        public static let pppSecondaryDNS: IPv4Address = IPv4Address(8, 8, 8, 8)
        public static let pppAuthMode: PPPAuthMode = .auto
        public static let pppMRU: UInt16 = PPPConstants.defaultMRU
        public static let pppEnableICMPProxy = true
    }

    /// Build a validated ``ARAPServerConfiguration`` from normalized frontend options.
    ///
    /// Automatically appends a trailing `"\r"` to `physicalModemInit` when omitted, validates
    /// the AppleTalk network range (`1...65279`) and PPP IPv4 subnet/gateway/pool/DNS addresses,
    /// ensures at least one transport (serial or TCP) is enabled, and derives ``ARAPAuthPolicy``
    /// consistently across CLI, GUI, and MCP.
    public static func build(
        protocolMode: DialInProtocolMode = Defaults.protocolMode,
        serialDevicePath: String? = nil,
        serialBaudRate: UInt32 = Defaults.serialBaudRate,
        serialHardwareFlowControl: Bool = Defaults.serialHardwareFlowControl,
        tcpBindHost: String? = nil,
        enableTCP: Bool = true,
        tcpPort: UInt16? = nil,
        modemMode: ATModemMode = Defaults.modemMode,
        physicalModemInit: String? = nil,
        network: UInt16 = Defaults.network,
        zone: String? = nil,
        serverName: String? = nil,
        banner: String? = nil,
        allowGuest: Bool? = nil,
        users: [ARAPUserAccount] = [],
        maxConnectTimeSeconds: UInt32 = Defaults.maxConnectTimeSeconds,
        pppSubnetCIDR: String? = nil,
        pppGatewayIP: String? = nil,
        pppPoolStart: String? = nil,
        pppPoolEnd: String? = nil,
        pppPrimaryDNS: String? = nil,
        pppSecondaryDNS: String? = nil,
        pppAuthMode: PPPAuthMode = Defaults.pppAuthMode,
        pppMRU: UInt16 = Defaults.pppMRU,
        pppEnableICMPProxy: Bool = Defaults.pppEnableICMPProxy,
        pppAdditionalHostPorts: [UInt16] = [],
        pppServiceTCPPorts: [UInt16] = []
    ) throws -> ARAPServerConfiguration {
        let trimmedSerial = serialDevicePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSerial: String? = (trimmedSerial?.isEmpty ?? true) ? nil : trimmedSerial
        let effectiveTCPPort: UInt16? = enableTCP ? (tcpPort ?? Defaults.tcpPort) : nil
        guard effectiveSerial != nil || effectiveTCPPort != nil else {
            throw ARAPServerError.noTransportsConfigured
        }
        guard network >= 1 && network <= 0xFEFF else {
            throw ARAPServerError.invalidNetwork(network)
        }

        // Validate PPP IPv4 subnet, gateway, pool range, and DNS settings.
        let trimmedSubnet = (pppSubnetCIDR ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCIDR = trimmedSubnet.isEmpty ? Defaults.pppSubnetCIDR : trimmedSubnet
        guard let parsedSubnet = IPv4Subnet(cidr: effectiveCIDR) else {
            throw ARAPServerError.invalidPPPSubnet(effectiveCIDR)
        }

        let resolvedGateway: IPv4Address
        if let rawGW = pppGatewayIP?.trimmingCharacters(in: .whitespacesAndNewlines), !rawGW.isEmpty {
            guard let gw = IPv4Address(rawGW), parsedSubnet.isUsableHost(gw) else {
                throw ARAPServerError.invalidPPPIPAddress(field: "gateway", value: rawGW)
            }
            resolvedGateway = gw
        } else {
            resolvedGateway = parsedSubnet.defaultGateway
        }

        let resolvedPool: ClosedRange<IPv4Address>
        let trimmedStart = (pppPoolStart ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEnd = (pppPoolEnd ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedStart.isEmpty || !trimmedEnd.isEmpty {
            let startIP: IPv4Address
            if trimmedStart.isEmpty {
                startIP = parsedSubnet.defaultDynamicPool.lowerBound
            } else {
                guard let parsed = IPv4Address(trimmedStart), parsedSubnet.isUsableHost(parsed) else {
                    throw ARAPServerError.invalidPPPIPAddress(field: "pool start", value: trimmedStart)
                }
                startIP = parsed
            }
            let endIP: IPv4Address
            if trimmedEnd.isEmpty {
                endIP = parsedSubnet.defaultDynamicPool.upperBound
            } else {
                guard let parsed = IPv4Address(trimmedEnd), parsedSubnet.isUsableHost(parsed) else {
                    throw ARAPServerError.invalidPPPIPAddress(field: "pool end", value: trimmedEnd)
                }
                endIP = parsed
            }
            guard startIP <= endIP else {
                throw ARAPServerError.invalidPPPPoolRange(start: startIP.description, end: endIP.description)
            }
            resolvedPool = startIP...endIP
        } else {
            resolvedPool = parsedSubnet.defaultDynamicPool
        }

        let resolvedPrimaryDNS: IPv4Address
        if let rawDNS = pppPrimaryDNS?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDNS.isEmpty {
            guard let dns = IPv4Address(rawDNS), !dns.isZero else {
                throw ARAPServerError.invalidPPPIPAddress(field: "primary DNS", value: rawDNS)
            }
            resolvedPrimaryDNS = dns
        } else {
            resolvedPrimaryDNS = Defaults.pppPrimaryDNS
        }

        let resolvedSecondaryDNS: IPv4Address?
        if let rawSec = pppSecondaryDNS {
            let trimmedSec = rawSec.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedSec.isEmpty {
                resolvedSecondaryDNS = nil
            } else {
                guard let sec = IPv4Address(trimmedSec), !sec.isZero else {
                    throw ARAPServerError.invalidPPPIPAddress(field: "secondary DNS", value: trimmedSec)
                }
                resolvedSecondaryDNS = sec
            }
        } else {
            resolvedSecondaryDNS = Defaults.pppSecondaryDNS
        }

        let trimmedHost = (tcpBindHost ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHost = trimmedHost.isEmpty ? Defaults.tcpBindHost : trimmedHost

        let rawInit = (physicalModemInit ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveInit: String
        if rawInit.isEmpty {
            effectiveInit = Defaults.physicalModemInit
        } else {
            effectiveInit = rawInit.hasSuffix("\r") ? rawInit : (rawInit + "\r")
        }

        let trimmedZone = (zone ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveZone = trimmedZone.isEmpty ? Defaults.zone : trimmedZone

        let trimmedName = (serverName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = trimmedName.isEmpty ? Defaults.serverName : trimmedName

        let configuration = ARAPServerConfiguration(
            protocolMode: protocolMode,
            serialDevicePath: effectiveSerial,
            serialBaudRate: serialBaudRate,
            serialHardwareFlowControl: serialHardwareFlowControl,
            tcpBindHost: effectiveHost,
            tcpPort: effectiveTCPPort,
            modemMode: modemMode,
            physicalModemInit: effectiveInit,
            network: network,
            zone: effectiveZone,
            serverName: effectiveName,
            banner: banner ?? Defaults.banner,
            authPolicy: ARAPAuthPolicy(allowGuest: allowGuest, users: users),
            maxConnectTimeSeconds: maxConnectTimeSeconds,
            pppSubnet: parsedSubnet,
            pppGatewayIP: resolvedGateway,
            pppPoolRange: resolvedPool,
            pppPrimaryDNS: resolvedPrimaryDNS,
            pppSecondaryDNS: resolvedSecondaryDNS,
            pppAuthMode: pppAuthMode,
            pppMRU: pppMRU,
            pppEnableICMPProxy: pppEnableICMPProxy,
            pppAdditionalHostPorts: pppAdditionalHostPorts,
            pppServiceTCPPorts: pppServiceTCPPorts
        )
        try configuration.validateAuthentication()
        return configuration
    }

    /// Reject PPP without authentication when guests are not allowed: such callers have no
    /// identity, so they would all be let in as guests.
    func validateAuthentication() throws {
        if protocolMode != .arap, pppAuthMode == .none, !authPolicy.allowGuest {
            throw ARAPServerError.guestAccessRequired
        }
    }

    /// Build the per-session ARAP configuration derived from this server configuration.
    public func makeSessionConfiguration(forTCP: Bool) -> ARAPSessionConfiguration {
        // TCP listeners always use null-modem/auto-detect framing (never physical-modem RING/ATA).
        let effectiveModemMode: ATModemMode = forTCP
            ? (modemMode == .directRawMNP4 ? .directRawMNP4 : .nullModemEmulator)
            : modemMode
        return ARAPSessionConfiguration(
            serverName: serverName,
            banner: banner,
            authPolicy: authPolicy,
            modemMode: effectiveModemMode,
            baudRate: serialBaudRate,
            physicalModemInit: physicalModemInit,
            maxConnectTimeSeconds: maxConnectTimeSeconds
        )
    }

    /// Build the per-session PPP configuration derived from this server configuration.
    public func makePPPSessionConfiguration(forTCP: Bool) -> PPPSessionConfiguration {
        let effectiveModemMode: ATModemMode = forTCP
            ? (modemMode == .directRawMNP4 ? .directRawMNP4 : .nullModemEmulator)
            : modemMode
        return PPPSessionConfiguration(
            serverName: serverName,
            authPolicy: authPolicy,
            authMode: pppAuthMode,
            modemMode: effectiveModemMode,
            baudRate: serialBaudRate,
            physicalModemInit: physicalModemInit,
            mru: pppMRU,
            maxConnectTimeSeconds: maxConnectTimeSeconds
        )
    }
}

/// Errors thrown while configuring or starting `ARAPServer`.
public enum ARAPServerError: Error, LocalizedError, Equatable, Sendable {
    case noTransportsConfigured
    /// PPP authentication is off while guest access is not allowed.
    case guestAccessRequired
    /// All TCP session slots are in use.
    case tooManySessions
    case invalidNetwork(UInt16)
    /// The router that dial-in should join has this network already, on `port`.
    case networkInUse(UInt16, port: String)
    case invalidPPPSubnet(String)
    case invalidPPPIPAddress(field: String, value: String)
    case invalidPPPPoolRange(start: String, end: String)

    public var errorDescription: String? {
        switch self {
        case .noTransportsConfigured:
            return "Configure at least one transport (serial device path or TCP listener port) for Dial-In."
        case .guestAccessRequired:
            return "PPP authentication is off, which lets every caller in as Guest. Allow guest access or choose PAP or CHAP."
        case .tooManySessions:
            return "Too many dial-in sessions are open."
        case .invalidNetwork(let net):
            return "Invalid ARAP AppleTalk network number \(net). Expected 1...65279."
        case .networkInUse(let net, let port):
            return "Callers reach only each other, because the router already has AppleTalk network \(net), on port \(port). Choose another network number for Dial-In."
        case .invalidPPPSubnet(let raw):
            return "Invalid PPP subnet CIDR '\(raw)'. Expected e.g. '192.168.200.0/24'."
        case .invalidPPPIPAddress(let field, let value):
            return "Invalid IPv4 address '\(value)' for PPP \(field)."
        case .invalidPPPPoolRange(let start, let end):
            return "Invalid PPP pool range '\(start)...\(end)'. Start must be <= end and within the configured subnet."
        }
    }
}

/// Immutable live status snapshot of `ARAPServer` for CLI monitoring, Platinum GUI, and MCP.
public struct ARAPServerSnapshot: Equatable, Sendable {
    public let isRunning: Bool
    public let startedAt: Date?
    public let protocolMode: DialInProtocolMode
    public let serialDevice: String?
    public let serialActive: Bool
    public let tcpBoundAddress: String?
    public let tcpBoundPort: UInt16?
    public let network: UInt16
    public let zone: String
    public let pppSubnet: IPv4Subnet?
    public let pppGatewayIP: IPv4Address?
    public let pppPrimaryDNS: IPv4Address?
    public let pppSecondaryDNS: IPv4Address?
    public let clients: [ARAPClientSnapshot]
    public let totalSessionsServed: UInt64
    /// Why ARAP callers reach only each other although AfterTalk's router runs, for the user.
    public let routerProblem: String?

    public static let stopped = ARAPServerSnapshot(
        isRunning: false,
        startedAt: nil,
        protocolMode: .auto,
        serialDevice: nil,
        serialActive: false,
        tcpBoundAddress: nil,
        tcpBoundPort: nil,
        network: ARAPConstants.defaultNetwork,
        zone: ARAPConstants.defaultZone,
        pppSubnet: nil,
        pppGatewayIP: nil,
        pppPrimaryDNS: nil,
        pppSecondaryDNS: nil,
        clients: [],
        totalSessionsServed: 0
    )

    public init(
        isRunning: Bool,
        startedAt: Date?,
        protocolMode: DialInProtocolMode = .auto,
        serialDevice: String?,
        serialActive: Bool,
        tcpBoundAddress: String?,
        tcpBoundPort: UInt16?,
        network: UInt16,
        zone: String,
        pppSubnet: IPv4Subnet? = nil,
        pppGatewayIP: IPv4Address? = nil,
        pppPrimaryDNS: IPv4Address? = nil,
        pppSecondaryDNS: IPv4Address? = nil,
        clients: [ARAPClientSnapshot],
        totalSessionsServed: UInt64,
        routerProblem: String? = nil
    ) {
        self.isRunning = isRunning
        self.startedAt = startedAt
        self.protocolMode = protocolMode
        self.serialDevice = serialDevice
        self.serialActive = serialActive
        self.tcpBoundAddress = tcpBoundAddress
        self.tcpBoundPort = tcpBoundPort
        self.network = network
        self.zone = zone
        self.pppSubnet = pppSubnet
        self.pppGatewayIP = pppGatewayIP
        self.pppPrimaryDNS = pppPrimaryDNS
        self.pppSecondaryDNS = pppSecondaryDNS
        self.clients = clients
        self.totalSessionsServed = totalSessionsServed
        self.routerProblem = routerProblem
    }
}

