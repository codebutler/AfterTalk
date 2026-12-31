// WASIVirtualEnvironment+Services.swift
// AfterTalkGUI
//
// Virtual TCP/IP AFP/SLP service lifecycle, mounted YoreFS AFP volume opener,
// and co-located WASM C-ABI shims for demo service actions, P2P directory
// requests, and YoreFS mount table synchronization.

#if os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import AppleTalkCore
import AppleTalkP2P
import SwiftImGui
import Utilities
import HostPolledExecutor

// MARK: - YoreFS Host Imports & C-ABI Exports

/// Requests that the browser host mount an AFP volume into YoreFS (`/Volumes/<VolumeName>`).
/// JS completes asynchronously via `aftertalk_yorefs_mount_complete` and pushes the updated
/// mount table via `aftertalk_yorefs_sync_mounts`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_yorefs_mount")
func aftertalk_yorefs_mount(
    _ reqId: UInt32,
    _ jsonPtr: UnsafeRawPointer?,
    _ jsonLen: Int32
)

/// Requests that the browser host unmount a YoreFS mount point (e.g. `/Volumes/AfterTalk Shared`).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_yorefs_unmount")
func aftertalk_yorefs_unmount(
    _ pathPtr: UnsafeRawPointer?,
    _ pathLen: Int32
)

/// Requests that the browser host reveal a mounted YoreFS volume by focusing AfterTalk
/// and opening/focusing its Platinum Finder window for the volume at `path`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_yorefs_reveal")
func aftertalk_yorefs_reveal(
    _ pathPtr: UnsafeRawPointer?,
    _ pathLen: Int32
)

/// Starts or stops a named virtual TCP/IP or P2P service (`"retro-proxy"`, `"macip"`, `"p2p"`, `"time"`, etc.)
/// and optionally opens its Settings or Activity window (`openWindow != 0`). Used by the browser
/// demo E2E harness and developer API.
@_expose(wasm, "aftertalk_demo_service_action")
@_cdecl("aftertalk_demo_service_action")
func aftertalk_demo_service_action(
    _ servicePtr: UnsafeRawPointer?,
    _ serviceLen: Int32,
    _ startFlag: Int32,
    _ openWindow: Int32
) -> Int32 {
    guard wasiRuntimeReady else { return 0 }
    let name = wasiUTF8String(servicePtr, serviceLen)
    let ok: Bool = MainActor.assumeIsolated {
        guard let appState = wasiAppState else { return false }
        switch name {
        case "retro-proxy":
            if startFlag != 0 {
                appState.retroProxyService.startHTTPProxy()
            } else {
                appState.retroProxyService.stopHTTPProxy()
            }
            if openWindow == 1 {
                appState.openRetroProxySettingsWindow()
            } else if openWindow == 2 {
                appState.openRetroProxyLogWindow()
            }
            return true
        case "macip":
            if startFlag != 0 {
                appState.macIPGatewayService.start(availableInterfaces: ["wasm0"], useXPC: false)
            } else {
                appState.macIPGatewayService.stop()
            }
            if openWindow == 1 {
                appState.openSettingsWindow(tab: 4)
            } else if openWindow == 2 {
                appState.openMacIPLeasesWindow()
            }
            return true
        case "p2p":
            if startFlag != 0 {
                if !appState.p2pService.snapshot.isRunning && !appState.p2pService.isStarting {
                    appState.p2pService.start()
                }
            } else {
                appState.p2pService.stop()
            }
            if openWindow == 1 {
                appState.openP2PSettingsWindow(tab: 0)
            } else if openWindow == 2 {
                appState.openP2PActivityWindow()
            } else if openWindow == 3 {
                appState.openP2PSettingsWindow(tab: 2)
            }
            return true
        case "time":
            if startFlag != 0 {
                appState.timeServerService.start(availableInterfaces: ["wasm0"], useXPC: false)
            } else {
                appState.timeServerService.stop()
            }
            if openWindow == 1 {
                appState.openSettingsWindow(tab: 5)
            }
            return true
        case "time-sntp":
            appState.timeServerService.enableSNTP = true
            if startFlag != 0 {
                appState.timeServerService.start(availableInterfaces: ["wasm0"], useXPC: false)
            } else {
                appState.timeServerService.stop()
            }
            if openWindow == 1 {
                appState.openSettingsWindow(tab: 5)
            }
            return true
        case "printing-lpr":
            appState.printSharingService.enableLPR = true
            if startFlag != 0 {
                appState.printSharingService.start(availableInterfaces: ["wasm0"], useXPC: false)
            } else {
                appState.printSharingService.stop()
            }
            if openWindow == 1 {
                appState.openSettingsWindow(tab: 3)
            } else if openWindow == 2 {
                appState.openPrintersWindow()
            }
            return true
        case "arap-tcp":
            appState.arapService.enableSerial = false
            appState.arapService.enableTCP = true
            // The browser's own emulated Mac is the only possible caller, and it dials in as a guest.
            appState.arapService.allowGuest = true
            if startFlag != 0 {
                appState.arapService.start(attachedRouter: appState.routerService.activeRouter)
            } else {
                appState.arapService.stop()
            }
            if openWindow == 1 {
                appState.openSettingsWindow(tab: 8)
            } else if openWindow == 2 {
                appState.openARAPActivityWindow()
            }
            return true
        default:
            return false
        }
    }
    _ = ReactorExecutor.shared.poll(budget: 4_000)
    return ok ? 1 : 0
}

@_expose(wasm, "aftertalk_p2p_request_directory_peer")
@_cdecl("aftertalk_p2p_request_directory_peer")
func aftertalk_p2p_request_directory_peer(
    _ peerIDPtr: UnsafeRawPointer?,
    _ peerIDLen: Int32,
    _ notePtr: UnsafeRawPointer?,
    _ noteLen: Int32
) -> Int32 {
    guard wasiRuntimeReady else { return 0 }
    let peerID = wasiUTF8String(peerIDPtr, peerIDLen).lowercased()
    let note = wasiUTF8String(notePtr, noteLen)
    let ok: Bool = MainActor.assumeIsolated {
        guard let appState = wasiAppState,
              let card = appState.p2pService.snapshot.directoryPeers.first(where: { $0.peerID.lowercased() == peerID }) else {
            return false
        }
        appState.p2pService.requestDirectoryPeer(card, customNote: note)
        return true
    }
    _ = ReactorExecutor.shared.poll(budget: 4_000)
    return ok ? 1 : 0
}

/// Syncs the live YoreFS mount table JSON array from JS into `AppState.fskitService.mountedVolumes`
/// so AfterTalk's **Mounted Volumes** window and system tray reflect mounts created from either
/// the Ghostty Terminal (`aft afp mount`) or AfterTalk's Volume Select dialog.
@_expose(wasm, "aftertalk_yorefs_sync_mounts")
@_cdecl("aftertalk_yorefs_sync_mounts")
func aftertalk_yorefs_sync_mounts(_ jsonPtr: UnsafeRawPointer?, _ jsonLen: Int32) {
    guard wasiRuntimeReady else { return }
    let data: Data
    if let jsonPtr, jsonLen > 0 {
        data = Data(bytes: jsonPtr, count: Int(jsonLen))
    } else {
        data = Data("[]".utf8)
    }
    MainActor.assumeIsolated {
        wasiAppState?.fskitService.applySyncedMounts(jsonData: data)
    }
    _ = ReactorExecutor.shared.poll(budget: 1_000)
}

/// Completes a GUI-initiated YoreFS mount request (`aftertalk_yorefs_mount`), updating
/// `FSKitMountService.isMounting`, `statusMessage`, and `errorMessage`.
@_expose(wasm, "aftertalk_yorefs_mount_complete")
@_cdecl("aftertalk_yorefs_mount_complete")
func aftertalk_yorefs_mount_complete(
    _ reqId: UInt32,
    _ ok: Int32,
    _ msgPtr: UnsafeRawPointer?,
    _ msgLen: Int32
) {
    guard wasiRuntimeReady else { return }
    let message = wasiUTF8String(msgPtr, msgLen)
    MainActor.assumeIsolated {
        wasiAppState?.fskitService.handleMountComplete(
            reqID: reqId,
            succeeded: ok != 0,
            message: message
        )
    }
    _ = ReactorExecutor.shared.poll(budget: 1_000)
}

/// Opens or focuses AfterTalk's Classic Mac OS 9 Platinum Finder / File Browser window
/// for a mounted AFP share (invoked when double-clicking a mounted volume desktop icon
/// on `/demo/` or choosing Open from its Platinum context menu).
///
/// If an open `BrowserSession` already matches `(host, volume)`, it is immediately brought
/// to the front; otherwise an asynchronous AFP session is established over the live virtual
/// EtherTalk Phase 2 or TCP/IP DSI transport and opened directly at the volume's root.
///
/// Returns `1` if the request was dispatched, or `0` if the runtime is uninitialized or both
/// `host` and `volume` are empty.
@_expose(wasm, "wasi_gui_open_mounted_volume")
@_cdecl("wasi_gui_open_mounted_volume")
func wasi_gui_open_mounted_volume(
    _ hostPtr: UnsafeRawPointer?,
    _ hostLen: Int32,
    _ volumePtr: UnsafeRawPointer?,
    _ volumeLen: Int32,
    _ userPtr: UnsafeRawPointer?,
    _ userLen: Int32,
    _ passPtr: UnsafeRawPointer?,
    _ passLen: Int32
) -> Int32 {
    guard wasiRuntimeReady else { return 0 }
    let host = wasiUTF8String(hostPtr, hostLen)
    let volume = wasiUTF8String(volumePtr, volumeLen)
    let user = wasiUTF8String(userPtr, userLen)
    let pass = wasiUTF8String(passPtr, passLen)
    guard !host.isEmpty || !volume.isEmpty else { return 0 }
    let dispatched: Bool = MainActor.assumeIsolated {
        guard let appState = wasiAppState else { return false }
        WASIVirtualEnvironment.shared.openMountedVolume(
            host: host,
            volume: volume,
            username: user,
            password: pass,
            appState: appState
        )
        return true
    }
    _ = ReactorExecutor.shared.poll(budget: 4_000)
    return dispatched ? 1 : 0
}

// MARK: - Virtual TCP Services & Mounted Volume Opener

extension WASIVirtualEnvironment {
    /// Opens a fresh DDP socket (preferring classic AFP SLS socket 250) on `Self.node`.
    /// Because `ASPServer.stop()` closes its `AppleTalkDatagramIO`, each server start must
    /// open a new socket rather than reusing a previously closed one.
    func openServerSocket() async throws -> AppleTalkSocket {
        let sock: AppleTalkSocket
        do {
            sock = try await Self.node.openSocket(250, capacity: 256)
        } catch AppleTalkNodeError.socketInUse {
            sock = try await Self.node.openSocket(nil, capacity: 256)
        }
        serverSocket = sock
        return sock
    }

    func clearServerSocketIfCurrent(_ sock: AppleTalkSocket) {
        if serverSocket === sock {
            serverSocket = nil
        }
    }

    var activeServerSocketNumber: UInt8 {
        serverSocket?.number ?? 250
    }

    func syncActiveServerCore(_ core: AFPServerCore?, serverName: String) {
        serverCore = core
        hostedServerName = serverName
    }

    func markServerRunning(_ running: Bool) {
        serverRunning = running
    }

    /// Starts (or replaces) the virtual TCP/IP DSI (`10.0.2.1:<port>`) and SLPv1/v2 (`UDP :427`)
    /// frontends for `core` in virtual LAN demo mode.
    func startVirtualTCPServices(core: AFPServerCore, serverName: String, tcpPort: UInt16 = 548) async -> (dsiRunning: Bool, slpRunning: Bool) {
        await stopVirtualTCPServices()
        guard Self.isVirtualLANMode else { return (false, false) }
        var dsiOk = false
        var slpOk = false
        let dsiServer = WASIVNetDSIServer(core: core, port: tcpPort)
        if (try? await dsiServer.start()) != nil {
            self.dsiTCPServer = dsiServer
            self.dsiTCPRunning = true
            dsiOk = true
        }
        let slp = WASISLPResponder(serverName: serverName, host: "10.0.2.1", afpPort: tcpPort)
        if (try? await slp.start()) != nil {
            self.slpResponder = slp
            slpOk = true
        }
        return (dsiOk, slpOk)
    }

    /// Stops any active virtual TCP/IP DSI and SLPv1/v2 responders.
    func stopVirtualTCPServices() async {
        if let dsi = dsiTCPServer {
            await dsi.stop()
            dsiTCPServer = nil
        }
        dsiTCPRunning = false
        if let slp = slpResponder {
            await slp.stop()
            slpResponder = nil
        }
    }

    /// Forgets the AFP server on `sock`, which has ended, and its TCP/IP frontends.
    func serverEnded(on sock: AppleTalkSocket) async {
        clearServerSocketIfCurrent(sock)
        markServerRunning(false)
        await stopVirtualTCPServices()
    }

    /// Triggers an immediate NBP `=:=@*` broadcast pass in `NBPBrowseService`.
    func triggerNBPRefresh() {
        nbpRefreshToken &+= 1
    }

    // MARK: - Open / Focus Mounted AFP Volume in Platinum Finder

    /// Returns an already-open `BrowserSession` matching `(host, volume)` (preferring a window
    /// currently positioned at the volume root `directoryID == 2`), or `nil` if none is open.
    func findOpenBrowserSession(
        host: String,
        volume: String,
        appState: AppState
    ) -> BrowserSession? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVol = volume.trimmingCharacters(in: .whitespacesAndNewlines)

        let matches = appState.browserSessions.filter { session in
            guard session.isOpen else { return false }
            if !trimmedVol.isEmpty && !AppleTalkNameCodec.equalsCaseInsensitive(session.volumeName, trimmedVol) {
                return false
            }
            return sessionMatchesHost(session, host: trimmedHost, appState: appState)
        }
        return matches.first(where: { $0.currentDirectoryID == 2 }) ?? matches.first
    }

    /// Brings an existing `BrowserSession` window to the front inside AfterTalk's Platinum desktop.
    func focusBrowserSession(_ session: BrowserSession, appState: AppState) {
        session.isOpen = true
        appState._focusedSession = session
        appState._focusedWindow = .browser(session)
        SetWindowFocus.now("###browser_\(session.id)")
    }

    /// Opens (or focuses if already open) AfterTalk's Classic Mac OS 9 Platinum Finder / File Browser
    /// window for a mounted AFP share over the live EtherTalk Phase 2 or virtual TCP/IP DSI transport.
    func openMountedVolume(
        host: String,
        volume: String,
        username: String = "",
        password: String = "",
        isReadOnly: Bool? = nil,
        appState: AppState
    ) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVolume = volume.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Focus an already-open Finder window for this (server, volume) if one exists.
        if let existing = findOpenBrowserSession(host: trimmedHost, volume: trimmedVolume, appState: appState) {
            focusBrowserSession(existing, appState: appState)
            return
        }

        // 2. Deduplicate rapid repeated double-clicks while the async AFP open is in flight.
        let dedupKey = "\(trimmedHost.lowercased())|\(trimmedVolume.lowercased())"
        guard !pendingMountedVolumeOpens.contains(dedupKey) else { return }
        pendingMountedVolumeOpens.insert(dedupKey)

        // Inherit read-only state from the synced YoreFS mount entry if not explicitly specified.
        let matchedMount = appState.fskitService.mountedVolumes.first { entry in
            AppleTalkNameCodec.equalsCaseInsensitive(entry.name, trimmedVolume)
                && (trimmedHost.isEmpty || AppleTalkNameCodec.equalsCaseInsensitive(entry.serverHost, trimmedHost))
        }
        let effectiveReadOnly = isReadOnly ?? matchedMount?.isReadOnly ?? false

        Task { @MainActor [weak self, weak appState] in
            guard let self, let appState else { return }
            defer { self.pendingMountedVolumeOpens.remove(dedupKey) }

            do {
                let resolved = try await self.resolveMountedAFPTarget(host: trimmedHost, appState: appState)

                // Re-check against the resolved friendly server name in case it was already open
                // under its NBP name while `host` was an AppleTalk address or IP.
                if let existing = self.findOpenBrowserSession(
                    host: resolved.serverName,
                    volume: trimmedVolume,
                    appState: appState
                ) {
                    self.focusBrowserSession(existing, appState: appState)
                    return
                }

                let client = AFPClient(transport: resolved.transport)
                await client.setReadOnly(effectiveReadOnly)
                do {
                    try await client.connect()
                    if !trimmedUser.isEmpty {
                        try await client.login(username: trimmedUser, password: password)
                    } else {
                        try await client.loginGuest()
                    }

                    let finalVolumeName: String
                    if !trimmedVolume.isEmpty {
                        finalVolumeName = trimmedVolume
                    } else {
                        let vols = try await client.getVolumes()
                        guard let first = vols.first else {
                            throw NSError(
                                domain: "AfterTalk.WASIMount",
                                code: -1,
                                userInfo: [
                                    NSLocalizedDescriptionKey: "No AFP volumes are available on '\(resolved.serverName)'.",
                                ]
                            )
                        }
                        finalVolumeName = first.name
                    }

                    let openedVolID = try await client.openVolume(name: finalVolumeName)
                    let session = BrowserSession(
                        client: client,
                        volumeID: openedVolID,
                        volumeName: finalVolumeName,
                        serverName: resolved.serverName,
                        ownsVolume: true,
                        isReadOnly: effectiveReadOnly
                    )
                    session.onError = { [weak appState] msg in
                        appState?.showError(title: "The operation could not be completed.", message: msg)
                    }
                    try await session.loadDirectory()

                    // Final duplicate guard before appending in case another flow opened the same share.
                    if let existing = self.findOpenBrowserSession(
                        host: resolved.serverName,
                        volume: finalVolumeName,
                        appState: appState
                    ) {
                        await session.close(closeVolume: true)
                        await client.disconnect()
                        self.focusBrowserSession(existing, appState: appState)
                        return
                    }

                    appState.browserSessions.append(session)
                    self.focusBrowserSession(session, appState: appState)
                } catch {
                    await client.disconnect()
                    throw error
                }
            } catch {
                let displayVol = trimmedVolume.isEmpty ? (trimmedHost.isEmpty ? self.hostedServerName : trimmedHost) : trimmedVolume
                WASIAssetRegistry.log(3, "Failed to open mounted volume '\(displayVol)': \(error)")
                appState.showError(
                    title: "The volume \"\(displayVol)\" could not be opened.",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func sessionMatchesHost(_ session: BrowserSession, host: String, appState: AppState) -> Bool {
        if host.isEmpty { return true }
        if AppleTalkNameCodec.equalsCaseInsensitive(session.serverName, host) {
            return true
        }
        // Strip optional `:type@zone` suffix if caller passed a full NBP entity string.
        let nbpObject: String = {
            var base = host
            if let atIdx = base.firstIndex(of: "@") { base = String(base[..<atIdx]) }
            if let colonIdx = base.firstIndex(of: ":") { base = String(base[..<colonIdx]) }
            return base
        }()
        if !nbpObject.isEmpty && AppleTalkNameCodec.equalsCaseInsensitive(session.serverName, nbpObject) {
            return true
        }
        // Treat localhost / 10.0.2.1 / local AppleTalk address as matching our hosted server name.
        if AppleTalkNameCodec.equalsCaseInsensitive(session.serverName, hostedServerName) {
            let lower = host.lowercased()
            if lower == "localhost" || lower == "10.0.2.1" || lower == "10.0.2.1:548" || lower == "aftertalk.internal" {
                return true
            }
            if let localAddr = Self.node.address {
                let netNode = "\(localAddr.network).\(localAddr.node)"
                if lower == netNode || lower == "\(netNode).\(activeServerSocketNumber)" {
                    return true
                }
            }
        }
        // Match numeric AppleTalk `net.node` or `net.node.sock` against cached NBP entries.
        let parts = host.split(separator: ".")
        if (parts.count == 2 || parts.count == 3),
           let net = UInt16(parts[0]),
           let nodeNum = UInt8(parts[1]) {
            let sockOpt = parts.count == 3 ? UInt8(parts[2]) : nil
            if let hit = appState.discovery.nbp.allEntries.first(where: {
                $0.network == net && $0.node == nodeNum && (sockOpt == nil || $0.socket == sockOpt)
            }) {
                if AppleTalkNameCodec.equalsCaseInsensitive(session.serverName, hit.object) {
                    return true
                }
            }
        }
        return false
    }

    /// Resolves a mounted share's `host` specification (NBP name, `object:type@zone`, numeric
    /// AppleTalk `net.node[.sock]`, or virtual TCP/IP `host[:port]`) into a display server name
    /// and live `AFPTransport`, reusing the exact same transport factory as Chooser / `WASIMCPBridge`.
    private func resolveMountedAFPTarget(
        host: String,
        appState: AppState
    ) async throws -> (serverName: String, transport: any AFPTransport) {
        var spec = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if spec.lowercased().hasPrefix("afp://") {
            spec = String(spec.dropFirst(6))
            if let slashIdx = spec.firstIndex(of: "/") {
                spec = String(spec[..<slashIdx])
            }
        }

        // 1. Empty host or explicit self-host -> connect directly to our hosted AFPServerCore over EtherTalk.
        if spec.isEmpty
            || AppleTalkNameCodec.equalsCaseInsensitive(spec, hostedServerName)
            || spec.caseInsensitiveCompare("localhost") == .orderedSame {
            let localAddr = try await Self.node.start()
            let sls = AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: activeServerSocketNumber)
            return (hostedServerName, makeAFPTransport(to: sls))
        }

        // 2. Numeric AppleTalk address (`net.node` or `net.node.socket`).
        let dotParts = spec.split(separator: ".")
        if (dotParts.count == 2 || dotParts.count == 3),
           let net = UInt16(dotParts[0]),
           let nodeNum = UInt8(dotParts[1]) {
            let sock = dotParts.count == 3 ? (UInt8(dotParts[2]) ?? 250) : 250
            let addr = AppleTalkAddress(network: net, node: nodeNum, socket: sock)
            let friendlyName: String = {
                if let localAddr = Self.node.address,
                   localAddr.network == net && localAddr.node == nodeNum {
                    return hostedServerName
                }
                if let hit = appState.discovery.nbp.allEntries.first(where: {
                    $0.network == net && $0.node == nodeNum && $0.type.caseInsensitiveCompare("AFPServer") == .orderedSame
                }) ?? appState.discovery.nbp.allEntries.first(where: {
                    $0.network == net && $0.node == nodeNum
                }) {
                    return hit.object
                }
                return spec
            }()
            return (friendlyName, makeAFPTransport(to: addr))
        }

        // 3. IPv4 address (`a.b.c.d` or `a.b.c.d:port`) or `aftertalk.internal` -> virtual TCP/IP DSI.
        let (tcpHost, tcpPort): (String, UInt16) = {
            if let colonIdx = spec.lastIndex(of: ":"),
               !spec.contains("@"),
               let parsedPort = UInt16(spec[spec.index(after: colonIdx)...]) {
                return (String(spec[..<colonIdx]), parsedPort)
            }
            return (spec, 548)
        }()
        let ipv4Parts = tcpHost.split(separator: ".")
        let isIPv4 = ipv4Parts.count == 4 && ipv4Parts.allSatisfy { UInt8($0) != nil }
        if isIPv4 || tcpHost.caseInsensitiveCompare("aftertalk.internal") == .orderedSame {
            let displayName = (tcpHost == "10.0.2.1" || tcpHost.caseInsensitiveCompare("aftertalk.internal") == .orderedSame)
                ? hostedServerName
                : tcpHost
            let selection = ServerSelection(name: displayName, transport: .tcp(host: tcpHost, port: tcpPort))
            if let transport = makeTransport(for: selection) {
                return (displayName, transport)
            }
        }

        // 4. Parse optional `object:type@zone` NBP syntax.
        var objQuery = spec
        var typeQuery = "AFPServer"
        var zoneQuery = "*"
        if let atIdx = objQuery.firstIndex(of: "@") {
            zoneQuery = String(objQuery[objQuery.index(after: atIdx)...])
            objQuery = String(objQuery[..<atIdx])
        }
        if let colonIdx = objQuery.firstIndex(of: ":") {
            typeQuery = String(objQuery[objQuery.index(after: colonIdx)...])
            objQuery = String(objQuery[..<colonIdx])
        }

        if AppleTalkNameCodec.equalsCaseInsensitive(objQuery, hostedServerName) {
            let localAddr = try await Self.node.start()
            let sls = AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: activeServerSocketNumber)
            return (hostedServerName, makeAFPTransport(to: sls))
        }

        // 5. Cached NBP entries (instant for already-discovered Classic Macs on the L2 switch).
        if let hit = appState.discovery.nbp.allEntries.first(where: {
            AppleTalkNameCodec.equalsCaseInsensitive($0.object, objQuery)
                && (typeQuery == "=" || AppleTalkNameCodec.equalsCaseInsensitive($0.type, typeQuery))
        }) {
            let addr = AppleTalkAddress(network: hit.network, node: hit.node, socket: hit.socket)
            return (hit.object, makeAFPTransport(to: addr))
        }

        // 6. Live EtherTalk Phase 2 NBP lookup across the browser L2 switch.
        _ = try await Self.node.start()
        let tuples = try await Self.node.lookup(
            object: objQuery,
            type: typeQuery,
            zone: zoneQuery,
            timeout: .milliseconds(1800),
            interval: .milliseconds(400),
            limit: 16
        )
        if let first = tuples.first {
            let addr = AppleTalkAddress(network: first.network, node: first.node, socket: first.socket)
            return (first.object, makeAFPTransport(to: addr))
        }

        throw NSError(
            domain: "AfterTalk.WASIMount",
            code: -1,
            userInfo: [
                NSLocalizedDescriptionKey: "Could not resolve AFP server '\(spec)' on the virtual AppleTalk LAN.",
            ]
        )
    }
}

#endif
