// ARAPTransport.swift
// ARAPServer
//
// Native macOS & Linux transports and high-level `ARAPServer` dial-in coordinator
// supporting ARAP 1.0/2.0 (AppleTalk), PPP (RFC 1661/1662/1332 IPv4 + Userspace NAT),
// and Auto-Detect (`ARAP` vs `PPP`) over:
// - `POSIXSerialPort` from `AppleTalkCore` for USB-to-serial null-modem cables and
//   real Hayes/V.34 modems (`/dev/cu.*`, `/dev/ttyUSB*`).
// - SwiftNIO TCP listener (e.g. port 2323) for WiModem232 and Classic Mac emulator
//   serial-over-TCP bridges (QEMU, SheepShaver, Basilisk II, Mini vMac).
// - `ARAPRouterPort` + `AppleTalkRouter` for AppleTalk ARAP sessions.
// - `PPPNATBridge` + `MacIPGateway.UserspaceNATEngine` for PPP TCP/IP sessions.
//
// Excluded on WASI (`#if !os(WASI)`) so wire codecs, MNP4/PPP framing, AT modem
// responder, `ARAPSession`, `PPPSession`, `DialInAutoSession`, and `ARAPRouterPort`
// remain 100% WASI-compatible.

public import Foundation
#if !os(WASI)
import Logging
import NIOCore
import NIOPosix
public import AppleTalkCore
public import AppleTalkRouter
#endif
public import MacIPGateway

#if !os(WASI)
private let serverLogger = Logger(label: "com.codebutler.aftertalk.arap.server")
#endif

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
    /// Optional TCP listener bind host (default `"0.0.0.0"`).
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

    public init(
        protocolMode: DialInProtocolMode = Defaults.protocolMode,
        serialDevicePath: String? = nil,
        serialBaudRate: UInt32 = ARAPConstants.defaultBaudRate,
        serialHardwareFlowControl: Bool = true,
        tcpBindHost: String = "0.0.0.0",
        tcpPort: UInt16? = ARAPConstants.defaultTCPPort,
        modemMode: ATModemMode = .nullModemEmulator,
        physicalModemInit: String = "ATZ\r",
        network: UInt16 = ARAPConstants.defaultNetwork,
        zone: String = ARAPConstants.defaultZone,
        serverName: String = ARAPConstants.defaultServerName,
        banner: String = "",
        authPolicy: ARAPAuthPolicy = ARAPAuthPolicy(allowGuest: true, users: []),
        maxConnectTimeSeconds: UInt32 = 0,
        pppSubnet: IPv4Subnet = PPPIPAddressPool.defaultSubnet,
        pppGatewayIP: IPv4Address? = nil,
        pppPoolRange: ClosedRange<IPv4Address>? = nil,
        pppPrimaryDNS: IPv4Address = Defaults.pppPrimaryDNS,
        pppSecondaryDNS: IPv4Address? = Defaults.pppSecondaryDNS,
        pppAuthMode: PPPAuthMode = Defaults.pppAuthMode,
        pppMRU: UInt16 = Defaults.pppMRU,
        pppEnableICMPProxy: Bool = Defaults.pppEnableICMPProxy
    ) {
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
    }

    /// Canonical single-source-of-truth defaults shared across `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
    public enum Defaults {
        public static let protocolMode: DialInProtocolMode = .auto
        public static let serialBaudRate: UInt32 = ARAPConstants.defaultBaudRate
        public static let serialHardwareFlowControl = true
        public static let tcpBindHost = "0.0.0.0"
        public static let tcpPort: UInt16 = ARAPConstants.defaultTCPPort
        public static let modemMode: ATModemMode = .nullModemEmulator
        public static let physicalModemInit = "ATZ\r"
        public static let network: UInt16 = ARAPConstants.defaultNetwork
        public static let zone = ARAPConstants.defaultZone
        public static let serverName = ARAPConstants.defaultServerName
        public static let banner = ""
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
        allowGuest: Bool = Defaults.allowGuest,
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
        pppEnableICMPProxy: Bool = Defaults.pppEnableICMPProxy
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

        return ARAPServerConfiguration(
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
            pppEnableICMPProxy: pppEnableICMPProxy
        )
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
            mru: pppMRU
        )
    }
}

/// Errors thrown while configuring or starting `ARAPServer`.
public enum ARAPServerError: Error, LocalizedError, Equatable, Sendable {
    case noTransportsConfigured
    case invalidNetwork(UInt16)
    case invalidPPPSubnet(String)
    case invalidPPPIPAddress(field: String, value: String)
    case invalidPPPPoolRange(start: String, end: String)

    public var errorDescription: String? {
        switch self {
        case .noTransportsConfigured:
            return "Configure at least one transport (serial device path or TCP listener port) for Dial-In."
        case .invalidNetwork(let net):
            return "Invalid ARAP AppleTalk network number \(net). Expected 1...65279."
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
        totalSessionsServed: UInt64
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
    }
}

#if !os(WASI)

/// Active dial-in session handle wrapping ARAP, PPP, or Auto-Detect session actors.
public enum DialInSessionHandle: Sendable {
    case arap(ARAPSession)
    case ppp(PPPSession)
    case auto(DialInAutoSession)

    /// Suspend until the underlying dial-in session terminates.
    public func waitForCompletion() async {
        switch self {
        case .arap(let s): await s.waitForCompletion()
        case .ppp(let s): await s.waitForCompletion()
        case .auto(let s): await s.waitForCompletion()
        }
    }

    /// Cleanly stop the underlying dial-in session.
    public func stop(reason: ARAPResultCode = .serverDisconnect, message: String = "Disconnected by server.") async {
        switch self {
        case .arap(let s): await s.stop(reason: reason, message: message)
        case .ppp(let s): await s.stop(sendTerminate: true, reason: message)
        case .auto(let s): await s.stop(reason: reason, message: message)
        }
    }
}

// MARK: - SwiftNIO TCP -> SerialByteStream Adapter

/// Wraps an accepted SwiftNIO TCP `Channel` as a `SerialByteStream` so ARAP and PPP
/// sessions run identically over TCP (WiModem232 / emulator serial-over-TCP) and POSIX serial ports.
final class NIOChannelSerialStream: SerialByteStream, @unchecked Sendable {
    let deviceDescription: String

    private let channel: any Channel
    private let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    init(channel: any Channel) {
        self.channel = channel
        if let remote = channel.remoteAddress {
            self.deviceDescription = "tcp://\(remote.ipAddress ?? "unknown"):\(remote.port ?? 0)"
        } else {
            self.deviceDescription = "tcp://dial-in"
        }
        var cont: AsyncStream<Data>.Continuation!
        self.incoming = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(512)) { c in
            cont = c
        }
        self.continuation = cont
    }

    func yieldIncoming(_ data: Data) {
        continuation.yield(data)
    }

    func finishIncoming() {
        continuation.finish()
    }

    func open() async throws {
        // NIO channel is already active on accept.
    }

    func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        guard channel.isActive else { throw SerialPortError.notOpen }
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        try await channel.writeAndFlush(buf)
    }

    func incomingBytes() async -> AsyncStream<Data> {
        incoming
    }

    func close() async {
        continuation.finish()
        if channel.isActive {
            try? await channel.close()
        }
    }
}

/// NIO `ChannelInboundHandler` bridging raw TCP `ByteBuffer` reads into `NIOChannelSerialStream`.
private final class ARAPTCPInboundHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let stream: NIOChannelSerialStream

    init(stream: NIOChannelSerialStream) {
        self.stream = stream
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty {
            stream.yieldIncoming(Data(bytes))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        stream.finishIncoming()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        stream.finishIncoming()
        context.close(promise: nil)
    }
}

// MARK: - High-Level Dial-In Server Actor (ARAP + PPP)

/// Unified ARAP 1.0/2.0 & PPP (RFC 1661/1662/1332) dial-in server coordinating POSIX serial
/// ports, SwiftNIO TCP listeners, `ARAPRouterPort` (AppleTalk), `PPPNATBridge` (IPv4 userspace NAT),
/// and automatic protocol detection.
public actor ARAPServer {
    public let configuration: ARAPServerConfiguration
    public let routerPort: ARAPRouterPort
    public let pppNATBridge: PPPNATBridge

    private weak var externalRouter: AppleTalkRouter?
    private var ownedRouter: AppleTalkRouter?
    private let onUpdate: (@Sendable (ARAPServerSnapshot) -> Void)?

    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var tcpServerChannel: (any Channel)?
    private var tcpBoundAddress: String?
    private var tcpBoundPort: UInt16?

    private var serialLoopTask: Task<Void, Never>?
    private var serialActive = false

    private var activeSessions: [String: DialInSessionHandle] = [:]
    private var clientSnapshots: [String: ARAPClientSnapshot] = [:]
    private var totalSessionsServed: UInt64 = 0
    private var isRunning = false
    private var startedAt: Date?

    /// Create a Dial-In `ARAPServer` supporting `Auto`, `ARAP`, or `PPP` modes.
    ///
    /// - Parameters:
    ///   - configuration: Serial, TCP, protocol mode, AppleTalk network/zone, PPP subnet/DNS, and auth settings.
    ///   - router: Optional running `AppleTalkRouter` to hot-plug `routerPort` into for ARAP sessions.
    ///     If `nil` and `protocolMode != .ppp`, starts an internal standalone `AppleTalkRouter`.
    ///   - bridgePorts: Additional router ports (e.g., EtherTalk or LToUDP) to bridge with
    ///     `routerPort` when `router == nil`.
    ///   - onUpdate: Optional snapshot callback invoked whenever clients connect, update, or disconnect.
    public init(
        configuration: ARAPServerConfiguration,
        router: AppleTalkRouter? = nil,
        bridgePorts: [any RouterPort] = [],
        onUpdate: (@Sendable (ARAPServerSnapshot) -> Void)? = nil
    ) {
        self.configuration = configuration
        self.routerPort = ARAPRouterPort(
            id: "arap:\(configuration.network)",
            network: configuration.network,
            zone: configuration.zone
        )
        self.pppNATBridge = PPPNATBridge(
            subnet: configuration.pppSubnet,
            gatewayIP: configuration.pppGatewayIP,
            poolRange: configuration.pppPoolRange,
            primaryDNS: configuration.pppPrimaryDNS,
            secondaryDNS: configuration.pppSecondaryDNS,
            mru: configuration.pppMRU,
            enableICMPProxy: configuration.pppEnableICMPProxy
        )
        self.externalRouter = router
        self.onUpdate = onUpdate
        if router == nil && configuration.protocolMode != .ppp {
            let allPorts: [any RouterPort] = [self.routerPort] + bridgePorts
            let routerConfig = AppleTalkRouterConfig(ports: allPorts.map(\.config))
            self.ownedRouter = AppleTalkRouter(config: routerConfig, ports: allPorts)
        }
    }

    /// Current live server snapshot.
    public func snapshot() -> ARAPServerSnapshot {
        let sortedClients = clientSnapshots.values.sorted { $0.connectedAt < $1.connectedAt }
        let includePPP = (configuration.protocolMode != .arap)
        return ARAPServerSnapshot(
            isRunning: isRunning,
            startedAt: startedAt,
            protocolMode: configuration.protocolMode,
            serialDevice: configuration.serialDevicePath,
            serialActive: serialActive,
            tcpBoundAddress: tcpBoundAddress,
            tcpBoundPort: tcpBoundPort,
            network: configuration.network,
            zone: configuration.zone,
            pppSubnet: includePPP ? configuration.pppSubnet : nil,
            pppGatewayIP: includePPP ? configuration.pppGatewayIP : nil,
            pppPrimaryDNS: includePPP ? configuration.pppPrimaryDNS : nil,
            pppSecondaryDNS: includePPP ? configuration.pppSecondaryDNS : nil,
            clients: sortedClients,
            totalSessionsServed: totalSessionsServed
        )
    }

    /// Start the ARAP router port (when enabled), PPP NAT bridge (when enabled),
    /// optional serial listener, and optional TCP listener.
    public func start() async throws {
        guard !isRunning else { return }

        let trimmedSerial = configuration.serialDevicePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSerial = !(trimmedSerial?.isEmpty ?? true)
        let hasTCP = (configuration.tcpPort != nil)
        guard hasSerial || hasTCP else {
            throw ARAPServerError.noTransportsConfigured
        }
        guard configuration.network >= 1 && configuration.network <= 0xFEFF else {
            throw ARAPServerError.invalidNetwork(configuration.network)
        }

        // Attach ARAPRouterPort when ARAP is enabled (.auto or .arap).
        if configuration.protocolMode != .ppp {
            if let externalRouter {
                try await externalRouter.attachPort(routerPort)
            } else if let ownedRouter {
                try await ownedRouter.start()
            }
        }

        // Start PPP userspace NAT bridge when PPP is enabled (.auto or .ppp).
        if configuration.protocolMode != .arap {
            await pppNATBridge.start()
        }

        isRunning = true
        startedAt = Date()

        do {
            if let port = configuration.tcpPort {
                try await startTCPListener(host: configuration.tcpBindHost, port: port)
            }
            if let devPath = trimmedSerial, !devPath.isEmpty {
                startSerialLoop(devicePath: devPath)
            }
        } catch {
            await stop()
            throw error
        }

        serverLogger.info(
            "Dial-In server started (mode=\(configuration.protocolMode.rawValue), net=\(configuration.network), zone='\(configuration.zone)', ppp=\(configuration.pppSubnet), serial=\(trimmedSerial ?? "off"), tcp=\(tcpBoundPort.map(String.init) ?? "off"))"
        )
        notifyUpdate()
    }

    /// Stop all listeners, disconnect active dial-in sessions, stop PPP NAT, and detach from `AppleTalkRouter`.
    public func stop() async {
        guard isRunning || tcpServerChannel != nil || serialLoopTask != nil else { return }
        isRunning = false
        startedAt = nil
        serialActive = false

        serialLoopTask?.cancel()
        serialLoopTask = nil

        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        clientSnapshots.removeAll()
        for session in sessions {
            await session.stop(reason: .serverDisconnect, message: "Dial-In server stopped.")
        }

        if let ch = tcpServerChannel {
            tcpServerChannel = nil
            try? await ch.close()
        }
        tcpBoundAddress = nil
        tcpBoundPort = nil

        if let group = eventLoopGroup {
            eventLoopGroup = nil
            try? await group.shutdownGracefully()
        }

        if configuration.protocolMode != .arap {
            await pppNATBridge.stop()
        }

        if configuration.protocolMode != .ppp {
            if let externalRouter {
                await externalRouter.detachPort(id: routerPort.id)
            } else if let ownedRouter {
                await ownedRouter.stop()
            }
        }

        notifyUpdate()
        serverLogger.info("Dial-In server stopped")
    }

    /// Disconnect a single active ARAP or PPP dial-in client session by its snapshot/session ID.
    @discardableResult
    public func disconnectClient(
        id: String,
        message: String = "Disconnected by administrator."
    ) async -> Bool {
        guard let session = activeSessions.removeValue(forKey: id) else {
            return false
        }
        clientSnapshots.removeValue(forKey: id)
        await session.stop(reason: .serverDisconnect, message: message)
        notifyUpdate()
        return true
    }

    /// Attach an already-open `SerialByteStream` (e.g., from a test or custom transport)
    /// as a live dial-in session managed by this `ARAPServer` according to `configuration.protocolMode`.
    @discardableResult
    public func acceptStream(_ stream: any SerialByteStream, isTCP: Bool = false) async throws -> DialInSessionHandle {
        let sessionID = UUID().uuidString
        let arapCfg = configuration.makeSessionConfiguration(forTCP: isTCP)
        let pppCfg = configuration.makePPPSessionConfiguration(forTCP: isTCP)
        let onClientUpdate: @Sendable (ARAPClientSnapshot) -> Void = { [weak self] clientSnap in
            Task { await self?.recordClientUpdate(clientSnap) }
        }
        let onClientEnded: @Sendable (String) -> Void = { [weak self] endedID in
            Task { await self?.recordClientEnded(endedID) }
        }

        let handle: DialInSessionHandle
        switch configuration.protocolMode {
        case .arap:
            let session = ARAPSession(
                id: sessionID,
                stream: stream,
                configuration: arapCfg,
                routerBridge: routerPort,
                onUpdate: onClientUpdate,
                onEnded: onClientEnded
            )
            handle = .arap(session)
            activeSessions[sessionID] = handle
            totalSessionsServed &+= 1
            try await session.start()

        case .ppp:
            let session = PPPSession(
                id: sessionID,
                stream: stream,
                configuration: pppCfg,
                networkBridge: pppNATBridge,
                onUpdate: onClientUpdate,
                onEnded: onClientEnded
            )
            handle = .ppp(session)
            activeSessions[sessionID] = handle
            totalSessionsServed &+= 1
            try await session.start()

        case .auto:
            let session = DialInAutoSession(
                id: sessionID,
                stream: stream,
                arapConfig: arapCfg,
                pppConfig: pppCfg,
                routerBridge: routerPort,
                pppBridge: pppNATBridge,
                onUpdate: onClientUpdate,
                onEnded: onClientEnded
            )
            handle = .auto(session)
            activeSessions[sessionID] = handle
            totalSessionsServed &+= 1
            try await session.start()
        }

        notifyUpdate()
        return handle
    }

    // MARK: - Serial Port Listener Loop

    private func startSerialLoop(devicePath: String) {
        let serialCfg = SerialPortConfiguration.arap(
            baudRate: configuration.serialBaudRate,
            hardwareFlowControl: configuration.serialHardwareFlowControl
        )
        serialActive = true

        serialLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, await self.isRunning else { break }
                let port = POSIXSerialPort(path: devicePath, configuration: serialCfg)
                do {
                    let session = try await self.acceptStream(port, isTCP: false)
                    await session.waitForCompletion()
                } catch {
                    serverLogger.warning("Dial-In serial port '\(devicePath)' open/run failed: \(error.localizedDescription)")
                    await port.close()
                    // Brief backoff before retrying serial port open.
                    try? await Task.sleep(for: .seconds(2))
                }
                // Brief pause before re-arming the serial line for the next dial-in call.
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    // MARK: - SwiftNIO TCP Listener (WiModem232 / Emulator Serial-over-TCP)

    private func startTCPListener(host: String, port: UInt16) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.eventLoopGroup = group

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 32)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { [weak self] channel in
                let stream = NIOChannelSerialStream(channel: channel)
                let handler = ARAPTCPInboundHandler(stream: stream)
                let server = self
                return channel.pipeline.addHandler(handler).map { [weak server] in
                    let transport = server
                    Task {
                        guard let transport else {
                            await stream.close()
                            return
                        }
                        do {
                            _ = try await transport.acceptStream(stream, isTCP: true)
                        } catch {
                            await stream.close()
                        }
                    }
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)

        let channel = try await bootstrap.bind(host: host, port: Int(port)).get()
        self.tcpServerChannel = channel
        if let local = channel.localAddress {
            self.tcpBoundAddress = "\(local.ipAddress ?? host):\(local.port ?? Int(port))"
            self.tcpBoundPort = UInt16(local.port ?? Int(port))
        } else {
            self.tcpBoundAddress = "\(host):\(port)"
            self.tcpBoundPort = port
        }
    }

    // MARK: - Session Tracking

    private func recordClientUpdate(_ clientSnap: ARAPClientSnapshot) {
        if clientSnap.phase == .disconnected {
            clientSnapshots.removeValue(forKey: clientSnap.id)
        } else {
            clientSnapshots[clientSnap.id] = clientSnap
        }
        notifyUpdate()
    }

    private func recordClientEnded(_ sessionID: String) {
        activeSessions.removeValue(forKey: sessionID)
        clientSnapshots.removeValue(forKey: sessionID)
        notifyUpdate()
    }

    private func notifyUpdate() {
        onUpdate?(snapshot())
    }
}

#endif // !os(WASI)
