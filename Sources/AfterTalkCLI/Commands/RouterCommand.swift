// RouterCommand.swift
// AfterTalkCLI
//
// `aft router start` — Built-in Phase 2 AppleTalk Internet Router CLI
// bridging EtherTalk, LocalTalk over UDP (LToUDP), and AURP ports.

import ArgumentParser
import Dispatch
import Foundation
import AppleTalkCore
import AppleTalkRouter

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct RouterCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "router",
        abstract: "Built-in Phase 2 AppleTalk Internet Router (EtherTalk, UDP Ethernet, LToUDP, TashTalk, AURP)",
        subcommands: [Start.self]
    )

    @OptionGroup var root: AFTCommand

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "start",
            abstract: "Start routing AppleTalk traffic across configured ports"
        )

        @OptionGroup var parent: RouterCommand

        @Option(
            name: [.short, .long],
            help: "Port spec: <iface>:<start-end>:<zone[,zone2]> | udp://<host>:<port>:<start-end>:<zone> | udp-eth://<host>:<port>:<start-end>:<zone> | <iface>:nonseed | ltoudp:<net>:<zone> | tashtalk[@<serial-dev>|auto]:<net>:<zone>"
        )
        var port: [String] = []

        @Option(
            name: .long,
            help: "Remote router for the AURP tunnel, host[:port] (default port: 387)"
        )
        var aurpPeer: [String] = []

        @Option(
            name: .long,
            help: "Local UDP port for AURP (default: 387)"
        )
        var aurpLocalPort: UInt16 = AppleTalkRouterConfig.Defaults.aurpLocalPort

        @Flag(
            name: .long,
            help: "Run AURP in passive-only listener mode (DHCP-friendly LAN AURP)"
        )
        var aurpPassive: Bool = false

        @Flag(
            name: .long,
            help: "Enable EtherTalk Phase 1 (Ethernet II 0x809B / 0x80F3) transition routing on Ethernet ports (LocalTalk/TashTalk/LToUDP serve Phase 1 automatically)"
        )
        var phase1Transition: Bool = false

        @Flag(
            name: .long,
            help: "Disable automatic USB hotplug reconnect recovery on TashTalk LocalTalk ports"
        )
        var noTashtalkHotplug: Bool = false

        @Option(
            name: .long,
            help: "Status log interval in seconds (default: 15, 0 to print only on topology changes)"
        )
        var statusInterval: Int = 15

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            var routerConfig: AppleTalkRouterConfig
            do {
                routerConfig = try AppleTalkRouterConfig.build(
                    portSpecs: port,
                    aurpPeers: aurpPeer,
                    aurpLocalPort: aurpLocalPort,
                    aurpPassiveOnly: aurpPassive,
                    phase1TransitionRouting: phase1Transition
                )
            } catch {
                throw ValidationError(error.localizedDescription)
            }
            if noTashtalkHotplug {
                routerConfig.ports = routerConfig.ports.map { cfg in
                    var copy = cfg
                    if copy.kind == .tashTalk { copy.tashTalkHotplugEnabled = false }
                    return copy
                }
            }

            guard !routerConfig.ports.isEmpty else {
                throw ValidationError("Specify at least one --port or --aurp-peer (e.g. --port vmenet0:100-105:AfterTalk --port ltoudp:200:AfterTalk).")
            }

            let router = AppleTalkRouter(config: routerConfig)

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

            let portCount = routerConfig.ports.count
            print("Starting AfterTalk AppleTalk Router (\(portCount) port\(portCount == 1 ? "" : "s"))...")
            try await router.start()

            let initial = await router.snapshot()
            printSnapshot(initial, heading: "Router active (Ctrl-C to stop)")

            let intervalSeconds = max(0, statusInterval)
            let monitorTask = Task {
                var lastRoutes = initial.routes
                var lastZones = initial.zones
                var lastStatsPrint = ContinuousClock.now

                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { break }
                    let snap = await router.snapshot()
                    let topologyChanged = (snap.routes != lastRoutes || snap.zones != lastZones)
                    let periodicDue = intervalSeconds > 0
                        && (ContinuousClock.now - lastStatsPrint >= .seconds(intervalSeconds))
                    if topologyChanged || periodicDue {
                        lastRoutes = snap.routes
                        lastZones = snap.zones
                        lastStatsPrint = ContinuousClock.now
                        printSnapshot(snap, heading: topologyChanged ? "Topology updated" : "Router status")
                    }
                }
            }

            // Wait for SIGINT / SIGTERM while emitting a 24-hour anonymous heartbeat
            await CLIServerTelemetry.withHeartbeat {
                for await _ in stopStream {
                    break
                }
            }

            monitorTask.cancel()
            print("\nShutting down AfterTalk AppleTalk Router...")
            let finalSnap = await router.snapshot()
            await router.stop()
            print("Stopped. Forwarded: \(finalSnap.stats.totalForwarded), Dropped: \(finalSnap.stats.totalDropped), Local: \(finalSnap.stats.totalLocalDelivered).")
        }

        private func printSnapshot(_ snap: RouterSnapshot, heading: String) {
            print("\n=== \(heading) ===")
            print("Ports:")
            for p in snap.ports {
                let addrStr = p.address.map { "\($0.network).\($0.node)" } ?? "unassigned"
                let rangeStr = p.networkRange.map { $0.start == $0.end ? "\($0.start)" : "\($0.start)-\($0.end)" } ?? "learning"
                let zoneStr = p.zones.isEmpty ? "(none)" : p.zones.joined(separator: ", ")
                let phaseStr: String
                if !p.isExtended {
                    phaseStr = ", Phase 1"
                } else if p.phase1TransitionEnabled {
                    phaseStr = ", Phase 1/2"
                } else {
                    phaseStr = ""
                }
                printLine("  - \(p.id) [\(p.kind.displayName), \(p.seedMode.displayName)\(phaseStr)] addr=\(addrStr) range=\(rangeStr) zones=\(zoneStr) rx=\(p.rxPackets) tx=\(p.txPackets) fwd=\(p.forwardedPackets) drop=\(p.droppedPackets)")
                if let problem = p.problem { printLine("    Can't connect, trying again: \(problem)") }
            }

            print("Routing Table (\(snap.routes.count)):")
            if snap.routes.isEmpty {
                print("  (empty)")
            } else {
                for r in snap.routes {
                    let rangeStr = r.networkRange.start == r.networkRange.end
                        ? "\(r.networkRange.start)"
                        : "\(r.networkRange.start)-\(r.networkRange.end)"
                    let nextStr = r.nextHop.map { "\($0.network).\($0.node)" } ?? "direct"
                    let zoneStr = r.zones.isEmpty ? "(querying)" : r.zones.joined(separator: ", ")
                    let phaseTag = r.isExtended ? "" : " [Phase 1]"
                    printLine("  - Net \(rangeStr)\(phaseTag) -> port=\(r.portID) next=\(nextStr) hops=\(r.hops) state=\(r.state.rawValue) zones=\(zoneStr)")
                }
            }

            printLine("Zones (\(snap.zones.count)): \(snap.zones.map(\.zoneName).joined(separator: ", "))")
            print("Counters: forwarded=\(snap.stats.totalForwarded) dropped=\(snap.stats.totalDropped) (hopLimit=\(snap.stats.hopLimitDrops), noRoute=\(snap.stats.noRouteDrops), bogusSource=\(snap.stats.bogusSourceDrops), firewall=\(snap.stats.firewallDrops)) local=\(snap.stats.totalLocalDelivered)")
            let blocked = PacketFirewallLog.shared.snapshot()
            if !blocked.isEmpty {
                print("Blocked by the firewall:")
                for b in blocked.prefix(20) {
                    printLine("  - \(b.rule.displayName) from \(b.source) to \(b.destination) on \(b.origin), \(b.count)x")
                }
            }
            fflush(nil)
        }
    }
}
