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
        _ = (interface, replySocket, useXPC)
        return nil
    }

    nonisolated static func makeAppleTalkToolDatagramIO(
        spec: AppleTalkToolTransportSpec,
        socket: UInt8,
        preferredNode: UInt8? = nil
    ) -> any AppleTalkDatagramIO {
        _ = (spec, socket, preferredNode)
        return LocalAppleTalkService()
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
        _ = (useHelper, localSocket)
        let effective = interface.isEmpty ? "wasm0" : interface
        return (LocalAppleTalkService(), effective, effective)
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
    func runInterfaceWorker(
        interface: String,
        accessMode: NetworkAccessMode,
        helperWorking: Bool,
        generation gen: UInt64
    ) async {
        _ = (interface, accessMode, helperWorking, gen)
    }
}

#endif
