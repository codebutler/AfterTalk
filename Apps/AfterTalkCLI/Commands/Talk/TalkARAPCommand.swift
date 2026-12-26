// TalkARAPCommand.swift
// AfterTalkCLI
//
// `aft talk arap` — AppleTalk Remote Access Protocol (ARAP 1.0/2.0) dial-in
// server over async serial ports (null-modem or real Hayes modem) and/or TCP
// (WiModem232 / emulator serial-over-TCP), bridged into AfterTalk's Phase 2
// AppleTalk Internet Router.

import ArgumentParser
import Dispatch
import Foundation
import AppleTalkCore
import AppleTalkRouter
import ARAPServer

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension TalkCommand {
    struct ARAP: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "arap",
            abstract: "Run an AppleTalk Remote Access Protocol (ARAP 1.0/2.0) dial-in server"
        )

        @OptionGroup var parent: TalkCommand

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

        @Option(name: .long, help: "TCP listener bind host (default: 0.0.0.0)")
        var tcpHost: String = ARAPServerConfiguration.Defaults.tcpBindHost

        @Flag(name: .long, help: "Real physical modem answer mode (sends ATZ, answers RING with ATA)")
        var modemAnswer: Bool = false

        @Option(name: .long, help: "Custom AT init command for --modem-answer (default: ATZ)")
        var modemInit: String = "ATZ"

        @Flag(name: .long, help: "Allow Guest dial-in access (enabled automatically when no --user is provided)")
        var guest: Bool = false

        @Option(name: .long, help: "Registered user account name for ARAP 2.0 DES challenge-response auth")
        var user: String?

        @Option(name: .long, help: "Password for --user (or set AFTERTALK_ARAP_PASSWORD / --password-stdin)")
        var password: String?

        @Flag(name: .long, help: "Read --user password from standard input")
        var passwordStdin: Bool = false

        @Option(name: .long, help: "AppleTalk zone name for the ARAP dial-in network (default: Dial-In)")
        var zone: String = ARAPServerConfiguration.Defaults.zone

        @Option(name: .long, help: "Virtual AppleTalk network number for dial-in clients (default: 500)")
        var network: UInt16 = ARAPServerConfiguration.Defaults.network

        @Option(name: .long, help: "ARAP server display name advertised during login (default: AfterTalk ARAP)")
        var serverName: String = ARAPServerConfiguration.Defaults.serverName

        @Option(name: .long, help: "Optional greeting banner sent to dial-in clients during authentication")
        var banner: String = ARAPServerConfiguration.Defaults.banner

        @Option(name: .long, help: "Maximum connection duration per dial-in session in seconds (0 = unlimited)")
        var maxConnectTime: UInt32 = ARAPServerConfiguration.Defaults.maxConnectTimeSeconds

        @Option(
            name: .long,
            help: "Optional router port spec to bridge dial-in clients onto LAN (e.g. vmenet0:100-105:Engineering or ltoudp:200:LocalTalk)"
        )
        var bridgePort: [String] = []

        func run() async throws {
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
                accounts.append(ARAPUserAccount(username: rawUser, password: resolvedPassword))
            }

            let allowGuest = guest || accounts.isEmpty

            // Parse optional bridge ports so dial-in Macs can reach local EtherTalk / LToUDP / TashTalk networks.
            var extraPorts: [any RouterPort] = []
            for spec in bridgePort {
                let portCfg = try RouterPortConfig.parseCLISpec(spec)
                switch portCfg.kind {
                case .etherTalk:
                    extraPorts.append(EtherTalkRouterPort(config: portCfg))
                case .ltoUDP:
                    extraPorts.append(LToUDPRouterPort(config: portCfg))
                case .tashTalk:
                    extraPorts.append(TashTalkRouterPort(config: portCfg))
                case .aurp:
                    extraPorts.append(AURPRouterPort(config: portCfg, passiveOnly: portCfg.passiveOnly))
                case .p2p, .arap:
                    throw ValidationError("Bridge port '\(spec)' must be an EtherTalk, LToUDP, TashTalk, or AURP port.")
                }
            }

            // If parent --ltoudp or --interface was explicitly given without --bridge-port, bridge it as non-seed!
            if extraPorts.isEmpty {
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
                    let cfg = RouterPortConfig(
                        id: iface,
                        kind: .etherTalk,
                        interface: iface,
                        seedMode: .nonSeed
                    )
                    extraPorts.append(EtherTalkRouterPort(config: cfg))
                }
            }

            let serverConfig: ARAPServerConfiguration
            do {
                serverConfig = try ARAPServerConfiguration.build(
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
                    maxConnectTimeSeconds: maxConnectTime
                )
            } catch {
                throw ValidationError(error.localizedDescription)
            }

            let server = ARAPServer(
                configuration: serverConfig,
                bridgePorts: extraPorts,
                onUpdate: { snap in
                    // Status printed concisely on client connect/disconnect changes below.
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
            print("AfterTalk ARAP Server active (Ctrl-C to stop)")
            print("  Server Name : \(serverName)")
            print("  AppleTalk   : Network \(initial.network), Zone \"\(initial.zone)\"")
            if let dev = initial.serialDevice {
                let flow = noFlowControl ? "no flow control" : "RTS/CTS"
                let modeLabel = modemAnswer ? "Physical Modem Answer (ATA)" : "Null-Modem / Direct MNP4"
                print("  Serial Port : \(dev) @ \(baud) bps (\(flow), \(modeLabel))")
            }
            if let tcpAddr = initial.tcpBoundAddress {
                print("  TCP Listener: \(tcpAddr) (WiModem232 / emulator serial-over-TCP)")
            }
            let authSummary = [
                allowGuest ? "Guest" : nil,
                accounts.isEmpty ? nil : "DES User (\(accounts.map(\.username).joined(separator: ", ")))",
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
                            let ver = client.arapVersion?.displayName ?? "ARAP"
                            print("  [\(client.phase.rawValue)] \(client.userDisplay) (\(ver)) addr=\(client.addressDisplay) via \(client.transportDescription)")
                        }
                        for (oldID, _) in lastClientIDs where current[oldID] == nil {
                            print("  [Disconnected] session \(oldID.prefix(8))")
                        }
                        try? FileHandle.standardOutput.synchronize()
                        lastClientIDs = current
                    }
                }
            }

            for await _ in stopStream {
                break
            }

            monitorTask.cancel()
            print("\nStopping AfterTalk ARAP Server...")
            let finalSnap = await server.snapshot()
            await server.stop()
            print("Stopped. Total sessions served: \(finalSnap.totalSessionsServed).")
        }
    }
}
