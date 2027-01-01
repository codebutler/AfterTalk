// MacIPCommand.swift
// AfterTalkCLI
//
// MacIP Gateway CLI (`aft macip start`): IP over AppleTalk (DDP type 22)
// with KIP control plane, and zero-root userspace NAT or addresses of the local network.

import ArgumentParser
import Foundation
import AFPSession
import AppleTalkCore
import AFPProtocol
import MacIPGateway
import Shared
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct MacIPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "macip",
        abstract: "MacIP Gateway (IP over AppleTalk, DDP type 22, with NAT or directly on your network)",
        subcommands: [Start.self]
    )

    @OptionGroup var root: AFTCommand

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "start",
            abstract: "Start the MacIP Gateway on all AppleTalk networks of this computer"
        )

        @OptionGroup var parent: MacIPCommand

        @Option(name: [.short, .long], help: "Serve only this network: an interface name (e.g. en0, vmenet0), 'ltoudp', 'tashtalk:///dev/...', or serial device path (default: all networks of this computer)")
        var interface: String?

        @Flag(name: .long, help: "Connect Macs directly to your network, with addresses from its DHCP server or from --pool-start and --pool-end, instead of sharing this computer's connection. Needs root, or '--mode xpc' on macOS.")
        var direct = false

        @Option(name: .long, help: "With --direct: the Ethernet or Wi-Fi interface of your network (default: the one this computer uses for the internet)")
        var lanInterface: String?

        @Option(name: .long, help: "IPv4 subnet in CIDR notation (default: 192.168.199.0/24)")
        var subnet: String = MacIPGatewayConfiguration.Defaults.subnetCIDR

        @Option(name: .long, help: "Gateway IPv4 address within the subnet (default: first usable host address)")
        var gatewayIp: String?

        @Option(name: .long, help: "Dynamic IPv4 lease pool start address (must be paired with --pool-end)")
        var poolStart: String?

        @Option(name: .long, help: "Dynamic IPv4 lease pool end address (must be paired with --pool-start)")
        var poolEnd: String?

        @Option(name: .long, help: "Primary DNS server IPv4 address (default: the one this computer uses, also after it changes)")
        var dns: String?

        @Option(name: .long, help: "Optional secondary DNS server IPv4 address")
        var secondaryDns: String?

        @Option(name: .long, help: "Gateway NBP name (default: the computer's name)")
        var name: String = MacIPGatewayConfiguration.Defaults.gatewayName

        @Option(name: .long, help: "AppleTalk zone for NBP registration (default: '*')")
        var zone: String = MacIPGatewayConfiguration.Defaults.zone

        @Option(name: .long, help: "DDP socket number for MacIP gateway (default: 72)")
        var socket: UInt8 = MacIPGatewayConfiguration.Defaults.socket

        @Option(name: .long, help: "IPv4 MTU over DDP in bytes (default: 576)")
        var mtu: Int = MacIPGatewayConfiguration.Defaults.mtu

        @Option(name: .long, help: "Dynamic IPv4 lease duration in seconds (default: 3600)")
        var leaseDuration: Double = MacIPGatewayConfiguration.Defaults.leaseDuration

        @Flag(name: .long, help: "Disable ICMP echo proxy forwarding")
        var noIcmpProxy: Bool = false

        @Option(
            name: .long,
            help: "Extra TCP/UDP port on this computer that MacIP clients may reach, for example a Retro Proxy or AFP server on a non-standard port (repeatable, 1-65535). The standard service ports are always reachable."
        )
        var hostPort: [UInt16] = []

        func validate() throws {
            guard !hostPort.contains(0) else {
                throw ValidationError("--host-port must be between 1 and 65535.")
            }
            guard direct || lanInterface == nil else { throw ValidationError("--lan-interface needs --direct.") }
            guard !direct || (subnet == MacIPGatewayConfiguration.Defaults.subnetCIDR && gatewayIp == nil) else {
                throw ValidationError("With --direct, the subnet and the gateway's address are those of your network, so leave out --subnet and --gateway-ip.")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let config: MacIPGatewayConfiguration
            do {
                config = try MacIPGatewayConfiguration.build(
                    gatewayName: name,
                    zone: zone,
                    subnetCIDR: subnet,
                    gatewayIP: gatewayIp,
                    poolStart: poolStart,
                    poolEnd: poolEnd,
                    dnsServer: dns,
                    secondaryDNSServer: secondaryDns,
                    socket: socket,
                    mtu: mtu,
                    leaseDuration: leaseDuration,
                    enableICMPProxy: !noIcmpProxy,
                    additionalHostPorts: hostPort,
                    direct: direct,
                    lanInterface: lanInterface
                )
            } catch {
                throw ValidationError(error.localizedDescription)
            }

            let gateway = MacIPGateways(
                on: try parent.root.globalOptions.networks(interface: interface),
                configuration: config,
                openPort: { [mode = parent.root.globalOptions.mode] in try await LANPorts.open($0, mode: mode) },
                onEvent: { interface, event in
                    switch event {
                    case .leaseAssigned(let lease):
                        print("[lease] Assigned \(lease.ipAddress) to \(lease.appleTalkAddressString) (dynamic)")
                        fflush(nil)
                    case .leaseStaticConfirmed(let lease):
                        print("[lease] Confirmed static \(lease.ipAddress) for \(lease.appleTalkAddressString)")
                        fflush(nil)
                    case .leaseReleased(let ip, let client):
                        print("[lease] Released \(ip) from \(client.network).\(client.node).\(client.socket)")
                        fflush(nil)
                    case .hostnameResolved(let hostname, let ip, let client):
                        let result = ip?.description ?? "not found"
                        printLine("[dns]   \(hostname) -> \(result) (requested by \(client.network).\(client.node))")
                        fflush(nil)
                    case .started(let address, _):
                        ServedNetworks.printStarted(at: address, interface: interface)
                    case .stopped:
                        ServedNetworks.printStopped(interface: interface)
                    }
                }
            )

            do {
                print("MacIP Gateway")
                if let settings = config.direct {
                    // Everything else comes from the network, so connect first.
                    try await gateway.start()
                    let now = await gateway.snapshot()
                    print("  Network:      \(now.directInterface ?? "") \(now.subnet), directly")
                    print("  NBP Entity:   \(now.gatewayIP):\(MacIPConstants.nbpGatewayType)@\(config.zone) (\(config.gatewayName))")
                    print("  Addresses:    \(settings.range.map { "\($0.lowerBound)–\($0.upperBound)" } ?? "from the network's DHCP server")")
                    print("  DNS Server:   \(now.dnsServer)")
                } else {
                print("  NBP Entity:   \(config.gatewayIP):\(MacIPConstants.nbpGatewayType)@\(config.zone) (\(config.gatewayName))")
                print("  Subnet:       \(config.subnet) (gateway \(config.gatewayIP), mask \(config.subnet.mask))")
                print("  Dynamic Pool: \(config.poolRange.lowerBound)–\(config.poolRange.upperBound)")
                print("  DNS Server:   \(config.dnsServer)\(config.usesSystemDNS ? ", follows this computer's settings" : "")")
                }
                print("  MTU / MSS:    \(config.mtu) bytes (TCP MSS clamped <= \(MacIPMTU.clampedTCPMSS))")
                if config.direct == nil { try await gateway.start() }
                ServedNetworks.printProblems(await gateway.snapshot().networks)
                print("Press Ctrl+C to stop.")
                fflush(nil)

                await CLIServerTelemetry.withHeartbeat {
                    await waitForShutdownSignal()
                }
                print("\nShutting down MacIP Gateway...")
                fflush(nil)
                await gateway.stop()
            } catch {
                await gateway.stop()
                throw error
            }
        }

        private func waitForShutdownSignal() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
                let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                signal(SIGINT, SIG_IGN)
                signal(SIGTERM, SIG_IGN)

                let state = ShutdownResumeOnce(continuation: continuation, sources: [sigIntSource, sigTermSource])
                sigIntSource.setEventHandler { state.resume() }
                sigTermSource.setEventHandler { state.resume() }
                sigIntSource.resume()
                sigTermSource.resume()
            }
        }
    }
}

private final class ShutdownResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var sources: [any DispatchSourceSignal]

    init(continuation: CheckedContinuation<Void, Never>, sources: [any DispatchSourceSignal]) {
        self.continuation = continuation
        self.sources = sources
    }

    func resume() {
        let cont: CheckedContinuation<Void, Never>?
        let srcs: [any DispatchSourceSignal]
        lock.lock()
        cont = continuation
        continuation = nil
        srcs = sources
        sources = []
        lock.unlock()

        for src in srcs { src.cancel() }
        cont?.resume()
    }
}
