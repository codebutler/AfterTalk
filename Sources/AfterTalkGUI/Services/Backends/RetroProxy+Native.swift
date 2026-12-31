// RetroProxy+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `RetroProxyService` (matched by `WASI/Backends/RetroProxy+WASI.swift`).

#if !os(WASI)

import Foundation
import Logging
import RetroProxy

// MARK: - RetroProxyService Native Backend

private final class RetroProxyNativeState {
    var httpServer: RetroHTTPProxyServer?
    var tlsServer: RetroTLSBridgeServer?
}

extension RetroProxyService {
    private var nativeState: RetroProxyNativeState {
        if let existing = platformRuntime as? RetroProxyNativeState { return existing }
        let created = RetroProxyNativeState()
        platformRuntime = created
        return created
    }

    var httpServer: RetroHTTPProxyServer? {
        get { nativeState.httpServer }
        set { nativeState.httpServer = newValue }
    }

    var tlsServer: RetroTLSBridgeServer? {
        get { nativeState.tlsServer }
        set { nativeState.tlsServer = newValue }
    }

    func updateLiveHTTPServerConfiguration(_ cfg: RetroHTTPProxyConfiguration) {
        if let activeServer = httpServer {
            Task { await activeServer.updateConfiguration(cfg) }
        }
    }

    func updateLiveHTTPServerConfigurationAsync(_ cfg: RetroHTTPProxyConfiguration) async {
        if let activeServer = httpServer {
            await activeServer.updateConfiguration(cfg)
        }
    }

    func startHTTPProxy(allowEphemeralPort: Bool = false) {
        guard !isHTTPRunning, !isHTTPStarting else { return }
        httpErrorMessage = ""

        let port: UInt16
        if let parsed = parsedHTTPPort {
            port = parsed
        } else if allowEphemeralPort && httpPort.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
            port = 0
        } else {
            httpErrorMessage = "Enter a valid TCP port (1–65535)."
            return
        }
        if currentTransformMode == .wayback && !isWaybackDateValid {
            httpErrorMessage = "Enter a valid Wayback date (YYYYMMDD, e.g. 19991231)."
            return
        }

        let cfg: RetroHTTPProxyConfiguration
        do {
            cfg = try makeHTTPConfiguration(port: port)
        } catch {
            httpErrorMessage = error.localizedDescription
            return
        }
        if !allowEphemeralPort {
            autoStartHTTP = true
        }
        persistConfig()
        httpRunToken &+= 1
        let myToken = httpRunToken
        let pendingStop = httpStoppingTask

        isHTTPStarting = true
        httpStatusMessage = "Starting HTTP proxy on :\(port)..."

        let logBuf = self.logBuffer
        httpTask = Task { @MainActor [weak self] in
            // Wait for any previous server shutdown to finish releasing its TCP socket
            // before attempting to bind the same port again.
            await pendingStop?.value
            guard let self, self.httpRunToken == myToken, !Task.isCancelled else { return }

            let srv = RetroHTTPProxyServer(configuration: cfg, logBuffer: logBuf)
            self.httpServer = srv
            do {
                let bound = try await srv.start()
                guard self.httpRunToken == myToken, !Task.isCancelled else {
                    await srv.stop()
                    return
                }
                self.isHTTPStarting = false
                self.isHTTPRunning = true
                self.httpBoundPort = bound
                self.httpStatusMessage = "Listening on \(cfg.bindHost):\(bound)"

                while !Task.isCancelled && self.httpRunToken == myToken && self.isHTTPRunning {
                    let st = await srv.stats()
                    guard self.httpRunToken == myToken else { break }
                    self.httpActiveConnections = st.activeConnections
                    self.httpTotalRequests = st.totalRequests
                    self.httpTotalBytes = st.totalBytesTransferred
                    self.refreshLogSnapshot()
                    try? await Task.sleep(for: .milliseconds(400))
                }
            } catch is CancellationError {
                // Normal stop
            } catch {
                if self.httpRunToken == myToken {
                    self.httpErrorMessage = PlatinumForm.friendlyError(error)
                }
            }

            await srv.stop()
            // Guard teardown with run token so an older cancelled stop cannot clobber
            // a newly started HTTP proxy instance.
            guard self.httpRunToken == myToken else { return }
            self.httpServer = nil
            self.isHTTPStarting = false
            self.isHTTPRunning = false
            self.httpBoundPort = 0
            self.httpActiveConnections = 0
            self.refreshLogSnapshot()
            self.httpStatusMessage = self.httpErrorMessage.isEmpty
                ? "HTTP Proxy is off."
                : "HTTP Proxy stopped."
        }
    }

    func stopHTTPProxy(persistStop: Bool = true) {
        if persistStop {
            autoStartHTTP = false
            persistConfig()
        }
        guard isHTTPRunning || isHTTPStarting || httpServer != nil || httpTask != nil else {
            httpStatusMessage = "HTTP Proxy is off."
            return
        }
        httpRunToken &+= 1
        httpStatusMessage = "Stopping HTTP Proxy..."
        isHTTPRunning = false
        isHTTPStarting = false
        let prevTask = httpTask
        httpTask = nil
        prevTask?.cancel()
        let active = httpServer
        httpServer = nil
        let previousStop = httpStoppingTask
        httpStoppingTask = Task { @MainActor [weak self] in
            await previousStop?.value
            await active?.stop()
            await prevTask?.value
            guard let self, !self.isHTTPRunning, !self.isHTTPStarting else { return }
            self.httpBoundPort = 0
            self.httpActiveConnections = 0
            self.httpStatusMessage = self.httpErrorMessage.isEmpty
                ? "HTTP Proxy is off."
                : "HTTP Proxy stopped."
        }
        httpActiveConnections = 0
    }

    func startTLSBridge() {
        guard !isTLSRunning, !isTLSStarting else { return }
        tlsErrorMessage = ""

        let enabledRules = tlsRules.filter(\.enabled)
        guard !enabledRules.isEmpty else {
            tlsErrorMessage = "Enable at least one TLS bridge forward rule first."
            return
        }

        autoStartTLS = true
        persistConfig()
        tlsRunToken &+= 1
        let myToken = tlsRunToken
        let pendingStop = tlsStoppingTask

        isTLSStarting = true
        tlsStatusMessage = "Starting \(PlatinumForm.plural(enabledRules.count, "listener"))..."

        let logBuf = self.logBuffer
        let rulesSnapshot = enabledRules
        tlsTask = Task { @MainActor [weak self] in
            // Wait for any previous bridge shutdown to close its listening sockets before rebinding.
            await pendingStop?.value
            guard let self, self.tlsRunToken == myToken, !Task.isCancelled else { return }

            let srv = RetroTLSBridgeServer(logBuffer: logBuf)
            self.tlsServer = srv
            do {
                let bound = try await srv.start(rules: rulesSnapshot)
                guard self.tlsRunToken == myToken, !Task.isCancelled else {
                    await srv.stop()
                    return
                }
                self.isTLSStarting = false
                self.isTLSRunning = true
                self.tlsActiveListeners = bound.count
                self.tlsStatusMessage = "Active (\(PlatinumForm.plural(bound.count, "port")) forwarded)"

                while !Task.isCancelled && self.tlsRunToken == myToken && self.isTLSRunning {
                    let st = await srv.stats()
                    guard self.tlsRunToken == myToken else { break }
                    self.tlsActiveListeners = st.activeListeners
                    self.tlsActiveSessions = st.activeSessions
                    self.tlsTotalSessions = st.totalSessions
                    self.tlsTotalBytes = st.totalBytesTransferred
                    self.refreshLogSnapshot()
                    try? await Task.sleep(for: .milliseconds(400))
                }
            } catch is CancellationError {
                // Normal stop
            } catch {
                if self.tlsRunToken == myToken {
                    self.tlsErrorMessage = PlatinumForm.friendlyError(error)
                }
            }

            await srv.stop()
            guard self.tlsRunToken == myToken else { return }
            self.tlsServer = nil
            self.isTLSStarting = false
            self.isTLSRunning = false
            self.tlsActiveListeners = 0
            self.tlsActiveSessions = 0
            self.refreshLogSnapshot()
            self.tlsStatusMessage = self.tlsErrorMessage.isEmpty
                ? "TLS Bridge is off."
                : "TLS Bridge stopped."
        }
    }

    func stopTLSBridge(persistStop: Bool = true) {
        if persistStop {
            autoStartTLS = false
            persistConfig()
        }
        guard isTLSRunning || isTLSStarting || tlsServer != nil || tlsTask != nil else {
            tlsStatusMessage = "TLS Bridge is off."
            return
        }
        tlsRunToken &+= 1
        tlsStatusMessage = "Stopping TLS Bridge..."
        isTLSRunning = false
        isTLSStarting = false
        let prevTask = tlsTask
        tlsTask = nil
        prevTask?.cancel()
        let active = tlsServer
        tlsServer = nil
        let previousStop = tlsStoppingTask
        tlsStoppingTask = Task { @MainActor [weak self] in
            await previousStop?.value
            await active?.stop()
            await prevTask?.value
            guard let self, !self.isTLSRunning, !self.isTLSStarting else { return }
            self.tlsActiveListeners = 0
            self.tlsActiveSessions = 0
            self.tlsStatusMessage = self.tlsErrorMessage.isEmpty
                ? "TLS Bridge is off."
                : "TLS Bridge stopped."
        }
        tlsActiveListeners = 0
        tlsActiveSessions = 0
    }
}

#endif
