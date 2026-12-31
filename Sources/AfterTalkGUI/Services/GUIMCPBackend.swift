// GUIMCPBackend.swift
// AfterTalkGUI
//
// Live `AfterTalkMCPBackend` hosted inside `AfterTalkGUI`:
// - Wraps `StandaloneMCPBackend` for all stateless protocol execution (zero duplication)
// - Exposes live GUI Finder sessions, live FSKit/FUSE mounts, and live `P2PService`
//   manager state & peer actions
// - Extensions split out Packet Monitor (`GUIMCPBackend+PacketMonitor.swift`),
//   Managed Services (`GUIMCPBackend+Services.swift`), and GUI Bridge
//   (`GUIMCPBackend+GUIBridge.swift`).

import AfterTalkDaemon
import Foundation
import MCP
import AfterTalkMCP
import Shared
import AppleTalkP2P
import AfterTalkClient

/// Live `AfterTalkMCPBackend` hosted inside `AfterTalkGUI`.
final class GUIMCPBackend: AfterTalkMCPBackend, @unchecked Sendable {
    typealias Value = MCP.Value
    public let configuration: MCPConfiguration
    public let eventBus: MCPEventBus
    public var coordinator: MachineCoordinator { standalone.coordinator }

    weak var appState: AppState?
    let standalone: StandaloneMCPBackend
    private let aliasLock = NSLock()
    private var guiServiceAliases: [String: String] = [:]

    init(appState: AppState, configuration: MCPConfiguration) {
        self.appState = appState
        self.configuration = configuration
        let bus = MCPEventBus()
        self.eventBus = bus
        self.standalone = StandaloneMCPBackend(configuration: configuration, eventBus: bus)
    }

    func resolveGUIServiceID(_ serviceID: String) -> String? {
        if serviceID.hasPrefix("gui:") { return serviceID }
        return aliasLock.withLock { guiServiceAliases[serviceID] }
    }

    func registerAlias(_ customID: String?, for canonicalGUIID: String) -> String {
        guard let customID, !customID.isEmpty, customID != canonicalGUIID else {
            return canonicalGUIID
        }
        aliasLock.withLock { guiServiceAliases[customID] = canonicalGUIID }
        return customID
    }

    func clearAliases(for canonicalGUIID: String) {
        aliasLock.withLock {
            guiServiceAliases = guiServiceAliases.filter { $0.value != canonicalGUIID }
        }
    }

    func shutdown() async {
        await standalone.shutdown()
    }

    // MARK: - Capabilities & Discovery

    func capabilitiesSnapshot() async -> Value {
        let base = await standalone.capabilitiesSnapshot()
        guard case .object(var dict) = base else { return base }
        dict["gui_attached"] = .bool(true)
        dict["mode"] = .string(MCPRuntimeMode.guiAttached.rawValue)
        return .object(dict)
    }

    func listInterfaces() async -> Value {
        await standalone.listInterfaces()
    }

    func savedServersSnapshot() async -> Value {
        await standalone.savedServersSnapshot()
    }

    func listZones(transport: TransportSpec?, localOnly: Bool, timeoutSeconds: Double) async throws -> Value {
        try await standalone.listZones(transport: transport, localOnly: localOnly, timeoutSeconds: timeoutSeconds)
    }

    func discoverNetwork(
        transport: TransportSpec?,
        nbpObject: String?,
        nbpType: String?,
        zone: String?,
        probeAFP: Bool,
        groupByMachine: Bool,
        timeoutSeconds: Double,
        gamesOnly: Bool = false
    ) async throws -> Value {
        try await standalone.discoverNetwork(
            transport: transport,
            nbpObject: nbpObject,
            nbpType: nbpType,
            zone: zone,
            probeAFP: probeAFP,
            groupByMachine: groupByMachine,
            timeoutSeconds: timeoutSeconds,
            gamesOnly: gamesOnly
        )
    }

    func probeTarget(
        target: String,
        transport: TransportSpec?,
        checks: [String]?,
        pingCount: Int,
        payloadSize: Int,
        deep: Bool,
        username: String?,
        password: String?
    ) async throws -> Value {
        try await standalone.probeTarget(
            target: target,
            transport: transport,
            checks: checks,
            pingCount: pingCount,
            payloadSize: payloadSize,
            deep: deep,
            username: username,
            password: password
        )
    }

    func networkTopologySnapshot() async -> Value {
        await standalone.networkTopologySnapshot()
    }

    // MARK: - AFP Sessions & File Operations (delegated + GUI Finder window visibility)

    func sessionsSnapshot() async -> Value {
        let base = await standalone.sessionsSnapshot()
        let guiWindows = await MainActor.run { [weak appState] () -> [Value] in
            guard let appState else { return [] }
            return appState.browserSessions.filter(\.isOpen).map { s in
                .object([
                    "window_id": .string(s.id.uuidString),
                    "server_name": .string(s.serverName),
                    "volume": .string(s.volumeName),
                    "path": .string(AFPPath(components: s.pathComponents, isAbsolute: true).string),
                    "read_only": .bool(s.isReadOnly),
                    "item_count": .int(s.items.count),
                    "selected_count": .int(s.selectedNodeIDs.count),
                ])
            }
        }
        guard case .object(var dict) = base else { return base }
        dict["gui_finder_windows"] = .array(guiWindows)
        return .object(dict)
    }

    func sessionMessagesSnapshot(sessionID: String) async throws -> Value {
        try await standalone.sessionMessagesSnapshot(sessionID: sessionID)
    }

    func connectAFP(
        savedServer: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        volume: String?,
        readOnly: Bool?,
        openInGUI: Bool,
        uam: String?
    ) async throws -> Value {
        let base = try await standalone.connectAFP(
            savedServer: savedServer,
            transport: transport,
            credentials: credentials,
            volume: volume,
            readOnly: readOnly,
            openInGUI: openInGUI,
            uam: uam
        )
        guard openInGUI, let appState else { return base }
        let openedGUI = await MainActor.run { () -> Bool in
            if let name = savedServer, !name.isEmpty,
               let saved = appState.savedServerStore.servers.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.key == name }) {
                appState.connectSavedServer(saved)
                return true
            }
            if let host = transport?.host, !host.isEmpty,
               let saved = appState.savedServerStore.servers.first(where: { $0.host.caseInsensitiveCompare(host) == .orderedSame }) {
                appState.connectSavedServer(saved)
                return true
            }
            return false
        }
        guard case .object(var dict) = base else { return base }
        dict["opened_in_gui"] = .bool(openedGUI)
        return .object(dict)
    }

    func changeAFPPassword(
        savedServer: String?,
        transport: TransportSpec?,
        username: String,
        oldPasswordEnv: String?,
        newPasswordEnv: String?,
        uam: String?
    ) async throws -> Value {
        try await standalone.changeAFPPassword(
            savedServer: savedServer,
            transport: transport,
            username: username,
            oldPasswordEnv: oldPasswordEnv,
            newPasswordEnv: newPasswordEnv,
            uam: uam
        )
    }

    func disconnectAFP(sessionID: String) async throws -> Value {
        try await standalone.disconnectAFP(sessionID: sessionID)
    }

    func manageVolumes(sessionID: String, action: String, volume: String?, volumePasswordEnv: String?) async throws -> Value {
        try await standalone.manageVolumes(sessionID: sessionID, action: action, volume: volume, volumePasswordEnv: volumePasswordEnv)
    }

    func listFiles(target: FileTarget, includeHidden: Bool) async throws -> Value {
        try await standalone.listFiles(target: target, includeHidden: includeHidden)
    }

    func statFile(target: FileTarget, includeRecursiveSize: Bool) async throws -> Value {
        try await standalone.statFile(target: target, includeRecursiveSize: includeRecursiveSize)
    }

    func readFile(target: FileTarget, fork: String, encoding: String, offset: Int?, length: Int?) async throws -> Value {
        try await standalone.readFile(target: target, fork: fork, encoding: encoding, offset: offset, length: length)
    }

    func writeFile(
        sessionID: String,
        volume: String?,
        path: String,
        content: String,
        encoding: String,
        fileType: String?,
        creator: String?,
        overwrite: Bool,
        createParents: Bool
    ) async throws -> Value {
        try await standalone.writeFile(
            sessionID: sessionID,
            volume: volume,
            path: path,
            content: content,
            encoding: encoding,
            fileType: fileType,
            creator: creator,
            overwrite: overwrite,
            createParents: createParents
        )
    }

    func transferFile(
        source: FileTarget,
        destination: FileTarget,
        preserveMetadata: Bool,
        createParents: Bool,
        clearHasBeenInited: Bool,
        progress: MCPProgressReporter?
    ) async throws -> Value {
        try await standalone.transferFile(
            source: source,
            destination: destination,
            preserveMetadata: preserveMetadata,
            createParents: createParents,
            clearHasBeenInited: clearHasBeenInited,
            progress: progress
        )
    }

    func transfersSnapshot() async -> Value {
        await standalone.transfersSnapshot()
    }

    func manageEntry(sessionID: String, action: String, path: String, destination: String?, volume: String?, recursive: Bool) async throws -> Value {
        try await standalone.manageEntry(sessionID: sessionID, action: action, path: path, destination: destination, volume: volume, recursive: recursive)
    }

    // MARK: - Classic Mac Metadata, Resources, Icons & Archives

    func macMetadata(action: String, target: FileTarget, fileType: String?, creator: String?) async throws -> Value {
        try await standalone.macMetadata(action: action, target: target, fileType: fileType, creator: creator)
    }

    func listResources(target: FileTarget, resourceType: String?) async throws -> Value {
        try await standalone.listResources(target: target, resourceType: resourceType)
    }

    func readResource(target: FileTarget, resourceType: String, resourceID: Int16, format: String) async throws -> (payload: Value, mediaContent: [Tool.Content]) {
        try await standalone.readResource(target: target, resourceType: resourceType, resourceID: resourceID, format: format)
    }

    func getIcon(target: FileTarget?, sessionID: String?, creator: String?, fileType: String?, size: Int) async throws -> (payload: Value, pngData: Data) {
        try await standalone.getIcon(target: target, sessionID: sessionID, creator: creator, fileType: fileType, size: size)
    }

    func encodeArchive(source: FileTarget, outputLocalPath: String, format: String, macBinaryVersion: Int?) async throws -> Value {
        try await standalone.encodeArchive(source: source, outputLocalPath: outputLocalPath, format: format, macBinaryVersion: macBinaryVersion)
    }

    func unpackArchive(
        source: FileTarget,
        destination: FileTarget?,
        maxDepth: Int,
        maxTotalBytes: Int64,
        maxFileCount: Int,
        unpackDiskImages: Bool,
        unpackZip: Bool,
        strictDepth: Bool,
        dryRun: Bool,
        wrapMultipleRoots: Bool,
        clearHasBeenInited: Bool,
        createParents: Bool
    ) async throws -> Value {
        try await standalone.unpackArchive(
            source: source,
            destination: destination,
            maxDepth: maxDepth,
            maxTotalBytes: maxTotalBytes,
            maxFileCount: maxFileCount,
            unpackDiskImages: unpackDiskImages,
            unpackZip: unpackZip,
            strictDepth: strictDepth,
            dryRun: dryRun,
            wrapMultipleRoots: wrapMultipleRoots,
            clearHasBeenInited: clearHasBeenInited,
            createParents: createParents
        )
    }

    func decodeMedia(
        target: FileTarget,
        format: String,
        cardIndex: Int,
        includeScripts: Bool,
        includeImage: Bool,
        includePartOverlays: Bool
    ) async throws -> (payload: Value, mediaContent: [Tool.Content]) {
        try await standalone.decodeMedia(
            target: target,
            format: format,
            cardIndex: cardIndex,
            includeScripts: includeScripts,
            includeImage: includeImage,
            includePartOverlays: includePartOverlays
        )
    }

    // MARK: - Network Time & Printing Clients

    func queryTime(
        protocolMode: String,
        target: String?,
        transport: TransportSpec?,
        zone: String?,
        port: UInt16?,
        ntpVersion: UInt8?,
        localTime: Bool,
        timeoutSeconds: Double
    ) async throws -> Value {
        try await standalone.queryTime(
            protocolMode: protocolMode,
            target: target,
            transport: transport,
            zone: zone,
            port: port,
            ntpVersion: ntpVersion,
            localTime: localTime,
            timeoutSeconds: timeoutSeconds
        )
    }

    func queryPrinters(printer: String?, transport: TransportSpec?, zone: String?, printerTypes: [String]?, queryStatus: Bool) async throws -> Value {
        try await standalone.queryPrinters(printer: printer, transport: transport, zone: zone, printerTypes: printerTypes, queryStatus: queryStatus)
    }

    func sendPrintJob(
        printer: String,
        localPath: String?,
        textContent: String?,
        postscriptContent: String?,
        printerType: String?,
        transport: TransportSpec?,
        zone: String?,
        color: Bool
    ) async throws -> Value {
        try await standalone.sendPrintJob(
            printer: printer,
            localPath: localPath,
            textContent: textContent,
            postscriptContent: postscriptContent,
            printerType: printerType,
            transport: transport,
            zone: zone,
            color: color
        )
    }

    func laserWriterUtility(
        printer: String,
        action: String,
        params: [String: Value]?,
        transport: TransportSpec?,
        zone: String?
    ) async throws -> Value {
        try await standalone.laserWriterUtility(
            printer: printer,
            action: action,
            params: params,
            transport: transport,
            zone: zone
        )
    }

    // MARK: - Live P2P Trusted Peers Wiring (`appState.p2pService` + Standalone Fallback)

    func p2pStatus(includeDirectory: Bool, query: String?, accessFilter: String?) async throws -> Value {
        let mgr = await MainActor.run { [weak appState] () -> P2PManager? in
            appState?.p2pService.manager
        }
        guard let mgr else {
            return try await standalone.p2pStatus(includeDirectory: includeDirectory, query: query, accessFilter: accessFilter)
        }
        let cfg = await mgr.currentConfig()
        let snap = await mgr.snapshot()
        return StandaloneMCPBackend.encodeP2PSnapshot(
            snap,
            config: cfg,
            includeDirectory: includeDirectory,
            query: query,
            accessFilter: accessFilter
        )
    }

    func p2pConfigure(params: [String: Value]) async throws -> Value {
        let mgrAndState = await MainActor.run { [weak appState] () -> (P2PManager, AppState)? in
            guard let appState, let mgr = appState.p2pService.manager else { return nil }
            return (mgr, appState)
        }
        guard let (mgr, appState) = mgrAndState else {
            return try await standalone.p2pConfigure(params: params)
        }

        let requestedEnabled = params["enabled"]?.boolValue
        let requestedAutoBridge = params["auto_lan_bridge"]?.boolValue
        let requestedAutoBridgeIfaces = params["auto_lan_bridge_interfaces"]?.arrayValue?.compactMap(\.stringValue)
        let requestedVisibility = params["visibility"]?.stringValue
            .flatMap { PeerVisibility(rawValue: $0.lowercased()) }
        let requestedPrivacy = params["privacy_policy"]?.stringValue
            .flatMap { RequestPrivacyPolicy(rawValue: $0.lowercased()) }

        await MainActor.run {
            let p2p = appState.p2pService
            if let name = params["display_name"]?.stringValue { p2p.displayName = name }
            if let zone = params["zone"]?.stringValue { p2p.zoneName = zone }
            if let note = params["note"]?.stringValue { p2p.note = note }
            if let relays = params["relays"]?.arrayValue?.compactMap(\.stringValue), !relays.isEmpty {
                p2p.relaysText = relays.joined(separator: "\n")
            }
            if let relayOnly = params["relay_only"]?.boolValue { p2p.turnRelayOnly = relayOnly }
            if let autoBridge = requestedAutoBridge { p2p.autoLANBridgeEnabled = autoBridge }
            if let vis = requestedVisibility, let idx = PeerVisibility.allCases.firstIndex(of: vis) {
                p2p.visibilityIndex = Int32(idx)
            }
            if let policy = requestedPrivacy, let idx = RequestPrivacyPolicy.allCases.firstIndex(of: policy) {
                p2p.privacyPolicyIndex = Int32(idx)
            }
            if let enabled = requestedEnabled {
                p2p.isEnabled = enabled
            }
            p2p.persistPreferences()
        }

        if let vis = requestedVisibility {
            await mgr.setVisibility(vis)
        }
        await mgr.updateConfig { cfg in
            if let name = params["display_name"]?.stringValue { cfg.displayName = name }
            if let zone = params["zone"]?.stringValue { cfg.zoneName = zone }
            if let note = params["note"]?.stringValue { cfg.note = note }
            if let relays = params["relays"]?.arrayValue?.compactMap(\.stringValue), !relays.isEmpty {
                cfg.relays = relays
            }
            if let relayOnly = params["relay_only"]?.boolValue { cfg.turnServer.relayOnly = relayOnly }
            if let autoBridge = requestedAutoBridge { cfg.autoLANBridge.enabled = autoBridge }
            if let bridgeIfaces = requestedAutoBridgeIfaces {
                cfg.autoLANBridge.interfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(bridgeIfaces)
            }
            if let policy = requestedPrivacy { cfg.privacyPolicy = policy }
        }
        if let enabled = requestedEnabled {
            let currentlyRunning = await mgr.snapshot().isRunning
            if enabled && !currentlyRunning {
                await MainActor.run { appState.p2pService.start() }
                await mgr.start()
            } else if !enabled && currentlyRunning {
                await MainActor.run { appState.p2pService.stop() }
                await mgr.stop()
            }
        }

        let updatedSnap = await mgr.snapshot()
        await MainActor.run {
            appState.p2pService.snapshot = updatedSnap
        }
        await eventBus.notifyResourceUpdated("aftertalk://p2p/state", "aftertalk://gui/state/p2p")
        return try await p2pStatus(includeDirectory: false, query: nil, accessFilter: nil)
    }

    func p2pPeerAction(
        action: String,
        peerID: String?,
        greeting: String?,
        expiresHours: Double?,
        permissions: [String: Value]?,
        shareOverrides: [String: String]?
    ) async throws -> Value {
        let mgr = await MainActor.run { [weak appState] () -> P2PManager? in
            appState?.p2pService.manager
        }
        guard let mgr else {
            return try await standalone.p2pPeerAction(
                action: action,
                peerID: peerID,
                greeting: greeting,
                expiresHours: expiresHours,
                permissions: permissions,
                shareOverrides: shareOverrides
            )
        }
        let result = try await StandaloneMCPBackend.executeP2PPeerAction(
            on: mgr,
            action: action,
            peerID: peerID,
            greeting: greeting,
            expiresHours: expiresHours,
            permissions: permissions,
            shareOverrides: shareOverrides
        )
        let updatedSnap = await mgr.snapshot()
        await MainActor.run { [weak appState] in
            appState?.p2pService.snapshot = updatedSnap
        }
        await eventBus.notifyResourceUpdated("aftertalk://p2p/state", "aftertalk://gui/state/p2p")
        return result
    }

    // MARK: - Mounts, Program Linking & Apple Network Assistant

    func listMounts() async -> Value {
        let guiMounts = await MainActor.run { [weak appState] () -> Value? in
            guard let appState else { return nil }
            let fs = appState.fskitService
            return .object([
                "platform": .string(appState.mountUIPlatform == .linux ? "linux" : "macos"),
                "extension_status": .string(fs.extensionStatus.label),
                "helper_status": .string(fs.helperStatus.label),
                "mounted_volumes": .array(fs.mountedVolumes.map { v in
                    .object([
                        "id": .string(v.id),
                        "name": .string(v.name),
                        "source_url": .string(v.sourceURL),
                        "mount_point": .string(v.mountPoint.path),
                        "read_only": .bool(v.isReadOnly),
                    ])
                }),
            ])
        }
        if let guiMounts { return guiMounts }
        return await standalone.listMounts()
    }

    func mountVolume(mountPoint: String, savedServer: String?, transport: TransportSpec?, credentials: CredentialRef?, volume: String?, readOnly: Bool) async throws -> Value {
        try await standalone.mountVolume(mountPoint: mountPoint, savedServer: savedServer, transport: transport, credentials: credentials, volume: volume, readOnly: readOnly)
    }

    func unmountVolume(mountPoint: String) async throws -> Value {
        try await standalone.unmountVolume(mountPoint: mountPoint)
    }

    func ppcListPorts(target: String, transport: TransportSpec?, credentials: CredentialRef?) async throws -> Value {
        try await standalone.ppcListPorts(target: target, transport: transport, credentials: credentials)
    }

    func ppcGetDictionary(target: String, portName: String, transport: TransportSpec?, credentials: CredentialRef?, language: Int16) async throws -> Value {
        try await standalone.ppcGetDictionary(target: target, portName: portName, transport: transport, credentials: credentials, language: language)
    }

    func ppcSendEvent(target: String, portName: String, eventClass: String, eventID: String, parameters: [String: Value]?, waitReply: Bool, transport: TransportSpec?, credentials: CredentialRef?) async throws -> Value {
        try await standalone.ppcSendEvent(target: target, portName: portName, eventClass: eventClass, eventID: eventID, parameters: parameters, waitReply: waitReply, transport: transport, credentials: credentials)
    }

    func applescriptRun(script: String, defaultTarget: String?, zone: String?, checkOnly: Bool, timeoutSeconds: Double, transport: TransportSpec?, credentials: CredentialRef?) async throws -> Value {
        try await standalone.applescriptRun(script: script, defaultTarget: defaultTarget, zone: zone, checkOnly: checkOnly, timeoutSeconds: timeoutSeconds, transport: transport, credentials: credentials)
    }

    func anaDiscover(transport: TransportSpec?, host: String?, port: UInt16?, zone: String?, timeoutSeconds: Double) async throws -> Value {
        try await standalone.anaDiscover(transport: transport, host: host, port: port, zone: zone, timeoutSeconds: timeoutSeconds)
    }

    func anaCommand(target: String?, action: String, anaSessionID: String?, params: [String: Value]?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value {
        try await standalone.anaCommand(target: target, action: action, anaSessionID: anaSessionID, params: params, transport: transport, credentials: credentials, timeoutSeconds: timeoutSeconds)
    }

    func anaScreenshot(target: String?, anaSessionID: String?, controlMode: Bool, keepSession: Bool, refresh: Bool, useTileProtocol: Bool?, timeoutSeconds: Double, maxWidth: Int?, maxHeight: Int?, transport: TransportSpec?, credentials: CredentialRef?) async throws -> (payload: Value, pngData: Data) {
        try await standalone.anaScreenshot(target: target, anaSessionID: anaSessionID, controlMode: controlMode, keepSession: keepSession, refresh: refresh, useTileProtocol: useTileProtocol, timeoutSeconds: timeoutSeconds, maxWidth: maxWidth, maxHeight: maxHeight, transport: transport, credentials: credentials)
    }

    func anaInput(
        target: String?,
        anaSessionID: String?,
        action: String,
        x: Int?,
        y: Int?,
        toX: Int?,
        toY: Int?,
        steps: Int?,
        key: String?,
        text: String?,
        modifiers: [String]?,
        captureScreenshot: Bool,
        settleMilliseconds: Int?,
        keepSession: Bool,
        maxWidth: Int?,
        maxHeight: Int?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?) {
        try await standalone.anaInput(
            target: target,
            anaSessionID: anaSessionID,
            action: action,
            x: x,
            y: y,
            toX: toX,
            toY: toY,
            steps: steps,
            key: key,
            text: text,
            modifiers: modifiers,
            captureScreenshot: captureScreenshot,
            settleMilliseconds: settleMilliseconds,
            keepSession: keepSession,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds
        )
    }

    func anaShareScreen(
        target: String?,
        anaSessionID: String?,
        source: String?,
        listSources: Bool,
        imagePath: String?,
        imageBase64: String?,
        displayIndex: Int?,
        displayName: String?,
        windowID: String?,
        windowTitle: String?,
        mode: String?,
        fps: Double?,
        durationSeconds: Double,
        scaleToFit: Bool,
        keepSession: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        try await standalone.anaShareScreen(
            target: target,
            anaSessionID: anaSessionID,
            source: source,
            listSources: listSources,
            imagePath: imagePath,
            imageBase64: imageBase64,
            displayIndex: displayIndex,
            displayName: displayName,
            windowID: windowID,
            windowTitle: windowTitle,
            mode: mode,
            fps: fps,
            durationSeconds: durationSeconds,
            scaleToFit: scaleToFit,
            keepSession: keepSession,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds
        )
    }

    func anaCopyItems(
        target: String?,
        anaSessionID: String?,
        localPaths: [String],
        destination: String?,
        conflictPolicy: String?,
        copyAndOpen: Bool,
        unwrapArchives: Bool,
        fileType: String?,
        creator: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        try await standalone.anaCopyItems(
            target: target,
            anaSessionID: anaSessionID,
            localPaths: localPaths,
            destination: destination,
            conflictPolicy: conflictPolicy,
            copyAndOpen: copyAndOpen,
            unwrapArchives: unwrapArchives,
            fileType: fileType,
            creator: creator,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds
        )
    }

    func anaQuitApps(
        target: String?,
        anaSessionID: String?,
        appName: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        try await standalone.anaQuitApps(
            target: target,
            anaSessionID: anaSessionID,
            appName: appName,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds
        )
    }

    func anaAnnounceAudio(
        target: String?,
        anaSessionID: String?,
        filePath: String?,
        chime: Bool,
        toneHz: Double?,
        durationSeconds: Double?,
        codec: String?,
        sampleRateHz: Double?,
        gain: Double?,
        paceRealTime: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        try await standalone.anaAnnounceAudio(
            target: target,
            anaSessionID: anaSessionID,
            filePath: filePath,
            chime: chime,
            toneHz: toneHz,
            durationSeconds: durationSeconds,
            codec: codec,
            sampleRateHz: sampleRateHz,
            gain: gain,
            paceRealTime: paceRealTime,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds
        )
    }

    func anaChat(
        action: String,
        target: String?,
        anaSessionID: String?,
        message: String?,
        adminName: String?,
        sinceSequence: UInt64?,
        waitSeconds: Double?,
        disconnectSession: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        try await standalone.anaChat(
            action: action,
            target: target,
            anaSessionID: anaSessionID,
            message: message,
            adminName: adminName,
            sinceSequence: sinceSequence,
            waitSeconds: waitSeconds,
            disconnectSession: disconnectSession,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds
        )
    }
    func timbuktuDiscover(transport: TransportSpec?, zone: String?, timeoutSeconds: Double) async throws -> Value {
        try await standalone.timbuktuDiscover(transport: transport, zone: zone, timeoutSeconds: timeoutSeconds)
    }

    func timbuktuInfo(target: String, service: String?, transport: TransportSpec?, timeoutSeconds: Double) async throws -> Value {
        try await standalone.timbuktuInfo(target: target, service: service, transport: transport, timeoutSeconds: timeoutSeconds)
    }

    func timbuktuScreenshot(target: String, transport: TransportSpec?, credentials: CredentialRef?, settleMilliseconds: Int?, timeoutSeconds: Double) async throws -> (payload: Value, pngData: Data) {
        try await standalone.timbuktuScreenshot(target: target, transport: transport, credentials: credentials, settleMilliseconds: settleMilliseconds, timeoutSeconds: timeoutSeconds)
    }

    func timbuktuInput(
        target: String,
        action: String,
        x: Int?,
        y: Int?,
        key: String?,
        text: String?,
        modifiers: [String]?,
        captureScreenshot: Bool,
        settleMilliseconds: Int?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?) {
        try await standalone.timbuktuInput(
            target: target,
            action: action,
            x: x,
            y: y,
            key: key,
            text: text,
            modifiers: modifiers,
            captureScreenshot: captureScreenshot,
            settleMilliseconds: settleMilliseconds,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds
        )
    }

    func timbuktuFlashNote(target: String, message: String, attachments: [String]?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value {
        try await standalone.timbuktuFlashNote(target: target, message: message, attachments: attachments, transport: transport, credentials: credentials, timeoutSeconds: timeoutSeconds)
    }

    func ppcClipboardGet(target: String, portName: String?, requestedType: String?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> (payload: Value, pngData: Data?) {
        try await standalone.ppcClipboardGet(target: target, portName: portName, requestedType: requestedType, transport: transport, credentials: credentials, timeoutSeconds: timeoutSeconds)
    }

    func ppcClipboardSet(target: String, portName: String?, text: String?, imagePath: String?, imageBase64: String?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value {
        try await standalone.ppcClipboardSet(target: target, portName: portName, text: text, imagePath: imagePath, imageBase64: imageBase64, transport: transport, credentials: credentials, timeoutSeconds: timeoutSeconds)
    }

    func timbuktuClipboardGet(target: String, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> (payload: Value, pngData: Data?) {
        try await standalone.timbuktuClipboardGet(target: target, transport: transport, credentials: credentials, timeoutSeconds: timeoutSeconds)
    }

    func timbuktuClipboardSet(target: String, text: String?, imagePath: String?, imageBase64: String?, transport: TransportSpec?, credentials: CredentialRef?, timeoutSeconds: Double) async throws -> Value {
        try await standalone.timbuktuClipboardSet(target: target, text: text, imagePath: imagePath, imageBase64: imageBase64, transport: transport, credentials: credentials, timeoutSeconds: timeoutSeconds)
    }
}
