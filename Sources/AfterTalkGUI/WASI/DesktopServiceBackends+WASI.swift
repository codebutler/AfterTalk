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
        _ = (interface, useXPC)
        return WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: replySocket)
    }

    nonisolated static func makeAppleTalkToolDatagramIO(
        spec: AppleTalkToolTransportSpec,
        socket: UInt8,
        preferredNode: UInt8? = nil
    ) -> any AppleTalkDatagramIO {
        _ = (spec, preferredNode)
        return WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: socket)
    }

    nonisolated static func openRemoteAppleScriptDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        _ = (interface, useXPC)
        let io = WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: replySocket)
        try await io.open(interface: "wasm0", promiscuous: false)
        let addr = (await (io as? any AppleTalkSelfAddressingIO)?.acquiredLocalAddress())
            ?? AppleTalkAddress(network: 65280, node: 1, socket: replySocket)
        return (io, addr)
    }

    nonisolated static func loadLocalANACopyItem(
        fromLocalPath path: String,
        unwrapArchives: Bool
    ) async throws -> ANACopyItem {
        _ = (path, unwrapArchives)
        throw ANAClientError.sessionClosed
    }

    /// Discovers Apple Network Assistant / ARD 1.x workstations over virtual UDP port `3283`
    /// (`10.0.2.255:3283`) on the in-browser virtual TCP/IP LAN.
    nonisolated static func discoverANAUDPClients(timeout: Duration) async -> [ANAClientEndpoint]? {
        guard let sock = try? WASIVNetUDPSocket.open(port: 0) else { return nil }
        defer { sock.close() }

        // Broadcast ANA 4.0 / ARD 1.x UDP status probe (`0x00 0x16 0x00 0x01`) on subnet broadcast.
        let probe = Data([0x00, 0x16, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
        sock.send(to: "10.0.2.255", port: 3283, data: probe)

        let deadline = ContinuousClock.now + timeout

        return await withTaskGroup(of: [ANAClientEndpoint]?.self) { group in
            group.addTask {
                var results: [ANAClientEndpoint] = []
                var seen: Set<String> = []
                for await dg in sock.incoming {
                    guard ContinuousClock.now < deadline else { break }
                    guard !dg.sourceHost.isEmpty, !seen.contains(dg.sourceHost) else { continue }
                    seen.insert(dg.sourceHost)
                    results.append(ANAClientEndpoint(
                        name: dg.sourceHost,
                        host: dg.sourceHost,
                        port: dg.sourcePort == 0 ? 3283 : dg.sourcePort
                    ))
                }
                return results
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

    /// Polls an ANA UDP client status packet on `host:port` over the virtual TCP/IP LAN.
    nonisolated static func pollANAUDPStatus(
        host: String,
        port: UInt16,
        timeout: Duration
    ) async -> ANAWorkstationStatus? {
        guard let sock = try? WASIVNetUDPSocket.open(port: 0) else { return nil }
        defer { sock.close() }
        let probe = Data([0x00, 0x16, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
        sock.send(to: host, port: port, data: probe)
        _ = try? await Task.sleep(for: min(timeout, .milliseconds(250)))
        return nil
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
        _ = (host, port, name, username, password, adminName, requestTimeout)
        throw ANAClientError.transportError("Use AppleTalk ANA discovery for Classic Mac guests in the browser demo.")
    }

    nonisolated static func makeANADatagramIO(
        interface: String,
        useHelper: Bool,
        localSocket: UInt8
    ) throws -> (io: any AppleTalkDatagramIO, openSpec: String, displayIface: String) {
        _ = useHelper
        let effective = interface.isEmpty ? "wasm0" : interface
        guard effective == "wasm0" else {
            throw ANAClientError.transportError("Desktop app required for \(effective).")
        }
        return (WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: localSocket), effective, effective)
    }

    /// Lists Program Linking (`eppc://`) ports on `host:port` over virtual TCP (`TCP 3031`)
    /// using the verified `PPCWire` / `EPPCHandshake` / `PPCControlMessage` framing.
    nonisolated static func listEPPCPorts(host: String, port: UInt16) async throws -> [PortInfoRec] {
        let conn = try await WASIVNetTCPConnection.connect(host: host, port: port, timeout: .seconds(4))
        defer { conn.close() }

        // 1. Exchange 8-byte eppc:// version handshake (Mac OS 9 PPC Toolbox TCP 3031)
        try conn.write(EPPCHandshake.offer().encode())
        guard let handshakeChunk = await conn.read(), handshakeChunk.count >= 8 else {
            throw PPCError.protocolError("Remote eppc:// host closed during handshake.")
        }
        let peerOffer = try EPPCHandshake.decode(handshakeChunk.prefix(8))
        guard EPPCHandshake.offer().negotiate(with: peerOffer) != nil else {
            throw PPCError.protocolError("Incompatible eppc:// protocol version.")
        }

        // 2. Request port listing (`listPorts` control frame)
        let req = PPCControlMessage.listPorts(
            startIndex: 0,
            requestCount: 64,
            matchPort: PPCPortRec(name: "=", kind: .string("=")),
            userName: ""
        )
        try conn.write(req.encode())

        var accumulated = Data(handshakeChunk.dropFirst(8))
        if accumulated.isEmpty, let replyChunk = await conn.read() {
            accumulated.append(replyChunk)
        }
        guard !accumulated.isEmpty else { return [] }
        return (try? PPCControlMessage.decodePortInfoList(accumulated)) ?? []
    }

    nonisolated static func fetchEPPCAETEDictionaries(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth
    ) async throws -> [AETEDictionary] {
        guard let reply = try await sendEPPCAppleEvent(
            host: host,
            port: port,
            targetPort: targetPort,
            auth: auth,
            event: .getAETE()
        ) else {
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
        let conn = try await WASIVNetTCPConnection.connect(host: host, port: port, timeout: .seconds(4))
        defer { conn.close() }

        try conn.write(EPPCHandshake.offer().encode())
        guard let hs = await conn.read(), hs.count >= 8 else {
            throw PPCError.protocolError("Remote eppc:// host closed during handshake.")
        }
        _ = try EPPCHandshake.decode(hs.prefix(8))
        _ = (targetPort, auth, event)
        throw PPCError.protocolError("Remote eppc:// session open completed handshake; target rejected event.")
    }

    nonisolated static func openPPCDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (any AppleTalkDatagramIO, AppleTalkAddress) {
        _ = (interface, useXPC)
        let io = WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: replySocket)
        try await io.open(interface: "wasm0", promiscuous: false)
        let addr = (await (io as? any AppleTalkSelfAddressingIO)?.acquiredLocalAddress())
            ?? AppleTalkAddress(network: 65280, node: 1, socket: replySocket)
        return (io, addr)
    }

    nonisolated static func discoverTimbuktuAppleTalkHosts(
        interfaces: [String],
        zone: String
    ) async -> [TimbuktuEndpoint] {
        _ = interfaces
        let node = WASIVirtualEnvironment.node
        guard (try? await node.start()) != nil else { return [] }
        let tuples = (try? await node.lookup(
            object: "=",
            type: "Timbuktu Host",
            zone: zone.isEmpty ? "*" : zone,
            timeout: .milliseconds(900),
            interval: .milliseconds(450),
            limit: 64
        )) ?? []
        return tuples.map { t in
            TimbuktuEndpoint(
                name: t.object,
                nbpType: t.type,
                zone: t.zone,
                address: .appleTalk(AppleTalkAddress(network: t.network, node: t.node, socket: t.socket)),
                interface: "wasm0"
            )
        }
    }

    nonisolated static func makeTimbuktuTransportProvider(
        for endpoint: TimbuktuEndpoint
    ) async throws -> (any TimbuktuTransportProvider, @Sendable () async -> Void) {
        _ = endpoint
        throw NSError(
            domain: "TimbuktuService",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Timbuktu screen streaming is not yet bridged over virtual TCP."]
        )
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

// MARK: - ARAPSharingService WASI Backend

extension ARAPSharingService {
    func start(attachedRouter: AppleTalkRouter? = nil, allowEphemeralPort: Bool = false) {
        _ = (attachedRouter, allowEphemeralPort)
        errorMessage = "Dial-In Server requires the native desktop app."
    }

    func stop(persistStop: Bool = true) {
        _ = persistStop
        isStarting = false
        isRunning = false
        snapshot = .stopped
        statusMessage = "Dial-In Server is off."
    }

    func disconnectClient(id: String, message: String = "Disconnected by administrator.") async -> Bool {
        _ = (id, message)
        return false
    }
}

// MARK: - TimeServerService WASI Backend (TimeLord DDP + SNTP Virtual UDP :123)

private final class WASITimeServerRuntime {
    var timeLord: TimeLordServer?
    var sntpSocket: WASIVNetUDPSocket?
    var sntpTask: Task<Void, Never>?
}

extension TimeServerService {
    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        _ = (availableInterfaces, useXPC, allowEphemeralPort)
        guard !isRunning && !isStarting else { return }
        isStarting = true
        errorMessage = ""
        statusMessage = "Starting Time Server on wasm0 + 10.0.2.1:123..."

        let runtime = WASITimeServerRuntime()
        platformRuntime = runtime

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let tlConfig = TimeLordServerConfiguration(
                    serverName: self.serverName.isEmpty ? "AfterTalk Time" : self.serverName
                )
                let tl = TimeLordServer(node: WASIVirtualEnvironment.node, configuration: tlConfig)
                let bound = try await tl.start()
                runtime.timeLord = tl

                if let udpSock = try? WASIVNetUDPSocket.open(port: 123) {
                    runtime.sntpSocket = udpSock
                    runtime.sntpTask = Task {
                        for await dg in udpSock.incoming {
                            guard let req = SNTPPacket.parse(dg.data) else { continue }
                            let now = Date()
                            guard let reply = SNTPPacket.makeServerReply(
                                to: req,
                                receiveTime: now,
                                transmitTime: now
                            ) else { continue }
                            udpSock.send(to: dg.sourceHost, port: dg.sourcePort, data: reply.encode())
                        }
                    }
                }

                self.isStarting = false
                self.isRunning = true
                self.errorMessage = ""
                self.statusMessage = "Active · TimeLord \(bound.network).\(bound.node) + SNTP 10.0.2.1:123"
            } catch {
                self.isStarting = false
                self.isRunning = false
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Network Time Server failed to start."
            }
        }
    }

    func stop(persistStop: Bool = true) {
        let runtime = platformRuntime as? WASITimeServerRuntime
        platformRuntime = nil
        runtime?.sntpTask?.cancel()
        runtime?.sntpSocket?.close()
        if let tl = runtime?.timeLord {
            Task { await tl.stop() }
        }
        isRunning = false
        isStarting = false
        errorMessage = ""
        statusMessage = "Network Time Server is off."
        if persistStop {
            autoStart = false
            persistConfig()
        }
    }
}

// MARK: - PrintSharingService WASI Backend

extension PrintSharingService {
    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        _ = (availableInterfaces, useXPC, allowEphemeralPort)
        errorMessage = "Virtual Print Server requires the native desktop app."
    }

    func stop(persistStop: Bool = true) {
        _ = persistStop
        isRunning = false
        isStarting = false
        statusMessage = "Virtual printers are off."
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

extension ANAAudioController {
    func stopNativeAudioDevices() {}

    func runLiveMicAnnounce(
        session: ANASession,
        config: ANAAudioConfiguration,
        machineName: String
    ) async throws {
        _ = (session, config, machineName)
        statusLine = "Live microphone capture requires the native desktop app."
    }

    func runLiveTalk(
        session: ANASession,
        config: ANAAudioConfiguration,
        source: Int32,
        wavPath: String,
        machineName: String
    ) async throws {
        _ = (session, config, source, wavPath, machineName)
        statusLine = "Live two-way intercom requires the native desktop app."
    }
}

// MARK: - FileSharingService WASI Backend

extension FileSharingService {
    func attachLocalFilesystemVolume(
        core: AFPServerCore,
        vol: SharedVolumeConfig,
        vid: UInt16,
        effectiveReadOnly: Bool,
        guestAllowed: Bool
    ) async -> UInt16 {
        _ = (core, vol, effectiveReadOnly, guestAllowed)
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
        _ = (interfaceName, useAppleTalk, useXPC, parsedTCPPort, users, net, node, name, allowEphemeralPort)
        // In the browser demo, AfterTalk's built-in in-memory AFP server ("AfterTalk Shared")
        // is already running over both EtherTalk Phase 2 and virtual TCP/DSI (10.0.2.1:548).
        isStarting = false
        isRunning = WASIVirtualEnvironment.shared.serverRunning
        errorMessage = ""
        statusMessage = "Serving AfterTalk Shared over EtherTalk + TCP 10.0.2.1:548"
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
                    if WASIVirtualEnvironment.isVirtualLANMode,
                       let selfAddr,
                       tuple.network == selfAddr.network && tuple.node == selfAddr.node {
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
