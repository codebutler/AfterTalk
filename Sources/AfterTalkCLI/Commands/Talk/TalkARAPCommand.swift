// TalkARAPCommand.swift
// AfterTalkCLI
//
// `aft talk arap` & `aft talk dialin` — Unified Dial-In server supporting
// AppleTalk Remote Access Protocol (ARAP 1.0/2.0) and Point-to-Point Protocol
// (PPP RFC 1661/1662/1332 IPv4 + userspace NAT) with automatic protocol detection
// over async serial ports (null-modem or real Hayes modem) and/or TCP
// (WiModem232 / emulator serial-over-TCP).

import ArgumentParser
import Dispatch
import Foundation
import AppleTalkCore
import AppleTalkRouter
import ARAPServer
import MacIPGateway
import Shared

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Shared CLI options for both `aft talk arap` and `aft talk dialin`.
struct DialInCLIOptions: ParsableArguments {
    @OptionGroup var parent: TalkCommand

    @Option(name: .long, help: "Dial-in protocol mode: auto (ARAP & PPP), arap, or ppp (default: auto)")
    var `protocol`: String = ARAPServerConfiguration.Defaults.protocolMode.rawValue

    @Flag(name: .long, help: "Shorthand for --protocol ppp (PPP IPv4 dial-in only)")
    var ppp: Bool = false

    @Option(name: .long, help: "Serial device path (e.g. /dev/cu.usbserial-... or /dev/ttyUSB0)")
    var serial: String?

    @Flag(name: .long, help: "List available local serial ports and exit")
    var listSerialPorts: Bool = false

    @Option(name: .long, help: "Serial baud rate (default: 57600; supports 1200–230400)")
    var baud: UInt32 = ARAPServerConfiguration.Defaults.serialBaudRate

    @Flag(name: .long, help: "Disable RTS/CTS hardware flow control (for 3-wire null-modem cables)")
    var noFlowControl: Bool = false

    @Option(name: .long, help: "TCP listener port for WiModem232 / emulator serial-over-TCP (e.g. 2323)")
    var tcpPort: UInt16?

    @Option(name: .long, help: "TCP listener bind host (default: 127.0.0.1; use 0.0.0.0 to accept other computers)")
    var tcpHost: String = ARAPServerConfiguration.Defaults.tcpBindHost

    @Flag(name: .long, help: "Real physical modem answer mode (sends ATZ, answers RING with ATA)")
    var modemAnswer: Bool = false

    @Option(name: .long, help: "Custom AT init command for --modem-answer (default: ATZ)")
    var modemInit: String = "ATZ"

    @Flag(name: .long, help: "Allow Guest dial-in access (enabled automatically when no --user is provided)")
    var guest: Bool = false

    @Option(name: .long, help: "Registered user account name for ARAP DES / PPP PAP & CHAP-MD5 auth")
    var user: String?

    @Flag(name: .long, help: "Read --user password from standard input (or set AFTERTALK_ARAP_PASSWORD)")
    var passwordStdin: Bool = false

    @Option(name: .long, help: "AppleTalk zone name for the ARAP dial-in network (default: Dial-In)")
    var zone: String = ARAPServerConfiguration.Defaults.zone

    @Option(name: .long, help: "Virtual AppleTalk network number for ARAP dial-in clients (default: 500)")
    var network: UInt16 = ARAPServerConfiguration.Defaults.network

    @Option(name: .long, help: "Server display name advertised during login / CHAP challenge (default: the computer's name)")
    var serverName: String = ARAPServerConfiguration.Defaults.serverName

    @Option(name: .long, help: "Maximum connection duration per dial-in session in seconds (0 = unlimited)")
    var maxConnectTime: UInt32 = ARAPServerConfiguration.Defaults.maxConnectTimeSeconds

    // MARK: PPP IPv4 & NAT Options

    @Option(name: .long, help: "PPP IPv4 CIDR subnet for dial-in clients (default: 192.168.200.0/24)")
    var pppSubnet: String = ARAPServerConfiguration.Defaults.pppSubnetCIDR

    @Option(name: .long, help: "PPP gateway IPv4 address (default: .1 in --ppp-subnet)")
    var pppGateway: String?

    @Option(name: .long, help: "PPP dynamic client IPv4 pool start address")
    var pppPoolStart: String?

    @Option(name: .long, help: "PPP dynamic client IPv4 pool end address")
    var pppPoolEnd: String?

    @Option(name: .long, help: "PPP Primary DNS server IPv4 address (default: 1.1.1.1)")
    var pppDns: String = ARAPServerConfiguration.Defaults.pppPrimaryDNS.description

    @Option(name: .long, help: "PPP Secondary DNS server IPv4 address (default: 8.8.8.8; use 'none' to disable)")
    var pppSecondaryDns: String = ARAPServerConfiguration.Defaults.pppSecondaryDNS.description

    @Option(name: .long, help: "PPP auth mode: auto, pap, chap, or none (default: auto)")
    var pppAuth: String = ARAPServerConfiguration.Defaults.pppAuthMode.rawValue

    @Option(name: .long, help: "PPP Maximum-Receive-Unit in bytes (default: 1500)")
    var pppMru: UInt16 = ARAPServerConfiguration.Defaults.pppMRU

    @Flag(name: .long, help: "Disable unprivileged ICMP echo proxy for PPP clients")
    var noIcmpProxy: Bool = false

    @Option(
        name: .long,
        help: "Extra TCP/UDP port on this computer that PPP clients may reach, for example a Retro Proxy or AFP server on a non-standard port (repeatable, 1-65535). The standard service ports are always reachable."
    )
    var hostPort: [UInt16] = []

    @Option(
        name: .long,
        help: "Optional router port spec to bridge ARAP dial-in clients onto LAN (e.g. vmenet0:100-105:Engineering or ltoudp:200:LocalTalk)"
    )
    var bridgePort: [String] = []

    func runDialInServer() async throws {
        parent.root.globalOptions.configureLogging()

        if listSerialPorts {
            printSerialPorts()
            return
        }

        guard !hostPort.contains(0) else {
            throw ValidationError("--host-port must be between 1 and 65535.")
        }

        let resolvedMode = try resolveProtocolMode()
        guard let resolvedPPPAuth = PPPAuthMode.parse(pppAuth) else {
            throw ValidationError("Invalid --ppp-auth '\(pppAuth)'. Expected 'auto', 'pap', 'chap', or 'none'.")
        }

        let effectiveSecondaryDNS: String
        if pppSecondaryDns.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none" {
            effectiveSecondaryDNS = ""
        } else {
            effectiveSecondaryDNS = pppSecondaryDns
        }

        // Default to TCP port 2323 if neither --serial nor --tcp-port was explicitly provided.
        let effectiveSerial = serial?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSerial = !(effectiveSerial?.isEmpty ?? true)
        let enableTCP = (tcpPort != nil) || !hasSerial

        let accounts = try await resolveAccounts()
        let allowGuest = guest || accounts.isEmpty

        let extraPorts = try makeBridgePorts(protocolMode: resolvedMode)

        let serverConfig: ARAPServerConfiguration
        do {
            serverConfig = try ARAPServerConfiguration.build(
                protocolMode: resolvedMode,
                serialDevicePath: hasSerial ? effectiveSerial : nil,
                serialBaudRate: baud,
                serialHardwareFlowControl: !noFlowControl,
                tcpBindHost: tcpHost,
                enableTCP: enableTCP,
                tcpPort: tcpPort,
                modemMode: modemAnswer ? .physicalModemAnswer : .nullModemEmulator,
                physicalModemInit: modemInit,
                network: network,
                zone: zone,
                serverName: serverName,
                allowGuest: allowGuest,
                users: accounts,
                maxConnectTimeSeconds: maxConnectTime,
                pppSubnetCIDR: pppSubnet,
                pppGatewayIP: pppGateway,
                pppPoolStart: pppPoolStart,
                pppPoolEnd: pppPoolEnd,
                pppPrimaryDNS: pppDns,
                pppSecondaryDNS: effectiveSecondaryDNS,
                pppAuthMode: resolvedPPPAuth,
                pppMRU: pppMru,
                pppEnableICMPProxy: !noIcmpProxy,
                pppAdditionalHostPorts: hostPort
            )
        } catch {
            throw ValidationError(error.localizedDescription)
        }

        let server = ARAPServer(
            configuration: serverConfig,
            bridgePorts: extraPorts,
            onUpdate: { snap in
                _ = snap
            }
        )

        // Created before the start, so that a signal during it also leads to a clean shutdown.
        let shutdown = ShutdownSignal(endsOnSecondSignal: false)

        try await server.start()
        let initial = await server.snapshot()
        announce(
            initial, config: serverConfig, allowGuest: allowGuest, accounts: accounts, bridgePorts: extraPorts
        )

        let monitorTask = Task { await Self.reportCallers(of: server) }

        await CLIServerTelemetry.withHeartbeat {
            await shutdown.wait()
        }

        monitorTask.cancel()
        print("\nStopping AfterTalk Dial-In Server...")
        let finalSnap = await server.snapshot()
        await server.stop()
        print("Stopped. Total sessions served: \(finalSnap.totalSessionsServed).")
    }

    private func printSerialPorts() {
        let devices = SerialPortDiscovery.availableDevices()
        if devices.isEmpty {
            print("No serial ports found.")
        } else {
            for dev in devices {
                print("\(dev.path)  (\(dev.displayLabel))")
            }
        }
    }

    private func resolveProtocolMode() throws -> DialInProtocolMode {
        if ppp {
            return .ppp
        } else if let parsed = DialInProtocolMode.parse(`protocol`) {
            return parsed
        } else {
            throw ValidationError("Invalid --protocol '\(`protocol`)'. Expected 'auto', 'arap', or 'ppp'.")
        }
    }

    /// The account that `--user` names, with its password from standard input or the environment.
    private func resolveAccounts() async throws -> [ARAPUserAccount] {
        var accounts: [ARAPUserAccount] = []
        if let rawUser = user?.trimmingCharacters(in: .whitespacesAndNewlines), !rawUser.isEmpty {
            let resolvedPassword: String
            if passwordStdin {
                resolvedPassword = await TerminalHelpers.readLineAsync(strippingNewline: true) ?? ""
            } else if let envPass = ProcessInfo.processInfo.environment["AFTERTALK_ARAP_PASSWORD"] {
                resolvedPassword = envPass
            } else {
                throw ValidationError("Provide --password-stdin or AFTERTALK_ARAP_PASSWORD when using --user.")
            }
            guard !resolvedPassword.isEmpty else {
                throw ValidationError("--user '\(rawUser)' needs a non-empty password.")
            }
            accounts.append(ARAPUserAccount(username: rawUser, password: resolvedPassword))
        }
        return accounts
    }

    /// The ports that connect callers to networks of this computer.
    private func makeBridgePorts(protocolMode resolvedMode: DialInProtocolMode) throws -> [any RouterPort] {
        var extraPorts: [any RouterPort] = []
        for spec in bridgePort {
            guard let port = Self.makeBridgePort(try RouterPortConfig.parseCLISpec(spec)) else {
                throw ValidationError("Bridge port '\(spec)' must be an EtherTalk, UDP Ethernet, LToUDP, TashTalk, or AURP port.")
            }
            extraPorts.append(port)
        }

        // Without --bridge-port, the network that the options of `aft talk` name is bridged as non-seed.
        if extraPorts.isEmpty && resolvedMode != .ppp && (parent.link.isGiven || parent.transport != nil) {
            guard parent.transport?.lowercased() != "tcp",
                  let config = Self.bridgePortConfig(for: try parent.resolveTransport()),
                  let port = Self.makeBridgePort(config) else {
                throw ValidationError("Callers can only be connected to an AppleTalk network, not to TCP. Use --transport ethertalk, ltoudp, tashtalk or aurp.")
            }
            extraPorts.append(port)
        }
        return extraPorts
    }

    private func announce(
        _ initial: ARAPServerSnapshot,
        config: ARAPServerConfiguration,
        allowGuest: Bool,
        accounts: [ARAPUserAccount],
        bridgePorts: [any RouterPort]
    ) {
        print("AfterTalk Dial-In Server active (Ctrl-C to stop)")
        print("  Protocol    : \(config.protocolMode.displayLabel)")
        print("  Server Name : \(config.serverName)")
        if config.protocolMode != .ppp {
            print("  AppleTalk   : Network \(initial.network), Zone \"\(initial.zone)\"")
        }
        if config.protocolMode != .arap {
            let secDNS = config.pppSecondaryDNS.map { ", \($0)" } ?? ""
            print("  PPP IPv4    : \(config.pppSubnet) (GW \(config.pppGatewayIP), Pool \(config.pppPoolRange.lowerBound)–\(config.pppPoolRange.upperBound), DNS \(config.pppPrimaryDNS)\(secDNS), Auth \(config.pppAuthMode.rawValue))")
        }
        if let dev = initial.serialDevice {
            let flow = noFlowControl ? "no flow control" : "RTS/CTS"
            let modeLabel = modemAnswer ? "Physical Modem Answer (ATA)" : "Null-Modem / Direct"
            print("  Serial Port : \(dev) @ \(baud) bps (\(flow), \(modeLabel))")
        }
        if let tcpAddr = initial.tcpBoundAddress {
            print("  TCP Listener: \(tcpAddr) (WiModem232 / emulator serial-over-TCP)")
        }
        let authSummary = [
            allowGuest ? "Guest" : nil,
            accounts.isEmpty ? nil : "User (\(accounts.map(\.username).joined(separator: ", ")))",
        ].compactMap { $0 }.joined(separator: " + ")
        print("  Auth Policy : \(authSummary)")
        if !bridgePorts.isEmpty {
            print("  Bridged LAN : \(bridgePorts.map(\.id).joined(separator: ", "))")
        }
        fflush(nil)
    }

    /// Prints who calls, logs in and hangs up, until the task is cancelled.
    private static func reportCallers(of server: ARAPServer) async {
        var lastClientIDs: [String: ARAPSessionPhase] = [:]
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { break }
            let snap = await server.snapshot()
            let current = Dictionary(uniqueKeysWithValues: snap.clients.map { ($0.id, $0.phase) })
            if current != lastClientIDs {
                for client in snap.clients where lastClientIDs[client.id] != client.phase {
                    print("  [\(client.phase.rawValue)] \(client.userDisplay) (\(client.protocolDisplay)) addr=\(client.addressDisplay) via \(client.transportDescription)")
                }
                for (oldID, _) in lastClientIDs where current[oldID] == nil {
                    print("  [Disconnected] session \(oldID.prefix(8))")
                }
                fflush(nil)
                lastClientIDs = current
            }
        }
    }

    /// The router port that connects callers to the network `transport` names. `nil` for TCP and for peers.
    ///
    /// A non-seed port: it takes its network range and zones from a router on that network, and never
    /// announces any (*Inside AppleTalk, 2nd Ed.*, Ch. 5, "Seed and nonseed routers").
    static func bridgePortConfig(for transport: NetworkTransport) -> RouterPortConfig? {
        switch transport.link {
        case let link as EtherTalkLink:
            return RouterPortConfig(
                id: link.interface, kind: link.isOverUDP ? .udpEthernet : .etherTalk, interface: link.interface,
                seedMode: .nonSeed
            )
        case let link as LToUDPLink:
            return RouterPortConfig(
                id: "ltoudp", kind: .ltoUDP, interface: "\(link.group):\(link.port)", seedMode: .nonSeed
            )
        case let link as TashTalkLink:
            return RouterPortConfig(
                id: "tashtalk:\(TashTalkConstants.shortDeviceName(for: link.device))", kind: .tashTalk,
                interface: link.device, seedMode: .nonSeed
            )
        case let link as AURPLink:
            let peer = "\(link.peerHost):\(link.peerPort)"
            return RouterPortConfig(
                id: "aurp:\(peer)", kind: .aurp, interface: peer, seedMode: .nonSeed, localPort: link.localPort
            )
        default:
            return nil
        }
    }

    /// The port that `config` describes, not started. `nil` for the kinds that callers can't be bridged to.
    private static func makeBridgePort(_ config: RouterPortConfig) -> (any RouterPort)? {
        switch config.kind {
        case .etherTalk: EtherTalkRouterPort(config: config)
        case .udpEthernet: UDPEthernetRouterPort(config: config)
        case .ltoUDP: LToUDPRouterPort(config: config)
        case .tashTalk: TashTalkRouterPort(config: config)
        case .aurp: AURPRouterPort(config: config, passiveOnly: config.passiveOnly)
        case .p2p, .arap: nil
        }
    }
}

extension TalkCommand {
    struct ARAP: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "arap",
            abstract: "Run an ARAP 1.0/2.0 & PPP dial-in server over serial or TCP"
        )

        @OptionGroup var options: DialInCLIOptions

        func run() async throws {
            try await options.runDialInServer()
        }
    }

    struct DialIn: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "dialin",
            abstract: "Run a unified ARAP & PPP dial-in server over serial or TCP (alias for 'talk arap')"
        )

        @OptionGroup var options: DialInCLIOptions

        func run() async throws {
            try await options.runDialInServer()
        }
    }
}
