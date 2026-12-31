// DesktopServiceBackends+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux implementations of desktop transport factories and host
// daemon lifecycle backends (matched by `WASI/DesktopServiceBackends+WASI.swift`).
// Isolating all native-only daemon/socket wiring here keeps every shared
// `Services/*.swift` class 100% free of `#if os(WASI)` guards.

#if !os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import AFPSession
import ARAPServer
import AfterTalkClient
import AfterTalkMCP
import AppleNetworkAssistant
import AppleScriptEngine
import AppleTalkCore
import AirPrintBridge
import AppleTalkP2P
import AppleTalkRouter
import Logging
import MacIPGateway
import PAPProtocol
import PPCToolbox
import RetroProxy
import Shared
import SwiftImGui
import TimbuktuProtocol
import TimeServer
import Utilities

// MARK: - PlatformBridge Transport Helpers (Native)

extension PlatformBridge {
    nonisolated static func evaluateTCPServerUAMCompatibility(
        supportedUAMs: [String]
    ) -> (compatible: Bool, reason: String?) {
        AFPServerProber.evaluateUAMCompatibility(supportedUAMs, transportKind: .tcp)
    }

    nonisolated static func makeOptionalAppleTalkDatagramIO(
        interface: String,
        replySocket: UInt8,
        useXPC: Bool
    ) -> (any AppleTalkDatagramIO)? {
        guard let transport = try? AppleTalkDatagramOpener.resolveTransport(interface: interface) else {
            return nil
        }
        let mode: RuntimeMode
        #if os(macOS)
        mode = useXPC ? .xpc : .standalone
        #else
        _ = useXPC
        mode = .standalone
        #endif
        return try? AppleTalkDatagramOpener.make(
            transport: transport,
            mode: mode,
            replySocket: replySocket
        ).io
    }

    nonisolated static func makeAppleTalkToolDatagramIO(
        spec: AppleTalkToolTransportSpec,
        socket: UInt8,
        preferredNode: UInt8? = nil
    ) -> any AppleTalkDatagramIO {
        let mode: RuntimeMode
        if case .etherTalk(_, let useXPC) = spec, useXPC {
            #if os(macOS)
            mode = .xpc
            #else
            mode = .standalone
            #endif
        } else {
            mode = .standalone
        }
        return (try? AppleTalkDatagramOpener.make(
            transport: spec.networkTransport,
            mode: mode,
            replySocket: socket,
            preferredNode: preferredNode
        ).io) ?? LocalAppleTalkService()
    }

    nonisolated static func openRemoteAppleScriptDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "(none)" else {
            throw AppleScriptError.transportError(message: "No active AppleTalk interface is configured in Settings -> Network.")
        }
        let transport = try AppleTalkDatagramOpener.resolveTransport(interface: trimmed)
        let runtimeMode: RuntimeMode
        #if os(macOS)
        runtimeMode = useXPC ? .xpc : .standalone
        #else
        _ = useXPC
        runtimeMode = .standalone
        #endif
        let opened = try await AppleTalkDatagramOpener.open(
            transport: transport,
            mode: runtimeMode,
            replySocket: replySocket,
            promiscuous: true
        )
        let io = opened.io
        let localAddr: AppleTalkAddress
        if let selfAddr = io as? any AppleTalkSelfAddressingIO,
           let acquired = await selfAddr.acquiredLocalAddress() {
            let effectiveSocket = acquired.socket != 0 ? acquired.socket : replySocket
            localAddr = AppleTalkAddress(network: acquired.network, node: acquired.node, socket: effectiveSocket)
        } else {
            let net: UInt16 = 65280
            let node = UInt8.random(in: 1...253)
            try await io.setLocalAddress(network: net, node: node)
            localAddr = AppleTalkAddress(network: net, node: node, socket: replySocket)
        }
        return (io, localAddr)
    }

    nonisolated static func loadLocalANACopyItem(
        fromLocalPath path: String,
        unwrapArchives: Bool
    ) async throws -> ANACopyItem {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let loaded = try ANACopyItemLoader.load(
                        fromLocalPath: path,
                        unwrapArchives: unwrapArchives
                    )
                    cont.resume(returning: loaded)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    nonisolated static func discoverANAUDPClients(timeout: Duration) async -> [ANAClientEndpoint]? {
        guard let udpFound = try? await ANAClient.discoverUDPClients(timeout: timeout) else {
            return nil
        }
        return udpFound.map(\.endpoint)
    }

    nonisolated static func pollANAUDPStatus(
        host: String,
        port: UInt16,
        timeout: Duration
    ) async -> ANAWorkstationStatus? {
        try? await ANAClient.pollStatusUDP(host: host, port: port, timeout: timeout)
    }

    nonisolated static func connectANAUDP(
        host: String,
        port: UInt16,
        name: String,
        username: String,
        password: String,
        adminName: String,
        requestTimeout: Duration
    ) async throws -> ANASession {
        try await ANAClient.connectUDP(
            host: host,
            port: port,
            name: name,
            username: username,
            password: password,
            adminName: adminName,
            requestTimeout: requestTimeout
        )
    }

    nonisolated static func makeANADatagramIO(
        interface: String,
        useHelper: Bool,
        localSocket: UInt8
    ) throws -> (io: any AppleTalkDatagramIO, openSpec: String, displayIface: String) {
        let lower = interface.lowercased()
        if TashTalkConstants.isTashTalkInterface(interface),
           let devPath = TashTalkConstants.parseSpec(interface) {
            let spec = TashTalkConstants.interfaceString(device: devPath)
            return (TashTalkService(devicePath: devPath), spec, spec)
        }
        if lower == "ltoudp" || lower.hasPrefix(LToUDPConstants.interfacePrefix) {
            let parsed = lower == "ltoudp" ? nil : LToUDPConstants.parseSpec(interface)
            let group = parsed?.group ?? LToUDPConstants.defaultMulticastGroup
            let port = parsed?.port ?? LToUDPConstants.defaultPort
            let spec = LToUDPConstants.interfaceString(group: group, port: port)
            return (LToUDPService(group: group, port: port), spec, spec)
        }
        if lower.hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(interface) {
            let spec = AURPConstants.interfaceString(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort
            )
            return (
                AURPTunnelService(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                ),
                spec,
                spec
            )
        }

        #if os(macOS)
        let defaultIface = "en0"
        #else
        let defaultIface = "eth0"
        #endif
        let effective = interface.isEmpty ? defaultIface : interface
        #if os(macOS)
        if useHelper {
            return (XPCDDPDatagramIO(socket: localSocket), effective, effective)
        }
        #else
        _ = (useHelper, localSocket)
        #endif
        return (LocalAppleTalkService(), effective, effective)
    }

    nonisolated static func openEPPCByteStream(
        host: String,
        port: UInt16
    ) async throws -> any EPPCByteStream {
        try await EPPCClient.openStream(host: host, port: port)
    }

    nonisolated static func makeCustomRouterPorts(
        for configs: [RouterPortConfig]
    ) -> [any RouterPort]? {
        _ = configs
        return nil
    }

    nonisolated static func listEPPCPorts(host: String, port: UInt16) async throws -> [PortInfoRec] {
        let client = try await EPPCClient.connect(host: host, port: port)
        defer { Task { await client.close() } }
        return try await client.listPorts()
    }

    nonisolated static func fetchEPPCAETEDictionaries(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth
    ) async throws -> [AETEDictionary] {
        let client = try await EPPCClient.connect(host: host, port: port)
        defer { Task { await client.close() } }
        try await client.startSession(targetPort: targetPort, auth: auth)
        guard let reply = try await client.sendAppleEvent(.getAETE(), expectReply: true) else {
            return []
        }
        if let errn = reply.errorNumber, errn != 0 {
            throw PPCError.appleEventError(code: errn, message: reply.errorString)
        }
        return try AETEDecoder.decodeFromReply(reply)
    }

    nonisolated static func sendEPPCAppleEvent(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth,
        event: PPCToolbox.AppleEvent
    ) async throws -> PPCToolbox.AppleEvent? {
        let client = try await EPPCClient.connect(host: host, port: port)
        defer { Task { await client.close() } }
        try await client.startSession(targetPort: targetPort, auth: auth)
        return try await client.sendAppleEvent(event, expectReply: true)
    }

    nonisolated static func pullEPPCClipboard(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth,
        requestedType: AEFourCC? = nil
    ) async throws -> MacClipboardContent {
        let client = try await EPPCClient.connect(host: host, port: port)
        defer { Task { await client.close() } }
        try await client.startSession(targetPort: targetPort, auth: auth)
        return try await client.getClipboard(requestedType: requestedType)
    }

    nonisolated static func pushEPPCClipboard(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth,
        content: MacClipboardContent,
        preferImage: Bool = false
    ) async throws {
        let client = try await EPPCClient.connect(host: host, port: port)
        defer { Task { await client.close() } }
        try await client.startSession(targetPort: targetPort, auth: auth)
        try await client.setClipboard(content, preferImage: preferImage)
    }

    nonisolated static func openPPCDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (any AppleTalkDatagramIO, AppleTalkAddress) {
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "(none)" else {
            throw PPCError.protocolError("No active AppleTalk interface is configured in Settings.")
        }
        let transport = try AppleTalkDatagramOpener.resolveTransport(interface: trimmed)
        let runtimeMode: RuntimeMode
        #if os(macOS)
        runtimeMode = useXPC ? .xpc : .standalone
        #else
        _ = useXPC
        runtimeMode = .standalone
        #endif
        let opened = try await AppleTalkDatagramOpener.open(
            transport: transport,
            mode: runtimeMode,
            replySocket: replySocket,
            promiscuous: true
        )
        let io = opened.io
        let localAddr: AppleTalkAddress
        if let selfAddr = io as? any AppleTalkSelfAddressingIO,
           let acquired = await selfAddr.acquiredLocalAddress() {
            let effectiveSocket = acquired.socket != 0 ? acquired.socket : replySocket
            localAddr = AppleTalkAddress(network: acquired.network, node: acquired.node, socket: effectiveSocket)
        } else {
            let net: UInt16 = 65280
            let node = UInt8.random(in: 1...253)
            try await io.setLocalAddress(network: net, node: node)
            localAddr = AppleTalkAddress(network: net, node: node, socket: replySocket)
        }
        return (io, localAddr)
    }

    nonisolated static func discoverTimbuktuAppleTalkHosts(
        interfaces: [String],
        zone: String
    ) async -> [TimbuktuEndpoint] {
        var found: [TimbuktuEndpoint] = []
        for iface in interfaces {
            guard !Task.isCancelled else { break }
            do {
                let device = try await PlatformFactory.createRawEthernetDeviceAsync(
                    interface: iface,
                    promiscuous: true,
                    enableSNAPFilter: true
                )
                let mac = try PlatformFactory.macAddress(for: iface)
                let node = AppleTalkNode(device: device, mac: mac)
                defer {
                    node.close()
                    device.close()
                }
                _ = try await node.start()
                let discovered = try await TimbuktuClient.discoverHosts(
                    on: node,
                    zone: zone,
                    interface: iface,
                    timeout: .seconds(2)
                )
                found.append(contentsOf: discovered)
            } catch {
                // Continue scanning remaining interfaces
            }
        }
        return found
    }

    nonisolated static func makeTimbuktuTransportProvider(
        for endpoint: TimbuktuEndpoint
    ) async throws -> (any TimbuktuTransportProvider, @Sendable () async -> Void) {
        switch endpoint.address {
        case .ip(let host, let port):
            return (TimbuktuTCPIPTransportProvider(host: host, udpPort: port), {})
        case .appleTalk(let addr):
            let iface = endpoint.interface.isEmpty ? PlatformFactory.defaultEthernetInterface() ?? "en0" : endpoint.interface
            let device = try await PlatformFactory.createRawEthernetDeviceAsync(
                interface: iface,
                promiscuous: true,
                enableSNAPFilter: true
            )
            let mac = try PlatformFactory.macAddress(for: iface)
            let node = AppleTalkNode(device: device, mac: mac)
            do {
                _ = try await node.start()
                let provider = TimbuktuAppleTalkTransportProvider(node: node, hostAddress: addr)
                return (provider, {
                    node.close()
                    device.close()
                })
            } catch {
                node.close()
                device.close()
                throw error
            }
        }
    }
}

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


// MARK: - ARAPSharingService Native Backend

private final class ARAPNativeState {
    var server: ARAPServer?
    /// Shutdown still in progress. A new server waits for it, because the old one may hold the TCP
    /// port or serial device until then.
    var stoppingTask: Task<Void, Never>?
}

extension ARAPSharingService {
    private var nativeState: ARAPNativeState {
        if let existing = platformRuntime as? ARAPNativeState { return existing }
        let created = ARAPNativeState()
        platformRuntime = created
        return created
    }

    var server: ARAPServer? {
        get { nativeState.server }
        set { nativeState.server = newValue }
    }

    var activeServer: ARAPServer? {
        server
    }

    func start(attachedRouter: AppleTalkRouter? = nil, allowEphemeralPort: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let mode = selectedProtocolMode
        let trimmedSerial = serialDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enableSerial || enableTCP else {
            errorMessage = "Enable a serial port and/or TCP listener before starting."
            return
        }
        if enableSerial && trimmedSerial.isEmpty {
            errorMessage = "Select or enter a serial device path."
            return
        }
        var effectiveTCPPort: UInt16? = nil
        if enableTCP {
            if let port = parsedTCPPort {
                effectiveTCPPort = port
            } else if allowEphemeralPort && tcpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                effectiveTCPPort = 0
            } else {
                errorMessage = "Enter a valid TCP port (1–65535)."
                return
            }
        }
        let net = parsedNetwork ?? ARAPServerConfiguration.Defaults.network
        if mode != .ppp && parsedNetwork == nil {
            errorMessage = "Enter a valid AppleTalk network number (1–65279)."
            return
        }

        let trimmedUser = registeredUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        var accounts: [ARAPUserAccount] = trimmedUser.isEmpty
            ? []
            : [ARAPUserAccount(username: trimmedUser, password: registeredPassword)]
        accounts.append(contentsOf: additionalUsers)
        guard allowGuest || !accounts.isEmpty else {
            errorMessage = Self.noAccessMessage
            return
        }
        if let message = missingPasswordMessage {
            errorMessage = message
            return
        }

        let resolvedModemMode: ATModemMode = modemModeOverride
            ?? (physicalModemAnswer ? .physicalModemAnswer : .nullModemEmulator)
        let serverCfg: ARAPServerConfiguration
        do {
            serverCfg = try ARAPServerConfiguration.build(
                protocolMode: mode,
                serialDevicePath: enableSerial ? trimmedSerial : nil,
                serialBaudRate: selectedBaudRate,
                serialHardwareFlowControl: hardwareFlowControl,
                tcpBindHost: tcpBindHost,
                enableTCP: enableTCP,
                tcpPort: effectiveTCPPort,
                modemMode: resolvedModemMode,
                physicalModemInit: physicalModemInit,
                network: net,
                zone: zoneName,
                serverName: serverName,
                banner: banner,
                allowGuest: allowGuest,
                users: accounts,
                maxConnectTimeSeconds: maxConnectTimeSeconds,
                pppSubnetCIDR: pppSubnetCIDR,
                pppGatewayIP: pppGatewayIP,
                pppPoolStart: pppPoolStart,
                pppPoolEnd: pppPoolEnd,
                pppPrimaryDNS: pppPrimaryDNS,
                pppSecondaryDNS: pppSecondaryDNS,
                pppAuthMode: pppAuthMode,
                pppMRU: pppMRU,
                pppEnableICMPProxy: pppEnableICMPProxy,
                pppAdditionalHostPorts: hostPortsProvider?() ?? []
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()
        runToken &+= 1
        let myToken = runToken
        isStarting = true
        statusMessage = "Starting Dial-In Server..."

        let arapServer = ARAPServer(
            configuration: serverCfg,
            router: attachedRouter,
            onUpdate: { [weak self] snap in
                Task { @MainActor [weak self] in
                    guard let self, self.runToken == myToken else { return }
                    self.applySnapshot(snap)
                }
            }
        )
        self.server = arapServer

        let previousStop = nativeState.stoppingTask
        serviceTask = Task { [weak self] in
            await previousStop?.value
            do {
                try Task.checkCancellation()
                try await arapServer.start()
                let stillActive = await MainActor.run { [weak self] in
                    guard let self else { return false }
                    return self.runToken == myToken && !Task.isCancelled
                }
                guard stillActive else {
                    await arapServer.stop()
                    return
                }
                let snap = await arapServer.snapshot()
                await MainActor.run {
                    guard let self, self.runToken == myToken, !Task.isCancelled else { return }
                    self.isStarting = false
                    self.isRunning = true
                    self.applySnapshot(snap)
                    self.appendLog(
                        event: "Started",
                        clientLabel: "Server",
                        detail: self.statusMessage
                    )
                }
            } catch {
                await arapServer.stop()
                await MainActor.run {
                    guard let self, self.runToken == myToken else { return }
                    self.isStarting = false
                    self.isRunning = false
                    self.server = nil
                    if !(error is CancellationError) {
                        self.errorMessage = error.localizedDescription
                        self.statusMessage = "Dial-In Server failed to start."
                        self.appendLog(
                            event: "Error",
                            clientLabel: "Server",
                            detail: error.localizedDescription,
                            isError: true
                        )
                    }
                }
            }
        }
    }

    func stop(persistStop: Bool = true) {
        runToken &+= 1
        if persistStop {
            autoStart = false
            persistConfig()
        }
        let wasRunning = isRunning || isStarting
        serviceTask?.cancel()
        serviceTask = nil
        let running = server
        server = nil
        isStarting = false
        isRunning = false
        snapshot = .stopped
        selectedClientIndex = -1
        lastClientPhases.removeAll()
        lastClientLabels.removeAll()
        statusMessage = "Dial-In Server is off."
        if wasRunning {
            appendLog(event: "Stopped", clientLabel: "Server", detail: "Dial-In Server stopped.")
        }

        if let running {
            let previousStop = nativeState.stoppingTask
            nativeState.stoppingTask = Task {
                await previousStop?.value
                await running.stop()
            }
        }
    }

    func disconnectClient(id: String, message: String = "Disconnected by administrator.") async -> Bool {
        guard let activeServer else { return false }
        return await activeServer.disconnectClient(id: id, message: message)
    }
}


// MARK: - TimeServerService Native Backend

private final class TimeServerNativeState {
    var sntpServer: SNTPServer?
}

extension TimeServerService {
    private var nativeState: TimeServerNativeState {
        if let existing = platformRuntime as? TimeServerNativeState { return existing }
        let created = TimeServerNativeState()
        platformRuntime = created
        return created
    }

    var sntpServer: SNTPServer? {
        get { nativeState.sntpServer }
        set { nativeState.sntpServer = newValue }
    }

    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        timeLordWarning = ""
        sntpWarning = ""

        guard enableTimeLord || enableSNTP else {
            errorMessage = "Enable TimeLord and/or SNTP before starting."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        var effectiveInterface = ""
        if enableTimeLord {
            if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
                effectiveInterface = selectedInterface
            } else if let first = validInterfaces.first {
                effectiveInterface = first
                selectedInterface = first
            } else {
                errorMessage = "No active AppleTalk interface is available for TimeLord."
                return
            }
        }

        var effectiveSNTPPort: UInt16 = TimeServerServiceConfiguration.Defaults.sntpPort
        if enableSNTP {
            if let parsed = parsedSNTPPort {
                effectiveSNTPPort = parsed
            } else if allowEphemeralPort && sntpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                effectiveSNTPPort = 0
            } else {
                errorMessage = "Enter a valid UDP port (1–65535) for SNTP."
                return
            }
        }

        let serviceConfig = TimeServerServiceConfiguration(
            enableTimeLord: enableTimeLord,
            enableSNTP: enableSNTP,
            serverName: serverName,
            zone: zone,
            timeZoneMode: timeZoneMode,
            socket: timeLordSocket,
            sntpHost: sntpHost,
            sntpPort: effectiveSNTPPort,
            sntpStratum: sntpStratum
        )
        let startTimeLord = serviceConfig.enableTimeLord
        let startSNTP = serviceConfig.enableSNTP
        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        isStarting = true
        statusMessage = "Starting Network Time Server..."

        let timeLordIO: (any AppleTalkDatagramIO)?
        if startTimeLord {
            do {
                let transport = try AppleTalkDatagramOpener.resolveTransport(interface: effectiveInterface)
                let mode: RuntimeMode
                #if os(macOS)
                mode = useXPC ? .xpc : .standalone
                #else
                _ = useXPC
                mode = .standalone
                #endif
                timeLordIO = try AppleTalkDatagramOpener.make(
                    transport: transport,
                    mode: mode,
                    replySocket: serviceConfig.resolvedTimeLordSocket,
                    isServerNode: true
                ).io
            } catch {
                isStarting = false
                errorMessage = error.localizedDescription
                return
            }
        } else {
            timeLordIO = nil
        }

        let tlConfig = serviceConfig.buildTimeLordConfiguration()
        let sntpConfig = serviceConfig.buildSNTPConfiguration()

        runToken &+= 1
        let myToken = runToken
        let priorStop = pendingStopTask

        serviceTask = Task { @MainActor [weak self] in
            if let priorStop {
                await priorStop.value
            }
            guard let self, self.runToken == myToken, !Task.isCancelled else {
                if let io = timeLordIO { await io.close() }
                return
            }

            var activeTL: TimeLordServer?
            var activeSNTP: SNTPServer?

            if let io = timeLordIO {
                let server = TimeLordServer(
                    io: io,
                    interface: effectiveInterface,
                    ownsIO: true,
                    configuration: tlConfig
                )
                do {
                    let bound = try await server.start()
                    guard self.runToken == myToken, !Task.isCancelled else {
                        await server.stop()
                        return
                    }
                    activeTL = server
                    self.timeLordServer = server
                    self.timeLordRunning = true
                    self.timeLordInterface = effectiveInterface
                    self.timeLordAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                } catch {
                    await server.stop()
                    if self.runToken == myToken {
                        self.timeLordWarning = PlatinumForm.friendlyError(error)
                    }
                }
            }

            if startSNTP && self.runToken == myToken && !Task.isCancelled {
                let server = SNTPServer(configuration: sntpConfig)
                do {
                    let boundPort = try await server.start()
                    guard self.runToken == myToken, !Task.isCancelled else {
                        await server.stop()
                        await activeTL?.stop()
                        return
                    }
                    activeSNTP = server
                    self.sntpServer = server
                    self.sntpRunning = true
                    self.sntpBoundPort = boundPort
                } catch {
                    await server.stop()
                    if self.runToken == myToken {
                        self.sntpWarning = error.localizedDescription
                    }
                }
            }

            guard self.runToken == myToken, !Task.isCancelled else {
                await activeSNTP?.stop()
                await activeTL?.stop()
                return
            }

            if activeTL == nil && activeSNTP == nil {
                self.isStarting = false
                self.isRunning = false
                self.errorMessage = !self.sntpWarning.isEmpty
                    ? self.sntpWarning
                    : (!self.timeLordWarning.isEmpty ? self.timeLordWarning : "Failed to start Network Time Server.")
                self.statusMessage = "Network Time Server stopped."
                return
            }

            self.isStarting = false
            self.isRunning = true
            self.updateStatusSummary()

            while !Task.isCancelled && self.runToken == myToken && self.isRunning {
                let tlSnap = await activeTL?.snapshot()
                let sntpSnap = await activeSNTP?.snapshot()
                guard !Task.isCancelled, self.runToken == myToken, self.isRunning else { break }
                self.applySnapshots(timeLord: tlSnap, sntp: sntpSnap)
                try? await Task.sleep(for: .milliseconds(500))
            }

            await activeSNTP?.stop()
            await activeTL?.stop()
            guard self.runToken == myToken else { return }
            self.timeLordServer = nil
            self.sntpServer = nil
            self.isStarting = false
            self.isRunning = false
            self.timeLordRunning = false
            self.timeLordAddress = ""
            self.timeLordInterface = ""
            self.sntpRunning = false
            self.sntpBoundPort = nil
            self.timeLordRequests = 0
            self.sntpRequests = 0
            self.recentSyncs = []
            if self.errorMessage.isEmpty {
                self.statusMessage = "Network Time Server is off."
            } else {
                self.statusMessage = "Network Time Server stopped."
            }
        }
    }

    func stop(persistStop: Bool = true) {
        runToken &+= 1
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || timeLordServer != nil || sntpServer != nil else {
            statusMessage = "Network Time Server is off."
            return
        }
        statusMessage = "Stopping Network Time Server..."
        isRunning = false
        isStarting = false
        serviceTask?.cancel()
        serviceTask = nil

        let tl = timeLordServer
        let sntp = sntpServer
        timeLordServer = nil
        sntpServer = nil
        if tl != nil || sntp != nil {
            pendingStopTask = Task {
                await sntp?.stop()
                await tl?.stop()
            }
        }

        timeLordRunning = false
        timeLordAddress = ""
        timeLordInterface = ""
        sntpRunning = false
        sntpBoundPort = nil
        recentSyncs = []
    }

    private func applySnapshots(timeLord: TimeLordServerSnapshot?, sntp: SNTPServerSnapshot?) {
        timeLordRequests = timeLord?.requestsServed ?? 0
        sntpRequests = sntp?.requestsServed ?? 0

        var merged: [UnifiedTimeSyncRow] = []
        if let tl = timeLord {
            for rec in tl.recentSyncs {
                let client = rec.clientName.map { "\($0) (\(rec.clientAddress))" } ?? rec.clientAddress
                let detail = rec.context.map { "ATP, \($0.rawValue)" } ?? "ATP, \(tl.timeZoneMode.displayName)"
                merged.append(UnifiedTimeSyncRow(
                    id: "tl-\(rec.id)",
                    protocolLabel: "TimeLord",
                    clientLabel: client,
                    detailLabel: detail,
                    timestamp: rec.timestamp
                ))
            }
        }
        if let sn = sntp {
            for rec in sn.recentSyncs {
                merged.append(UnifiedTimeSyncRow(
                    id: "sntp-\(rec.id)",
                    protocolLabel: "SNTP",
                    clientLabel: rec.clientAddress,
                    detailLabel: "NTPv\(rec.ntpVersion), UDP",
                    timestamp: rec.timestamp
                ))
            }
        }
        merged.sort { $0.timestamp > $1.timestamp }
        if merged.count > 50 {
            merged.removeLast(merged.count - 50)
        }
        recentSyncs = merged
        updateStatusSummary()
    }
}


// MARK: - PrintSharingService Native Backend

private final class PrintSharingNativeState {
    var lprServer: LPRServer?
    var airPrintBridge: AirPrintBridge?
    var airPrintTask: Task<Void, Never>?
    var airPrintScanTask: Task<Void, Never>?
}

extension PrintSharingService {
    private var nativeState: PrintSharingNativeState {
        if let existing = platformRuntime as? PrintSharingNativeState { return existing }
        let created = PrintSharingNativeState()
        platformRuntime = created
        return created
    }

    var lprServer: LPRServer? {
        get { nativeState.lprServer }
        set { nativeState.lprServer = newValue }
    }

    var airPrintBridge: AirPrintBridge? {
        get { nativeState.airPrintBridge }
        set { nativeState.airPrintBridge = newValue }
    }

    var airPrintTask: Task<Void, Never>? {
        get { nativeState.airPrintTask }
        set { nativeState.airPrintTask = newValue }
    }

    var airPrintScanTask: Task<Void, Never>? {
        get { nativeState.airPrintScanTask }
        set { nativeState.airPrintScanTask = newValue }
    }

    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        guard let outputMode = currentOutputMode else {
            let kind = PrintDestinationKind(rawValue: destinationKind) ?? .savePDF
            if kind == .cupsPrinter {
                errorMessage = "Select a local CUPS printer before starting virtual printers."
            } else {
                errorMessage = "Choose an output folder before starting virtual printers."
            }
            return
        }

        let selectedTypes = enabledPrinterTypes
        let lprEnabled = enableLPR
        guard !selectedTypes.isEmpty || lprEnabled else {
            errorMessage = "Enable at least one virtual AppleTalk printer type or LPR."
            return
        }

        let effectiveLPRPort: UInt16
        if lprEnabled {
            if let port = parsedLPRPort {
                effectiveLPRPort = port
            } else if allowEphemeralPort && lprPort.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                effectiveLPRPort = 0
            } else {
                errorMessage = "Enter a valid LPR TCP port (1–65535)."
                return
            }
        } else {
            effectiveLPRPort = LPRConstants.defaultPort
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        let useAppleTalk: Bool
        if !selectedTypes.isEmpty && !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
            useAppleTalk = true
        } else if !selectedTypes.isEmpty, let first = validInterfaces.first {
            interfaceName = first
            selectedInterface = first
            useAppleTalk = true
        } else if lprEnabled {
            interfaceName = ""
            useAppleTalk = false
        } else {
            errorMessage = "No active network interface is available."
            return
        }

        let cleanName = printerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBaseName = cleanName.isEmpty ? "AfterTalk" : cleanName
        let serviceConfig = PrintServerServiceConfiguration(
            printerName: effectiveBaseName,
            printerTypes: selectedTypes,
            zone: zone,
            maxConcurrentJobs: maxConcurrentJobs,
            greenBarPaper: imageWriterGreenBar,
            enableLPR: lprEnabled,
            lprOnly: !useAppleTalk && lprEnabled,
            lprBindHost: lprBindHost,
            lprPort: effectiveLPRPort,
            idleStatus: idleStatus,
            busyStatus: busyStatus
        )
        let processingOptions = serviceConfig.processingOptions
        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        let papConfigs = serviceConfig.buildPAPConfigurations()
        let lprConfig = serviceConfig.buildLPRConfiguration()

        let ifaceLabel = useAppleTalk ? NetworkInterfaceDisplay.shortLabel(for: interfaceName) : "LPR (TCP/IP)"
        isStarting = true
        statusMessage = "Starting virtual printer(s) on \(ifaceLabel)..."

        // Prepare shared IO or XPC per-socket factory
        enum PAPTransportSetup {
            case none
            case sharedIO(any AppleTalkDatagramIO)
            case xpcFactory
        }

        let papSetup: PAPTransportSetup
        if useAppleTalk && !papConfigs.isEmpty {
            do {
                let transport = try AppleTalkDatagramOpener.resolveTransport(interface: interfaceName)
                #if os(macOS)
                if case .etherTalk = transport, useXPC {
                    papSetup = .xpcFactory
                } else {
                    papSetup = .sharedIO(try AppleTalkDatagramOpener.make(
                        transport: transport,
                        mode: .standalone,
                        isServerNode: true
                    ).io)
                }
                #else
                _ = useXPC
                papSetup = .sharedIO(try AppleTalkDatagramOpener.make(
                    transport: transport,
                    mode: .standalone,
                    isServerNode: true
                ).io)
                #endif
            } catch {
                isStarting = false
                errorMessage = error.localizedDescription
                return
            }
        } else {
            papSetup = .none
        }

        printRunToken &+= 1
        let myToken = printRunToken
        let priorStop = pendingStopTask

        serverTask = Task { @MainActor [weak self] in
            if let priorStop {
                await priorStop.value
            }
            guard let self, self.printRunToken == myToken, !Task.isCancelled else {
                if case .sharedIO(let io) = papSetup { await io.close() }
                return
            }
            let resolver = self.peerNameResolver

            var activePAP: PAPMultiPrinterServer?
            var activeLPR: LPRServer?

            do {
                if lprEnabled {
                    let lpr = LPRServer(
                        configuration: lprConfig,
                        onJobReceived: { [weak self] job in
                            let record: ReceivedPrintJobRecord
                            do {
                                let result = try await PrintOutputBackend.processAsync(job: job, mode: outputMode)
                                record = ReceivedPrintJobRecord(
                                    id: job.id,
                                    title: job.title,
                                    fromAddress: job.peerAddress,
                                    byteCount: job.data.count,
                                    receivedAt: job.receivedAt,
                                    format: result.format,
                                    detail: result.detail,
                                    outputPath: result.outputURL?.path,
                                    transport: .lpr,
                                    printerType: .laserWriter,
                                    userHost: job.userHostDisplay,
                                    queue: job.effectiveQueue
                                )
                            } catch {
                                record = ReceivedPrintJobRecord(
                                    id: job.id,
                                    title: job.title,
                                    fromAddress: job.peerAddress,
                                    byteCount: job.data.count,
                                    receivedAt: job.receivedAt,
                                    format: "Error",
                                    detail: "\(error)",
                                    outputPath: nil,
                                    transport: .lpr,
                                    printerType: .laserWriter,
                                    userHost: job.userHostDisplay,
                                    queue: job.effectiveQueue
                                )
                            }
                            await MainActor.run { [weak self] in
                                self?.recordReceivedJob(record)
                            }
                        }
                    )
                    let boundPort = try await lpr.start()
                    activeLPR = lpr
                    guard self.printRunToken == myToken, !Task.isCancelled else {
                        throw CancellationError()
                    }
                    self.lprServer = lpr
                    self.boundLPRPort = boundPort
                    let hostIP = LPRNetworkHelper.localIPv4Addresses().first ?? "127.0.0.1"
                    self.boundLPRAddress = "\(hostIP):\(boundPort)"
                }

                let jobCallback: @Sendable (PAPReceivedJob) async -> Void = { [weak self] job in
                    let title = job.metadata.title ?? "\(job.printerType.displayName) Job"
                    let peerName = await resolver?(job.sourceAddress)
                    let from = peerName ?? "\(job.sourceAddress.network).\(job.sourceAddress.node)"
                    let record: ReceivedPrintJobRecord
                    do {
                        let result = try await PrintOutputBackend.processAsync(
                            job: job,
                            mode: outputMode,
                            options: processingOptions
                        )
                        record = ReceivedPrintJobRecord(
                            id: job.id,
                            title: title,
                            fromAddress: from,
                            byteCount: job.data.count,
                            receivedAt: job.receivedAt,
                            format: result.format,
                            detail: result.detail,
                            outputPath: result.outputURL?.path,
                            transport: .pap,
                            printerType: job.printerType
                        )
                    } catch {
                        record = ReceivedPrintJobRecord(
                            id: job.id,
                            title: title,
                            fromAddress: from,
                            byteCount: job.data.count,
                            receivedAt: job.receivedAt,
                            format: "Error",
                            detail: "\(error)",
                            outputPath: nil,
                            transport: .pap,
                            printerType: job.printerType
                        )
                    }
                    await MainActor.run { [weak self] in
                        self?.recordReceivedJob(record)
                    }
                }

                let multi: PAPMultiPrinterServer?
                switch papSetup {
                case .none:
                    multi = nil
                case .sharedIO(let io):
                    multi = PAPMultiPrinterServer(
                        io: io,
                        interface: interfaceName,
                        ownsIO: true,
                        configurations: papConfigs,
                        onJobReceived: jobCallback
                    )
                case .xpcFactory:
                    #if os(macOS)
                    multi = PAPMultiPrinterServer(
                        interface: interfaceName,
                        configurations: papConfigs,
                        makeIO: { socket in XPCDDPDatagramIO(socket: socket) },
                        onJobReceived: jobCallback
                    )
                    #else
                    multi = nil
                    #endif
                }

                if let multi {
                    self.multiServer = multi
                    let boundList = try await multi.start()
                    activePAP = multi
                    guard self.printRunToken == myToken, !Task.isCancelled else {
                        throw CancellationError()
                    }
                    self.boundInterface = interfaceName
                    if let first = boundList.first {
                        self.boundAddress = "\(first.address.network).\(first.address.node)"
                    }
                    self.activePrinterSummary = boundList.map(\.printerType.displayName).joined(separator: ", ")
                }

                guard self.printRunToken == myToken, !Task.isCancelled else {
                    throw CancellationError()
                }
                self.isStarting = false
                self.isRunning = true
                if !self.activePrinterSummary.isEmpty && !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing \(self.activePrinterSummary) on \(ifaceLabel) & LPR (\(self.boundLPRAddress))"
                } else if !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing LPR on \(self.boundLPRAddress)"
                } else {
                    self.statusMessage = "Sharing \(self.activePrinterSummary) on \(ifaceLabel) (\(self.boundAddress))"
                }

                while !Task.isCancelled && self.printRunToken == myToken && self.isRunning {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
                // Normal stop
            } catch let lprError as LPRServerError {
                if self.printRunToken == myToken {
                    self.errorMessage = lprError.localizedDescription
                }
            } catch {
                if self.printRunToken == myToken {
                    self.errorMessage = PlatinumForm.friendlyError(error)
                }
            }

            await activeLPR?.stop()
            await activePAP?.stop()
            guard self.printRunToken == myToken else { return }
            self.lprServer = nil
            self.multiServer = nil
            self.isStarting = false
            self.isRunning = false
            self.boundInterface = ""
            self.boundAddress = ""
            self.boundLPRAddress = ""
            self.boundLPRPort = 0
            self.activePrinterSummary = ""
            if self.errorMessage.isEmpty {
                self.statusMessage = "Virtual printers are off."
            } else {
                self.statusMessage = "Virtual printers stopped."
            }
        }
    }

    func stop(persistStop: Bool = true) {
        printRunToken &+= 1
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || multiServer != nil || lprServer != nil else {
            statusMessage = "Virtual printers are off."
            return
        }
        statusMessage = "Stopping virtual printers..."
        isRunning = false
        isStarting = false
        serverTask?.cancel()
        serverTask = nil
        let activePAP = multiServer
        let activeLPR = lprServer
        multiServer = nil
        lprServer = nil
        boundInterface = ""
        boundAddress = ""
        boundLPRAddress = ""
        boundLPRPort = 0
        activePrinterSummary = ""
        if activePAP != nil || activeLPR != nil {
            pendingStopTask = Task {
                await activeLPR?.stop()
                await activePAP?.stop()
            }
        }
    }

    func startEnabledPrintServices(availableInterfaces: [String], useXPC: Bool = false) {
        if canStartVirtualPrinters(availableInterfaces: availableInterfaces) && !isRunning && !isStarting {
            start(availableInterfaces: availableInterfaces, useXPC: useXPC)
        }
        if canStartAirPrintBridge(availableInterfaces: availableInterfaces) && !isAirPrintRunning && !isAirPrintStarting {
            startAirPrintBridge(availableInterfaces: availableInterfaces, useXPC: useXPC)
        }
    }

    func stopAllPrintServices(persistStop: Bool = true) {
        stop(persistStop: persistStop)
        stopAirPrintBridge(persistStop: persistStop)
    }

    func startAirPrintBridge(
        availableInterfaces: [String],
        useXPC: Bool = false,
        allowEphemeralPort: Bool = false
    ) {
        guard !isAirPrintRunning, !isAirPrintStarting else { return }
        airPrintErrorMessage = ""

        let activePrinters = sharedAirPrintPrinters
        guard !activePrinters.isEmpty else {
            airPrintErrorMessage = "Select at least one AppleTalk printer to share via AirPrint."
            return
        }

        let effectivePort: UInt16
        if let parsed = parsedAirPrintPort {
            effectivePort = parsed
        } else if allowEphemeralPort && airPrintPort.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
            effectivePort = 0
        } else {
            airPrintErrorMessage = "Enter a valid AirPrint IPP TCP port (1–65535)."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        if !airPrintInterface.isEmpty && validInterfaces.contains(airPrintInterface) {
            interfaceName = airPrintInterface
        } else if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
            airPrintInterface = selectedInterface
        } else if let first = validInterfaces.first {
            interfaceName = first
            airPrintInterface = first
        } else {
            airPrintErrorMessage = "No active AppleTalk network interface is available."
            return
        }

        let bridgeConfig: AirPrintBridgeConfiguration
        do {
            bridgeConfig = try AirPrintBridgeConfiguration.build(
                bindHost: airPrintBindHost,
                port: effectivePort,
                enableBonjour: airPrintEnableBonjour,
                zone: airPrintZone,
                printers: activePrinters
            )
        } catch {
            airPrintErrorMessage = error.localizedDescription
            return
        }

        let io: any AppleTalkDatagramIO
        do {
            let transport = try AppleTalkDatagramOpener.resolveTransport(interface: interfaceName)
            #if os(macOS)
            if case .etherTalk = transport, useXPC {
                io = XPCDDPDatagramIO(socket: 0x24)
            } else {
                io = try AppleTalkDatagramOpener.make(
                    transport: transport,
                    mode: .standalone,
                    replySocket: 0x24,
                    isServerNode: false
                ).io
            }
            #else
            _ = useXPC
            io = try AppleTalkDatagramOpener.make(
                transport: transport,
                mode: .standalone,
                replySocket: 0x24,
                isServerNode: false
            ).io
            #endif
        } catch {
            airPrintErrorMessage = error.localizedDescription
            return
        }

        if !allowEphemeralPort {
            autoStartAirPrint = true
        }
        persistConfig()

        airPrintRunToken &+= 1
        let myToken = airPrintRunToken
        let priorStop = pendingAirPrintStopTask
        isAirPrintStarting = true
        airPrintStatusMessage = "Starting AirPrint Bridge on :\(effectivePort)..."

        airPrintTask = Task { @MainActor [weak self] in
            if let priorStop {
                await priorStop.value
            }
            guard let self, self.airPrintRunToken == myToken, !Task.isCancelled else {
                await io.close()
                return
            }

            let bridge = AirPrintBridge(
                configuration: bridgeConfig,
                io: io,
                interface: interfaceName,
                ownsIO: true,
                replySocket: 0x24,
                onJobEvent: { [weak self] event in
                    await MainActor.run { [weak self] in
                        self?.recordOrUpdateAirPrintJob(event)
                    }
                }
            )
            self.airPrintBridge = bridge

            do {
                let boundPort = try await bridge.start()
                let advertisedHost = await bridge.advertisedHost
                guard self.airPrintRunToken == myToken, !Task.isCancelled else {
                    throw CancellationError()
                }
                self.airPrintBoundPort = boundPort
                self.airPrintBoundAddress = "\(advertisedHost):\(boundPort)"
                self.isAirPrintStarting = false
                self.isAirPrintRunning = true
                let bonjourLabel = bridgeConfig.enableBonjour ? ", Bonjour _ipp._tcp" : ""
                self.airPrintStatusMessage = "Listening on \(self.airPrintBoundAddress), \(PlatinumForm.plural(bridgeConfig.activePrinters.count, "printer"))\(bonjourLabel)"

                while !Task.isCancelled && self.airPrintRunToken == myToken && self.isAirPrintRunning {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
                // Normal stop
            } catch {
                if self.airPrintRunToken == myToken {
                    self.airPrintErrorMessage = PlatinumForm.friendlyError(error)
                }
            }

            await bridge.stop()
            guard self.airPrintRunToken == myToken else { return }
            if self.airPrintBridge === bridge {
                self.airPrintBridge = nil
            }
            self.isAirPrintStarting = false
            self.isAirPrintRunning = false
            self.airPrintBoundAddress = ""
            self.airPrintBoundPort = 0
            self.airPrintStatusMessage = self.airPrintErrorMessage.isEmpty
                ? "AirPrint Bridge is off."
                : "AirPrint Bridge stopped."
        }
    }

    func stopAirPrintBridge(persistStop: Bool = true) {
        airPrintRunToken &+= 1
        if persistStop {
            autoStartAirPrint = false
            persistConfig()
        }
        guard isAirPrintRunning || isAirPrintStarting || airPrintBridge != nil || airPrintTask != nil else {
            airPrintStatusMessage = "AirPrint Bridge is off."
            return
        }
        airPrintStatusMessage = "Stopping AirPrint Bridge..."
        isAirPrintRunning = false
        isAirPrintStarting = false
        airPrintTask?.cancel()
        airPrintTask = nil
        let active = airPrintBridge
        airPrintBridge = nil
        airPrintBoundAddress = ""
        airPrintBoundPort = 0
        if let active {
            pendingAirPrintStopTask = Task {
                await active.stop()
            }
        }
    }

    func refreshAirPrintPrinters(availableInterfaces: [String], useXPC: Bool = false) {
        guard !isScanningAirPrintPrinters else { return }
        airPrintErrorMessage = ""

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        if !airPrintInterface.isEmpty && validInterfaces.contains(airPrintInterface) {
            interfaceName = airPrintInterface
        } else if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
        } else if let first = validInterfaces.first {
            interfaceName = first
        } else {
            airPrintErrorMessage = "No active AppleTalk network interface is available to scan."
            return
        }

        let scanZone = airPrintZone
        isScanningAirPrintPrinters = true
        airPrintScanTask?.cancel()
        airPrintScanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isScanningAirPrintPrinters = false }
            do {
                let transport = try AppleTalkDatagramOpener.resolveTransport(interface: interfaceName)
                let io: any AppleTalkDatagramIO
                #if os(macOS)
                if case .etherTalk = transport, useXPC {
                    io = XPCDDPDatagramIO(socket: 0x25)
                } else {
                    io = try AppleTalkDatagramOpener.make(
                        transport: transport,
                        mode: .standalone,
                        replySocket: 0x25,
                        isServerNode: false
                    ).io
                }
                #else
                _ = useXPC
                io = try AppleTalkDatagramOpener.make(
                    transport: transport,
                    mode: .standalone,
                    replySocket: 0x25,
                    isServerNode: false
                ).io
                #endif
                defer {
                    Task { await io.close() }
                }
                let discovered = try await AirPrintBridge.discoverAppleTalkPrinters(
                    io: io,
                    interface: interfaceName,
                    zone: scanZone,
                    replySocket: 0x25,
                    timeout: .seconds(2)
                )
                let servers: [DiscoveredServer] = discovered.compactMap { item in
                    guard let addr = try? AppleTalkAddressParser.parse(item.address) else { return nil }
                    return DiscoveredServer(
                        object: item.displayName,
                        type: item.printerType.nbpType,
                        zone: item.zone,
                        network: addr.network,
                        node: addr.node,
                        socket: addr.socket,
                        interface: interfaceName
                    )
                }
                self.mergeDiscoveredPrinters(servers)
            } catch is CancellationError {
                // Cancelled
            } catch {
                self.airPrintErrorMessage = PlatinumForm.friendlyError(error)
            }
        }
    }
}


// MARK: - MacIPGatewayService Native Backend

private final class MacIPGatewayNativeState {
    var gateway: MacIPGateway?
}

extension MacIPGatewayService {
    private var nativeState: MacIPGatewayNativeState {
        if let existing = platformRuntime as? MacIPGatewayNativeState { return existing }
        let created = MacIPGatewayNativeState()
        platformRuntime = created
        return created
    }

    var gateway: MacIPGateway? {
        get { nativeState.gateway }
        set { nativeState.gateway = newValue }
    }

    func start(availableInterfaces: [String], useXPC: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
        } else if let first = validInterfaces.first {
            interfaceName = first
            selectedInterface = first
        } else {
            errorMessage = "No active network interface is available."
            return
        }

        let config: MacIPGatewayConfiguration
        do {
            config = try MacIPGatewayConfiguration.build(
                gatewayName: gatewayName,
                zone: zone,
                subnetCIDR: subnetCIDR,
                gatewayIP: gatewayIPOverride.isEmpty ? nil : gatewayIPOverride,
                poolStart: poolStart.isEmpty ? nil : poolStart,
                poolEnd: poolEnd.isEmpty ? nil : poolEnd,
                dnsServer: dnsServer,
                secondaryDNSServer: secondaryDNSServer.isEmpty ? nil : secondaryDNSServer,
                socket: socket,
                mtu: mtu,
                leaseDuration: leaseDuration,
                enableICMPProxy: enableICMPProxy,
                additionalHostPorts: hostPortsProvider?() ?? []
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        autoStart = true
        persistConfig()

        let ifaceLabel = NetworkInterfaceDisplay.shortLabel(for: interfaceName)
        isStarting = true
        gatewayIPDisplay = config.gatewayIP.description
        statusMessage = "Starting \"\(config.gatewayName)\" on \(ifaceLabel)..."

        let io: any AppleTalkDatagramIO
        do {
            let transport = try AppleTalkDatagramOpener.resolveTransport(interface: interfaceName)
            let mode: RuntimeMode
            #if os(macOS)
            mode = useXPC ? .xpc : .standalone
            #else
            _ = useXPC
            mode = .standalone
            #endif
            io = try AppleTalkDatagramOpener.make(
                transport: transport,
                mode: mode,
                replySocket: config.socket,
                isServerNode: true
            ).io
        } catch {
            isStarting = false
            errorMessage = error.localizedDescription
            return
        }

        runToken &+= 1
        let myToken = runToken
        let priorStop = pendingStopTask

        gatewayTask = Task { @MainActor [weak self] in
            if let priorStop {
                await priorStop.value
            }
            guard let self, self.runToken == myToken, !Task.isCancelled else {
                await io.close()
                return
            }
            let gw = MacIPGateway(
                io: io,
                interface: interfaceName,
                ownsIO: true,
                configuration: config
            )
            self.gateway = gw
            do {
                let bound = try await gw.start()
                guard self.runToken == myToken, !Task.isCancelled else {
                    throw CancellationError()
                }
                self.isStarting = false
                self.isRunning = true
                self.boundInterface = interfaceName
                self.boundAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                self.gatewayIPDisplay = config.gatewayIP.description
                self.statusMessage = "Active on \(ifaceLabel), \(self.boundAddress)"

                while !Task.isCancelled && self.runToken == myToken && self.isRunning {
                    let snap = await gw.snapshot()
                    guard !Task.isCancelled, self.runToken == myToken, self.isRunning else { break }
                    self.applySnapshot(snap)
                    try? await Task.sleep(for: .milliseconds(500))
                }
            } catch is CancellationError {
                // Normal stop
            } catch {
                if self.runToken == myToken {
                    self.errorMessage = PlatinumForm.friendlyError(error)
                }
            }

            await gw.stop()
            guard self.runToken == myToken else { return }
            self.gateway = nil
            self.isStarting = false
            self.isRunning = false
            self.boundInterface = ""
            self.boundAddress = ""
            self.leases = []
            self.activeTCPConnections = 0
            self.activeUDPFlows = 0
            self.totalPacketsRx = 0
            self.totalPacketsTx = 0
            self.totalBytesRx = 0
            self.totalBytesTx = 0
            if self.errorMessage.isEmpty {
                self.statusMessage = "MacIP Gateway is off."
            } else {
                self.statusMessage = "MacIP Gateway stopped."
            }
        }
    }

    func stop(persistStop: Bool = true) {
        runToken &+= 1
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || gateway != nil else {
            statusMessage = "MacIP Gateway is off."
            return
        }
        statusMessage = "Stopping MacIP Gateway..."
        isRunning = false
        isStarting = false
        gatewayTask?.cancel()
        gatewayTask = nil
        if let active = gateway {
            gateway = nil
            pendingStopTask = Task { await active.stop() }
        }
        leases = []
        activeTCPConnections = 0
        activeUDPFlows = 0
    }
}


// MARK: - SLPAFPBrowser Native Backend

private final class SLPAFPNativeState {
    let userAgent = SLPUserAgent()
}

extension SLPAFPBrowser {
    private var nativeState: SLPAFPNativeState {
        if let existing = platformRuntime as? SLPAFPNativeState { return existing }
        let created = SLPAFPNativeState()
        platformRuntime = created
        return created
    }

    var userAgent: SLPUserAgent {
        nativeState.userAgent
    }

    func start() {
        guard browseTask == nil else { return }

        generation &+= 1
        let gen = generation
        serversByID = [:]
        lastSeenByID = [:]
        cancelAllProbeTasks()
        isBrowsing = true
        recomputePublished()

        let ua = userAgent
        browseTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == gen else { return }
                let discovered: [SLPDiscoveredServer]
                do {
                    discovered = try await ua.discoverAFPServers(
                        timeout: Self.queryTimeout,
                        retries: 2,
                        fetchMissingNames: true
                    )
                } catch is CancellationError {
                    return
                } catch {
                    self.logger.debug("SLP discovery cycle failed: \(error.localizedDescription)")
                    discovered = []
                }

                guard !Task.isCancelled, self.generation == gen else { return }
                self.mergeDiscoveryResults(discovered, generation: gen)

                do {
                    try await Task.sleep(for: Self.pollInterval)
                } catch {
                    return
                }
            }
        }
    }

    nonisolated static func probeEndpoint(host: String, port: UInt16) async -> SLPProbeOutcome {
        guard let probed = try? await AFPServerProber.probeTCP(host: host, port: port, timeout: probeTimeout) else {
            return SLPProbeOutcome(
                serverName: nil,
                supportedUAMs: [],
                supportedAFPVersions: [],
                serverSignature: nil,
                didParseServerInfo: false
            )
        }
        return SLPProbeOutcome(
            serverName: probed.preferredDisplayName,
            supportedUAMs: probed.supportedUAMs,
            supportedAFPVersions: probed.afpVersions,
            serverSignature: probed.serverSignature,
            didParseServerInfo: true
        )
    }
}


// MARK: - ANAAudioController Native Backend

private final class ANAAudioNativeState {
    var activeCapture: ANAAudioCapture?
    var activePlayer: ANAAudioPlayer?
}

extension ANAAudioController {
    private var nativeState: ANAAudioNativeState {
        if let existing = platformRuntime as? ANAAudioNativeState { return existing }
        let created = ANAAudioNativeState()
        platformRuntime = created
        return created
    }

    var activeCapture: ANAAudioCapture? {
        get { nativeState.activeCapture }
        set { nativeState.activeCapture = newValue }
    }

    var activePlayer: ANAAudioPlayer? {
        get { nativeState.activePlayer }
        set { nativeState.activePlayer = newValue }
    }

    func stopNativeAudioDevices() {
        activeCapture?.stop()
        activeCapture = nil
        activePlayer?.stop()
        activePlayer = nil
    }

    func runLiveMicAnnounce(
        session: ANASession,
        config: ANAAudioConfiguration,
        machineName: String
    ) async throws {
        let capture = ANAAudioCapture(sampleRateHz: config.sampleRateHz)
        let micStream = try capture.start()
        activeCapture = capture
        defer {
            capture.stop()
            activeCapture = nil
        }

        _ = try await session.startAudioAnnounce(config: config)
        try await Task.sleep(for: .milliseconds(40))
        statusLine = "Announcing live microphone to \(machineName)..."

        var encState = ANAAudioCodecState()
        do {
            for await chunk in micStream {
                if Task.isCancelled { break }
                txLevel = ANAAudioCodec.computeRMSLevel(chunk)
                let encoded = ANAAudioCodec.encode(
                    monoFloat: chunk,
                    compression: config.compression,
                    state: &encState
                )
                if !encoded.isEmpty {
                    try await session.sendAudioData(encoded, compression: config.compression)
                    packetsSent += 1
                }
            }
        } catch {
            _ = try? await session.stopAudio()
            throw error
        }
        _ = try? await session.stopAudio()
        statusLine = "Announce stopped (\(packetsSent) pkts)."
    }

    func runLiveTalk(
        session: ANASession,
        config: ANAAudioConfiguration,
        source: Int32,
        wavPath: String,
        machineName: String
    ) async throws {
        let rxStream = try await session.startAudioTalk(config: config)
        let player = ANAAudioPlayer(sampleRateHz: config.sampleRateHz)
        let playbackReady = (try? player.start()) != nil
        if playbackReady {
            activePlayer = player
        }
        defer {
            player.stop()
            activePlayer = nil
        }

        statusLine = "Two-Way Talk active with \(machineName) (\(config.compression.cliName))."

        let rxTask = Task { [weak self] in
            var decState = ANAAudioCodecState()
            for await payload in rxStream {
                if Task.isCancelled { break }
                let decoded = ANAAudioCodec.decodeToMonoFloat(
                    payload,
                    compression: config.compression,
                    state: &decState
                )
                let level = ANAAudioCodec.computeRMSLevel(decoded)
                if playbackReady {
                    player.enqueue(decoded)
                }
                await MainActor.run { [weak self] in
                    self?.packetsReceived += 1
                    self?.rxLevel = level
                }
            }
        }
        defer { rxTask.cancel() }

        do {
            if source == 1 && !wavPath.isEmpty {
                let raw = try Data(contentsOf: URL(fileURLWithPath: wavPath))
                let wav = try ANAWAVCodec.decode(raw)
                let resampled = ANAAudioCodec.resampleMono(
                    wav.monoSamples,
                    fromRate: wav.sampleRateHz,
                    toRate: config.sampleRateHz
                )
                var encState = ANAAudioCodecState()
                let framesPerChunk = max(1, config.maxPacketBytes / config.compression.bytesPerPacketFrame)
                let samplesPerChunk = framesPerChunk * config.compression.samplesPerPacketFrame
                let start = ContinuousClock.now
                var cursor = 0
                while cursor < resampled.count && !Task.isCancelled {
                    let end = min(resampled.count, cursor + samplesPerChunk)
                    let slice = Array(resampled[cursor..<end])
                    txLevel = ANAAudioCodec.computeRMSLevel(slice)
                    let encoded = ANAAudioCodec.encode(
                        monoFloat: slice,
                        compression: config.compression,
                        state: &encState
                    )
                    if !encoded.isEmpty {
                        try await session.sendAudioData(encoded, compression: config.compression)
                        packetsSent += 1
                    }
                    cursor = end
                    let wake = start + Duration.milliseconds(Int((Double(cursor) / config.sampleRateHz) * 1000.0))
                    if wake > ContinuousClock.now {
                        try await Task.sleep(until: wake, clock: .continuous)
                    }
                }
            } else {
                let capture = ANAAudioCapture(sampleRateHz: config.sampleRateHz)
                let micStream = try capture.start()
                activeCapture = capture
                defer {
                    capture.stop()
                    activeCapture = nil
                }
                var encState = ANAAudioCodecState()
                for await chunk in micStream {
                    if Task.isCancelled { break }
                    txLevel = ANAAudioCodec.computeRMSLevel(chunk)
                    let encoded = ANAAudioCodec.encode(
                        monoFloat: chunk,
                        compression: config.compression,
                        state: &encState
                    )
                    if !encoded.isEmpty {
                        try await session.sendAudioData(encoded, compression: config.compression)
                        packetsSent += 1
                    }
                }
            }
        } catch {
            _ = try? await session.stopAudio()
            throw error
        }

        _ = try? await session.stopAudio()
        statusLine = "Talk ended (TX \(packetsSent) pkts, RX \(packetsReceived) pkts)."
    }
}


// MARK: - FileSharingService Native Backend

extension FileSharingService {
    func validateSharedFolderPath(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    func isDiskImageFilePath(_ path: String) -> Bool {
        AFPVolumeFactory.isDiskImageFile(at: path)
    }

    func probeDiskImageVolumeName(at path: String) -> Result<String, any Error> {
        do {
            let probed = try AFPVolumeFactory.probeDiskImage(at: path)
            return .success(probed.volumeName)
        } catch {
            return .failure(error)
        }
    }

    func attachLocalFilesystemVolume(
        core: AFPServerCore,
        vol: SharedVolumeConfig,
        vid: UInt16,
        effectiveReadOnly: Bool,
        guestAllowed: Bool
    ) async -> UInt16 {
        let serverVol: any AFPServerVolume
        do {
            serverVol = try AFPVolumeFactory.makeVolume(
                from: vol,
                volumeID: vid,
                forceReadOnly: effectiveReadOnly,
                remotePassword: vol.isRemoteAFP ? resolveProxyPassword(for: vol.id) : nil
            )
        } catch {
            errorMessage = PlatinumForm.friendlyError(error)
            return vid
        }
        let access = AFPVolumeAccess(
            guestAllowed: guestAllowed,
            guestReadOnly: effectiveReadOnly || vol.isDiskImage || vol.guestReadOnly,
            p2pAudience: vol.p2pAudience
        )
        await core.addVolume(serverVol, access: access)
        return vid
    }

    func startNativeFileSharing(
        interfaceName: String,
        useAppleTalk: Bool,
        useXPC: Bool,
        parsedTCPPort: UInt16,
        users: [AFPServerUser],
        net: UInt16,
        node: UInt8,
        name: String,
        allowEphemeralPort: Bool
    ) {
        var serverVolumes: [any AFPServerVolume] = []
        var volumeAccess: [UInt16: AFPVolumeAccess] = [:]
        var volMetaByID: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)] = [:]
        var assignedIDs: [UUID: UInt16] = [:]
        var nextVolID: UInt16 = 1
        for vol in volumes {
            let effectiveRO = effectiveReadOnly(for: vol)
            let createdVol: any AFPServerVolume
            do {
                createdVol = try AFPVolumeFactory.makeVolume(
                    from: vol,
                    volumeID: nextVolID,
                    forceReadOnly: effectiveRO,
                    remotePassword: vol.isRemoteAFP ? resolveProxyPassword(for: vol.id) : nil
                )
            } catch {
                errorMessage = PlatinumForm.friendlyError(error)
                return
            }
            serverVolumes.append(createdVol)
            volumeAccess[nextVolID] = access(for: vol)
            volMetaByID[nextVolID] = (vol.name, vol.p2pAudience, effectiveRO)
            assignedIDs[vol.id] = nextVolID
            nextVolID += 1
        }
        liveVolumeIDs = assignedIDs
        liveVolumeMeta.reset(volMetaByID)

        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        var config = AFPServerConfig.build(
            serverName: name,
            interface: interfaceName,
            localNode: node,
            network: net,
            enableAppleTalk: useAppleTalk,
            enableTCP: enableTCP,
            tcpHost: tcpHost,
            tcpPort: parsedTCPPort,
            enableBonjour: enableBonjour,
            enableSLP: enableSLP,
            slpPort: slpPort,
            machineType: machineType,
            allowGuest: allowGuest,
            users: users,
            allowChangePassword: allowChangePassword,
            minimumPasswordLength: minimumPasswordLength,
            disallowSamePassword: disallowSamePassword,
            loginMessage: loginMessage,
            volumeAccess: volumeAccess,
            volumeStateDirectory: AFPVolumeStateStore.defaultDirectory
        )
        if let mgr = p2pManagerProvider?() {
            let metaRegistry = liveVolumeMeta
            config.dynamicAccessResolver = mgr.makeAFPAccessResolver { vid in metaRegistry.lookup(volumeID: vid) }
            config.sessionOriginResolver = mgr.makeAFPSessionOriginResolver()
        }

        isStarting = true
        let ifaceLabel = useAppleTalk ? NetworkInterfaceDisplay.shortLabel(for: interfaceName) : "TCP/IP"
        statusMessage = "Starting \"\(name)\" on \(ifaceLabel)..."

        #if os(macOS)
        let ioFactory: (@Sendable () throws -> any AppleTalkDatagramIO)? = (useAppleTalk && useXPC)
            ? { @Sendable () throws -> any AppleTalkDatagramIO in XPCDDPDatagramIO() }
            : nil
        #else
        let ioFactory: (@Sendable () throws -> any AppleTalkDatagramIO)? = nil
        #endif

        runToken &+= 1
        let myToken = runToken
        let tcpEnabled = enableTCP
        serverTask = Task { @MainActor [weak self] in
            guard let self, self.runToken == myToken, !Task.isCancelled else { return }
            var createdCore: AFPServerCore?
            do {
                let core = try await AFPServerCore(config: config, volumes: serverVolumes, ioFactory: ioFactory)
                createdCore = core
                guard self.runToken == myToken, !Task.isCancelled else {
                    await core.stop()
                    return
                }
                await core.setSessionObserver { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.runToken == myToken, self.serverCore === core else { return }
                        let sessions = await core.sessions()
                        guard self.runToken == myToken, self.serverCore === core else { return }
                        self.connectedSessions = sessions
                        self.connectedClients = sessions.count
                    }
                }
                guard self.runToken == myToken, !Task.isCancelled else {
                    await core.stop()
                    return
                }
                self.serverCore = core
                self.onServerStateChanged?(core)
                self.startedAt = Date()
                self.boundInterface = interfaceName
                self.boundAddress = useAppleTalk ? "\(net).\(node).250" : "—"
                self.connectedSessions = []
                self.connectedClients = 0

                let statusWatcher = Task { @MainActor [weak self] in
                    await core.waitUntilListening()
                    guard let self, !Task.isCancelled, self.runToken == myToken, self.serverCore === core else { return }
                    let slp = await core.isSLPActive
                    let actualPort = tcpEnabled ? (await core.boundTCPPort ?? parsedTCPPort) : 0
                    guard !Task.isCancelled, self.runToken == myToken, self.serverCore === core else { return }
                    self.isStarting = false
                    self.isRunning = true
                    self.slpActive = slp
                    if tcpEnabled {
                        self.boundTCPPort = actualPort
                        let hostIP = DSINetworkAddressHelper.localIPv4Addresses().first ?? "127.0.0.1"
                        self.boundTCPAddress = actualPort == 548 ? hostIP : "\(hostIP):\(actualPort)"
                    } else {
                        self.boundTCPPort = 0
                        self.boundTCPAddress = ""
                    }
                    if tcpEnabled && useAppleTalk {
                        self.statusMessage = "Sharing \"\(name)\" on \(ifaceLabel) & TCP/IP (\(self.boundTCPAddress))"
                    } else if tcpEnabled {
                        self.statusMessage = "Sharing \"\(name)\" on TCP/IP (\(self.boundTCPAddress))"
                    } else {
                        self.statusMessage = "Sharing \"\(name)\" on \(ifaceLabel)"
                    }
                }

                try await core.start()
                statusWatcher.cancel()
            } catch is CancellationError {
                if let core = createdCore {
                    await core.stop()
                }
            } catch {
                if let core = createdCore {
                    await core.stop()
                }
                if self.runToken == myToken {
                    self.errorMessage = PlatinumForm.friendlyError(error)
                }
            }

            guard self.runToken == myToken else { return }
            self.serverCore = nil
            self.liveVolumeIDs.removeAll()
            self.liveVolumeMeta.reset([:])
            self.onServerStateChanged?(nil)
            self.isStarting = false
            self.isRunning = false
            self.startedAt = nil
            self.boundInterface = ""
            self.boundAddress = ""
            self.boundTCPAddress = ""
            self.boundTCPPort = 0
            self.slpActive = false
            self.connectedSessions = []
            self.connectedClients = 0
            if self.errorMessage.isEmpty {
                self.statusMessage = "AppleShare is off."
            } else {
                self.statusMessage = "AppleShare stopped."
            }
        }
    }
}


// MARK: - NBPBrowseService Native Backend

extension NBPBrowseService {
    func runInterfaceWorker(
        interface: String,
        accessMode: NetworkAccessMode,
        helperWorking: Bool,
        generation gen: UInt64
    ) async {
        let isVirtual = interface.hasPrefix("vmenet") || interface.lowercased().hasPrefix("udp://")
        let transport: NetworkTransport
        do {
            transport = try AppleTalkDatagramOpener.resolveTransport(interface: interface)
        } catch {
            setStatus(interface: interface, state: .failed(error.localizedDescription), generation: gen)
            return
        }

        let mode: RuntimeMode
        if case .etherTalk = transport {
            // Determine EtherTalk transport mode: Direct vs Helper XPC
            switch accessMode {
            case .direct:
                mode = .standalone
            case .helper:
                if !helperWorking {
                    setStatus(interface: interface, state: .needsHelper, generation: gen)
                    return
                }
                mode = .xpc
            case .automatic:
                #if os(macOS)
                if isVirtual {
                    mode = .standalone
                } else if helperWorking {
                    mode = .xpc
                } else {
                    // Physical en* requires BPF privilege on macOS; avoid surfacing raw EACCES
                    setStatus(interface: interface, state: .needsHelper, generation: gen)
                    return
                }
                #else
                mode = .standalone
                #endif
            }
        } else {
            // LToUDP / TashTalk / AURP never require AfterTalk Helper
            mode = .standalone
        }

        let io: any AppleTalkDatagramIO
        do {
            io = try AppleTalkDatagramOpener.make(
                transport: transport,
                mode: mode,
                replySocket: 0x20
            ).io
        } catch {
            setStatus(interface: interface, state: .failed(error.localizedDescription), generation: gen)
            return
        }
        var isOpen = false
        do {
            try await io.open(interface: interface, promiscuous: true)
            isOpen = true

            // Phase 2 startup: acquire provisional address, probe for A-ROUTER (ZIP GetNetInfo / RTMP),
            // re-acquire inside THIS-NET-RANGE if routed, and fetch the zone list.
            let (localAddress, zoneDiscovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: interface,
                io: io,
                replySocket: 0x20,
                fetchZoneList: true,
                probeTimeout: .milliseconds(350),
                queryTimeout: .milliseconds(900)
            )
            guard generation == gen else {
                await io.close()
                return
            }
            if let router = zoneDiscovery.router {
                registerDiscoveredRouter(
                    router,
                    myZone: zoneDiscovery.myZone,
                    zones: zoneDiscovery.zones,
                    for: interface,
                    generation: gen
                )
            }

            setStatus(interface: interface, state: .browsing, generation: gen)

            let replyAddr = AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)

            // Progressive backoff: 1s, 2s, 4s, then steady 10s
            let backoffSchedule: [TimeInterval] = [1.0, 2.0, 4.0, 10.0]
            var sendCount = 0
            var lastLookup = Date.distantPast
            var lastPublish = Date.distantPast
            var lastZoneVersion = zoneSelectionVersion
            var dirty = false

            while !Task.isCancelled && generation == gen {
                // Immediately re-query when the user selects a different zone in the Chooser
                if zoneSelectionVersion != lastZoneVersion {
                    lastZoneVersion = zoneSelectionVersion
                    sendCount = 0
                    lastLookup = Date.distantPast
                }

                let interval = backoffSchedule[min(sendCount, backoffSchedule.count - 1)]
                if Date().timeIntervalSince(lastLookup) >= interval {
                    let targetZone = selectedZone
                    if let router = routerByInterface[interface] {
                        let ifaceZones = zonesByInterface[interface] ?? []
                        let zoneMatchesInterface = targetZone == "*"
                            || ifaceZones.isEmpty
                            || ifaceZones.contains(where: { $0.caseInsensitiveCompare(targetZone) == .orderedSame })
                        if zoneMatchesInterface {
                            let effectiveZone = router.effectiveNBPZone(for: targetZone)
                            let brRq = NBPBuilder.broadcastRequestPacket(
                                object: "=",
                                type: "=",
                                zone: effectiveZone,
                                id: UInt8.random(in: 1...255),
                                address: replyAddr
                            )
                            let routerNIS = AppleTalkAddress(
                                network: router.address.network,
                                node: router.address.node,
                                socket: NBPConstants.nisSocket
                            )
                            try await io.sendDDP(
                                destination: routerNIS,
                                sourceSocket: 0x20,
                                protocolType: DDPConstants.protocolNBP,
                                payload: brRq
                            )
                        }
                    } else if targetZone == "*" || availableZones.isEmpty {
                        // Zoneless local link: broadcast NBP LkUp to all local nodes
                        let nbpRequest = NBPBuilder.lookupPacket(
                            object: "=",
                            type: "=",
                            zone: "*",
                            id: UInt8.random(in: 1...255),
                            address: replyAddr
                        )
                        try await io.sendDDP(
                            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                            sourceSocket: 0x20,
                            protocolType: DDPConstants.protocolNBP,
                            payload: nbpRequest
                        )
                        try await io.sendDDP(
                            destination: AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket),
                            sourceSocket: 0x20,
                            protocolType: DDPConstants.protocolNBP,
                            payload: nbpRequest
                        )
                    }
                    lastLookup = Date()
                    sendCount += 1
                }

                if let datagram = try await io.readDDP() {
                    if datagram.protocolType == DDPConstants.protocolNBP {
                        let tuples = NBPParser.parseLookupReply(datagram.payload)
                        if !tuples.isEmpty {
                            let now = Date()
                            let activeZone = selectedZone
                            for tuple in tuples {
                                // Per Inside AppleTalk Ch. 7: non-extended responders may echo "*"
                                // even when queried for a named zone.
                                let resolvedZone = (tuple.zone == "*" && activeZone != "*") ? activeZone : tuple.zone
                                let entity = DiscoveredServer(
                                    object: tuple.object,
                                    type: tuple.type,
                                    zone: resolvedZone,
                                    network: tuple.network,
                                    node: tuple.node,
                                    socket: tuple.socket,
                                    interface: interface,
                                    lastSeen: now,
                                    isUnavailable: false
                                )
                                entriesByInterface[interface, default: [:]][entity.id] = entity
                                dirty = true
                            }
                        }
                    } else if datagram.protocolType == RTMPConstants.dataProtocolType,
                              let rtmp = RTMPParser.parseData(datagram.payload) {
                        if let existing = routerByInterface[interface] {
                            // Inside AppleTalk Ch. 5 p. 5-20: verify cable range matches THIS-NET-RANGE
                            // and refresh the 50s router aging timer.
                            if rtmp.networkRange == existing.networkRange {
                                routerLastHeardByInterface[interface] = Date()
                                if existing.address != rtmp.routerAddress {
                                    let rotated = AppleTalkRouterInfo(
                                        address: rtmp.routerAddress,
                                        networkRange: existing.networkRange,
                                        isExtended: existing.isExtended,
                                        defaultZone: existing.defaultZone,
                                        multicastAddress: existing.multicastAddress,
                                        onlyOneZone: existing.onlyOneZone,
                                        useBroadcast: existing.useBroadcast
                                    )
                                    routerByInterface[interface] = rotated
                                    if let routerConfigurable = io as? any AppleTalkRouterConfigurable {
                                        await routerConfigurable.setRouter(rotated)
                                    }
                                }
                            }
                        } else {
                            // Passively detected a router from its periodic 10s RTMP Data broadcast
                            let detected = AppleTalkRouterInfo(
                                address: rtmp.routerAddress,
                                networkRange: rtmp.networkRange,
                                isExtended: rtmp.isExtended
                            )
                            if let routerConfigurable = io as? any AppleTalkRouterConfigurable {
                                await routerConfigurable.setRouter(detected)
                            }
                            let fetched = await AppleTalkZoneDiscovery.fetchZones(
                                from: detected,
                                io: io,
                                replySocket: 0x20,
                                timeout: .milliseconds(900)
                            )
                            if let finalRouter = fetched.router {
                                if let routerConfigurable = io as? any AppleTalkRouterConfigurable {
                                    await routerConfigurable.setRouter(finalRouter)
                                }
                                registerDiscoveredRouter(
                                    finalRouter,
                                    myZone: fetched.myZone,
                                    zones: fetched.zones,
                                    for: interface,
                                    generation: gen
                                )
                                sendCount = 0
                                lastLookup = Date.distantPast
                            }
                        }
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(15))
                }

                let now = Date()
                // Inside AppleTalk Ch. 5 p. 5-20 & Ch. 8 p. 8-10: age out A-ROUTER & zones after 50s without RTMP.
                if let lastHeard = routerLastHeardByInterface[interface],
                   now.timeIntervalSince(lastHeard) >= RTMPConstants.agingTimeout {
                    routerByInterface.removeValue(forKey: interface)
                    routerLastHeardByInterface.removeValue(forKey: interface)
                    zonesByInterface.removeValue(forKey: interface)
                    myZoneByInterface.removeValue(forKey: interface)
                    if let routerConfigurable = io as? any AppleTalkRouterConfigurable {
                        await routerConfigurable.setRouter(nil)
                    }
                    recomputeZones()
                    sendCount = 0
                    lastLookup = Date.distantPast
                }
                if now.timeIntervalSince(lastPublish) >= 0.5 {
                    let expired = pruneStaleEntries(for: interface, now: now)
                    if dirty || expired {
                        recomputePublished()
                        dirty = false
                    }
                    lastPublish = now
                }
            }
        } catch is CancellationError {
            // Normal stop
        } catch {
            if generation == gen {
                let msg = error.localizedDescription
                let lowered = msg.lowercased()
                if lowered.contains("permission") || lowered.contains("eperm") || lowered.contains("eacces") || lowered.contains("operation not permitted") {
                    setStatus(interface: interface, state: .needsHelper, generation: gen)
                } else {
                    setStatus(interface: interface, state: .failed(msg), generation: gen)
                }
            }
        }

        if isOpen {
            await io.close()
        }
    }
}

#endif
