// AirPrintBridgeService.swift
// AfterTalkDaemon

#if !os(WASI)

import AirPrintBridge

/// The bridge from AirPrint to AppleTalk printers.
final class AirPrintBridgeService: ManagedService {
    static let kind = DaemonServiceKind.airPrintBridge
    static let otherNames = ["airprint"]

    let id: String
    private let bridge: AirPrintBridge

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let parsed = try DaemonServiceConfigParser.parseAirPrintBridge(start.config)
        let bridge = AirPrintBridge(
            configuration: parsed.config,
            networks: parsed.attachAppleTalk ? try start.networks(parsed.transportSpec) : nil
        )
        parts.add { await bridge.stop() }
        _ = try await bridge.start()
        id = start.id
        self.bridge = bridge
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeAirPrintSnapshot(await bridge.snapshot(), serviceID: id)
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        switch action.name {
        case "list_printers":
            let snapshot = await bridge.snapshot()
            return answer([
                "count": .int(snapshot.printers.count),
                "printers": .array(snapshot.printers.map { .object(DaemonServiceSnapshots.encodeAirPrintPrinter($0, of: snapshot)) }),
            ])
        case "list_jobs":
            let jobs = await bridge.snapshot().recentJobs
            return answer([
                "count": .int(jobs.count),
                "jobs": .array(jobs.map { .object(DaemonServiceSnapshots.encodeAirPrintJob($0)) }),
            ])
        default:
            return nil
        }
    }
}

#endif
