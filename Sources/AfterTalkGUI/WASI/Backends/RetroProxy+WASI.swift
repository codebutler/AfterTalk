// RetroProxy+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly backend for `RetroProxyService` backed by
// `WASIRetroHTTPProxy` and `WASIVNetTCPListener` on `10.0.2.1`.

#if os(WASI)

import Foundation
import RetroProxy

// MARK: - RetroProxyService WASI Backend (Virtual TCP 10.0.2.1:<port>)

/// The TCP ports of the TLS bridge on the virtual network.
private final class WASITLSBridge {
    let listeners: [WASIVNetTCPListener]

    init(listeners: [WASIVNetTCPListener]) { self.listeners = listeners }

    func close() {
        for listener in listeners { listener.close() }
    }
}

extension RetroProxyService {
    static let startsAgainAtLaunch = false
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

    /// Runs the TLS bridge until it is stopped. A port that is taken is left out.
    func serveTLS(_ run: ServiceRunner.Run, rules: [TLSBridgeForwardRule]) async throws {
        let opened = rules.compactMap { rule in
            (try? WASIVNetTCPListener.listen(port: rule.localPort)).map { (rule: rule, listener: $0) }
        }
        guard !opened.isEmpty else {
            throw StartProblem("TLS Bridge could not bind virtual ports.")
        }
        let bridge = WASITLSBridge(listeners: opened.map(\.listener))
        run.onStop { bridge.close() }
        for (rule, listener) in opened {
            Task { [weak self] in
                for await connection in listener.incoming {
                    Task { [weak self] in await self?.forward(connection, rule: rule, run: run) }
                }
            }
        }
        showTLSStarted(
            bridge, listeners: opened.count,
            status: "Active on 10.0.2.1 (\(PlatinumForm.plural(opened.count, "port")) bound, Wisp-ready)"
        )
        await run.untilStopped()
    }

    /// Carries one connection to the server that `rule` names, through the Wisp relay.
    private func forward(
        _ connection: WASIVNetTCPConnection,
        rule: TLSBridgeForwardRule,
        run: ServiceRunner.Run
    ) async {
        defer { connection.close() }
        guard run.isWanted else { return }
        tlsActiveSessions += 1
        tlsTotalSessions &+= 1
        defer {
            if run.isWanted { tlsActiveSessions = max(0, tlsActiveSessions - 1) }
        }
        let client = connection.remoteHost.isEmpty ? "10.0.2.x" : connection.remoteHost
        let summary = "\(rule.name) (:\(rule.localPort) -> \(rule.remoteHost):\(rule.remotePort))"
        guard let upstream = try? await WASIVNetTCPConnection.connect(
            host: rule.remoteHost,
            port: rule.remotePort,
            timeout: .seconds(4)
        ) else {
            let notice = "NOTICE * :Enable a Wisp relay (?wisp=wss://...) to tunnel \(rule.remoteHost):\(rule.remotePort) from the browser.\r\n"
            try? connection.write(Data(notice.utf8))
            _ = logBuffer.append(
                kind: .tlsBridge,
                clientAddress: client,
                summary: summary,
                status: "Wisp Uplink Off",
                bytesTransferred: UInt64(notice.utf8.count),
                isError: true
            )
            refreshLogSnapshot()
            return
        }
        defer { upstream.close() }
        _ = logBuffer.append(
            kind: .tlsBridge,
            clientAddress: client,
            summary: summary,
            status: "Wisp TCP Connected",
            bytesTransferred: 0
        )
        refreshLogSnapshot()

        let bytes = await withTaskGroup(of: UInt64.self) { group in
            for (from, to) in [(connection, upstream), (upstream, connection)] {
                group.addTask {
                    var copied: UInt64 = 0
                    while let chunk = await from.read() {
                        guard (try? to.write(chunk)) != nil else { break }
                        copied &+= UInt64(chunk.count)
                    }
                    to.close()
                    return copied
                }
            }
            var total: UInt64 = 0
            for await copied in group { total &+= copied }
            return total
        }
        tlsTotalBytes &+= bytes
        refreshLogSnapshot()
    }
}

#endif
