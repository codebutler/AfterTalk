// TimeServer+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `TimeServerService` (matched by `WASI/Backends/TimeServer+WASI.swift`).

#if !os(WASI)

import Foundation
import AFPSession
import AppleTalkCore
import Logging
import TimeServer

// MARK: - TimeServerService Native Backend

extension TimeServerService {
    /// The running SNTP server.
    var sntpServer: SNTPServer? { platformRuntime as? SNTPServer }

    /// Runs the enabled servers until the service is stopped. One that cannot start leaves a
    /// warning, and the other one runs alone.
    func serve(
        _ run: ServiceRunner.Run,
        configuration: TimeServerServiceConfiguration,
        networks: AppleTalkNetworks
    ) async throws {
        var timeLord: TimeLordServers?
        if configuration.enableTimeLord {
            let servers = TimeLordServers(on: networks, configuration: configuration.buildTimeLordConfiguration())
            run.onStop { await servers.stop() }
            do {
                try await servers.start()
                try run.checkWanted()
                timeLord = servers
                showTimeLord { await servers.snapshot() }
            } catch {
                try run.checkWanted()
                timeLordWarning = PlatinumForm.friendlyError(error)
            }
        }

        var sntp: SNTPServer?
        if configuration.enableSNTP {
            let server = SNTPServer(configuration: configuration.buildSNTPConfiguration())
            run.onStop { await server.stop() }
            do {
                let port = try await server.start()
                try run.checkWanted()
                sntp = server
                platformRuntime = server
                showSNTP(port: port)
            } catch {
                try run.checkWanted()
                sntpWarning = error.localizedDescription
            }
        }

        guard showStarted() else { return }
        await run.poll {
            (timeLord: await timeLord?.snapshot(), sntp: await sntp?.snapshot())
        } show: { state in
            showActivity(
                timeLord: state.timeLord,
                sntpRequests: state.sntp?.requestsServed ?? 0,
                sntpSyncs: (state.sntp?.recentSyncs ?? []).map { record in
                    UnifiedTimeSyncRow(
                        id: "sntp-\(record.id)",
                        protocolLabel: "SNTP",
                        clientLabel: record.clientAddress,
                        detailLabel: "NTPv\(record.ntpVersion), UDP",
                        timestamp: record.timestamp
                    )
                }
            )
        }
    }
}

#endif
