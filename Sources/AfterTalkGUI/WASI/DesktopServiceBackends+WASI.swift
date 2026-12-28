// DesktopServiceBackends+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly implementations of desktop transport factories and local
// host daemon lifecycle hooks backed by AfterTalk's virtual EtherTalk Phase 2
// NIC (`WASIVirtualEnvironment.node`) and the in-browser userspace TCP/IP router
// (`VirtualTCPIPRouter` at `10.0.2.1/24` via `WASIVNetBridge`).
//
// Isolating all browser/WASI wiring inside `Sources/AfterTalkGUI/WASI/` keeps
// every shared `Services/*.swift` class 100% free of `#if os(WASI)` guards.

#if os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import ARAPServer
import AfterTalkClient
import AppleNetworkAssistant
import AppleScriptEngine
import AppleTalkCore
import AppleTalkRouter
import MacIPGateway
import PAPProtocol
import PPCToolbox
import RetroProxy
import Shared
import TimbuktuProtocol
import TimeServer
import Utilities

// MARK: - PlatformBridge Transport Helpers (WASI)

extension PlatformBridge {
    nonisolated static func evaluateTCPServerUAMCompatibility(
        supportedUAMs: [String]
    ) -> (compatible: Bool, reason: String?) {
        _ = supportedUAMs
        return (true, nil)
    }

    nonisolated static func makeOptionalAppleTalkDatagramIO(
        interface: String,
        replySocket: UInt8,
        useXPC: Bool
    ) -> (any AppleTalkDatagramIO)? {
        _ = useXPC
        if interface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(interface) {
            return AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort,
                link: WASIAURPUDPWireLink(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                )
            )
        }
        return WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: replySocket)
    }

    nonisolated static func makeAppleTalkToolDatagramIO(
        spec: AppleTalkToolTransportSpec,
        socket: UInt8,
        preferredNode: UInt8? = nil
    ) -> any AppleTalkDatagramIO {
        _ = preferredNode
        if case .aurp(let peerHost, let peerPort, let localPort) = spec {
            return AURPTunnelService(
                peerHost: peerHost,
                peerPort: peerPort,
                localPort: localPort,
                link: WASIAURPUDPWireLink(
                    peerHost: peerHost,
                    peerPort: peerPort,
                    localPort: localPort
                )
            )
        }
        return WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: socket)
    }

    /// Builds WASI-compatible router ports when `AppleTalkRouter` starts in the browser,
    /// bridging `wasm0` onto `WASIVirtualEnvironment` and `aurp://` ports onto `WASIAURPUDPWireLink`.
    nonisolated static func makeCustomRouterPorts(
        for configs: [RouterPortConfig]
    ) -> [any RouterPort]? {
        var built: [any RouterPort] = []
        for cfg in configs {
            switch cfg.kind {
            case .etherTalk:
                let tapDevice = QueuedFrameDevice(capacity: 512) { frame in
                    WASIVirtualEnvironment.transmitFromRouterTap(frame)
                }
                WASIVirtualEnvironment.routerFrameTap = tapDevice
                let routerMAC: [UInt8] = [0x02, 0xAF, 0x7A, 0x00, 0x00, 0x03]
                built.append(EtherTalkRouterPort(
                    config: cfg,
                    device: tapDevice,
                    mac: routerMAC,
                    probeCount: 3,
                    probeInterval: .milliseconds(15),
                    aarpTimeout: .milliseconds(120)
                ))
            case .aurp:
                let parsed = AURPConstants.parseSpec(cfg.interface)
                let link = WASIAURPUDPWireLink(
                    peerHost: parsed?.peerHost ?? cfg.interface,
                    peerPort: parsed?.peerPort ?? AURPConstants.defaultPort,
                    localPort: cfg.localPort
                )
                built.append(AURPRouterPort(config: cfg, link: link, passiveOnly: cfg.passiveOnly))
            case .ltoUDP, .tashTalk, .p2p, .arap:
                break
            }
        }
        return built
    }

    /// Opens an AURP exterior-router tunnel over `WASIAURPUDPWireLink` and returns its
    /// `AppleTalkDatagramIO` + acquired local address.
    private nonisolated static func openWASIAURPDatagramIO(
        specString: String,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        guard let parsed = AURPConstants.parseSpec(specString) else {
            throw AURPError.resolutionFailed(specString)
        }
        try WASINetworkAddressGuard.validate(parsed.peerHost)
        let tunnel = AURPTunnelService(
            peerHost: parsed.peerHost,
            peerPort: parsed.peerPort,
            localPort: parsed.localPort,
            link: WASIAURPUDPWireLink(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort
            )
        )
        try await tunnel.open(interface: specString, promiscuous: true)
        let acquired = await tunnel.acquiredLocalAddress()
            ?? AppleTalkAddress(network: AURPConstants.defaultLocalNetwork, node: AURPConstants.defaultLocalNode, socket: replySocket)
        let effectiveSocket = acquired.socket != 0 ? acquired.socket : replySocket
        return (tunnel, AppleTalkAddress(network: acquired.network, node: acquired.node, socket: effectiveSocket))
    }

    /// Opens a live multiplexed DDP socket on `WASIVirtualEnvironment.node` (`wasm0`), ensuring
    /// the virtual EtherTalk Phase 2 node has completed AARP address acquisition and returning
    /// the dynamically bound socket address (honoring `replySocket == 0` dynamic allocation).
    private nonisolated static func openWASINodeDatagramIO(
        interface: String,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        let nodeAddr = try await WASIVirtualEnvironment.node.start()
        let preferred: UInt8? = replySocket == 0 ? nil : replySocket
        let io = WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: preferred)
        try await io.open(interface: interface, promiscuous: true)
        let localAddr: AppleTalkAddress
        if let selfAddr = io as? any AppleTalkSelfAddressingIO,
           let acquired = await selfAddr.acquiredLocalAddress() {
            let effectiveSocket = acquired.socket != 0 ? acquired.socket : replySocket
            localAddr = AppleTalkAddress(
                network: acquired.network,
                node: acquired.node,
                socket: effectiveSocket
            )
        } else {
            localAddr = AppleTalkAddress(
                network: nodeAddr.network,
                node: nodeAddr.node,
                socket: replySocket
            )
        }
        return (io, localAddr)
    }

    nonisolated static func openRemoteAppleScriptDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        _ = useXPC
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix(AURPConstants.interfacePrefix) {
            return try await openWASIAURPDatagramIO(specString: trimmed, replySocket: replySocket)
        }
        let effective = (trimmed.isEmpty || trimmed == "(none)") ? "wasm0" : trimmed
        guard effective == "wasm0" else {
            throw AppleScriptError.transportError(
                message: "Remote AppleScript over \(effective) requires the native desktop app; AppleTalk (wasm0), AURP, and eppc:// targets work directly in the browser."
            )
        }
        return try await openWASINodeDatagramIO(interface: effective, replySocket: replySocket)
    }

    nonisolated static func openEPPCByteStream(
        host: String,
        port: UInt16
    ) async throws -> any EPPCByteStream {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw PPCError.protocolError(reason)
        }
        return try await WASIEPPCByteStream.connect(host: host, port: port, timeout: .seconds(5))
    }

    nonisolated static func loadLocalANACopyItem(
        fromLocalPath path: String,
        unwrapArchives: Bool
    ) async throws -> ANACopyItem {
        _ = (path, unwrapArchives)
        throw ANAClientError.sessionClosed
    }

    /// Discovers Apple Network Assistant / ARD 1.x workstations over virtual UDP port `3283`
    /// (`10.0.2.255:3283`) on the in-browser virtual TCP/IP LAN using authentic `0x15` → `0x06`
    /// NetCommander probes (`ARD Agent` `Handler_0x15 @ 0x0003a0f4`).
    nonisolated static func discoverANAUDPClients(timeout: Duration) async -> [ANAClientEndpoint]? {
        let sock: WASIVNetUDPSocket
        if let staticSock = try? WASIVNetUDPSocket.open(port: ANAConstants.udpPort) {
            sock = staticSock
        } else if let ephemeral = try? WASIVNetUDPSocket.open(port: 0) {
            sock = ephemeral
        } else {
            return nil
        }
        defer { sock.close() }

        let probe = ANADatagram(
            handlerID: ANAOpcodes.discoveryProbe,
            payload: ANAWireCodec.encodeDiscoveryProbe(immediate: true)
        )
        guard let wire = try? ANAWireCodec.encodeDatagram(
            probe,
            maxPayloadSize: ANAConstants.maxUDPPayloadSize
        ) else {
            return nil
        }
        sock.send(to: "10.0.2.255", port: ANAConstants.udpPort, data: wire)

        let deadline = ContinuousClock.now + timeout

        return await withTaskGroup(of: [ANAClientEndpoint]?.self) { group in
            group.addTask {
                var resultsByKey: [String: ANAClientEndpoint] = [:]
                for await dg in sock.incoming {
                    guard ContinuousClock.now < deadline else { break }
                    guard !dg.sourceHost.isEmpty else { continue }
                    guard let parsed = try? ANAWireCodec.decodeDatagram(dg.data) else { continue }

                    let replyPayload: Data?
                    if parsed.handlerID == ANAOpcodes.discoveryReply {
                        replyPayload = parsed.payload
                    } else if parsed.handlerID == ANAOpcodes.rpcReply,
                              let rpc = try? ANAWireCodec.decodeRPCReply(parsed.payload),
                              rpc.echoedOpcode == ANAOpcodes.discoveryProbe {
                        replyPayload = rpc.body
                    } else {
                        replyPayload = nil
                    }

                    let srcPort = dg.sourcePort == 0 ? ANAConstants.udpPort : dg.sourcePort
                    let displayName: String
                    if let body = replyPayload,
                       let disc = try? ANAWireCodec.decodeDiscoveryReply(body),
                       !disc.computerName.isEmpty {
                        displayName = disc.computerName
                    } else if replyPayload != nil {
                        displayName = dg.sourceHost
                    } else {
                        continue
                    }

                    let key = "\(dg.sourceHost):\(srcPort)"
                    resultsByKey[key] = ANAClientEndpoint(
                        name: displayName,
                        host: dg.sourceHost,
                        port: srcPort
                    )
                }
                return resultsByKey.values.sorted { $0.name.lowercased() < $1.name.lowercased() }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                sock.close()
                return nil
            }
            var collected: [ANAClientEndpoint] = []
            for await batch in group {
                if let batch { collected = batch }
            }
            return collected
        }
    }

    /// Polls an ANA UDP client's `0x14` → `0x01` (226 B) workstation status on `host:port`
    /// over `WASIANAUDPTransport` (`ARD Agent` `Handler_0x14 @ 0x00009f88`).
    nonisolated static func pollANAUDPStatus(
        host: String,
        port: UInt16,
        timeout: Duration
    ) async -> ANAWorkstationStatus? {
        guard WASINetworkAddressGuard.rejectionMessage(for: host) == nil else {
            return nil
        }
        guard let transport = try? WASIANAUDPTransport(remoteHost: host, remotePort: port) else {
            return nil
        }
        defer { Task { await transport.close() } }
        return try? await ANAClient.pollStatus(over: transport, timeout: timeout)
    }

    /// Connects and authenticates to an ANA 4.0 / ARD 1.0–1.2 workstation over virtual UDP
    /// port `3283` (`10.0.2.0/24` guests or Wisp UDP) using ``WASIANAUDPTransport``.
    nonisolated static func connectANAUDP(
        host: String,
        port: UInt16,
        name: String,
        username: String,
        password: String,
        adminName: String,
        requestTimeout: Duration
    ) async throws -> ANASession {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw ANAClientError.transportError(reason)
        }
        let transport = try WASIANAUDPTransport(remoteHost: host, remotePort: port)
        let endpoint = ANAClientEndpoint(name: name.isEmpty ? host : name, host: host, port: port)
        return try await ANAClient.connect(
            to: endpoint,
            over: transport,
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
        _ = useHelper
        if interface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(interface) {
            if let reason = WASINetworkAddressGuard.rejectionMessage(for: parsed.peerHost) {
                throw ANAClientError.transportError(reason)
            }
            let spec = AURPConstants.interfaceString(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort
            )
            let tunnel = AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort,
                link: WASIAURPUDPWireLink(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                )
            )
            return (tunnel, spec, spec)
        }
        let effective = interface.isEmpty ? "wasm0" : interface
        guard effective == "wasm0" else {
            throw ANAClientError.transportError("Desktop app required for \(effective).")
        }
        return (WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: localSocket), effective, effective)
    }

    /// Lists Program Linking (`eppc://`) ports on `host:port` over virtual TCP (`TCP 3031`)
    /// using the verified ``EPPCClient`` (`'PPCT'` 12-byte handshake, COBS-ZPE + 20-byte trailer,
    /// two-message `'LPRT'` / `'LRSP'`).
    nonisolated static func listEPPCPorts(host: String, port: UInt16) async throws -> [PortInfoRec] {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw PPCError.protocolError(reason)
        }
        let stream = try await WASIEPPCByteStream.connect(host: host, port: port)
        let client = try await EPPCClient.connect(stream: stream)
        defer { Task { await client.close() } }
        return try await client.listPorts()
    }

    /// Fetches live `'aete'` scripting dictionaries from a remote `eppc://` application over
    /// virtual TCP (`TCP 3031`) using ``EPPCClient``.
    nonisolated static func fetchEPPCAETEDictionaries(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth
    ) async throws -> [AETEDictionary] {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw PPCError.protocolError(reason)
        }
        let stream = try await WASIEPPCByteStream.connect(host: host, port: port)
        let client = try await EPPCClient.connect(stream: stream)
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

    /// Executes an authenticated Mac OS 9 `eppc://` AppleEvent over virtual TCP (`TCP 3031`)
    /// using ``EPPCClient`` (12-byte `'PPCT'` handshake, PBKDF2-DES auth, chained 16-byte-inner
    /// HMAC-SHA1 COBS-ZPE framing, and `'timo'` reply gating).
    nonisolated static func sendEPPCAppleEvent(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth,
        event: PPCToolbox.AppleEvent
    ) async throws -> PPCToolbox.AppleEvent? {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw PPCError.protocolError(reason)
        }
        let stream = try await WASIEPPCByteStream.connect(host: host, port: port)
        let client = try await EPPCClient.connect(stream: stream)
        defer { Task { await client.close() } }
        try await client.startSession(targetPort: targetPort, auth: auth)
        return try await client.sendAppleEvent(event, expectReply: true)
    }

    nonisolated static func openPPCDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (any AppleTalkDatagramIO, AppleTalkAddress) {
        _ = useXPC
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix(AURPConstants.interfacePrefix) {
            return try await openWASIAURPDatagramIO(specString: trimmed, replySocket: replySocket)
        }
        let effective = (trimmed.isEmpty || trimmed == "(none)") ? "wasm0" : trimmed
        guard effective == "wasm0" else {
            throw PPCError.protocolError("Program Linking over \(effective) requires the native desktop app.")
        }
        let opened = try await openWASINodeDatagramIO(interface: effective, replySocket: replySocket)
        return (opened.io, opened.localAddress)
    }

    nonisolated static func discoverTimbuktuAppleTalkHosts(
        interfaces: [String],
        zone: String
    ) async -> [TimbuktuEndpoint] {
        guard interfaces.isEmpty || interfaces.contains("wasm0") else {
            return []
        }
        let targetZone = zone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : zone
        do {
            _ = try await WASIVirtualEnvironment.node.start()
            return try await TimbuktuClient.discoverHosts(
                on: WASIVirtualEnvironment.node,
                zone: targetZone,
                interface: "wasm0",
                timeout: .seconds(1)
            )
        } catch {
            return []
        }
    }

    nonisolated static func makeTimbuktuTransportProvider(
        for endpoint: TimbuktuEndpoint
    ) async throws -> (any TimbuktuTransportProvider, @Sendable () async -> Void) {
        switch endpoint.address {
        case .ip(let host, let port):
            if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
                throw NSError(
                    domain: "TimbuktuService",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: reason]
                )
            }
            return (WASITimbuktuTCPTransportProvider(host: host, udpPort: port), {})
        case .appleTalk(let addr):
            let iface = endpoint.interface.isEmpty ? "wasm0" : endpoint.interface
            if iface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
               let parsed = AURPConstants.parseSpec(iface) {
                if let reason = WASINetworkAddressGuard.rejectionMessage(for: parsed.peerHost) {
                    throw NSError(
                        domain: "TimbuktuService",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: reason]
                    )
                }
                let tunnel = AURPTunnelService(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort,
                    link: WASIAURPUDPWireLink(
                        peerHost: parsed.peerHost,
                        peerPort: parsed.peerPort,
                        localPort: parsed.localPort
                    )
                )
                try await tunnel.open(interface: iface, promiscuous: true)
                let provider = TimbuktuAppleTalkIOTransportProvider(
                    io: tunnel,
                    localSocket: 0x9C,
                    hostAddress: addr
                )
                return (provider, { await tunnel.close() })
            }
            guard iface == "wasm0" else {
                throw NSError(
                    domain: "TimbuktuService",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Timbuktu on \(iface) requires the native desktop app."]
                )
            }
            _ = try await WASIVirtualEnvironment.node.start()
            let provider = TimbuktuAppleTalkTransportProvider(
                node: WASIVirtualEnvironment.node,
                hostAddress: addr
            )
            // Keep the shared virtual EtherTalk Phase 2 node alive across sessions;
            // `TimbuktuAppleTalkTransportProvider` owns and closes its per-call sockets.
            return (provider, {})
        }
    }
}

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

// MARK: - ARAPSharingService WASI Backend (WebSerial)

private final class ARAPWASIState {
    var server: WASIARAPServer?
}

extension ARAPSharingService {
    private var wasiState: ARAPWASIState {
        if let existing = platformRuntime as? ARAPWASIState { return existing }
        let created = ARAPWASIState()
        platformRuntime = created
        return created
    }

    private var wasiServer: WASIARAPServer? {
        get { wasiState.server }
        set { wasiState.server = newValue }
    }

    func start(attachedRouter: AppleTalkRouter? = nil, allowEphemeralPort: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let mode = selectedProtocolMode
        if mode == .ppp {
            errorMessage = WASIWebSerialError.pppUnsupportedInBrowser.localizedDescription
            return
        }
        guard enableSerial || enableTCP else {
            errorMessage = "Enable Async Serial / Modem Port and/or TCP Listener before starting."
            return
        }
        if enableSerial && !WASIWebSerialBridge.isSupported {
            errorMessage = WASIWebSerialBridge.unsupportedBrowserMessage
            statusMessage = "Dial-In Server is off."
            appendLog(
                event: "Error",
                clientLabel: "WebSerial",
                detail: WASIWebSerialBridge.unsupportedBrowserMessage,
                isError: true
            )
            return
        }

        var effectiveTCPPort: UInt16? = nil
        if enableTCP {
            if let port = parsedTCPPort {
                effectiveTCPPort = port
            } else if allowEphemeralPort && tcpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                effectiveTCPPort = ARAPServerConfiguration.Defaults.tcpPort
            } else {
                errorMessage = "Enter a valid TCP port (1–65535)."
                return
            }
        }

        guard let net = parsedNetwork else {
            errorMessage = "Enter a valid AppleTalk network number (1–65279)."
            return
        }

        let trimmedUser = registeredUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        var accounts: [ARAPUserAccount] = trimmedUser.isEmpty
            ? []
            : [ARAPUserAccount(username: trimmedUser, password: registeredPassword)]
        accounts.append(contentsOf: additionalUsers)
        guard allowGuest || !accounts.isEmpty else {
            errorMessage = "Enable Guest access or specify a registered user account."
            return
        }

        let effectiveSerialPath: String?
        if enableSerial {
            let trimmed = serialDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
            effectiveSerialPath = trimmed.isEmpty ? WASIWebSerialBridge.virtualPortPath : trimmed
        } else {
            effectiveSerialPath = nil
        }
        let resolvedModemMode: ATModemMode = modemModeOverride
            ?? (physicalModemAnswer ? .physicalModemAnswer : .nullModemEmulator)

        let serverCfg: ARAPServerConfiguration
        do {
            serverCfg = try ARAPServerConfiguration.build(
                protocolMode: mode,
                serialDevicePath: effectiveSerialPath,
                serialBaudRate: selectedBaudRate,
                serialHardwareFlowControl: hardwareFlowControl,
                tcpBindHost: "10.0.2.1",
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
                pppEnableICMPProxy: pppEnableICMPProxy
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        persistConfig()
        isStarting = true
        statusMessage = enableSerial
            ? "Waiting for WebSerial port selection..."
            : "Starting Dial-In TCP listener on 10.0.2.1:\(effectiveTCPPort ?? ARAPServerConfiguration.Defaults.tcpPort)..."
        let transportLabel = enableTCP && !enableSerial ? "Virtual TCP" : "WebSerial"

        let server = WASIARAPServer(
            configuration: serverCfg,
            router: attachedRouter,
            onUpdate: { [weak self] snap in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning else { return }
                    self.applySnapshot(snap)
                }
            },
            onPortClosed: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.wasiServer = nil
                    self.isStarting = false
                    self.isRunning = false
                    self.snapshot = .stopped
                    self.statusMessage = "Dial-In Server is off."
                    self.appendLog(
                        event: "Stopped",
                        clientLabel: transportLabel,
                        detail: "Dial-In transport closed."
                    )
                }
            }
        )
        self.wasiServer = server

        serviceTask = Task { @MainActor [weak self] in
            do {
                try await server.start()
                let snap = await server.snapshot()
                guard let self, self.wasiServer === server else {
                    await server.stop()
                    return
                }
                self.isStarting = false
                self.isRunning = true
                self.applySnapshot(snap)
                self.appendLog(
                    event: "Started",
                    clientLabel: transportLabel,
                    detail: self.statusMessage
                )
            } catch is CancellationError {
                await server.stop()
            } catch {
                guard let self, self.wasiServer === server else { return }
                self.isStarting = false
                self.isRunning = false
                self.wasiServer = nil
                self.snapshot = .stopped
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Dial-In Server is off."
                self.appendLog(
                    event: "Error",
                    clientLabel: transportLabel,
                    detail: error.localizedDescription,
                    isError: true
                )
            }
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        let wasRunning = isRunning || isStarting
        serviceTask?.cancel()
        serviceTask = nil
        let running = wasiServer
        wasiServer = nil
        isStarting = false
        isRunning = false
        snapshot = .stopped
        lastClientPhases.removeAll()
        lastClientLabels.removeAll()
        selectedClientIndex = -1
        statusMessage = "Dial-In Server is off."
        if wasRunning {
            appendLog(event: "Stopped", clientLabel: "WebSerial", detail: "Dial-In Server stopped.")
        }
        if let running {
            Task { await running.stop() }
        }
    }

    func disconnectClient(id: String, message: String = "Disconnected by administrator.") async -> Bool {
        guard let running = wasiServer else { return false }
        return await running.disconnectClient(id: id, message: message)
    }
}

// MARK: - TimeServerService WASI Backend (TimeLord DDP + SNTP Virtual UDP :123)

private final class WASITimeServerRuntime {
    var sntpSocket: WASIVNetUDPSocket?
    var sntpTask: Task<Void, Never>?
    var sntpRecentSyncs: [UnifiedTimeSyncRow] = []
    var nextSNTPRecordID: UInt64 = 1
}

extension TimeServerService {
    /// Starts the genuine AppleTalk ATP `TimeLordServer` (`<name>:TimeLord@<zone>`) on
    /// `WASIVirtualEnvironment.node` (`wasm0`) AND (when enabled) the RFC 4330 SNTP/NTP
    /// UDP responder on `10.0.2.1:<port>` via `WASIVNetUDPSocket`
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 7 & Ch. 9; RFC 4330).
    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        _ = useXPC
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        timeLordWarning = ""
        sntpWarning = ""

        guard enableTimeLord || enableSNTP else {
            errorMessage = "Enable TimeLord over AppleTalk or SNTP over virtual UDP to start Network Time Server."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let effectiveInterface: String
        if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            effectiveInterface = selectedInterface
        } else if let first = validInterfaces.first {
            effectiveInterface = first
            selectedInterface = first
        } else {
            effectiveInterface = "wasm0"
            selectedInterface = "wasm0"
        }

        if enableTimeLord && effectiveInterface != "wasm0" {
            errorMessage = "Network Time Server on \(effectiveInterface) requires the native desktop app."
            return
        }

        let requestedSNTPPort = parsedSNTPPort ?? TimeServerServiceConfiguration.Defaults.sntpPort
        let serviceConfig = TimeServerServiceConfiguration(
            enableTimeLord: enableTimeLord,
            enableSNTP: enableSNTP,
            serverName: serverName,
            zone: zone,
            timeZoneMode: timeZoneMode,
            socket: timeLordSocket,
            sntpHost: sntpHost,
            sntpPort: requestedSNTPPort,
            sntpStratum: sntpStratum
        )
        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        isStarting = true
        statusMessage = "Starting Network Time Server..."

        let tlConfig = serviceConfig.buildTimeLordConfiguration()
        let wantsTimeLord = enableTimeLord
        let wantsSNTP = enableSNTP
        let runtime = WASITimeServerRuntime()
        platformRuntime = runtime

        serviceTask = Task { @MainActor [weak self] in
            guard let self else { return }

            var activeTimeLord: TimeLordServer?
            if wantsTimeLord {
                do {
                    _ = try await WASIVirtualEnvironment.node.start()
                    let server = TimeLordServer(
                        node: WASIVirtualEnvironment.node,
                        configuration: tlConfig
                    )
                    let bound = try await server.start()
                    guard !Task.isCancelled else {
                        await server.stop()
                        return
                    }
                    activeTimeLord = server
                    self.timeLordServer = server
                    self.timeLordRunning = true
                    self.timeLordInterface = effectiveInterface
                    self.timeLordAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                    WASIVirtualEnvironment.shared.triggerNBPRefresh()
                } catch {
                    self.timeLordWarning = PlatinumForm.friendlyError(error)
                }
            }

            if wantsSNTP {
                do {
                    let udpSock = try WASIVNetUDPSocket.open(port: requestedSNTPPort)
                    runtime.sntpSocket = udpSock
                    self.sntpRunning = true
                    self.sntpBoundPort = requestedSNTPPort
                    runtime.sntpTask = Task { [weak self] in
                        for await dg in udpSock.incoming {
                            guard let req = SNTPPacket.parse(dg.data) else { continue }
                            let now = Date()
                            guard let reply = SNTPPacket.makeServerReply(
                                to: req,
                                receiveTime: now,
                                transmitTime: now
                            ) else { continue }
                            udpSock.send(to: dg.sourceHost, port: dg.sourcePort, data: reply.encode())
                            await MainActor.run { [weak self] in
                                guard let self else { return }
                                self.sntpRequests &+= 1
                                let recID = runtime.nextSNTPRecordID
                                runtime.nextSNTPRecordID &+= 1
                                let row = UnifiedTimeSyncRow(
                                    id: "sntp-\(recID)",
                                    protocolLabel: "SNTP",
                                    clientLabel: dg.sourceHost.isEmpty ? "10.0.2.x" : dg.sourceHost,
                                    detailLabel: "NTPv\(req.version) · UDP",
                                    timestamp: now
                                )
                                runtime.sntpRecentSyncs.insert(row, at: 0)
                                if runtime.sntpRecentSyncs.count > 50 {
                                    runtime.sntpRecentSyncs.removeLast(runtime.sntpRecentSyncs.count - 50)
                                }
                                self.mergeRecentSyncs(timeLord: nil, sntpRows: runtime.sntpRecentSyncs)
                            }
                        }
                    }
                } catch {
                    self.sntpWarning = PlatinumForm.friendlyError(error)
                }
            }

            guard activeTimeLord != nil || runtime.sntpSocket != nil else {
                self.isStarting = false
                self.isRunning = false
                self.errorMessage = !self.timeLordWarning.isEmpty ? self.timeLordWarning : self.sntpWarning
                self.statusMessage = "Network Time Server stopped."
                return
            }

            self.isStarting = false
            self.isRunning = true
            self.updateStatusSummary()

            while !Task.isCancelled && self.isRunning {
                if let server = activeTimeLord {
                    guard self.timeLordServer === server else { break }
                    let snap = await server.snapshot()
                    guard self.timeLordServer === server else { break }
                    self.applyTimeLordSnapshot(snap, sntpRows: runtime.sntpRecentSyncs)
                }
                try? await Task.sleep(for: .milliseconds(500))
            }

            runtime.sntpTask?.cancel()
            runtime.sntpSocket?.close()
            if let server = activeTimeLord {
                await server.stop()
                if self.timeLordServer === server {
                    self.timeLordServer = nil
                }
            }
            if self.platformRuntime === runtime {
                self.platformRuntime = nil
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
                WASIVirtualEnvironment.shared.triggerNBPRefresh()
            }
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || timeLordServer != nil || platformRuntime != nil else {
            statusMessage = "Network Time Server is off."
            return
        }
        statusMessage = "Stopping Network Time Server..."
        isRunning = false
        isStarting = false
        serviceTask?.cancel()
        serviceTask = nil

        let runtime = platformRuntime as? WASITimeServerRuntime
        platformRuntime = nil
        runtime?.sntpTask?.cancel()
        runtime?.sntpSocket?.close()

        let tl = timeLordServer
        timeLordServer = nil
        if let tl {
            Task {
                await tl.stop()
                await MainActor.run {
                    WASIVirtualEnvironment.shared.triggerNBPRefresh()
                }
            }
        }

        timeLordRunning = false
        timeLordAddress = ""
        timeLordInterface = ""
        sntpRunning = false
        sntpBoundPort = nil
        timeLordRequests = 0
        sntpRequests = 0
        recentSyncs = []
        errorMessage = ""
        statusMessage = "Network Time Server is off."
    }

    private func applyTimeLordSnapshot(_ timeLord: TimeLordServerSnapshot, sntpRows: [UnifiedTimeSyncRow]) {
        timeLordRequests = timeLord.requestsServed
        mergeRecentSyncs(timeLord: timeLord, sntpRows: sntpRows)
    }

    private func mergeRecentSyncs(timeLord: TimeLordServerSnapshot?, sntpRows: [UnifiedTimeSyncRow]) {
        var rows: [UnifiedTimeSyncRow] = []
        if let timeLord {
            for rec in timeLord.recentSyncs {
                let client = rec.clientName.map { "\($0) (\(rec.clientAddress))" } ?? rec.clientAddress
                let detail = rec.context.map { "ATP · \($0.rawValue)" } ?? "ATP · \(timeLord.timeZoneMode.displayName)"
                rows.append(UnifiedTimeSyncRow(
                    id: "tl-\(rec.id)",
                    protocolLabel: "TimeLord",
                    clientLabel: client,
                    detailLabel: detail,
                    timestamp: rec.timestamp
                ))
            }
        } else {
            rows.append(contentsOf: recentSyncs.filter { $0.protocolLabel == "TimeLord" })
        }
        rows.append(contentsOf: sntpRows)
        rows.sort { $0.timestamp > $1.timestamp }
        if rows.count > 50 {
            rows.removeLast(rows.count - 50)
        }
        recentSyncs = rows
    }
}

// MARK: - PrintSharingService WASI Backend

private final class WASIPrintSharingRuntime {
    var lprServer: WASILPRServer?
}

extension PrintSharingService {
    private var wasiRuntime: WASIPrintSharingRuntime {
        if let existing = platformRuntime as? WASIPrintSharingRuntime { return existing }
        let created = WASIPrintSharingRuntime()
        platformRuntime = created
        return created
    }
    /// Sanitizes a PostScript `%%Title:` or fallback job name into a clean `.pdf` download filename.
    ///
    /// Strips control characters and path separators, collapses whitespace, and always guarantees
    /// a `.pdf` suffix (never `.ps`).
    private nonisolated static func makeSafePDFFilename(title: String?, printerName: String) -> String {
        let raw = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var stem = raw.isEmpty ? printerName : raw
        if stem.lowercased().hasSuffix(".pdf") {
            stem = String(stem.dropLast(4))
        } else if stem.lowercased().hasSuffix(".ps") {
            stem = String(stem.dropLast(3))
        }
        let forbidden: Set<Character> = ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"]
        var cleaned = ""
        var prevUnderscore = false
        for scalar in stem.unicodeScalars {
            let ch = Character(scalar)
            if scalar.value < 0x20 || scalar.value == 0x7F || forbidden.contains(ch) {
                if !prevUnderscore && !cleaned.isEmpty {
                    cleaned.append("_")
                    prevUnderscore = true
                }
            } else if ch.isWhitespace {
                if !prevUnderscore && !cleaned.isEmpty {
                    cleaned.append(" ")
                    prevUnderscore = true
                }
            } else {
                cleaned.append(ch)
                prevUnderscore = false
            }
        }
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " ._"))
        let base = trimmed.isEmpty ? "AfterTalk_Print_Job" : String(trimmed.prefix(80))
        return "\(base).pdf"
    }

    /// Escapes a string as a JSON literal for the browser print-job metadata bridge.
    private nonisolated static func jsonEscape(_ value: String) -> String {
        var out = "\""
        for ch in value {
            switch ch {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if let scalar = ch.unicodeScalars.first, scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.append(ch)
                }
            }
        }
        out += "\""
        return out
    }

    /// Starts real AppleTalk PAP virtual printer(s) (`PAPMultiPrinterServer` / `PAPServer`)
    /// directly on `WASIVirtualEnvironment.node` (`wasm0`), registering `<PrinterName>:<NBPType>@*`
    /// on the node's Names Information Socket (DDP socket 2; *Inside AppleTalk, 2nd Ed.*
    /// Ch. 7 pp. 7-9–7-18, Ch. 10 pp. 10-4–10-20, Ch. 14 pp. 14-7–14-33).
    ///
    /// Received LaserWriter PostScript jobs are handed to the browser host via
    /// `aftertalk_print_job_received` for lazy-loaded Ghostscript WASM conversion to PDF;
    /// ImageWriter II/LQ and HP DeskWriter jobs are decoded in pure Swift to PDF 1.4 before
    /// delivery to the same browser PDF download/cache pipeline.
    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        _ = useXPC
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let selectedTypes = enabledPrinterTypes
        let lprEnabled = enableLPR
        guard !selectedTypes.isEmpty || lprEnabled else {
            errorMessage = "Enable at least one virtual AppleTalk printer type or LPR (TCP/IP)."
            return
        }

        let requestedLPRPort: UInt16
        if lprEnabled {
            if let parsed = parsedLPRPort {
                requestedLPRPort = parsed
            } else if allowEphemeralPort && lprPort.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                requestedLPRPort = LPRConstants.defaultPort
            } else {
                errorMessage = "Enter a valid LPR TCP port (1–65535)."
                return
            }
        } else {
            requestedLPRPort = LPRConstants.defaultPort
        }

        let validInterfaces = availableInterfaces.filter { $0 == "wasm0" }
        let interfaceName = validInterfaces.first ?? "wasm0"
        selectedInterface = interfaceName
        // Browser print server always delivers converted PDFs to the user.
        destinationKind = PrintDestinationKind.savePDF.rawValue
        if outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            outputDirectory = "/Downloads/AfterTalk Prints"
        }

        let cleanName = printerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBaseName = cleanName.isEmpty ? PrintServerServiceConfiguration.Defaults.printerName : cleanName
        let serviceConfig = PrintServerServiceConfiguration(
            printerName: effectiveBaseName,
            printerTypes: selectedTypes,
            zone: zone,
            maxConcurrentJobs: maxConcurrentJobs,
            greenBarPaper: imageWriterGreenBar,
            enableLPR: lprEnabled,
            lprOnly: selectedTypes.isEmpty && lprEnabled,
            lprBindHost: "10.0.2.1",
            lprPort: requestedLPRPort,
            idleStatus: idleStatus,
            busyStatus: busyStatus
        )
        let papConfigs = serviceConfig.buildPAPConfigurations()
        let greenBar = imageWriterGreenBar
        let runtime = wasiRuntime

        isStarting = true
        statusMessage = selectedTypes.isEmpty
            ? "Starting LPR server on 10.0.2.1:\(requestedLPRPort)..."
            : "Starting virtual printer(s) on \(interfaceName)..."

        serverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolver = self.peerNameResolver
            var activePAP: PAPMultiPrinterServer?
            var activeLPR: WASILPRServer?

            do {
                if lprEnabled {
                    let lprCallback: @Sendable (LPRReceivedJob) async -> Void = { [weak self] job in
                        let title = job.title
                        let suggestedFilename = Self.makeSafePDFFilename(title: title, printerName: effectiveBaseName)
                        let prepared = WASILPRServer.prepareBrowserPayload(for: job)
                        let initialDetail = prepared.payloadKind == "pdf"
                            ? "Preparing PDF..."
                            : "Converting PostScript to PDF with Ghostscript..."
                        let record = ReceivedPrintJobRecord(
                            id: job.id,
                            title: title,
                            fromAddress: job.peerAddress,
                            byteCount: job.data.count,
                            receivedAt: job.receivedAt,
                            format: "Converting...",
                            detail: initialDetail,
                            outputPath: nil,
                            transport: .lpr,
                            printerType: .laserWriter,
                            userHost: job.userHostDisplay,
                            queue: job.effectiveQueue
                        )
                        await MainActor.run { [weak self] in
                            self?.recordReceivedJob(record)
                            let metaJSON = "{"
                                + "\"jobID\":\(Self.jsonEscape(job.id.uuidString)),"
                                + "\"printerName\":\(Self.jsonEscape(effectiveBaseName)),"
                                + "\"printerType\":\(Self.jsonEscape(ClassicPrinterType.laserWriter.rawValue)),"
                                + "\"documentTitle\":\(Self.jsonEscape(title)),"
                                + "\"suggestedFilename\":\(Self.jsonEscape(suggestedFilename)),"
                                + "\"fromAddress\":\(Self.jsonEscape(job.userHostDisplay)),"
                                + "\"payloadKind\":\(Self.jsonEscape(prepared.payloadKind))"
                                + "}"
                            WASIAssetRegistry.notifyPrintJobReceived(metaJSON: metaJSON, data: prepared.payloadData)
                        }
                    }

                    let lpr = WASILPRServer(
                        printerName: effectiveBaseName,
                        port: requestedLPRPort,
                        onJobReceived: lprCallback
                    )
                    let boundPort = try await lpr.start()
                    activeLPR = lpr
                    runtime.lprServer = lpr
                    self.boundLPRPort = boundPort
                    self.boundLPRAddress = "10.0.2.1:\(boundPort)"
                }

                if !papConfigs.isEmpty {
                    // Ensure AfterTalk's EtherTalk Phase 2 node has completed AARP address acquisition
                    // before opening PAP Session Listening Sockets and registering NBP names.
                    _ = try await WASIVirtualEnvironment.node.start()
                    guard !Task.isCancelled else { throw CancellationError() }

                    let jobCallback: @Sendable (PAPReceivedJob) async -> Void = { [weak self] job in
                        let rawTitle = job.metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let title = (rawTitle?.isEmpty == false) ? rawTitle! : "\(job.printerType.displayName) Job"
                        let peerName = await resolver?(job.sourceAddress)
                        let from = peerName ?? "\(job.sourceAddress.network).\(job.sourceAddress.node)"
                        let suggestedFilename = Self.makeSafePDFFilename(title: rawTitle, printerName: job.printerName)

                        // Determine payload kind: LaserWriter jobs carry raw PostScript for in-browser
                        // Ghostscript WASM conversion; raster classic printers decode in pure Swift to PDF.
                        let payloadKind: String
                        let payloadData: Data
                        let initialFormat: String
                        let initialDetail: String
                        var conversionError: String? = nil

                        switch job.printerType {
                        case .laserWriter:
                            payloadKind = "postscript"
                            payloadData = job.data
                            initialFormat = "Converting..."
                            initialDetail = "Converting PostScript to PDF with Ghostscript..."
                        case .imageWriterII, .imageWriterLQ:
                            let decoder = ImageWriterDecoder(
                                options: ImageWriterDecoderOptions(
                                    model: job.printerType == .imageWriterLQ ? .imageWriterLQ : .imageWriterII,
                                    greenBarPaper: greenBar
                                )
                            )
                            let decoded = decoder.decode(job.data)
                            if !decoded.pages.isEmpty {
                                payloadKind = "pdf"
                                payloadData = RasterPageEncoder.encodePDF(decoded.pages, title: title)
                                initialFormat = "Converting..."
                                initialDetail = "Preparing \(decoded.pages.count)-page PDF..."
                            } else {
                                payloadKind = "error"
                                payloadData = Data()
                                initialFormat = "Error"
                                initialDetail = "ImageWriter job produced no printable pages."
                                conversionError = initialDetail
                            }
                        case .deskWriter:
                            let decoded = PCL3Decoder().decode(job.data)
                            if !decoded.pages.isEmpty {
                                payloadKind = "pdf"
                                payloadData = RasterPageEncoder.encodePDF(decoded.pages, title: title)
                                initialFormat = "Converting..."
                                initialDetail = "Preparing \(decoded.pages.count)-page PDF..."
                            } else {
                                payloadKind = "error"
                                payloadData = Data()
                                initialFormat = "Error"
                                initialDetail = "DeskWriter PCL3 job produced no printable pages."
                                conversionError = initialDetail
                            }
                        case .styleWriter:
                            let decoded = StyleWriterDecoder().decode(job.data)
                            if !decoded.pages.isEmpty {
                                payloadKind = "pdf"
                                payloadData = RasterPageEncoder.encodePDF(decoded.pages, title: title)
                                initialFormat = "Converting..."
                                initialDetail = "Preparing \(decoded.pages.count)-page PDF..."
                            } else {
                                payloadKind = "error"
                                payloadData = Data()
                                initialFormat = "Error"
                                initialDetail = "StyleWriter job could not be converted to PDF."
                                conversionError = initialDetail
                            }
                        }

                        let record = ReceivedPrintJobRecord(
                            id: job.id,
                            title: title,
                            fromAddress: from,
                            byteCount: job.data.count,
                            receivedAt: job.receivedAt,
                            format: initialFormat,
                            detail: initialDetail,
                            outputPath: nil,
                            transport: .pap,
                            printerType: job.printerType
                        )

                        await MainActor.run { [weak self] in
                            self?.recordReceivedJob(record)
                            if conversionError == nil {
                                let metaJSON = "{"
                                    + "\"jobID\":\(Self.jsonEscape(job.id.uuidString)),"
                                    + "\"printerName\":\(Self.jsonEscape(job.printerName)),"
                                    + "\"printerType\":\(Self.jsonEscape(job.printerType.rawValue)),"
                                    + "\"documentTitle\":\(Self.jsonEscape(title)),"
                                    + "\"suggestedFilename\":\(Self.jsonEscape(suggestedFilename)),"
                                    + "\"fromAddress\":\(Self.jsonEscape(from)),"
                                    + "\"payloadKind\":\(Self.jsonEscape(payloadKind))"
                                    + "}"
                                WASIAssetRegistry.notifyPrintJobReceived(metaJSON: metaJSON, data: payloadData)
                            }
                        }
                    }

                    // Inside AppleTalk Ch. 10 pp. 10-4–10-20: bind each configured printer on a distinct
                    // SLS socket on `WASIVirtualEnvironment.node` and register its NBP entity on NIS socket 2.
                    let multi = PAPMultiPrinterServer(
                        node: WASIVirtualEnvironment.node,
                        configurations: papConfigs,
                        onJobReceived: jobCallback
                    )
                    self.multiServer = multi
                    let boundList = try await multi.start()
                    activePAP = multi

                    self.boundInterface = interfaceName
                    if let first = boundList.first {
                        self.boundAddress = "\(first.address.network).\(first.address.node)"
                    }
                    self.activePrinterSummary = boundList.map(\.printerType.displayName).joined(separator: ", ")
                }

                self.isStarting = false
                self.isRunning = true
                if !self.activePrinterSummary.isEmpty && !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing \(self.activePrinterSummary) on \(interfaceName) & LPR (\(self.boundLPRAddress))"
                } else if !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing LPR on \(self.boundLPRAddress)"
                } else {
                    self.statusMessage = "Sharing \(self.activePrinterSummary) on \(interfaceName) (\(self.boundAddress))"
                }

                while !Task.isCancelled && self.isRunning {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
                // Normal stop
            } catch {
                self.errorMessage = error.localizedDescription
            }

            await activeLPR?.stop()
            await activePAP?.stop()
            if runtime.lprServer === activeLPR {
                runtime.lprServer = nil
            }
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

    /// Stops all active virtual PAP printers and virtual LPR TCP server and releases
    /// their SLS sockets, NBP registrations, and virtual TCP port.
    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        let runtime = platformRuntime as? WASIPrintSharingRuntime
        let activeLPR = runtime?.lprServer
        guard isRunning || isStarting || multiServer != nil || activeLPR != nil else {
            statusMessage = "Virtual printers are off."
            return
        }
        statusMessage = "Stopping virtual printers..."
        isRunning = false
        isStarting = false
        serverTask?.cancel()
        serverTask = nil
        let activePAP = multiServer
        multiServer = nil
        runtime?.lprServer = nil
        boundInterface = ""
        boundAddress = ""
        boundLPRAddress = ""
        boundLPRPort = 0
        activePrinterSummary = ""
        if activePAP != nil || activeLPR != nil {
            Task {
                await activeLPR?.stop()
                await activePAP?.stop()
            }
        }
    }
}

// MARK: - MacIPGatewayService WASI Backend (AppleTalk DDP Type 22 <-> VirtualTCPIPRouter)

private final class WASIMacIPRuntime {
    var gateway: WASIMacIPGateway?
}

extension MacIPGatewayService {
    func start(availableInterfaces: [String], useXPC: Bool = false) {
        _ = (availableInterfaces, useXPC)
        guard !isRunning && !isStarting else { return }

        // Default cleanly to the virtual LAN subnet `10.0.2.0/24` (pool `10.0.2.200–10.0.2.240`,
        // gateway & DNS `10.0.2.1`) so MacIP Classic Macs talk directly to `VirtualTCPIPRouter`
        // without colliding with DHCP (`10.0.2.100–10.0.2.199`).
        let effectiveCIDR = subnetCIDR.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "10.0.2.0/24"
            : subnetCIDR
        let effectivePoolStart = poolStart.isEmpty && effectiveCIDR == "10.0.2.0/24" ? "10.0.2.200" : poolStart
        let effectivePoolEnd = poolEnd.isEmpty && effectiveCIDR == "10.0.2.0/24" ? "10.0.2.240" : poolEnd
        let effectiveDNS = dnsServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "10.0.2.1" : dnsServer

        let config: MacIPGatewayConfiguration
        do {
            config = try MacIPGatewayConfiguration.build(
                gatewayName: gatewayName,
                zone: zone,
                subnetCIDR: effectiveCIDR,
                gatewayIP: gatewayIPOverride.isEmpty ? nil : gatewayIPOverride,
                poolStart: effectivePoolStart.isEmpty ? nil : effectivePoolStart,
                poolEnd: effectivePoolEnd.isEmpty ? nil : effectivePoolEnd,
                dnsServer: effectiveDNS,
                secondaryDNSServer: secondaryDNSServer.isEmpty ? nil : secondaryDNSServer,
                socket: socket,
                mtu: mtu,
                leaseDuration: leaseDuration,
                enableICMPProxy: enableICMPProxy
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        isStarting = true
        errorMessage = ""
        statusMessage = "Registering IPGATEWAY on wasm0 (\(config.gatewayIP))..."

        let runtime = WASIMacIPRuntime()
        platformRuntime = runtime

        gatewayTask?.cancel()
        gatewayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let gw = WASIMacIPGateway(
                node: WASIVirtualEnvironment.node,
                configuration: config,
                onSnapshot: { [weak self] snap in
                    Task { @MainActor [weak self] in
                        self?.applySnapshot(snap)
                    }
                }
            )
            runtime.gateway = gw
            do {
                let bound = try await gw.start()
                guard !Task.isCancelled else {
                    await gw.stop()
                    return
                }
                self.isStarting = false
                self.isRunning = true
                self.boundInterface = "wasm0"
                self.boundAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                self.gatewayIPDisplay = config.gatewayIP.description
                self.errorMessage = ""
                self.statusMessage = "Active on wasm0 · \(bound.network).\(bound.node).\(bound.socket) · \(config.gatewayIP)"
                self.persistConfig()
            } catch {
                self.isStarting = false
                self.isRunning = false
                self.errorMessage = error.localizedDescription
                self.statusMessage = "MacIP Gateway failed to start."
            }
        }
    }

    func stop(persistStop: Bool = true) {
        gatewayTask?.cancel()
        gatewayTask = nil
        let gw = (platformRuntime as? WASIMacIPRuntime)?.gateway
        platformRuntime = nil
        isRunning = false
        isStarting = false
        boundInterface = ""
        boundAddress = ""
        errorMessage = ""
        statusMessage = "MacIP Gateway is off."
        if persistStop {
            autoStart = false
            persistConfig()
        }
        if let gw {
            Task { await gw.stop() }
        }
    }
}

// MARK: - SLPAFPBrowser WASI Backend (Virtual UDP :427 + Virtual TCP DSI Probe)

extension SLPAFPBrowser {
    /// Periodically broadcasts SLPv1 (`224.0.1.22:427`) and SLPv2 (`239.255.255.253:427`)
    /// `SrvRqst` queries for `service:afpovertcp` and `afp` over `WASIVNetUDPSocket`.
    func start() {
        guard !isBrowsing else { return }
        generation &+= 1
        let gen = generation
        isBrowsing = true

        browseTask?.cancel()
        browseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var xid: UInt16 = 1

            while !Task.isCancelled && self.generation == gen {
                let discovered = await Self.runVirtualSLPPoll(xid: xid)
                xid = xid == UInt16.max ? 1 : xid &+ 1
                guard !Task.isCancelled && self.generation == gen else { break }
                self.mergeDiscoveryResults(discovered, generation: gen)
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    nonisolated private static func runVirtualSLPPoll(xid: UInt16) async -> [SLPDiscoveredServer] {
        guard let sock = try? WASIVNetUDPSocket.open(port: 0) else { return [] }
        defer { sock.close() }

        let queries: [(SLPPacket, String)] = [
            (
                SLPPacket(
                    version: .v2,
                    xid: xid,
                    isMulticast: true,
                    body: .srvRqst(SLPSrvRqst(serviceType: SLPConstants.afpOverTCPServiceType))
                ),
                SLPConstants.v2MulticastAddress
            ),
            (
                SLPPacket(
                    version: .v1,
                    xid: xid &+ 1,
                    isMulticast: true,
                    body: .srvRqst(SLPSrvRqst(serviceType: SLPConstants.afpLegacyServiceType))
                ),
                SLPConstants.v1MulticastAddress
            ),
        ]

        for (pkt, group) in queries {
            if let encoded = try? SLPCodec.encodeForUDP(pkt) {
                sock.send(to: group, port: SLPConstants.port, data: encoded)
            }
        }

        return await withTaskGroup(of: [SLPDiscoveredServer]?.self) { group in
            group.addTask {
                var found: [String: SLPDiscoveredServer] = [:]
                for await dg in sock.incoming {
                    guard let resp = try? SLPCodec.decode(dg.data) else { continue }
                    guard case .srvRply(let rply) = resp.body else { continue }
                    for entry in rply.entries {
                        guard let parsed = SLPServiceURL.parse(entry.url),
                              let host = parsed.host else { continue }
                        let port = parsed.port
                        // Skip our own virtual gateway host (`10.0.2.1`) in virtual LAN mode
                        // so AfterTalk doesn't clutter its own Chooser with itself.
                        if WASIVirtualEnvironment.isVirtualLANMode && host == "10.0.2.1" {
                            continue
                        }
                        let name = parsed.name ?? host
                        let server = SLPDiscoveredServer(
                            name: name,
                            host: host,
                            port: port,
                            url: entry.url,
                            serviceType: parsed.serviceType,
                            slpVersion: resp.version,
                            lifetime: entry.lifetime,
                            responderAddress: dg.sourceHost
                        )
                        found[server.id] = server
                    }
                }
                return Array(found.values)
            }
            group.addTask {
                try? await Task.sleep(for: SLPAFPBrowser.queryTimeout)
                sock.close()
                return nil
            }
            var result: [SLPDiscoveredServer] = []
            for await batch in group {
                if let batch { result = batch }
            }
            return result
        }
    }

    /// Probes an AFP-over-TCP endpoint (`host:port`) with a real login-free DSI `GetStatus`
    /// (`FPGetSrvrInfo`) over `WASIVNetDSIFrameTransport`.
    nonisolated static func probeEndpoint(host: String, port: UInt16) async -> SLPProbeOutcome {
        guard WASINetworkAddressGuard.rejectionMessage(for: host) == nil else {
            return SLPProbeOutcome(
                serverName: nil,
                supportedUAMs: [],
                supportedAFPVersions: [],
                serverSignature: nil,
                didParseServerInfo: false
            )
        }
        let transport = WASIVNetDSIFrameTransport(host: host, port: port)
        do {
            try await transport.connect()
            defer { Task { await transport.disconnect() } }
            try await transport.send(DSIPacketBuilder.getStatusPacket(requestID: 1))
            let frame = try await transport.recv()
            guard frame.count >= DSIHeader.size else {
                return SLPProbeOutcome(serverName: nil, supportedUAMs: [], supportedAFPVersions: [], serverSignature: nil, didParseServerInfo: false)
            }
            let payload = Data(frame.dropFirst(DSIHeader.size))
            let info = try AFPServerInfo(data: payload)
            return SLPProbeOutcome(
                serverName: info.utf8ServerName ?? info.serverName,
                supportedUAMs: info.uamList,
                supportedAFPVersions: info.afpVersions,
                serverSignature: info.serverSignature,
                didParseServerInfo: true
            )
        } catch {
            return SLPProbeOutcome(
                serverName: nil,
                supportedUAMs: [],
                supportedAFPVersions: [],
                serverSignature: nil,
                didParseServerInfo: false
            )
        }
    }
}

// MARK: - ANAAudioController WASI Backend
// Implemented in `WASIWebAudioBridge.swift` using the browser WebAudio + `getUserMedia()`
// bridge (`scripts/wasm/demo/webaudio-ana.mjs`).

// MARK: - FileSharingService WASI Backend

extension FileSharingService {
    func validateSharedFolderPath(_ path: String) -> Bool {
        if path.hasPrefix("memory://") {
            return WASIVirtualEnvironment.shared.primaryVolume != nil
        }
        if path.hasPrefix("fsa://") {
            return WASIFSAccessBridge.shared.hasHandle(path)
        }
        return false
    }

    func attachLocalFilesystemVolume(
        core: AFPServerCore,
        vol: SharedVolumeConfig,
        vid: UInt16,
        effectiveReadOnly: Bool,
        guestAllowed: Bool
    ) async -> UInt16 {
        let access = AFPVolumeAccess(
            guestAllowed: guestAllowed,
            guestReadOnly: effectiveReadOnly,
            p2pAudience: vol.p2pAudience
        )
        if vol.path.hasPrefix("fsa://") {
            let fsaVol = WASIFSAccessVolume(
                name: vol.name,
                volumeID: vid,
                handleID: vol.path,
                readOnly: effectiveReadOnly
            )
            await core.addVolume(fsaVol, access: access)
            return vid
        }
        if vol.path.hasPrefix("memory://"), let memVol = WASIVirtualEnvironment.shared.primaryVolume {
            await core.addVolume(memVol, access: access)
            return memVol.volumeID
        }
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
        _ = (interfaceName, useAppleTalk, useXPC, net, node, allowEphemeralPort)

        var serverVolumes: [any AFPServerVolume] = []
        var volumeAccess: [UInt16: AFPVolumeAccess] = [:]
        var volMetaByID: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)] = [:]
        var assignedIDs: [UUID: UInt16] = [:]
        var nextVolID: UInt16 = 2

        for vol in volumes {
            guard validateSharedFolderPath(vol.path) else {
                errorMessage = "Folder is no longer accessible: \(vol.path)"
                return
            }
            let effectiveRO = effectiveReadOnly(for: vol)
            if vol.path.hasPrefix("memory://"), let memVol = WASIVirtualEnvironment.shared.primaryVolume {
                let vid = memVol.volumeID
                serverVolumes.append(memVol)
                volumeAccess[vid] = AFPVolumeAccess(
                    guestAllowed: allowGuest,
                    guestReadOnly: effectiveRO,
                    p2pAudience: vol.p2pAudience
                )
                volMetaByID[vid] = (vol.name, vol.p2pAudience, effectiveRO)
                assignedIDs[vol.id] = vid
            } else if vol.path.hasPrefix("fsa://") {
                let vid = nextVolID
                nextVolID += 1
                let fsaVol = WASIFSAccessVolume(
                    name: vol.name,
                    volumeID: vid,
                    handleID: vol.path,
                    readOnly: effectiveRO
                )
                serverVolumes.append(fsaVol)
                volumeAccess[vid] = AFPVolumeAccess(
                    guestAllowed: allowGuest,
                    guestReadOnly: effectiveRO,
                    p2pAudience: vol.p2pAudience
                )
                volMetaByID[vid] = (vol.name, vol.p2pAudience, effectiveRO)
                assignedIDs[vol.id] = vid
            }
        }

        guard !serverVolumes.isEmpty else {
            errorMessage = "Add at least one folder to share before starting AppleShare."
            return
        }

        liveVolumeIDs = assignedIDs
        liveVolumeMeta.reset(volMetaByID)
        isStarting = true
        statusMessage = "Starting \"\(name)\" on wasm0..."

        let tcpEnabled = enableTCP && WASIVirtualEnvironment.isVirtualLANMode
        let tcpPortValue: UInt16 = parsedTCPPort > 0 ? parsedTCPPort : 548

        serverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var boundSock: AppleTalkSocket?
            do {
                let nodeAddr = try await WASIVirtualEnvironment.node.start()
                let sock = try await WASIVirtualEnvironment.shared.openServerSocket()
                boundSock = sock

                var afpConfig = AFPServerConfig(
                    serverName: name,
                    interface: "wasm0",
                    localNode: nodeAddr.node,
                    network: nodeAddr.network,
                    supportedUAMs: AFPServerUAM.allNames,
                    allowGuest: self.allowGuest,
                    users: users
                )
                afpConfig.machineType = "Macintosh"
                afpConfig.enableAppleTalk = true
                afpConfig.enableTCP = tcpEnabled
                afpConfig.tcpPort = tcpPortValue
                if tcpEnabled {
                    afpConfig.advertisedTCPAddresses = ["10.0.2.1"]
                }
                afpConfig.loginMessage = self.loginMessage
                afpConfig.volumeAccess = volumeAccess

                let core = try await AFPServerCore(
                    config: afpConfig,
                    volumes: serverVolumes,
                    ioFactory: { sock }
                )
                await core.setSessionObserver { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, let activeCore = self.serverCore else { return }
                        let sessions = await activeCore.sessions()
                        self.connectedSessions = sessions
                        self.connectedClients = sessions.count
                    }
                }
                self.serverCore = core
                WASIVirtualEnvironment.shared.syncActiveServerCore(core, serverName: name)
                self.startedAt = Date()
                self.boundInterface = "wasm0"
                self.boundAddress = "\(nodeAddr.network).\(nodeAddr.node).\(sock.number)"
                self.connectedSessions = []
                self.connectedClients = 0

                try? sock.registerNBPName(object: name, type: "AFPServer", zone: "*")

                let watcher = Task { @MainActor [weak self] in
                    await core.waitUntilListening()
                    guard let self, self.serverCore != nil else { return }
                    self.isStarting = false
                    self.isRunning = true
                    if tcpEnabled {
                        let (dsiOk, slpOk) = await WASIVirtualEnvironment.shared.startVirtualTCPServices(
                            core: core,
                            serverName: name,
                            tcpPort: tcpPortValue
                        )
                        self.boundTCPAddress = dsiOk ? (tcpPortValue == 548 ? "10.0.2.1" : "10.0.2.1:\(tcpPortValue)") : ""
                        self.boundTCPPort = dsiOk ? tcpPortValue : 0
                        self.slpActive = slpOk
                        self.statusMessage = dsiOk
                            ? "Sharing \"\(name)\" on wasm0 & TCP/IP (\(self.boundTCPAddress))"
                            : "Sharing \"\(name)\" on wasm0"
                    } else {
                        self.boundTCPAddress = ""
                        self.boundTCPPort = 0
                        self.slpActive = false
                        self.statusMessage = "Sharing \"\(name)\" on wasm0"
                    }
                    WASIVirtualEnvironment.shared.markServerRunning(true)
                }

                try await core.start()
                watcher.cancel()
            } catch is CancellationError {
                // Normal stop
            } catch {
                self.errorMessage = error.localizedDescription
            }

            if let boundSock {
                WASIVirtualEnvironment.shared.clearServerSocketIfCurrent(boundSock)
            }
            await WASIVirtualEnvironment.shared.stopVirtualTCPServices()
            self.serverCore = nil
            self.liveVolumeIDs.removeAll()
            self.liveVolumeMeta.reset([:])
            self.isStarting = false
            self.isRunning = false
            self.boundTCPAddress = ""
            self.boundTCPPort = 0
            self.slpActive = false
            self.connectedSessions = []
            self.connectedClients = 0
            self.statusMessage = "AppleShare is off."
            WASIVirtualEnvironment.shared.markServerRunning(false)
        }
    }
}

// MARK: - NBPBrowseService WASI Backend

extension NBPBrowseService {
    /// Runs live EtherTalk Phase 2 NBP (`=:=@*`) discovery over AfterTalk's real
    /// `AppleTalkNode` (`QueuedFrameDevice`) bridged into the browser's JS L2 switch
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 7, pp. 7-9–7-16).
    func runInterfaceWorker(
        interface: String,
        accessMode: NetworkAccessMode,
        helperWorking: Bool,
        generation gen: UInt64
    ) async {
        _ = (accessMode, helperWorking)
        // Handle TashTalk WebSerial hardware LocalTalk bridge alongside virtual `wasm0`.
        if TashTalkConstants.isTashTalkInterface(interface) {
            guard WASIWebSerialBridge.isSupported else {
                setStatus(
                    interface: interface,
                    state: .failed(WASIWebSerialBridge.tashTalkUnsupportedMessage),
                    generation: gen
                )
                return
            }
            do {
                _ = try await WASIWebSerialBridge.openTashTalkBridge()
                guard !Task.isCancelled && generation == gen else {
                    WASIWebSerialBridge.closeTashTalkBridge()
                    return
                }
                setStatus(interface: interface, state: .browsing, generation: gen)
                // TashTalk LLAP frames are bridged directly onto `l2-switch.mjs` and discovered
                // via the `wasm0` worker; keep the hardware bridge open until cancelled/disabled.
                while !Task.isCancelled && generation == gen && WASIWebSerialBridge.tashtalkPortOpen {
                    try? await Task.sleep(for: .milliseconds(500))
                }
                WASIWebSerialBridge.closeTashTalkBridge()
            } catch is CancellationError {
                WASIWebSerialBridge.closeTashTalkBridge()
            } catch {
                if generation == gen {
                    setStatus(interface: interface, state: .failed(error.localizedDescription), generation: gen)
                }
            }
            return
        }

        // Support RFC 1504 AURP peer discovery over `WASIAURPUDPWireLink` (UDP 387).
        if interface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(interface) {
            let tunnel = AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort,
                link: WASIAURPUDPWireLink(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                )
            )
            do {
                try await tunnel.open(interface: interface, promiscuous: true)
                guard !Task.isCancelled && generation == gen else {
                    await tunnel.close()
                    return
                }
                setStatus(interface: interface, state: .browsing, generation: gen)
                let localAddr = await tunnel.acquiredLocalAddress()
                    ?? AppleTalkAddress(network: AURPConstants.defaultLocalNetwork, node: AURPConstants.defaultLocalNode, socket: 0x26)
                let replySock: UInt8 = 0x26
                while !Task.isCancelled && generation == gen {
                    let zones = await tunnel.learnedZones()
                    let entities = (try? await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
                        io: tunnel,
                        localAddress: AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: replySock),
                        replySocket: replySock,
                        router: nil,
                        zones: zones.isEmpty ? ["*"] : zones,
                        object: "=",
                        type: "=",
                        targetZone: nil,
                        interface: interface,
                        timeout: .seconds(2)
                    )) ?? []
                    guard !Task.isCancelled && generation == gen else { break }
                    let now = Date()
                    var dirty = false
                    for ent in entities {
                        let entity = DiscoveredServer(
                            object: ent.object,
                            type: ent.type,
                            zone: ent.zone,
                            network: ent.address.network,
                            node: ent.address.node,
                            socket: ent.address.socket,
                            interface: interface,
                            lastSeen: now,
                            isUnavailable: false
                        )
                        entriesByInterface[interface, default: [:]][entity.id] = entity
                        dirty = true
                    }
                    let expired = pruneStaleEntries(for: interface, now: now)
                    if dirty || expired {
                        recomputePublished()
                    }
                    try? await Task.sleep(for: .seconds(4))
                }
                await tunnel.close()
            } catch is CancellationError {
                await tunnel.close()
            } catch {
                await tunnel.close()
                if generation == gen {
                    setStatus(interface: interface, state: .failed(String(describing: error)), generation: gen)
                }
            }
            return
        }

        // Only the virtual EtherTalk Phase 2 interface (`wasm0`) is backed by the browser's
        // JS L2 learning switch; skip desktop-only transports such as `ltoudp://` cleanly.
        guard interface == "wasm0" else {
            setStatus(interface: interface, state: .failed("Desktop app required"), generation: gen)
            return
        }
        let node = WASIVirtualEnvironment.node
        do {
            _ = try await node.start()
            guard !Task.isCancelled && generation == gen else { return }
            setStatus(interface: interface, state: .browsing, generation: gen)

            let schedule: [Duration] = [.milliseconds(600), .seconds(1), .seconds(2), .milliseconds(2500)]
            var step = 0
            var lastRefreshToken = WASIVirtualEnvironment.shared.nbpRefreshToken

            while !Task.isCancelled && generation == gen {
                let tuples = (try? await node.lookup(
                    object: "=",
                    type: "=",
                    zone: "*",
                    timeout: .milliseconds(900),
                    interval: .milliseconds(450),
                    limit: 128
                )) ?? []
                guard !Task.isCancelled && generation == gen else { break }

                let now = Date()
                let selfAddr = node.address
                var dirty = false
                for tuple in tuples {
                    // In shared virtual LAN demo mode, hide AfterTalk's own locally hosted
                    // AFPServer from its own Chooser AppleShare list (remote Classic Macs on
                    // the virtual L2 switch still discover and mount AfterTalk via NBP), while
                    // preserving locally registered services like `TimeLord` for inspection.
                    if WASIVirtualEnvironment.isVirtualLANMode,
                       let selfAddr,
                       tuple.network == selfAddr.network && tuple.node == selfAddr.node,
                       tuple.type == "AFPServer" {
                        continue
                    }
                    let entity = DiscoveredServer(
                        object: tuple.object,
                        type: tuple.type,
                        zone: tuple.zone,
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
                let expired = pruneStaleEntries(for: interface, now: now)
                if dirty || expired {
                    recomputePublished()
                }

                let wait = schedule[min(step, schedule.count - 1)]
                step += 1
                let deadline = ContinuousClock.now + wait
                while ContinuousClock.now < deadline && !Task.isCancelled && generation == gen {
                    if WASIVirtualEnvironment.shared.nbpRefreshToken != lastRefreshToken {
                        lastRefreshToken = WASIVirtualEnvironment.shared.nbpRefreshToken
                        step = 0
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
        } catch is CancellationError {
            // Normal stop
        } catch {
            if generation == gen {
                setStatus(interface: interface, state: .failed(error.localizedDescription), generation: gen)
            }
        }
    }
}

#endif
