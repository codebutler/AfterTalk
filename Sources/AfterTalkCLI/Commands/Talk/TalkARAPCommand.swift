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

    @Option(name: .long, help: "Password for --user (or set AFTERTALK_ARAP_PASSWORD / --password-stdin)")
    var password: String?

    @Flag(name: .long, help: "Read --user password from standard input")
    var passwordStdin: Bool = false

    @Option(name: .long, help: "AppleTalk zone name for the ARAP dial-in network (default: Dial-In)")
    var zone: String = ARAPServerConfiguration.Defaults.zone

    @Option(name: .long, help: "Virtual AppleTalk network number for ARAP dial-in clients (default: 500)")
    var network: UInt16 = ARAPServerConfiguration.Defaults.network

    @Option(name: .long, help: "Server display name advertised during login / CHAP challenge (default: AfterTalk ARAP)")
    var serverName: String = ARAPServerConfiguration.Defaults.serverName

    @Option(name: .long, help: "Optional greeting banner sent to ARAP dial-in clients during authentication")
    var banner: String = ARAPServerConfiguration.Defaults.banner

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
            let devices = SerialPortDiscovery.availableDevices()
            if devices.isEmpty {
                print("No serial ports found.")
            } else {
                for dev in devices {
                    print("\(dev.path)  (\(dev.displayLabel))")
                }
            }
            return
        }

        guard !hostPort.contains(0) else {
            throw ValidationError("--host-port must be between 1 and 65535.")
        }

        let resolvedMode: DialInProtocolMode
        if ppp {
            resolvedMode = .ppp
        } else if let parsed = DialInProtocolMode.parse(`protocol`) {
            resolvedMode = parsed
        } else {
            throw ValidationError("Invalid --protocol '\(`protocol`)'. Expected 'auto', 'arap', or 'ppp'.")
        }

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

        // Resolve user credentials & guest access policy.
        var accounts: [ARAPUserAccount] = []
        if let rawUser = user?.trimmingCharacters(in: .whitespacesAndNewlines), !rawUser.isEmpty {
            let resolvedPassword: String
            if let explicit = password {
                resolvedPassword = explicit
            } else if passwordStdin {
                resolvedPassword = await TerminalHelpers.readLineAsync(strippingNewline: true) ?? ""
            } else if let envPass = ProcessInfo.processInfo.environment["AFTERTALK_ARAP_PASSWORD"] {
                resolvedPassword = envPass
            } else {
                throw ValidationError("Provide --password, --password-stdin, or AFTERTALK_ARAP_PASSWORD when using --user.")
            }
            guard !resolvedPassword.isEmpty else {
                throw ValidationError("--user '\(rawUser)' needs a non-empty password.")
            }
            accounts.append(ARAPUserAccount(username: rawUser, password: resolvedPassword))
        }

        let allowGuest = guest || accounts.isEmpty

        // Parse optional bridge ports so ARAP dial-in Macs can reach local EtherTalk / UDP Ethernet / LToUDP / TashTalk networks.
        var extraPorts: [any RouterPort] = []
        for spec in bridgePort {
            let portCfg = try RouterPortConfig.parseCLISpec(spec)
            switch portCfg.kind {
            case .etherTalk:
                extraPorts.append(EtherTalkRouterPort(config: portCfg))
            case .udpEthernet:
                extraPorts.append(UDPEthernetRouterPort(config: portCfg))
            case .ltoUDP:
                extraPorts.append(LToUDPRouterPort(config: portCfg))
            case .tashTalk:
                extraPorts.append(TashTalkRouterPort(config: portCfg))
            case .aurp:
                extraPorts.append(AURPRouterPort(config: portCfg, passiveOnly: portCfg.passiveOnly))
            case .p2p, .arap:
                throw ValidationError("Bridge port '\(spec)' must be an EtherTalk, UDP Ethernet, LToUDP, TashTalk, or AURP port.")
            }
        }

        // If parent --ltoudp or --interface was explicitly given without --bridge-port, bridge it as non-seed.
        if extraPorts.isEmpty && resolvedMode != .ppp {
            if parent.ltoudp || parent.ltoudpGroup != nil {
                let endpoint = parent.ltoudpGroup ?? "\(LToUDPConstants.defaultMulticastGroup):\(LToUDPConstants.defaultPort)"
                let cfg = RouterPortConfig(
                    id: "ltoudp",
                    kind: .ltoUDP,
                    interface: endpoint,
                    seedMode: .nonSeed
                )
                extraPorts.append(LToUDPRouterPort(config: cfg))
            } else if let iface = parent.interface, !iface.isEmpty {
                if UDPEthernetSpec.isUDPEthernetInterface(iface) {
                    let cfg = RouterPortConfig(
                        id: iface,
                        kind: .udpEthernet,
                        interface: iface,
                        seedMode: .nonSeed
                    )
                    extraPorts.append(UDPEthernetRouterPort(config: cfg))
                } else {
                    let cfg = RouterPortConfig(
                        id: iface,
                        kind: .etherTalk,
                        interface: iface,
                        seedMode: .nonSeed
                    )
                    extraPorts.append(EtherTalkRouterPort(config: cfg))
                }
            }
        }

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
                banner: banner,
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

        // Install graceful SIGINT / SIGTERM handler
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let (stopStream, stopContinuation) = AsyncStream.makeStream(of: Void.self)
        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        sigInt.setEventHandler { stopContinuation.yield(()) }
        sigTerm.setEventHandler { stopContinuation.yield(()) }
        sigInt.resume()
        sigTerm.resume()
        defer {
            sigInt.cancel()
            sigTerm.cancel()
            stopContinuation.finish()
        }

        try await server.start()
        let initial = await server.snapshot()
        print("AfterTalk Dial-In Server active (Ctrl-C to stop)")
        print("  Protocol    : \(serverConfig.protocolMode.displayLabel)")
        print("  Server Name : \(serverConfig.serverName)")
        if serverConfig.protocolMode != .ppp {
            print("  AppleTalk   : Network \(initial.network), Zone \"\(initial.zone)\"")
        }
        if serverConfig.protocolMode != .arap {
            let secDNS = serverConfig.pppSecondaryDNS.map { ", \($0)" } ?? ""
            print("  PPP IPv4    : \(serverConfig.pppSubnet) (GW \(serverConfig.pppGatewayIP), Pool \(serverConfig.pppPoolRange.lowerBound)–\(serverConfig.pppPoolRange.upperBound), DNS \(serverConfig.pppPrimaryDNS)\(secDNS), Auth \(serverConfig.pppAuthMode.rawValue))")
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
        if !extraPorts.isEmpty {
            print("  Bridged LAN : \(extraPorts.map(\.id).joined(separator: ", "))")
        }
        try? FileHandle.standardOutput.synchronize()

        let monitorTask = Task {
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
                    try? FileHandle.standardOutput.synchronize()
                    lastClientIDs = current
                }
            }
        }

        await CLIServerTelemetry.withHeartbeat {
            for await _ in stopStream {
                break
            }
        }

        monitorTask.cancel()
        print("\nStopping AfterTalk Dial-In Server...")
        let finalSnap = await server.snapshot()
        await server.stop()
        print("Stopped. Total sessions served: \(finalSnap.totalSessionsServed).")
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
