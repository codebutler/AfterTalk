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
        abstract: "Built-in Phase 2 AppleTalk Internet Router (EtherTalk, LToUDP, TashTalk, AURP)",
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
            help: "Port spec: <iface>:<start-end>:<zone[,zone2]> | udp://<host>:<port>:<start-end>:<zone> | <iface>:nonseed | ltoudp:<net>:<zone> | tashtalk@<serial-dev>:<net>:<zone>"
        )
        var port: [String] = []

        @Option(
            name: .long,
            help: "AURP tunnel peer host[:port] (default port: 387)"
        )
        var aurpPeer: [String] = []

        @Option(
            name: .long,
            help: "Local UDP port for AURP peering (default: 387)"
        )
        var aurpLocalPort: UInt16 = AURPConstants.defaultPort

        @Option(
            name: .long,
            help: "Status log interval in seconds (default: 15, 0 to print only on topology changes)"
        )
        var statusInterval: Int = 15

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            var portConfigs: [RouterPortConfig] = []
            for spec in port {
                do {
                    portConfigs.append(try RouterPortConfig.parseCLISpec(spec))
                } catch {
                    throw ValidationError(error.localizedDescription)
                }
            }
            for peer in aurpPeer {
                do {
                    portConfigs.append(try RouterPortConfig.parseAURPPeerSpec(peer, localPort: aurpLocalPort))
                } catch {
                    throw ValidationError(error.localizedDescription)
                }
            }

            guard !portConfigs.isEmpty else {
                throw ValidationError("Specify at least one --port or --aurp-peer (e.g. --port vmenet0:100-105:Engineering --port ltoudp:200-200:LocalTalk).")
            }

            let routerConfig = AppleTalkRouterConfig(ports: portConfigs)
            do {
                try routerConfig.validate()
            } catch {
                throw ValidationError(error.localizedDescription)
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

            print("Starting AfterTalk AppleTalk Router (\(portConfigs.count) port\(portConfigs.count == 1 ? "" : "s"))...")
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

            // Wait for SIGINT / SIGTERM
            for await _ in stopStream {
                break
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
                print("  - \(p.id) [\(p.kind.displayName), \(p.seedMode.displayName)] addr=\(addrStr) range=\(rangeStr) zones=\(zoneStr) rx=\(p.rxPackets) tx=\(p.txPackets) fwd=\(p.forwardedPackets) drop=\(p.droppedPackets)")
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
                    print("  - Net \(rangeStr) -> port=\(r.portID) next=\(nextStr) hops=\(r.hops) state=\(r.state.rawValue) zones=\(zoneStr)")
                }
            }

            print("Zones (\(snap.zones.count)): \(snap.zones.map(\.zoneName).joined(separator: ", "))")
            print("Counters: forwarded=\(snap.stats.totalForwarded) dropped=\(snap.stats.totalDropped) (hopLimit=\(snap.stats.hopLimitDrops), noRoute=\(snap.stats.noRouteDrops)) local=\(snap.stats.totalLocalDelivered)")
            try? FileHandle.standardOutput.synchronize()
        }
    }
}
