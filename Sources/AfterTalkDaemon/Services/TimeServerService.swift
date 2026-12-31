// TimeServerService.swift
// AfterTalkDaemon

#if !os(WASI)

import AFPSession
import TimeServer

/// The time servers: TimeLord over AppleTalk and SNTP over UDP.
final class TimeServerService: ManagedService {
    static let kind = DaemonServiceKind.timeServer

    let id: String
    private let timeLord: TimeLordServer?
    private let sntp: SNTPServer?

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let parsed = try DaemonServiceConfigParser.parseTimeServer(start.config, defaultEnableTimeLord: false)
        let config = parsed.serviceConfig
        id = start.id
        if config.enableTimeLord {
            let network = try await start.openAppleTalk(
                parsed.transportSpec, socket: config.resolvedTimeLordSocket, isServerNode: true, parts: &parts
            )
            let server = TimeLordServer(
                io: network.io,
                interface: network.interface,
                ownsIO: false,
                configuration: config.buildTimeLordConfiguration()
            )
            parts.add { await server.stop() }
            _ = try await server.start()
            timeLord = server
        } else {
            timeLord = nil
        }
        if config.enableSNTP {
            let server = SNTPServer(configuration: config.buildSNTPConfiguration())
            parts.add { await server.stop() }
            _ = try await server.start()
            sntp = server
        } else {
            sntp = nil
        }
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeTimeServerSnapshot(
            timeLord: await timeLord?.snapshot(), sntp: await sntp?.snapshot(), serviceID: id
        )
    }
}

#endif
