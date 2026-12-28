// DesktopServiceBackends+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly implementations of desktop transport factories and local
// host daemon lifecycle hooks. Isolating these in a single platform-boundary file
// keeps all shared `Services/*.swift` classes 100% free of `#if os(WASI)` guards.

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
        let effective = (trimmed.isEmpty || trimmed == "(none)") ? "wasm0" : trimmed
        guard effective == "wasm0" else {
            throw AppleScriptError.transportError(
                message: "Remote AppleScript over \(effective) requires the native desktop app; AppleTalk targets on wasm0 work directly in the browser."
            )
        }
        return try await openWASINodeDatagramIO(interface: effective, replySocket: replySocket)
    }

    nonisolated static func loadLocalANACopyItem(
        fromLocalPath path: String,
        unwrapArchives: Bool
    ) async throws -> ANACopyItem {
        _ = (path, unwrapArchives)
        throw ANAClientError.sessionClosed
    }

    nonisolated static func discoverANAUDPClients(timeout: Duration) async -> [ANAClientEndpoint]? {
        _ = timeout
        return nil
    }

    nonisolated static func pollANAUDPStatus(
        host: String,
        port: UInt16,
        timeout: Duration
    ) async -> ANAWorkstationStatus? {
        _ = (host, port, timeout)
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
        throw ANAClientError.sessionClosed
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

    nonisolated static func listEPPCPorts(host: String, port: UInt16) async throws -> [PortInfoRec] {
        _ = (host, port)
        throw PPCError.protocolError("eppc:// over TCP requires the native desktop app.")
    }

    nonisolated static func fetchEPPCAETEDictionaries(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth
    ) async throws -> [AETEDictionary] {
        _ = (host, port, targetPort, auth)
        throw PPCError.protocolError("eppc:// over TCP requires the native desktop app.")
    }

    nonisolated static func sendEPPCAppleEvent(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth,
        event: PPCToolbox.AppleEvent
    ) async throws -> PPCToolbox.AppleEvent? {
        _ = (host, port, targetPort, auth, event)
        throw PPCError.protocolError("eppc:// over TCP requires the native desktop app.")
    }

    nonisolated static func openPPCDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (any AppleTalkDatagramIO, AppleTalkAddress) {
        _ = useXPC
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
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
        case .ip:
            throw NSError(
                domain: "TimbuktuService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Timbuktu over TCP/IP requires the native desktop app; AppleTalk Timbuktu hosts work directly in the browser."]
            )
        case .appleTalk(let addr):
            let iface = endpoint.interface.isEmpty ? "wasm0" : endpoint.interface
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

// MARK: - RetroProxyService WASI Backend

extension RetroProxyService {
    func updateLiveHTTPServerConfiguration(_ cfg: RetroHTTPProxyConfiguration) { _ = cfg }
    func updateLiveHTTPServerConfigurationAsync(_ cfg: RetroHTTPProxyConfiguration) async { _ = cfg }

    func startHTTPProxy(allowEphemeralPort: Bool = false) {
        _ = allowEphemeralPort
        httpErrorMessage = "Retro HTTP Proxy requires the native desktop app."
    }

    func stopHTTPProxy(persistStop: Bool = true) {
        _ = persistStop
        isHTTPRunning = false
        isHTTPStarting = false
        httpStatusMessage = "HTTP Proxy is off."
    }

    func startTLSBridge() {
        tlsErrorMessage = "TLS Bridge requires the native desktop app."
    }

    func stopTLSBridge(persistStop: Bool = true) {
        _ = persistStop
        isTLSRunning = false
        isTLSStarting = false
        tlsStatusMessage = "TLS Bridge is off."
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

// MARK: - TimeServerService WASI Backend

extension TimeServerService {
    /// Starts the genuine AppleTalk ATP `TimeLordServer` (`<name>:TimeLord@<zone>`) on
    /// `WASIVirtualEnvironment.node` (`wasm0`), registering via NBP on DDP socket 2 and
    /// serving live Classic Mac `TL_GETTIME` requests (*Inside AppleTalk, 2nd Ed.* Ch. 7 & Ch. 9).
    /// UDP SNTP/NTP is skipped in WASI because browsers cannot bind raw UDP sockets.
    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        _ = useXPC
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        timeLordWarning = ""
        sntpWarning = ""

        guard enableTimeLord else {
            errorMessage = "Enable TimeLord over AppleTalk to run Network Time Server in the browser demo."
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

        guard effectiveInterface == "wasm0" else {
            errorMessage = "Network Time Server on \(effectiveInterface) requires the native desktop app."
            return
        }

        let serviceConfig = TimeServerServiceConfiguration(
            enableTimeLord: true,
            enableSNTP: false,
            serverName: serverName,
            zone: zone,
            timeZoneMode: timeZoneMode,
            socket: timeLordSocket,
            sntpHost: sntpHost,
            sntpPort: parsedSNTPPort ?? TimeServerServiceConfiguration.Defaults.sntpPort,
            sntpStratum: sntpStratum
        )
        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        isStarting = true
        statusMessage = "Starting Network Time Server..."

        let tlConfig = serviceConfig.buildTimeLordConfiguration()

        serviceTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                _ = try await WASIVirtualEnvironment.node.start()
            } catch {
                self.isStarting = false
                self.isRunning = false
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = "Network Time Server stopped."
                return
            }

            let server = TimeLordServer(
                node: WASIVirtualEnvironment.node,
                configuration: tlConfig
            )
            do {
                let bound = try await server.start()
                guard !Task.isCancelled else {
                    await server.stop()
                    return
                }
                self.timeLordServer = server
                self.timeLordRunning = true
                self.timeLordInterface = effectiveInterface
                self.timeLordAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                self.sntpRunning = false
                self.sntpBoundPort = nil
                self.isStarting = false
                self.isRunning = true
                self.updateStatusSummary()
                WASIVirtualEnvironment.shared.triggerNBPRefresh()
            } catch {
                await server.stop()
                self.isStarting = false
                self.isRunning = false
                self.timeLordWarning = PlatinumForm.friendlyError(error)
                self.errorMessage = self.timeLordWarning
                self.statusMessage = "Network Time Server stopped."
                return
            }

            while !Task.isCancelled && self.isRunning && self.timeLordServer === server {
                let snap = await server.snapshot()
                guard self.timeLordServer === server else { break }
                self.applyTimeLordSnapshot(snap)
                try? await Task.sleep(for: .milliseconds(500))
            }

            await server.stop()
            if self.timeLordServer === server {
                self.timeLordServer = nil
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
        guard isRunning || isStarting || timeLordServer != nil else {
            statusMessage = "Network Time Server is off."
            return
        }
        statusMessage = "Stopping Network Time Server..."
        isRunning = false
        isStarting = false
        serviceTask?.cancel()
        serviceTask = nil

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
        statusMessage = "Network Time Server is off."
    }

    private func applyTimeLordSnapshot(_ timeLord: TimeLordServerSnapshot) {
        timeLordRequests = timeLord.requestsServed
        sntpRequests = 0

        var rows: [UnifiedTimeSyncRow] = []
        rows.reserveCapacity(timeLord.recentSyncs.count)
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
        rows.sort { $0.timestamp > $1.timestamp }
        if rows.count > 50 {
            rows.removeLast(rows.count - 50)
        }
        recentSyncs = rows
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

// MARK: - MacIPGatewayService WASI Backend

extension MacIPGatewayService {
    func start(availableInterfaces: [String], useXPC: Bool = false) {
        _ = (availableInterfaces, useXPC)
        errorMessage = "MacIP Gateway requires the native desktop app."
    }

    func stop(persistStop: Bool = true) {
        _ = persistStop
        isRunning = false
        isStarting = false
        statusMessage = "MacIP Gateway is off."
    }
}

// MARK: - SLPAFPBrowser WASI Backend

extension SLPAFPBrowser {
    func start() {}

    nonisolated static func probeEndpoint(host: String, port: UInt16) async -> SLPProbeOutcome {
        _ = (host, port)
        return SLPProbeOutcome(
            serverName: nil,
            supportedUAMs: [],
            supportedAFPVersions: [],
            serverSignature: nil,
            didParseServerInfo: false
        )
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
        errorMessage = "Hosting local filesystem AppleShare volumes requires the native desktop app."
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

            // Fast initial discovery cadence when the browser LAN boots, then steady 2.5s polls
            // so newly booted Classic Mac emulators appear in Chooser right away.
            let schedule: [Duration] = [.milliseconds(600), .seconds(1), .seconds(2), .milliseconds(2500)]
            var step = 0
            var lastRefreshToken = WASIVirtualEnvironment.shared.nbpRefreshToken

            while !Task.isCancelled && generation == gen {
                // Broadcast NBP LkUp (`=:=@*`) on EtherTalk multicast `09:00:07:ff:ff:ff`
                // and collect both intranode registrations and every remote Classic Mac reply.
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
