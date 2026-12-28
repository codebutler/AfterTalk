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
        _ = (interfaceName, useAppleTalk, useXPC, parsedTCPPort, net, node, allowEphemeralPort)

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
                afpConfig.enableTCP = false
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
                    self.statusMessage = "Sharing \"\(name)\" on wasm0"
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
            self.serverCore = nil
            self.liveVolumeIDs.removeAll()
            self.liveVolumeMeta.reset([:])
            self.isStarting = false
            self.isRunning = false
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
