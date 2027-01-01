// RetroProxy+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `RetroProxyService` (matched by `WASI/Backends/RetroProxy+WASI.swift`).

#if !os(WASI)

import Foundation
import Logging
import RetroProxy

// MARK: - RetroProxyService Native Backend

extension RetroProxyService {
    static let supportsTLSBridge = true
    static let startsAgainAtLaunch = true
    /// Lets the system choose the port.
    static let ephemeralHTTPPort: UInt16 = 0

    var httpServer: RetroHTTPProxyServer? { httpRuntime as? RetroHTTPProxyServer }
    var tlsServer: RetroTLSBridgeServer? { tlsRuntime as? RetroTLSBridgeServer }

    func updateLiveHTTPServerConfiguration(_ cfg: RetroHTTPProxyConfiguration) {
        if let httpServer {
            // `cfg` was made with `build`, which has checked it.
            Task { try? await httpServer.updateConfiguration(cfg) }
        }
    }

    func updateLiveHTTPServerConfigurationAsync(_ cfg: RetroHTTPProxyConfiguration) async {
        try? await httpServer?.updateConfiguration(cfg)
    }

    /// Runs the HTTP proxy until it is stopped.
    func serveHTTP(_ run: ServiceRunner.Run, configuration: RetroHTTPProxyConfiguration) async throws {
        let server = RetroHTTPProxyServer(configuration: configuration, logBuffer: logBuffer)
        run.onStop { await server.stop() }
        let port = try await server.start()
        try run.checkWanted()
        showHTTPStarted(server, port: port, status: "Listening on \(configuration.bindHost):\(port)")
        await run.poll(every: .milliseconds(400)) {
            await server.stats()
        } show: { stats in
            httpActiveConnections = stats.activeConnections
            httpTotalRequests = stats.totalRequests
            httpTotalBytes = stats.totalBytesTransferred
            refreshLogSnapshot()
        }
    }

    /// Runs the TLS bridge until it is stopped.
    func serveTLS(_ run: ServiceRunner.Run, rules: [TLSBridgeForwardRule]) async throws {
        let server = RetroTLSBridgeServer(logBuffer: logBuffer)
        run.onStop { await server.stop() }
        let bound = try await server.start(rules: rules)
        try run.checkWanted()
        showTLSStarted(
            server, listeners: bound.count,
            status: "Active (\(PlatinumForm.plural(bound.count, "port")) forwarded)"
        )
        await run.poll(every: .milliseconds(400)) {
            await server.stats()
        } show: { stats in
            tlsActiveListeners = stats.activeListeners
            tlsActiveSessions = stats.activeSessions
            tlsTotalSessions = stats.totalSessions
            tlsTotalBytes = stats.totalBytesTransferred
            refreshLogSnapshot()
        }
    }
}

#endif
