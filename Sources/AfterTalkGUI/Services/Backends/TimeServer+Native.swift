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
    /// Used for TimeLord when the list of interfaces is empty.
    static let fallbackInterface: String? = nil

    static func problem(withInterface interface: String) -> String? { nil }

    /// The running SNTP server.
    var sntpServer: SNTPServer? { platformRuntime as? SNTPServer }

    /// Runs the enabled servers until the service is stopped. One that cannot start leaves a
    /// warning, and the other one runs alone.
    func serve(
        _ run: ServiceRunner.Run,
        configuration: TimeServerServiceConfiguration,
        interface: String,
        useXPC: Bool
    ) async throws {
        var timeLord: TimeLordServer?
        if configuration.enableTimeLord {
            do {
                let io = try PlatformBridge.makeAppleTalkIO(
                    interface: interface,
                    useXPC: useXPC,
                    replySocket: configuration.resolvedTimeLordSocket,
                    isServerNode: true
                ).io
                run.onStop { await io.close() }
                let server = TimeLordServer(
                    io: io,
                    interface: interface,
                    ownsIO: true,
                    configuration: configuration.buildTimeLordConfiguration()
                )
                run.onStop { await server.stop() }
                let address = try await server.start()
                try run.checkWanted()
                timeLord = server
                showTimeLord(server, address: address, interface: interface)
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
