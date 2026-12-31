// AirPrintBridgeService.swift
// AfterTalkDaemon

#if !os(WASI)

import AFPSession
import AirPrintBridge

/// The bridge from AirPrint to AppleTalk printers.
final class AirPrintBridgeService: ManagedService {
    static let kind = DaemonServiceKind.airPrintBridge
    static let otherNames = ["airprint"]
    private static let socket: UInt8 = 0x24

    let id: String
    private let bridge: AirPrintBridge

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let parsed = try DaemonServiceConfigParser.parseAirPrintBridge(start.config)
        let network = parsed.attachAppleTalk
            ? try await start.openAppleTalk(parsed.transportSpec, socket: Self.socket, parts: &parts) : nil
        let bridge = AirPrintBridge(
            configuration: parsed.config,
            io: network?.io,
            interface: network?.interface,
            ownsIO: false,
            replySocket: Self.socket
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
