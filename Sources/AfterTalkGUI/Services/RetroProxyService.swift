// RetroProxyService.swift
// AfterTalkGUI
//
// In-app Retro HTTP Proxy & Retro TLS Bridge (mini stunnel) service with
// UserDefaults persistence, live stats/log polling, and deterministic demo seeding.

import Foundation
import RetroProxy
import SwiftImGui

private struct PersistedRetroProxyConfig: Codable {
    var enableHTTPProxy: Bool?
    var enableTLSBridge: Bool?
    var httpBindHost: String
    var httpPort: String
    var transformMode: RetroTransformMode
    var upgradeHTTPToHTTPS: Bool
    var transcodeModernImages: Bool
    var maxImageWidth: Int?
    var waybackDate: String
    var tlsRules: [TLSBridgeForwardRule]
    var autoStartHTTP: Bool?
    var autoStartTLS: Bool?
}

@MainActor
final class RetroProxyService {
    private static let defaultsKey = "AfterTalkGUI.RetroProxyConfig.v1"

    // HTTP Proxy configuration
    @State var enableHTTPProxy: Bool = true
    @State var httpBindHost: String = RetroProxyDefaults.bindHost
    @State var httpPort: String = "\(RetroProxyDefaults.httpPort)"
    @State var transformModeIndex: Int32 = 0
    @State var upgradeHTTPToHTTPS: Bool = RetroProxyDefaults.upgradeHTTPToHTTPS
    @State var transcodeModernImages: Bool = RetroProxyDefaults.transcodeModernImages
    var maxImageWidth: Int = RetroProxyDefaults.maxImageWidth
    @State var waybackDate: String = RetroProxyDefaults.waybackDate
    @State var autoStartHTTP: Bool = false
    @State var autoStartTLS: Bool = false
    var allowInsecureUpstreamTLS: Bool = RetroProxyDefaults.allowInsecureUpstreamTLS
    var maxBodyBytes: Int = RetroProxyDefaults.maxBodyBytes
    var connectTimeoutSeconds: Int = RetroProxyDefaults.connectTimeoutSeconds
    var waybackBaseURL: String = RetroProxyDefaults.waybackBaseURL

    // HTTP Proxy runtime state
    @State var isHTTPRunning: Bool = false
    @State var isHTTPStarting: Bool = false
    @State var httpBoundPort: UInt16 = 0
    @State var httpActiveConnections: Int = 0
    @State var httpTotalRequests: UInt64 = 0
    @State var httpTotalBytes: UInt64 = 0
    @State var httpStatusMessage: String = "HTTP Proxy is off."
    @State var httpErrorMessage: String = ""

    // TLS Bridge configuration & draft inputs
    @State var enableTLSBridge: Bool = true
    @State var tlsRules: [TLSBridgeForwardRule] = TLSBridgePreset.defaultRules()
    @State var selectedRuleIndex: Int32 = -1
    @State var draftLocalPort: String = ""
    @State var draftRemoteEndpoint: String = ""
    @State var draftStartTLSIndex: Int32 = 0

    // TLS Bridge runtime state
    @State var isTLSRunning: Bool = false
    @State var isTLSStarting: Bool = false
    @State var tlsActiveListeners: Int = 0
    @State var tlsActiveSessions: Int = 0
    @State var tlsTotalSessions: UInt64 = 0
    @State var tlsTotalBytes: UInt64 = 0
    @State var tlsStatusMessage: String = "TLS Bridge is off."
    @State var tlsErrorMessage: String = ""

    // Live connection log (newest first for display)
    @State var logEntries: [RetroProxyLogEntry] = []
    @State var logFilterIndex: Int32 = 0

    private let logBuffer = RetroProxyLogBuffer(capacity: RetroProxyDefaults.logBufferCapacity)
    #if !os(WASI)
    private var httpServer: RetroHTTPProxyServer?
    #endif
    private var httpTask: Task<Void, Never>?
    private var httpStoppingTask: Task<Void, Never>?
    private var httpRunToken: UInt64 = 0
    #if !os(WASI)
    private var tlsServer: RetroTLSBridgeServer?
    #endif
    private var tlsTask: Task<Void, Never>?
    private var tlsStoppingTask: Task<Void, Never>?
    private var tlsRunToken: UInt64 = 0

    init() {
        loadPersistedConfig()
    }

    var isAnyRunning: Bool {
        isHTTPRunning || isTLSRunning
    }

    var isAnyStarting: Bool {
        isHTTPStarting || isTLSStarting
    }

    var hasAnyError: Bool {
        !httpErrorMessage.isEmpty || !tlsErrorMessage.isEmpty
    }

    var canStartHTTP: Bool {
        parsedHTTPPort != nil && (currentTransformMode != .wayback || isWaybackDateValid)
    }

    var canStartTLS: Bool {
        enabledTLSRuleCount > 0
    }

    var canStartAny: Bool {
        (enableHTTPProxy && canStartHTTP) || (enableTLSBridge && canStartTLS)
    }

    func startEnabled() {
        if enableHTTPProxy && canStartHTTP && !isHTTPRunning && !isHTTPStarting {
            startHTTPProxy()
        }
        if enableTLSBridge && canStartTLS && !isTLSRunning && !isTLSStarting {
            startTLSBridge()
        }
    }

    var currentTransformMode: RetroTransformMode {
        let all = RetroTransformMode.allCases
        let idx = Int(transformModeIndex)
        guard idx >= 0 && idx < all.count else { return .passthrough }
        return all[idx]
    }

    var parsedHTTPPort: UInt16? {
        let trimmed = httpPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = UInt16(trimmed), value > 0 else { return nil }
        return value
    }

    /// Effective Retro HTTP Proxy TCP port for UI hints (live bound port while running,
    /// otherwise configured port or default `1984`).
    var effectiveHTTPPort: UInt16 {
        if isHTTPRunning && httpBoundPort > 0 {
            return httpBoundPort
        }
        return parsedHTTPPort ?? RetroProxyDefaults.httpPort
    }

    var isWaybackDateValid: Bool {
        #if os(WASI)
        let digits = waybackDate.trimmingCharacters(in: .whitespacesAndNewlines)
        return digits.count >= 4 && digits.count <= 14 && digits.allSatisfy(\.isNumber)
        #else
        WaybackURLRewriter.isValidDatePin(waybackDate)
        #endif
    }

    var enabledTLSRuleCount: Int {
        tlsRules.filter(\.enabled).count
    }

    var canAddDraftRule: Bool {
        guard let lp = UInt16(draftLocalPort.trimmingCharacters(in: .whitespacesAndNewlines)), lp > 0 else {
            return false
        }
        #if os(WASI)
        let parts = draftRemoteEndpoint.split(separator: ":")
        return parts.count == 2 && !parts[0].isEmpty && (UInt16(parts[1]) ?? 0) > 0
        #else
        let (host, port) = HTTPTargetEndpoint.parseHostPort(draftRemoteEndpoint)
        return !host.isEmpty && (port ?? 0) > 0
        #endif
    }

    func persistConfig() {
        let cfg = PersistedRetroProxyConfig(
            enableHTTPProxy: enableHTTPProxy,
            enableTLSBridge: enableTLSBridge,
            httpBindHost: httpBindHost,
            httpPort: httpPort,
            transformMode: currentTransformMode,
            upgradeHTTPToHTTPS: upgradeHTTPToHTTPS,
            transcodeModernImages: transcodeModernImages,
            maxImageWidth: maxImageWidth,
            waybackDate: waybackDate,
            tlsRules: tlsRules,
            autoStartHTTP: autoStartHTTP,
            autoStartTLS: autoStartTLS
        )
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        #if !os(WASI)
        // Apply transform mode / options live if HTTP proxy is already running
        if let activeServer = httpServer, let port = parsedHTTPPort,
           let liveCfg = try? makeHTTPConfiguration(port: port) {
            Task { await activeServer.updateConfiguration(liveCfg) }
        }
        #endif
    }

    private func loadPersistedConfig() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let cfg = try? JSONDecoder().decode(PersistedRetroProxyConfig.self, from: data) else {
            return
        }
        enableHTTPProxy = cfg.enableHTTPProxy ?? true
        enableTLSBridge = cfg.enableTLSBridge ?? true
        httpBindHost = cfg.httpBindHost
        httpPort = cfg.httpPort
        if let idx = RetroTransformMode.allCases.firstIndex(of: cfg.transformMode) {
            transformModeIndex = Int32(idx)
        }
        upgradeHTTPToHTTPS = cfg.upgradeHTTPToHTTPS
        transcodeModernImages = cfg.transcodeModernImages
        maxImageWidth = cfg.maxImageWidth ?? RetroProxyDefaults.maxImageWidth
        waybackDate = cfg.waybackDate
        if !cfg.tlsRules.isEmpty {
            tlsRules = cfg.tlsRules
        }
        autoStartHTTP = cfg.autoStartHTTP ?? false
        autoStartTLS = cfg.autoStartTLS ?? false
    }

    private func makeHTTPConfiguration(port: UInt16) throws -> RetroHTTPProxyConfiguration {
        try RetroHTTPProxyConfiguration.build(
            bindHost: httpBindHost,
            port: port,
            transformMode: currentTransformMode,
            upgradeHTTPToHTTPS: upgradeHTTPToHTTPS,
            waybackDate: waybackDate,
            transcodeModernImages: transcodeModernImages,
            maxImageWidth: maxImageWidth,
            allowInsecureUpstreamTLS: allowInsecureUpstreamTLS,
            maxBodyBytes: maxBodyBytes,
            connectTimeoutSeconds: connectTimeoutSeconds,
            waybackBaseURL: waybackBaseURL
        )
    }

    func updateLiveHTTPConfiguration(
        mode: RetroTransformMode? = nil,
        upgradeHTTPToHTTPS: Bool? = nil,
        transcodeModernImages: Bool? = nil,
        maxImageWidth: Int? = nil,
        waybackDate: String? = nil,
        allowInsecureUpstreamTLS: Bool? = nil,
        maxBodyBytes: Int? = nil,
        connectTimeoutSeconds: Int? = nil,
        waybackBaseURL: String? = nil
    ) async throws {
        if let mode, let idx = RetroTransformMode.allCases.firstIndex(of: mode) {
            self.transformModeIndex = Int32(idx)
        }
        if let upgradeHTTPToHTTPS { self.upgradeHTTPToHTTPS = upgradeHTTPToHTTPS }
        if let transcodeModernImages { self.transcodeModernImages = transcodeModernImages }
        if let maxImageWidth { self.maxImageWidth = maxImageWidth }
        if let waybackDate { self.waybackDate = waybackDate }
        if let allowInsecureUpstreamTLS { self.allowInsecureUpstreamTLS = allowInsecureUpstreamTLS }
        if let maxBodyBytes { self.maxBodyBytes = maxBodyBytes }
        if let connectTimeoutSeconds { self.connectTimeoutSeconds = connectTimeoutSeconds }
        if let waybackBaseURL { self.waybackBaseURL = waybackBaseURL }

        let effectivePort = httpBoundPort > 0 ? httpBoundPort : (parsedHTTPPort ?? RetroProxyDefaults.httpPort)
        let built = try makeHTTPConfiguration(port: effectivePort)
        persistConfig()
        #if !os(WASI)
        if let activeServer = httpServer {
            await activeServer.updateConfiguration(built)
        }
        #else
        _ = built
        #endif
    }

    // MARK: - HTTP Proxy Lifecycle

    func startHTTPProxy(allowEphemeralPort: Bool = false) {
        #if os(WASI)
        httpErrorMessage = "Retro HTTP Proxy requires the native desktop app."
        #else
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
        #endif
    }

    func stopHTTPProxy(persistStop: Bool = true) {
        #if os(WASI)
        isHTTPRunning = false
        isHTTPStarting = false
        httpStatusMessage = "HTTP Proxy is off."
        #else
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
        #endif
    }

    // MARK: - TLS Bridge Lifecycle

    func startTLSBridge() {
        #if os(WASI)
        tlsErrorMessage = "TLS Bridge requires the native desktop app."
        #else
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
        #endif
    }

    func stopTLSBridge(persistStop: Bool = true) {
        #if os(WASI)
        isTLSRunning = false
        isTLSStarting = false
        tlsStatusMessage = "TLS Bridge is off."
        #else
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
        #endif
    }

    func stopAll(persistStop: Bool = true) {
        stopHTTPProxy(persistStop: persistStop)
        stopTLSBridge(persistStop: persistStop)
    }

    func startIfAutoStartEnabled() {
        if autoStartHTTP && !isHTTPRunning && !isHTTPStarting {
            startHTTPProxy()
        }
        if autoStartTLS && !isTLSRunning && !isTLSStarting && enabledTLSRuleCount > 0 {
            startTLSBridge()
        }
    }

    func stopAllAndWait() async {
        stopAll()
        await httpStoppingTask?.value
        await tlsStoppingTask?.value
    }

    // MARK: - TLS Bridge Rule Management

    func addPreset(_ preset: TLSBridgePreset) {
        let rule = preset.makeRule(enabled: true)
        // Avoid duplicating identical localPort + remoteEndpoint
        if let existingIdx = tlsRules.firstIndex(where: {
            $0.localPort == rule.localPort && $0.remoteHost == rule.remoteHost && $0.remotePort == rule.remotePort
        }) {
            tlsRules[existingIdx].enabled = true
            selectedRuleIndex = Int32(existingIdx)
        } else {
            tlsRules.append(rule)
            selectedRuleIndex = Int32(tlsRules.count - 1)
        }
        persistConfig()
    }

    func addDraftRule() {
        guard let localPort = UInt16(draftLocalPort.trimmingCharacters(in: .whitespacesAndNewlines)), localPort > 0 else {
            return
        }
        #if os(WASI)
        let parts = draftRemoteEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", maxSplits: 1)
        let host = parts.first.map(String.init) ?? ""
        let parsedPort = parts.count > 1 ? UInt16(parts[1]) : nil
        #else
        let (host, parsedPort) = HTTPTargetEndpoint.parseHostPort(draftRemoteEndpoint)
        #endif
        guard !host.isEmpty, let remotePort = parsedPort, remotePort > 0 else {
            return
        }
        let startTLSAll = STARTTLSProtocol.allCases
        let protoIdx = Int(draftStartTLSIndex)
        let proto = (protoIdx >= 0 && protoIdx < startTLSAll.count) ? startTLSAll[protoIdx] : .none

        let rule = TLSBridgeForwardRule(
            name: "\(host):\(remotePort)",
            localHost: "0.0.0.0",
            localPort: localPort,
            remoteHost: host,
            remotePort: remotePort,
            startTLS: proto,
            enabled: true
        )
        tlsRules.append(rule)
        selectedRuleIndex = Int32(tlsRules.count - 1)
        draftLocalPort = ""
        draftRemoteEndpoint = ""
        draftStartTLSIndex = 0
        persistConfig()
    }

    func removeSelectedRule() {
        let idx = Int(selectedRuleIndex)
        guard idx >= 0 && idx < tlsRules.count else { return }
        tlsRules.remove(at: idx)
        if tlsRules.isEmpty {
            selectedRuleIndex = -1
        } else {
            selectedRuleIndex = Int32(min(idx, tlsRules.count - 1))
        }
        persistConfig()
    }

    func toggleRuleEnabled(at index: Int, enabled: Bool) {
        guard index >= 0 && index < tlsRules.count else { return }
        tlsRules[index].enabled = enabled
        persistConfig()
    }

    // MARK: - Log Buffer

    func refreshLogSnapshot() {
        logEntries = logBuffer.snapshot().reversed()
    }

    func logBufferSnapshot(limit: Int) -> [RetroProxyLogEntry] {
        let buffered = logBuffer.snapshot()
        if !buffered.isEmpty {
            return Array(buffered.suffix(limit))
        }
        return Array(logEntries.reversed().suffix(limit))
    }

    func clearLog() {
        logBuffer.clear()
        logEntries = []
    }

    // MARK: - Deterministic Demo Seeding (Visual QA Screenshots)

    func seedDemo(mode: RetroTransformMode = .retro) {
        httpBindHost = "0.0.0.0"
        httpPort = "\(RetroProxyDefaults.httpPort)"
        if let idx = RetroTransformMode.allCases.firstIndex(of: mode) {
            transformModeIndex = Int32(idx)
        }
        upgradeHTTPToHTTPS = true
        transcodeModernImages = true
        waybackDate = "19991231"

        isHTTPStarting = false
        isHTTPRunning = true
        httpBoundPort = RetroProxyDefaults.httpPort
        httpActiveConnections = 2
        httpTotalRequests = 48
        httpTotalBytes = 1_428_600
        httpErrorMessage = ""
        httpStatusMessage = "Listening on 0.0.0.0:\(RetroProxyDefaults.httpPort)"

        tlsRules = [
            TLSBridgePreset.ircLibera.makeRule(enabled: true),
            TLSBridgePreset.imaps.makeRule(enabled: true),
            TLSBridgePreset.smtpStartTLS.makeRule(enabled: true),
            TLSBridgePreset.nntps.makeRule(enabled: false),
        ]
        selectedRuleIndex = 0

        isTLSStarting = false
        isTLSRunning = true
        tlsActiveListeners = 3
        tlsActiveSessions = 2
        tlsTotalSessions = 9
        tlsTotalBytes = 384_512
        tlsErrorMessage = ""
        tlsStatusMessage = "Active (3 ports forwarded)"

        let now = Date()
        logEntries = [
            RetroProxyLogEntry(
                id: 5,
                timestamp: now.addingTimeInterval(-2),
                kind: .httpProxy,
                clientAddress: "192.168.199.10",
                summary: "GET http://www.macintoshgarden.org/",
                status: "200 OK",
                bytesTransferred: 18_420
            ),
            RetroProxyLogEntry(
                id: 4,
                timestamp: now.addingTimeInterval(-8),
                kind: .tlsBridge,
                clientAddress: "192.168.199.10",
                summary: "Libera.Chat IRC (:6667 -> irc.libera.chat:6697)",
                status: "TLS Connected",
                bytesTransferred: 12_840
            ),
            RetroProxyLogEntry(
                id: 3,
                timestamp: now.addingTimeInterval(-21),
                kind: .httpProxy,
                clientAddress: "192.168.199.11",
                summary: "GET http://en.wikipedia.org/wiki/Macintosh_Quadra",
                status: "200 OK",
                bytesTransferred: 42_110
            ),
            RetroProxyLogEntry(
                id: 2,
                timestamp: now.addingTimeInterval(-47),
                kind: .tlsBridge,
                clientAddress: "192.168.199.11",
                summary: "SMTP STARTTLS (:1587 -> smtp.gmail.com:587)",
                status: "SMTP+TLS Connected",
                bytesTransferred: 4_096
            ),
            RetroProxyLogEntry(
                id: 1,
                timestamp: now.addingTimeInterval(-94),
                kind: .httpProxy,
                clientAddress: "192.168.199.10",
                summary: "GET http://68k.news/",
                status: "200 OK",
                bytesTransferred: 9_640
            ),
        ]
    }

    func clearDemo() {
        isHTTPRunning = false
        isHTTPStarting = false
        httpBoundPort = 0
        httpActiveConnections = 0
        httpTotalRequests = 0
        httpTotalBytes = 0
        httpErrorMessage = ""
        httpStatusMessage = "HTTP Proxy is off."

        isTLSRunning = false
        isTLSStarting = false
        tlsActiveListeners = 0
        tlsActiveSessions = 0
        tlsTotalSessions = 0
        tlsTotalBytes = 0
        tlsErrorMessage = ""
        tlsStatusMessage = "TLS Bridge is off."

        logEntries = []
    }
}
