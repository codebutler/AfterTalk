// RetroProxy+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly backend for `RetroProxyService` backed by
// `WASIRetroHTTPProxy` and `WASIVNetTCPListener` on `10.0.2.1`.

#if os(WASI)

import Foundation
import RetroProxy

// MARK: - RetroProxyService WASI Backend (Virtual TCP 10.0.2.1:<port>)

extension RetroProxyService {
    static let startsAgainAtLaunch = false
    /// A page can't make the TLS connections that the bridge is for.
    static let supportsTLSBridge = false
    /// The virtual network has no free port to choose from.
    static let ephemeralHTTPPort: UInt16 = 8080

    func updateLiveHTTPServerConfiguration(_ cfg: RetroHTTPProxyConfiguration) {
        guard let server = httpRuntime as? WASIRetroHTTPProxy else { return }
        Task { await server.updateConfiguration(cfg) }
    }

    func updateLiveHTTPServerConfigurationAsync(_ cfg: RetroHTTPProxyConfiguration) async {
        await (httpRuntime as? WASIRetroHTTPProxy)?.updateConfiguration(cfg)
    }

    /// Runs the HTTP proxy until it is stopped.
    func serveHTTP(_ run: ServiceRunner.Run, configuration: RetroHTTPProxyConfiguration) async throws {
        let server = WASIRetroHTTPProxy(
            configuration: configuration,
            logBuffer: logBuffer,
            onUpdate: { [weak self] stats in
                Task { @MainActor [weak self] in
                    guard let self, run.isWanted else { return }
                    self.httpActiveConnections = stats.activeConnections
                    self.httpTotalRequests = stats.totalRequests
                    self.httpTotalBytes = stats.totalBytes
                    self.refreshLogSnapshot()
                }
            }
        )
        run.onStop { await server.stop() }
        let port = try await server.start()
        try run.checkWanted()
        showHTTPStarted(server, port: port, status: "Listening on 10.0.2.1:\(port) (aftertalk.internal)")
        await run.untilStopped()
    }

    /// Never called, because the bridge can't be turned on here.
    func serveTLS(_ run: ServiceRunner.Run, rules: [TLSBridgeForwardRule]) async throws {
        throw StartProblem("Retro TLS Bridge requires the native macOS or Linux desktop app.")
    }
}

#endif
