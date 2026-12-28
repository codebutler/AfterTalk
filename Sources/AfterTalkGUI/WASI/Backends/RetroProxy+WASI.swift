// RetroProxy+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly backend for `RetroProxyService` backed by
// `WASIRetroHTTPProxy` and `WASIVNetTCPListener` on `10.0.2.1`.

#if os(WASI)

import Foundation
import RetroProxy

// MARK: - RetroProxyService WASI Backend (Virtual TCP 10.0.2.1:<port>)

private final class WASIRetroProxyRuntime {
    var httpServer: WASIRetroHTTPProxy?
    var tlsListeners: [WASIVNetTCPListener] = []
}

extension RetroProxyService {
    private var wasiRuntime: WASIRetroProxyRuntime {
        if let existing = platformRuntime as? WASIRetroProxyRuntime {
            return existing
        }
        let created = WASIRetroProxyRuntime()
        platformRuntime = created
        return created
    }

    func updateLiveHTTPServerConfiguration(_ cfg: RetroHTTPProxyConfiguration) {
        guard let server = (platformRuntime as? WASIRetroProxyRuntime)?.httpServer else { return }
        Task { await server.updateConfiguration(cfg) }
    }

    func updateLiveHTTPServerConfigurationAsync(_ cfg: RetroHTTPProxyConfiguration) async {
        guard let server = (platformRuntime as? WASIRetroProxyRuntime)?.httpServer else { return }
        await server.updateConfiguration(cfg)
    }

    func startHTTPProxy(allowEphemeralPort: Bool = false) {
        guard !isHTTPRunning && !isHTTPStarting else { return }
        let requestedPort: UInt16
        if allowEphemeralPort && (parsedHTTPPort == nil || parsedHTTPPort == 0) {
            requestedPort = 8080
        } else {
            guard let p = parsedHTTPPort else {
                httpErrorMessage = "Enter a valid HTTP proxy port (1-65535)."
                return
            }
            requestedPort = p
        }

        let cfg: RetroHTTPProxyConfiguration
        do {
            cfg = try makeHTTPConfiguration(port: requestedPort)
        } catch {
            httpErrorMessage = error.localizedDescription
            return
        }

        isHTTPStarting = true
        httpErrorMessage = ""
        httpStatusMessage = "Starting Retro HTTP Proxy on 10.0.2.1:\(requestedPort)..."
        httpRunToken &+= 1
        let token = httpRunToken
        let runtime = wasiRuntime

        httpTask?.cancel()
        httpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let server = WASIRetroHTTPProxy(
                configuration: cfg,
                logBuffer: self.logBuffer,
                onUpdate: { [weak self] stats in
                    Task { @MainActor [weak self] in
                        guard let self, self.httpRunToken == token else { return }
                        self.httpActiveConnections = stats.activeConnections
                        self.httpTotalRequests = stats.totalRequests
                        self.httpTotalBytes = stats.totalBytes
                        self.refreshLogSnapshot()
                    }
                }
            )
            do {
                let bound = try await server.start()
                guard self.httpRunToken == token else {
                    await server.stop()
                    return
                }
                runtime.httpServer = server
                self.httpBoundPort = bound
                self.isHTTPStarting = false
                self.isHTTPRunning = true
                self.httpErrorMessage = ""
                self.httpStatusMessage = "Listening on 10.0.2.1:\(bound) (aftertalk.internal)"
                self.persistConfig()
            } catch {
                guard self.httpRunToken == token else { return }
                self.isHTTPStarting = false
                self.isHTTPRunning = false
                self.httpBoundPort = 0
                self.httpErrorMessage = error.localizedDescription
                self.httpStatusMessage = "HTTP Proxy failed to start."
            }
        }
    }

    func stopHTTPProxy(persistStop: Bool = true) {
        httpRunToken &+= 1
        httpTask?.cancel()
        httpTask = nil
        let runtime = platformRuntime as? WASIRetroProxyRuntime
        let server = runtime?.httpServer
        runtime?.httpServer = nil
        isHTTPRunning = false
        isHTTPStarting = false
        httpBoundPort = 0
        httpActiveConnections = 0
        httpErrorMessage = ""
        httpStatusMessage = "HTTP Proxy is off."
        if persistStop {
            autoStartHTTP = false
            persistConfig()
        }
        if let server {
            httpStoppingTask = Task { await server.stop() }
        }
    }

    func startTLSBridge() {
        guard !isTLSRunning && !isTLSStarting else { return }
        let enabledRules = tlsRules.filter(\.enabled)
        guard !enabledRules.isEmpty else {
            tlsErrorMessage = "Enable at least one TLS Bridge rule."
            return
        }
        isTLSStarting = true
        tlsErrorMessage = ""
        let runtime = wasiRuntime
        let logBuf = logBuffer
        var opened: [WASIVNetTCPListener] = []
        for rule in enabledRules {
            if let listener = try? WASIVNetTCPListener.listen(port: rule.localPort) {
                opened.append(listener)
                Task { [weak self] in
                    for await conn in listener.incoming {
                        Task { [weak self] in
                            await MainActor.run {
                                self?.tlsActiveSessions += 1
                                self?.tlsTotalSessions &+= 1
                            }
                            defer {
                                conn.close()
                                Task { @MainActor [weak self] in
                                    self?.tlsActiveSessions = max(0, (self?.tlsActiveSessions ?? 1) - 1)
                                }
                            }
                            let clientAddr = conn.remoteHost.isEmpty ? "10.0.2.x" : conn.remoteHost
                            let summary = "\(rule.name) (:\(rule.localPort) -> \(rule.remoteHost):\(rule.remotePort))"
                            guard let upstream = try? await WASIVNetTCPConnection.connect(
                                host: rule.remoteHost,
                                port: rule.remotePort,
                                timeout: .seconds(4)
                            ) else {
                                let notice = "NOTICE * :Enable a Wisp relay (?wisp=wss://...) to tunnel \(rule.remoteHost):\(rule.remotePort) from the browser.\r\n"
                                try? conn.write(Data(notice.utf8))
                                _ = logBuf.append(
                                    kind: .tlsBridge,
                                    clientAddress: clientAddr,
                                    summary: summary,
                                    status: "Wisp Uplink Off",
                                    bytesTransferred: UInt64(notice.utf8.count),
                                    isError: true
                                )
                                await MainActor.run { self?.refreshLogSnapshot() }
                                return
                            }
                            defer { upstream.close() }
                            _ = logBuf.append(
                                kind: .tlsBridge,
                                clientAddress: clientAddr,
                                summary: summary,
                                status: "Wisp TCP Connected",
                                bytesTransferred: 0
                            )
                            await MainActor.run { self?.refreshLogSnapshot() }

                            await withTaskGroup(of: UInt64.self) { group in
                                group.addTask {
                                    var sent: UInt64 = 0
                                    while let chunk = await conn.read() {
                                        guard (try? upstream.write(chunk)) != nil else { break }
                                        sent &+= UInt64(chunk.count)
                                    }
                                    upstream.close()
                                    return sent
                                }
                                group.addTask {
                                    var recvd: UInt64 = 0
                                    while let chunk = await upstream.read() {
                                        guard (try? conn.write(chunk)) != nil else { break }
                                        recvd &+= UInt64(chunk.count)
                                    }
                                    conn.close()
                                    return recvd
                                }
                                var bytes: UInt64 = 0
                                for await n in group { bytes &+= n }
                                await MainActor.run { [weak self] in
                                    self?.tlsTotalBytes &+= bytes
                                    self?.refreshLogSnapshot()
                                }
                            }
                        }
                    }
                }
            }
        }
        runtime.tlsListeners = opened
        isTLSStarting = false
        isTLSRunning = !opened.isEmpty
        tlsActiveListeners = opened.count
        tlsStatusMessage = opened.isEmpty
            ? "TLS Bridge could not bind virtual ports."
            : "Active on 10.0.2.1 (\(PlatinumForm.plural(opened.count, "port")) bound · Wisp-ready)"
    }

    func stopTLSBridge(persistStop: Bool = true) {
        tlsRunToken &+= 1
        tlsTask?.cancel()
        tlsTask = nil
        if let runtime = platformRuntime as? WASIRetroProxyRuntime {
            for l in runtime.tlsListeners { l.close() }
            runtime.tlsListeners.removeAll()
        }
        isTLSRunning = false
        isTLSStarting = false
        tlsActiveListeners = 0
        tlsActiveSessions = 0
        tlsErrorMessage = ""
        tlsStatusMessage = "TLS Bridge is off."
        if persistStop {
            autoStartTLS = false
            persistConfig()
        }
    }
}

#endif
