// MacIPCommand.swift
// AfterTalkCLI
//
// MacIP Gateway CLI (`aft macip start`): IP over AppleTalk (DDP type 22)
// with KIP control plane and zero-root userspace NAT.

import ArgumentParser
import Foundation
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
        abstract: "MacIP Gateway (IP over AppleTalk, DDP type 22 + userspace NAT)",
        subcommands: [Start.self]
    )

    @OptionGroup var root: AFTCommand

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "start",
            abstract: "Start the MacIP Gateway on EtherTalk or LocalTalk over UDP"
        )

        @OptionGroup var parent: MacIPCommand

        @Option(name: [.short, .long], help: "Interface name (e.g. en0, vmenet0), 'ltoudp', 'tashtalk:///dev/...', or serial device path")
        var interface: String?

        @Option(name: .long, help: "IPv4 subnet in CIDR notation (default: 192.168.199.0/24)")
        var subnet: String = "192.168.199.0/24"

        @Option(name: .long, help: "DNS server IPv4 address (default: system DNS or 1.1.1.1)")
        var dns: String?

        @Option(name: .long, help: "Gateway NBP name (default: 'AfterTalk MacIP')")
        var name: String = "AfterTalk MacIP"

        @Option(name: .long, help: "AppleTalk zone for NBP registration (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "DDP socket number for MacIP gateway (default: 72)")
        var socket: UInt8 = MacIPConstants.defaultSocket

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            guard let parsedSubnet = IPv4Subnet(cidr: subnet) else {
                throw ValidationError("Invalid CIDR subnet '\(subnet)'. Expected format like 192.168.199.0/24.")
            }

            let dnsIP: IPv4Address
            if let dnsArg = dns, !dnsArg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let parsed = IPv4Address(dnsArg) else {
                    throw ValidationError("Invalid DNS server IPv4 address '\(dnsArg)'.")
                }
                dnsIP = parsed
            } else {
                dnsIP = SystemDNSResolver.defaultDNSServer()
            }

            let config = MacIPGatewayConfiguration(
                gatewayName: name,
                zone: zone,
                subnet: parsedSubnet,
                dnsServer: dnsIP,
                socket: socket
            )

            let rawInterface = interface?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let effectiveInterface: String
            let io: AppleTalkDatagramIO
            var isEtherTalk = false

            if TashTalkConstants.isTashTalkInterface(rawInterface),
               let devPath = TashTalkConstants.parseSpec(rawInterface) {
                effectiveInterface = TashTalkConstants.interfaceString(device: devPath)
                io = TashTalkService(devicePath: devPath, isServerNode: true)
            } else if rawInterface.lowercased() == "ltoudp" || rawInterface.lowercased().hasPrefix(LToUDPConstants.interfacePrefix) {
                let parsed = rawInterface.lowercased() == "ltoudp" ? nil : LToUDPConstants.parseSpec(rawInterface)
                let group = parsed?.group ?? LToUDPConstants.defaultMulticastGroup
                let port = parsed?.port ?? LToUDPConstants.defaultPort
                effectiveInterface = LToUDPConstants.interfaceString(group: group, port: port)
                io = LToUDPService(group: group, port: port, isServerNode: true)
            } else if rawInterface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
                      let parsed = AURPConstants.parseSpec(rawInterface) {
                effectiveInterface = AURPConstants.interfaceString(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                )
                io = AURPTunnelService(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                )
            } else {
                isEtherTalk = true
                effectiveInterface = rawInterface.isEmpty
                    ? NetworkInterfaces.defaultEthernetInterface()
                    : rawInterface
                #if os(macOS)
                if parent.root.globalOptions.mode == .xpc {
                    io = XPCDDPDatagramIO(socket: config.socket)
                } else {
                    io = LocalAppleTalkService()
                }
                #else
                io = LocalAppleTalkService()
                #endif
            }

            let openSpec = (isEtherTalk && parent.root.globalOptions.receiveInterface != nil)
                ? "\(effectiveInterface),\(parent.root.globalOptions.receiveInterface!)"
                : effectiveInterface

            try await io.open(interface: openSpec, promiscuous: true)

            let gateway = MacIPGateway(
                io: io,
                interface: effectiveInterface,
                ownsIO: false,
                configuration: config,
                onEvent: { event in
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
                        print("[dns]   \(hostname) -> \(result) (requested by \(client.network).\(client.node))")
                        fflush(nil)
                    case .started, .stopped:
                        break
                    }
                }
            )

            do {
                let bound = try await gateway.start()
                print("MacIP Gateway started")
                print("  NBP Entity:   \(config.gatewayIP):\(MacIPConstants.nbpGatewayType)@\(config.zone) (\(config.gatewayName))")
                print("  AppleTalk:    \(bound.network).\(bound.node).\(bound.socket) on \(effectiveInterface)")
                print("  Subnet:       \(config.subnet) (gateway \(config.gatewayIP), mask \(config.subnet.mask))")
                print("  Dynamic Pool: \(config.poolRange.lowerBound)–\(config.poolRange.upperBound)")
                print("  DNS Server:   \(config.dnsServer)")
                print("  MTU / MSS:    \(config.mtu) bytes (TCP MSS clamped <= \(MacIPMTU.clampedTCPMSS))")
                print("Press Ctrl+C to stop.")
                fflush(nil)

                await waitForShutdownSignal()
                print("\nShutting down MacIP Gateway...")
                fflush(nil)
                await gateway.stop()
                await io.close()
            } catch {
                await gateway.stop()
                await io.close()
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
    private var sources: [DispatchSourceSignal]

    init(continuation: CheckedContinuation<Void, Never>, sources: [DispatchSourceSignal]) {
        self.continuation = continuation
        self.sources = sources
    }

    func resume() {
        let cont: CheckedContinuation<Void, Never>?
        let srcs: [DispatchSourceSignal]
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
