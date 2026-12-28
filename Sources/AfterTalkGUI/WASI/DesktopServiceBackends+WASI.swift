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

    nonisolated static func openRemoteAppleScriptDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        _ = (interface, useXPC, replySocket)
        throw AppleScriptError.transportError(
            message: "Remote AppleTalk script targets require the native desktop app; local Pure-Swift evaluation works directly in the browser."
        )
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
        _ = (interface, useXPC, replySocket)
        throw PPCError.protocolError("Program Linking over AppleTalk requires the native desktop app.")
    }

    nonisolated static func discoverTimbuktuAppleTalkHosts(
        interfaces: [String],
        zone: String
    ) async -> [TimbuktuEndpoint] {
        _ = (interfaces, zone)
        return []
    }

    nonisolated static func makeTimbuktuTransportProvider(
        for endpoint: TimbuktuEndpoint
    ) async throws -> (any TimbuktuTransportProvider, @Sendable () async -> Void) {
        _ = endpoint
        throw NSError(
            domain: "TimbuktuService",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Timbuktu remote screen requires the native desktop app."]
        )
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
        _ = allowEphemeralPort
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        guard WASIWebSerialBridge.isSupported else {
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

        let mode = selectedProtocolMode
        if mode == .ppp {
            errorMessage = WASIWebSerialError.pppUnsupportedInBrowser.localizedDescription
            return
        }
        guard enableSerial else {
            errorMessage = WASIWebSerialError.tcpUnsupportedInBrowser.localizedDescription
            return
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

        let effectiveSerialPath = serialDevicePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? WASIWebSerialBridge.virtualPortPath
            : serialDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModemMode: ATModemMode = modemModeOverride
            ?? (physicalModemAnswer ? .physicalModemAnswer : .nullModemEmulator)

        let serverCfg: ARAPServerConfiguration
        do {
            serverCfg = try ARAPServerConfiguration.build(
                protocolMode: mode,
                serialDevicePath: effectiveSerialPath,
                serialBaudRate: selectedBaudRate,
                serialHardwareFlowControl: hardwareFlowControl,
                tcpBindHost: tcpBindHost,
                enableTCP: false,
                tcpPort: nil,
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
        statusMessage = "Waiting for WebSerial port selection..."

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
                        clientLabel: "WebSerial",
                        detail: "WebSerial port closed."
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
                    clientLabel: "WebSerial",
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
                    clientLabel: "WebSerial",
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

// MARK: - TimeServerService WASI Backend

extension TimeServerService {
    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        _ = (availableInterfaces, useXPC, allowEphemeralPort)
        errorMessage = "Network Time Server requires the native desktop app."
    }

    func stop(persistStop: Bool = true) {
        _ = persistStop
        isRunning = false
        isStarting = false
        statusMessage = "Network Time Server is off."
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
                    // the virtual L2 switch still discover and mount AfterTalk via NBP).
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
