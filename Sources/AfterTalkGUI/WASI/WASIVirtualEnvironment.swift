// WASIVirtualEnvironment.swift
// AfterTalkGUI
//
// Live in-browser Classic Mac AppleTalk + AFP 2.2 virtual network and writable
// in-memory AFP volume ("Macintosh HD") executing the real `AFPServerCore` and
// `AFPClient` wire protocol inside WebAssembly.

#if os(WASI)
import Foundation
import AFPProtocol
import AFPServer
import AfterTalkClient
import AppleTalkCore
import AppleTalkP2P
import ClassicMacArchives
import PAPProtocol
import SwiftImGui
import Utilities

// MARK: - Virtual EtherTalk Phase 2 L2 Bridge Host Import & C-ABI Exports

/// Transmits one raw IEEE 802.3 / Ethernet II frame (without FCS, 14–1514 bytes)
/// from AfterTalk's virtual EtherTalk Phase 2 NIC onto the browser's JS L2 learning
/// Ethernet switch (*Inside AppleTalk, 2nd Ed.* Ch. 3, pp. 3-3–3-12).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_eth_tx")
func aftertalk_eth_tx(
    _ framePtr: UnsafeRawPointer?,
    _ frameLen: Int32
)

/// Selects whether AfterTalk boots in standalone demo mode (`0`, auto-opening `Macintosh HD`
/// alongside Chooser) or shared browser virtual LAN mode (`1`, hosting the `"AfterTalk"` AFP
/// server over EtherTalk Phase 2 and keeping the Chooser front-and-center for live Classic Macs).
/// Call before `wasi_gui_init`.
@_expose(wasm, "wasi_gui_set_lan_mode")
@_cdecl("wasi_gui_set_lan_mode")
func wasi_gui_set_lan_mode(_ enabled: Int32) {
    WASIVirtualEnvironment.isVirtualLANMode = (enabled != 0)
}

/// Selects whether browser P2P peering (`P2PService` / `BrowserP2PBridge`) automatically starts
/// on boot in virtual LAN demo mode (`1`, default) or stays off until manually started (`0`, e.g.
/// when `?nop2p=1` is passed in the URL). Call before `wasi_gui_init`.
@_expose(wasm, "wasi_gui_set_p2p_autostart")
@_cdecl("wasi_gui_set_p2p_autostart")
func wasi_gui_set_p2p_autostart(_ enabled: Int32) {
    WASIVirtualEnvironment.autoStartP2P = (enabled != 0)
}

/// Copies AfterTalk's 6-byte synthetic locally administered Ethernet MAC (`02:af:7a:xx:yy:zz`)
/// into `outPtr` and returns `6`.
@_expose(wasm, "aftertalk_eth_mac")
@_cdecl("aftertalk_eth_mac")
func aftertalk_eth_mac(_ outPtr: UnsafeMutableRawPointer?) -> Int32 {
    guard let outPtr else { return 0 }
    let mac = WASIVirtualEnvironment.virtualMAC
    mac.withUnsafeBytes { src in
        guard let base = src.baseAddress else { return }
        outPtr.copyMemory(from: base, byteCount: mac.count)
    }
    return Int32(mac.count)
}

/// Delivers one raw IEEE 802.3 / Ethernet II frame (without FCS, 14–1514 bytes) from the
/// browser's JS L2 learning switch into AfterTalk's `QueuedFrameDevice` (`RawFrameDevice`)
/// and pumps pending Swift concurrency tasks so AARP, NBP, AEP, and ASP/AFP replies leave promptly.
/// Passively mirrored third-party unicast EtherTalk DDP frames record peer-to-peer flows without
/// queueing into `QueuedFrameDevice` or forcing an executor poll.
@_expose(wasm, "aftertalk_eth_rx")
@_cdecl("aftertalk_eth_rx")
func aftertalk_eth_rx(_ framePtr: UnsafeRawPointer?, _ frameLen: Int32) {
    guard wasiRuntimeReady, let framePtr, frameLen >= 14, frameLen <= 1518 else { return }
    let frame = Data(bytes: framePtr, count: Int(frameLen))
    if WASIVirtualEnvironment.receiveEthernetFrame(frame) {
        _ = WASIReactorExecutor.shared.poll(budget: 1_000)
    }
}

/// Requests an immediate NBP `=:=@*` discovery pass across the virtual EtherTalk Phase 2 LAN.
@_expose(wasm, "aftertalk_trigger_nbp_refresh")
@_cdecl("aftertalk_trigger_nbp_refresh")
func aftertalk_trigger_nbp_refresh() {
    guard wasiRuntimeReady else { return }
    MainActor.assumeIsolated {
        WASIVirtualEnvironment.shared.triggerNBPRefresh()
        if let appState = wasiAppState,
           appState.selectedChooserService == .remoteControl,
           !appState.isDiscoveringRemoteControl {
            appState.refreshRemoteControlHosts()
        }
    }
    _ = WASIReactorExecutor.shared.poll(budget: 1_000)
}

// MARK: - Real EtherTalk Phase 2 Virtual NIC (QueuedFrameDevice + AppleTalkNode)

/// Real EtherTalk Phase 2 `AFPTransport` backed by a dynamically bound DDP socket on
/// `WASIVirtualEnvironment.shared.node` (`AppleTalkNode` over `QueuedFrameDevice`).
///
/// Opening the socket asynchronously inside `connect()` lets `PlatformBridge.makeAFPTransport`
/// remain synchronous while still using `AppleTalkTransport(serverSLS:socket:)` — supporting
/// both intranode delivery (to AfterTalk's own `AFPServerCore`) and real EtherTalk Phase 2
/// sessions over the browser's JS L2 switch to live Classic Mac emulators (*Inside AppleTalk,
/// 2nd Ed.* Ch. 3, 4, 11, 13).
private actor WASINodeAFPTransport: AFPTransport {
    private let node: AppleTalkNode
    private let serverSLS: AppleTalkAddress
    private var socket: AppleTalkSocket?
    private var inner: AppleTalkTransport?
    private var attentionHandlers: [@Sendable (UInt16) -> Void] = []

    init(node: AppleTalkNode, serverSLS: AppleTalkAddress) {
        self.node = node
        self.serverSLS = serverSLS
    }

    var maximumWriteSize: Int {
        get async {
            if let inner { return await inner.maximumWriteSize }
            return 8 * 578
        }
    }

    func connect() async throws {
        if inner != nil { return }
        // Acquire node address (if still probing) and allocate a fresh dynamic DDP socket (128–254).
        let sock = try await node.openSocket()
        let transport = AppleTalkTransport(serverSLS: serverSLS, socket: sock)
        for handler in attentionHandlers {
            await transport.onAttention(handler)
        }
        do {
            try await transport.connect()
            self.socket = sock
            self.inner = transport
        } catch {
            await transport.closeAfterLateReplies()
            sock.closeNow()
            throw error
        }
    }

    func disconnect() async {
        await inner?.close()
        inner = nil
        socket?.closeNow()
        socket = nil
    }

    func getServerStatus() async throws -> Data {
        guard let inner else { throw AFPError.notConnected }
        return try await inner.getServerStatus()
    }

    func openSession() async throws {
        guard let inner else { throw AFPError.notConnected }
        try await inner.openSession()
    }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        guard let inner else { throw AFPError.notConnected }
        return try await inner.sendAFPCommand(commandData)
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        guard let inner else { throw AFPError.notConnected }
        return try await inner.sendAFPWrite(commandData, writeData: writeData)
    }

    func onAttention(_ handler: @escaping @Sendable (UInt16) -> Void) async {
        attentionHandlers.append(handler)
        await inner?.onAttention(handler)
    }
}

/// Multiplexed `AppleTalkDatagramIO` wrapper over `WASIVirtualEnvironment.shared.node`
/// so AppleTalk Tools (AEP Ping, NBP Lookup), PAP, and ANA diagnostics share the same
/// EtherTalk Phase 2 virtual NIC (`QueuedFrameDevice`) as `AFPServerCore` and `AFPClient`.
actor WASINodeSocketIO: AppleTalkDatagramIO, AppleTalkSelfAddressingIO, AppleTalkDeliveryFeedback, AppleTalkDirectReplying {
    private let node: AppleTalkNode
    private let preferredSocket: UInt8?
    private var socket: AppleTalkSocket?

    init(node: AppleTalkNode, preferredSocket: UInt8? = nil) {
        self.node = node
        self.preferredSocket = preferredSocket
    }

    func open(interface: String, promiscuous: Bool) async throws {
        _ = (interface, promiscuous)
        guard socket == nil else { return }
        if let preferred = preferredSocket,
           preferred != 0, preferred != 255, preferred != 1, preferred != 2, preferred != 4 {
            do {
                socket = try await node.openSocket(preferred, capacity: 256)
                return
            } catch AppleTalkNodeError.socketInUse {
                // Fall back to any free dynamic DDP socket.
            }
        }
        socket = try await node.openSocket(nil, capacity: 256)
    }

    func close() async {
        socket?.closeNow()
        socket = nil
    }

    func setLocalAddress(network: UInt16, node: UInt8) async throws {
        _ = (network, node)
    }

    func acquiredLocalAddress() async -> AppleTalkAddress? {
        socket?.boundAddress ?? node.address
    }

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard let socket else { throw AppleTalkIOError.deviceNotOpen }
        try await socket.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payload: payload
        )
    }

    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        guard let socket else { throw AppleTalkIOError.deviceNotOpen }
        try await socket.sendDDPBatch(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payloads: payloads
        )
    }

    func sendDDPReplies(
        destination: AppleTalkAddress,
        protocolType: UInt8,
        payloads: [Data],
        replyingTo hardwareAddress: [UInt8]?
    ) async throws {
        guard let socket else { throw AppleTalkIOError.deviceNotOpen }
        try await socket.sendDDPReplies(
            destination: destination,
            protocolType: protocolType,
            payloads: payloads,
            replyingTo: hardwareAddress
        )
    }

    func deliveryFailed(to address: AppleTalkAddress) async {
        await socket?.deliveryFailed(to: address)
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        guard let socket else { return nil }
        return try await socket.readDDP()
    }
}

// MARK: - Live Browser Virtual EtherTalk Phase 2 & AFP Environment

/// Owns AfterTalk's real `QueuedFrameDevice` (`RawFrameDevice`) and `AppleTalkNode`
/// inside WebAssembly, bridging live IEEE 802.3 LLC/SNAP EtherTalk Phase 2 frames
/// (`0x809B` DDP, `0x80F3` AARP, `09:00:07:ff:ff:ff` multicast) to and from the browser's
/// JS L2 learning Ethernet switch while running a real `AFPServerCore` (`"AfterTalk"` /
/// `"Macintosh HD"`) and live NBP discovery.
@MainActor
final class WASIVirtualEnvironment {
    static let shared = WASIVirtualEnvironment()

    /// Locally administered unicast Ethernet MAC assigned to `AfterTalkGUI.wasm` on the
    /// browser virtual L2 switch (`02:af:7a:xx:yy:zz`), persisted per browser profile so
    /// reloads keep a consistent virtual NIC address while distinct `?profile=...` tabs
    /// never collide on the shared L2 switch.
    nonisolated static let virtualMAC: [UInt8] = {
        let storageKey = "aftertalk.virtualMAC.v1"
        if let saved = WASIAssetRegistry.readStorage(storageKey) {
            let parts = saved.split(separator: ":")
            if parts.count == 6 {
                let bytes = parts.compactMap { UInt8($0, radix: 16) }
                if bytes.count == 6 && (bytes[0] & 0x03) == 0x02 {
                    return bytes
                }
            }
        }
        let generated: [UInt8] = [
            0x02, 0xAF, 0x7A,
            UInt8.random(in: 0x00...0xFF),
            UInt8.random(in: 0x00...0xFF),
            UInt8.random(in: 0x01...0xFE),
        ]
        let formatted = generated.map { String(format: "%02x", $0) }.joined(separator: ":")
        WASIAssetRegistry.writeStorage(storageKey, value: formatted)
        return generated
    }()

    /// Monotonic counters for Ethernet frames transmitted/received over the WASM L2 hooks.
    nonisolated(unsafe) static var ethTxCount: UInt64 = 0
    nonisolated(unsafe) static var ethRxCount: UInt64 = 0

    /// Tracks whether the Network Map canvas is currently visible so incoming/outgoing
    /// EtherTalk frames only wake the browser renderer when activity pulses can be seen.
    nonisolated(unsafe) static var isNetworkMapVisible: Bool = true

    /// Throttled O(1) wakeup signaling that fresh EtherTalk traffic arrived while the
    /// Network Map is visible so pulses animate immediately even with a stationary cursor.
    nonisolated static func markTrafficDirtyIfMapVisible() {
        if isNetworkMapVisible && !Application.hasPendingRedraw {
            Application.requestRedraw()
        }
    }

    /// When `true` (browser desktop virtual LAN demo), AfterTalk registers as `"AfterTalk"`
    /// on the shared L2 switch and keeps Chooser front-and-center for live Classic Macs.
    /// When `false` (standalone `scripts/wasm/gui/`), AfterTalk auto-opens `Macintosh HD`
    /// alongside Chooser for immediate file-browser interaction.
    nonisolated(unsafe) static var isVirtualLANMode: Bool = false

    /// When `true` (default in virtual LAN demo mode unless `?nop2p=1` is passed),
    /// AfterTalk automatically starts `appState.p2pService` on boot so opening `/demo/`
    /// in two browser tabs auto-peers immediately via `BroadcastChannel` with zero clicks.
    nonisolated(unsafe) static var autoStartP2P: Bool = true

    /// Tracks whether the user explicitly stopped Peer Sharing during this session so
    /// boot-time auto-start never overrides an explicit Stop action.
    nonisolated(unsafe) static var userStoppedP2P: Bool = false

    /// Optional secondary `QueuedFrameDevice` tap used by the WASI ARAP `AppleTalkRouter`
    /// so dial-in AppleTalk packets bridge directly onto both the browser L2 switch and
    /// AfterTalk's own `AppleTalkNode` (`AFPServerCore`).
    nonisolated(unsafe) static var routerFrameTap: QueuedFrameDevice?

    /// Real `QueuedFrameDevice` (`RawFrameDevice`) transmitting EtherTalk frames via `aftertalk_eth_tx`.
    /// Capacity 1024 accommodates rapid multi-machine AppleTalk bursts and ANA 32-packet screen updates.
    nonisolated static let frameDevice: QueuedFrameDevice = QueuedFrameDevice(capacity: 1024) { frame in
        WASIVirtualEnvironment.ethTxCount &+= 1
        WASIVirtualEnvironment.markTrafficDirtyIfMapVisible()
        WASIVirtualEnvironment.routerFrameTap?.deliver(frame)
        frame.withUnsafeBytes { buf in
            aftertalk_eth_tx(buf.baseAddress, Int32(buf.count))
        }
    }

    /// Transmits an Ethernet frame originated by `routerFrameTap` both out to the browser's
    /// L2 switch (`aftertalk_eth_tx`) and directly into `frameDevice` (AfterTalk's own node).
    nonisolated static func transmitFromRouterTap(_ frame: Data) {
        ethTxCount &+= 1
        markTrafficDirtyIfMapVisible()
        frameDevice.deliver(frame)
        frame.withUnsafeBytes { buf in
            aftertalk_eth_tx(buf.baseAddress, Int32(buf.count))
        }
    }

    /// Real multiplexed EtherTalk Phase 2 node (AARP, DDP, NBP socket 2, AEP socket 4, dynamic sockets).
    nonisolated static let node: AppleTalkNode = {
        var limits = AppleTalkNode.Limits()
        // 10 AARP Probes at 40 ms = 400 ms startup acquisition on the sub-ms in-browser L2 switch
        // (preserves the full 10-probe sequence from Inside AppleTalk Ch. 2 p. 2-15 while keeping
        // cold browser boot snappy).
        limits.aarpProbeIntervalSeconds = 0.04
        // 256-datagram per-socket queue ensures ANA 32-packet screen bursts never overflow in WASM.
        limits.socketQueue = 256
        return AppleTalkNode(device: frameDevice, mac: virtualMAC, limits: limits)
    }()

    static let sharedVolumePath = "/home/aftertalk/Shared"
    static let legacySharedVolumeDir = "/home/aftertalk/.config/aftertalk/shared-volume"

    var serverCore: AFPServerCore?
    var serverSocket: AppleTalkSocket?
    var dsiTCPServer: WASIVNetDSIServer?
    var slpResponder: WASISLPResponder?
    private var serverTasks: [Task<Void, Never>] = []
    private(set) weak var boundAppState: AppState?
    var pendingMountedVolumeOpens: Set<String> = []
    private(set) var primaryVolume: WASIVFSVolume?
    private var booted = false
    var serverRunning = false
    var dsiTCPRunning = false
    var hostedServerName: String = "AfterTalk"
    var nbpRefreshToken: UInt64 = 0

    private init() {}

    /// Delivers a raw Ethernet frame from the browser L2 switch into `frameDevice` (and the
    /// optional WASI ARAP router bridge tap when active).
    ///
    /// Third-party unicast EtherTalk DDP (`0x809B`) frames addressed to another station's MAC
    /// (neither AfterTalk's own `virtualMAC` nor broadcast/multicast) are recorded passively as
    /// direct `(src -> dst)` peer flows — waking the renderer ONLY when the Network Map is
    /// visible — without delivering to `frameDevice`, incrementing Hub RX/TX counters, or
    /// disrupting AfterTalk's own DDP reception.
    ///
    /// - Returns: `true` if the frame was delivered to `frameDevice` or `routerFrameTap` and
    ///   should be pumped by the WASI reactor; `false` if handled solely as passive peer telemetry.
    @discardableResult
    nonisolated static func receiveEthernetFrame(_ frame: Data) -> Bool {
        if let flow = AppleTalkNode.extractThirdPartyDDPFlow(
            fromEthernetFrame: frame,
            localMAC: virtualMAC,
            localAddress: node.address
        ) {
            // `recordObservedPeerFlow` invokes `node`'s traffic observer, which calls
            // `markTrafficDirtyIfMapVisible()` (no redraw when Network Map is hidden).
            node.recordObservedPeerFlow(
                sourceNetwork: flow.source.network,
                sourceNode: flow.source.node,
                destinationNetwork: flow.destination.network,
                destinationNode: flow.destination.node
            )
            if let routerTap = routerFrameTap {
                routerTap.deliver(frame)
                return true
            }
            return false
        }

        ethRxCount &+= 1
        markTrafficDirtyIfMapVisible()
        frameDevice.deliver(frame)
        routerFrameTap?.deliver(frame)
        return true
    }

    /// Boots the real EtherTalk Phase 2 `AppleTalkNode` (`QueuedFrameDevice`), starts AfterTalk's
    /// live writable `AFPServerCore` (`Macintosh HD`) on DDP socket 250, registers its NBP name,
    /// and starts live `NBPBrowseService` discovery across the browser virtual LAN.
    func boot(appState: AppState) {
        boundAppState = appState
        guard !booted else { return }
        booted = true

        // Wake the renderer cleanly whenever real DDP frames or peer flows occur while Map is visible.
        Self.node.setTrafficObserver {
            WASIVirtualEnvironment.markTrafficDirtyIfMapVisible()
        }
        AppleTalkInterfaceTrafficRegistry.shared.setPacketObserver {
            WASIVirtualEnvironment.markTrafficDirtyIfMapVisible()
        }

        // Wire browser P2P fabric (`BroadcastChannel` multi-tab + WebRTC) into `P2PManager`.
        WASIP2PBridge.installHooks()

        // Wire browser virtual UDP (:387) into RFC 1504 AURP (`AURPTunnelService` & `AURPRouterPort`).
        AURPWireLinkRegistry.registerDefaultFactory { peerHost, peerPort, localPort in
            WASIAURPUDPWireLink(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        }

        let volumeName = Self.isVirtualLANMode ? "AfterTalk Shared" : "Macintosh HD"
        let legacyDir = Self.isVirtualLANMode ? Self.legacySharedVolumeDir : nil
        let volume = WASIVFSVolume(
            name: volumeName,
            volumeID: 1,
            rootPath: Self.sharedVolumePath,
            legacyMigrationDirectory: legacyDir
        )
        primaryVolume = volume
        let persistedSharingName = appState.fileSharingService.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultServerName = Self.isVirtualLANMode ? "AfterTalk" : "Macintosh Quadra 840AV"
        let serverName: String = {
            if Self.isVirtualLANMode,
               !persistedSharingName.isEmpty,
               persistedSharingName.lowercased() != "localhost",
               persistedSharingName != AFPServerConfig.Defaults.serverName {
                return persistedSharingName
            }
            return defaultServerName
        }()
        hostedServerName = serverName

        // Configure browser virtual TCP/IP defaults (`10.0.2.1/24`, Retro Proxy `:8080`,
        // MacIP pool `10.0.2.200–10.0.2.240`) so starting services works out of the box.
        if Self.isVirtualLANMode {
            appState.retroProxyService.httpBindHost = "10.0.2.1"
            appState.retroProxyService.httpPort = "8080"
            appState.macIPGatewayService.subnetCIDR = "10.0.2.0/24"
            appState.macIPGatewayService.gatewayIPOverride = "10.0.2.1"
            appState.macIPGatewayService.gatewayIPDisplay = "10.0.2.1"
            appState.macIPGatewayService.poolStart = "10.0.2.200"
            appState.macIPGatewayService.poolEnd = "10.0.2.240"
            appState.macIPGatewayService.dnsServer = "10.0.2.1"
        }

        // Ensure `"wasm0"` is active, configure browser WebSerial defaults, and start live NBP discovery.
        appState.refreshInterfaces()
        appState.appleTalkBrowsingMode = 1
        WASIWebSerialBridge.configureDefaults(appState: appState)

        // Initialize or migrate uncustomized P2P display names synchronously before the first
        // frame renders so the Network Map Hub, Chooser, Settings -> Peers, and the public
        // Nostr Peers Directory immediately show a clean deterministic handle (e.g.,
        // "AfterTalk-A7F2") instead of "localhost" or the legacy shared "AfterTalk Browser"
        // default, while preserving any custom user-edited display name.
        let p2p = appState.p2pService
        let hadPersistedP2P = UserDefaults.standard.data(forKey: "AfterTalkGUI.P2PPreferences.v1") != nil
        let resolvedFingerprint: String = {
            if let fp = p2p.identity?.fingerprint, !fp.isEmpty { return fp }
            if !p2p.snapshot.fingerprint.isEmpty { return p2p.snapshot.fingerprint }
            if let id = try? NodeIdentity.loadOrCreate(), !id.fingerprint.isEmpty { return id.fingerprint }
            return ""
        }()
        let trimmedP2PName = p2p.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedP2PName.isEmpty
            || trimmedP2PName.lowercased() == "localhost"
            || trimmedP2PName == "AfterTalk Browser"
        {
            p2p.displayName = NodeIdentity.defaultBrowserDisplayName(fingerprint: resolvedFingerprint)
            if hadPersistedP2P {
                p2p.persistPreferences()
            }
        }

        let bootTask = Task { @MainActor [weak self, weak appState] in
            guard let self, let appState else { return }
            if await volume.prepareAndNeedsSeed() {
                await self.populateQuadraVolume(volume)
            }

            do {
                // 1. Acquire a real conflict-free AppleTalk Phase 2 address (0xFF00..0xFFFE) via AARP Probes.
                let nodeAddr = try await Self.node.start()

                // 2. Bind DDP socket 250 (classic AFP Server Listening Socket) on our real AppleTalkNode.
                let sock = try await self.openServerSocket()

                // 3. Start real AFPServerCore (AFP 2.2 over ASP/ATP/DDP/EtherTalk Phase 2).
                let sharing = appState.fileSharingService
                let persistedBuiltin = sharing.volumes.first {
                    $0.path == Self.sharedVolumePath || $0.path.hasPrefix("memory://")
                }
                let defaultP2PAudience: AFPP2PAudience = persistedBuiltin?.p2pAudience
                    ?? (Self.isVirtualLANMode ? .publicReadOnly : .localLANOnly)
                let builtinReadOnly = persistedBuiltin?.isReadOnly ?? false
                var afpConfig = AFPServerConfig(
                    serverName: serverName,
                    interface: "wasm0",
                    localNode: nodeAddr.node,
                    network: nodeAddr.network,
                    supportedUAMs: AFPServerUAM.allNames,
                    allowGuest: sharing.allowGuest
                )
                afpConfig.machineType = "Macintosh"
                afpConfig.enableAppleTalk = true
                afpConfig.enableTCP = Self.isVirtualLANMode
                afpConfig.tcpPort = 548
                afpConfig.advertisedTCPAddresses = ["10.0.2.1"]
                afpConfig.volumeAccess = [
                    volume.volumeID: AFPVolumeAccess(
                        guestAllowed: sharing.allowGuest,
                        guestReadOnly: builtinReadOnly,
                        p2pAudience: defaultP2PAudience
                    ),
                ]
                if !Self.isVirtualLANMode {
                    afpConfig.loginMessage = "Welcome to \(serverName) — real AFP 2.2 over EtherTalk Phase 2 in WebAssembly!"
                }

                let core = try await AFPServerCore(
                    config: afpConfig,
                    volumes: [volume],
                    ioFactory: { sock }
                )
                self.serverCore = core

                // Sync live in-browser AFPServerCore with `appState.fileSharingService` so
                // Settings -> AppleShare shows the live server, built-in `AfterTalk Shared`
                // volume, active sessions, and supports adding real local folders via the
                // File System Access API (`window.showDirectoryPicker()`) live without restart.
                sharing.serverName = serverName
                sharing.selectedInterface = "wasm0"
                sharing.networkNumber = "\(nodeAddr.network)"
                sharing.localNode = "\(nodeAddr.node)"
                sharing.enableTCP = Self.isVirtualLANMode
                sharing.tcpPort = "548"
                sharing.enableBonjour = false
                sharing.enableSLP = Self.isVirtualLANMode
                sharing.serverCore = core
                sharing.boundInterface = "wasm0"
                sharing.boundAddress = "\(nodeAddr.network).\(nodeAddr.node).\(sock.number)"
                sharing.boundTCPAddress = Self.isVirtualLANMode ? "10.0.2.1" : ""
                sharing.boundTCPPort = Self.isVirtualLANMode ? 548 : 0
                sharing.slpActive = Self.isVirtualLANMode
                sharing.startedAt = Date()
                sharing.isStarting = false
                sharing.isRunning = true
                sharing.errorMessage = ""
                sharing.statusMessage = Self.isVirtualLANMode
                    ? "Sharing \"\(serverName)\" on wasm0 & TCP/IP (10.0.2.1)"
                    : "Sharing \"\(serverName)\" on wasm0"
                var builtinConfig = persistedBuiltin ?? SharedVolumeConfig(
                    name: volumeName,
                    path: Self.sharedVolumePath,
                    p2pAudience: defaultP2PAudience,
                    isReadOnly: builtinReadOnly
                )
                if builtinConfig.path.hasPrefix("memory://") {
                    builtinConfig.path = Self.sharedVolumePath
                }
                sharing.volumes = [builtinConfig]
                sharing.selectedVolumeIndex = 0
                sharing.liveVolumeIDs = [builtinConfig.id: volume.volumeID]
                sharing.liveVolumeMeta.reset([
                    volume.volumeID: (builtinConfig.name, builtinConfig.p2pAudience, builtinConfig.isReadOnly),
                ])

                await core.setSessionObserver { [weak sharing] _ in
                    Task { @MainActor [weak sharing] in
                        guard let sharing, let activeCore = sharing.serverCore else { return }
                        let sessions = await activeCore.sessions()
                        sharing.connectedSessions = sessions
                        sharing.connectedClients = sessions.count
                    }
                }

                // Advertise on the node's Names Information Socket (DDP socket 2) so both
                // AfterTalk's own Chooser and any Classic Mac on the L2 switch discover us via NBP!
                try sock.registerNBPName(object: serverName, type: "AFPServer", zone: "*")
                if !Self.isVirtualLANMode {
                    try? sock.registerNBPName(object: "LaserWriter 8500", type: "LaserWriter", zone: "*")
                }

                let runTask = Task<Void, Never> { [weak self, weak sharing] in
                    _ = try? await core.start()
                    await MainActor.run {
                        guard let self else { return }
                        self.clearServerSocketIfCurrent(sock)
                        if self.serverCore === core {
                            self.serverRunning = false
                            Task { await self.stopVirtualTCPServices() }
                        }
                        if let sharing, sharing.serverCore === core {
                            sharing.serverCore = nil
                            sharing.isRunning = false
                            sharing.isStarting = false
                            sharing.boundTCPAddress = ""
                            sharing.boundTCPPort = 0
                            sharing.slpActive = false
                            sharing.connectedSessions = []
                            sharing.connectedClients = 0
                            sharing.liveVolumeIDs.removeAll()
                            sharing.liveVolumeMeta.reset([:])
                            sharing.statusMessage = "AppleShare is off."
                        }
                    }
                }
                sharing.serverTask = runTask
                self.serverTasks.append(runTask)
                await core.waitUntilListening()
                self.serverRunning = true

                // 3b. In virtual LAN demo mode, automatically start Peer Sharing (`P2PService` /
                //     `BrowserP2PBridge`) unless disabled via `?nop2p=1` or an explicit user Stop.
                //     Starting before virtual TCP/IP setup lets `P2PService.start()` complete its
                //     initial snapshot update while `startVirtualTCPServices` awaits so `p2pRunning`
                //     is immediately `true` as soon as the demo reports ready.
                //     Note: `BrowserP2PBridge.start()` only opens the same-origin `BroadcastChannel`
                //     (zero external network traffic or ICE/TURN probes until a user explicitly
                //     creates or accepts a WebRTC offer/answer code).
                if Self.isVirtualLANMode && Self.autoStartP2P && !Self.userStoppedP2P {
                    let p2p = appState.p2pService
                    if !hadPersistedP2P {
                        p2p.zoneName = "AfterTalk"
                        if let pubIdx = PeerVisibility.allCases.firstIndex(of: .publicOpen) {
                            p2p.visibilityIndex = Int32(pubIdx)
                        }
                        p2p.start()
                    } else if p2p.isEnabled {
                        p2p.start()
                    }
                }

                // 3c. In virtual LAN mode, also expose AfterTalk's real AFPServerCore over
                //     virtual TCP/IP DSI (`10.0.2.1:548`) and advertise it via SLPv1/v2 (UDP :427).
                if Self.isVirtualLANMode {
                    let (dsiOk, slpOk) = await self.startVirtualTCPServices(core: core, serverName: serverName, tcpPort: 548)
                    sharing.boundTCPAddress = dsiOk ? "10.0.2.1" : ""
                    sharing.boundTCPPort = dsiOk ? 548 : 0
                    sharing.slpActive = slpOk
                }

                // 4. In virtual LAN demo mode, automatically start the default "AfterTalk LaserWriter"
                //    PAP virtual printer on our EtherTalk Phase 2 node so System 7.5.5 and Mac OS 8.1
                //    discover it immediately in Chooser -> LaserWriter 8 without extra setup.
                if Self.isVirtualLANMode {
                    let printing = appState.printSharingService
                    printing.printerName = PrintServerServiceConfiguration.Defaults.printerName
                    printing.selectedInterface = "wasm0"
                    printing.enableLaserWriter = true
                    printing.enableImageWriterII = false
                    printing.enableImageWriterLQ = false
                    printing.enableDeskWriter = false
                    printing.enableStyleWriter = false
                    printing.enableLPR = false
                    printing.destinationKind = PrintDestinationKind.savePDF.rawValue
                    if printing.outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        printing.outputDirectory = "/Downloads/AfterTalk Prints"
                    }
                    printing.start(availableInterfaces: ["wasm0"], useXPC: false)
                }

                // 5. Start live NBP + SLP discovery across the virtual EtherTalk & TCP/IP LAN.
                appState.startDiscovery()

                // 6. In standalone GUI mode, auto-mount Macintosh HD over real ASP/AFP so the
                //    browser opens straight to the live Platinum file browser.
                if !Self.isVirtualLANMode {
                    let serverSLS = AppleTalkAddress(
                        network: nodeAddr.network,
                        node: nodeAddr.node,
                        socket: sock.number
                    )
                    let clientTransport = WASINodeAFPTransport(node: Self.node, serverSLS: serverSLS)
                    await self.openInitialBrowserSession(
                        serverName: serverName,
                        volumeName: "Macintosh HD",
                        transport: clientTransport,
                        appState: appState
                    )
                }
            } catch {
                WASIAssetRegistry.log(4, "Virtual EtherTalk node / AFPServerCore boot failed: \(error)")
            }
        }
        serverTasks.append(bootTask)
    }

    /// Cleanly pauses live network services (sending P2P `bye` without flipping
    /// persisted `isEnabled` off) prior to single-tab handoff.
    func shutdownForHandoff(appState: AppState?) {
        appState?.p2pService.stop(persistStop: false)
        Task { @MainActor in
            await self.stopVirtualTCPServices()
        }
    }

    /// Creates a real EtherTalk Phase 2 `AFPTransport` targeting an arbitrary AppleTalk
    /// Server Listening Socket (SLS) on the browser virtual L2 switch.
    func makeAFPTransport(to address: AppleTalkAddress) -> any AFPTransport {
        WASINodeAFPTransport(node: Self.node, serverSLS: address)
    }

    /// Returns a real EtherTalk Phase 2 `AFPTransport` targeting the selected AppleTalk server
    /// (either AfterTalk's own `AFPServerCore` via intranode DDP or a live Classic Mac emulator
    /// across the browser's JS L2 learning switch).
    func makeTransport(for selection: ServerSelection) -> (any AFPTransport)? {
        switch selection.transport {
        case .etherTalk(_, let address):
            return WASINodeAFPTransport(node: Self.node, serverSLS: address)
        case .ltoUDP(_, _, let address), .tashTalk(_, let address):
            return WASINodeAFPTransport(node: Self.node, serverSLS: address)
        case .aurp(let peerHost, let peerPort, let localPort, let address):
            if WASINetworkAddressGuard.rejectionMessage(for: peerHost) != nil {
                return DSISession(frameTransport: WASIVNetDSIFrameTransport(host: peerHost, port: peerPort))
            }
            return AppleTalkTransport(
                interface: AURPConstants.interfaceString(
                    peerHost: peerHost,
                    peerPort: peerPort,
                    localPort: localPort
                ),
                serverSLS: address,
                localNode: 0,
                ioFactory: { @Sendable () -> any AppleTalkDatagramIO in
                    AURPTunnelService(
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
            )
        case .tcp(let host, let port):
            let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectivePort: UInt16 = port == 0 ? 548 : port
            if WASINetworkAddressGuard.rejectionMessage(for: trimmedHost) != nil {
                return DSISession(frameTransport: WASIVNetDSIFrameTransport(host: trimmedHost, port: effectivePort))
            }
            if Self.isVirtualLANMode {
                let effectiveHost = trimmedHost.isEmpty ? "10.0.2.1" : trimmedHost
                return DSISession(frameTransport: WASIVNetDSIFrameTransport(host: effectiveHost, port: effectivePort))
            }
            if let addr = Self.node.address, let sock = serverSocket {
                return WASINodeAFPTransport(
                    node: Self.node,
                    serverSLS: AppleTalkAddress(network: addr.network, node: addr.node, socket: sock.number)
                )
            }
            return nil
        }
    }

    /// Creates a `WASINodeSocketIO` bound to AfterTalk's real virtual EtherTalk Phase 2 node.
    nonisolated static func makeNodeDatagramIO(preferredSocket: UInt8? = nil) -> any AppleTalkDatagramIO {
        WASINodeSocketIO(node: node, preferredSocket: preferredSocket)
    }

    /// Handles a file dragged & dropped onto the browser canvas (or selected via Upload button).
    func handleDroppedFile(name: String, data: Data, appState: AppState) {
        let format = ClassicMacArchiveFormat.detect(data: data, filename: name)
        // Upload straight into the focused browser session (or primary Macintosh HD)
        let targetSession = appState.focusedSession ?? appState.browserSessions.first

        // Recursively unpack nested Classic Mac archives (.hqx, .bin, .sit, .dsk/.img/.smi,
        // or Mac .zip / .sit.zip) directly onto the target writable AFP session.
        if appState.autoDecodeArchivesOnUpload,
           let targetSession,
           !targetSession.isReadOnly,
           let unpacked = try? ClassicMacUnpacker.unpack(dataFork: data, filename: name),
           !unpacked.nodes.isEmpty {
            let isPlainSingleLayerZip = (format == .macZip)
                && !MacZipArchive.containsMacOSXMetadata(data)
                && unpacked.layers.count <= 1
            if !isPlainSingleLayerZip {
                let client = targetSession.client
                let volumeID = targetSession.volumeID
                let dirID = targetSession.currentDirectoryID
                let existingNames = Set(targetSession.allItems.map { $0.name.lowercased() })
                let chain = unpacked.layerChainSummary(separator: " -> ")
                Task { @MainActor in
                    do {
                        let summary = try await ClassicMacAFPUnpackUploader.upload(
                            unpacked,
                            client: client,
                            volumeID: volumeID,
                            directoryID: dirID,
                            existingLowercasedNames: existingNames,
                            wrapMultipleRoots: true
                        )
                        targetSession.unpackSummary = UnpackSummaryNotice(
                            sourceName: name,
                            layerChain: chain,
                            filesWritten: summary.filesWritten,
                            directoriesCreated: summary.directoriesCreated,
                            totalBytes: summary.totalBytes,
                            warnings: unpacked.warnings
                        )
                        targetSession.refresh()
                    } catch {
                        targetSession.onError?(error.localizedDescription)
                    }
                }
                return
            }
        }

        if format == .diskImage {
            // Write to WASI /tmp or parse in memory via DiskImageSession
            let tempPath = "/tmp/\(UUID().uuidString)-\(name)"
            let url = URL(fileURLWithPath: tempPath)
            try? FileManager.default.createDirectory(atPath: "/tmp", withIntermediateDirectories: true)
            if (try? data.write(to: url)) != nil {
                appState.openLocalDiskImage(url: url)
                return
            }
        }

        guard let volume = primaryVolume else { return }
        let targetDirID = targetSession?.currentDirectoryID ?? 2

        Task { @MainActor in
            var fileType = "TEXT"
            var creator = "ttxt"
            var dataFork = data
            var rsrcFork = Data()
            var finalName = name

            if format == .macBinary, let decoded = try? MacBinary.decode(data) {
                finalName = decoded.filename.isEmpty ? name : decoded.filename
                fileType = decoded.fileType.stringValue
                creator = decoded.creator.stringValue
                dataFork = decoded.dataFork
                rsrcFork = decoded.resourceFork
            } else if format == .binHex, let decoded = try? BinHex4.decode(data) {
                finalName = decoded.filename.isEmpty ? name : decoded.filename
                fileType = decoded.fileType.stringValue
                creator = decoded.creator.stringValue
                dataFork = decoded.dataFork
                rsrcFork = decoded.resourceFork
            } else if name.lowercased().hasSuffix(".pict") || name.lowercased().hasSuffix(".pct") {
                fileType = "PICT"
                creator = "ttxt"
            }

            await volume.seedFile(
                parentID: targetDirID,
                name: finalName,
                fileType: fileType,
                creator: creator,
                dataFork: dataFork,
                resourceFork: rsrcFork
            )
            targetSession?.refresh()
        }
    }

    /// Reads an item's data fork from the live AFP server and triggers a real browser file download.
    func downloadItem(_ item: AFPFileInfo, from session: BrowserSession) {
        guard !item.isDirectory else { return }
        let client = session.client
        let volumeID = session.volumeID
        let dirID = session.directoryID(for: item)
        let name = item.name
        let length = Int32(clamping: min(item.dataForkLength, 32 * 1024 * 1024))
        Task { @MainActor in
            do {
                let ref = try await client.openFork(
                    volumeID: volumeID,
                    directoryID: dirID,
                    path: name,
                    resourceFork: false,
                    accessMode: .readOnly
                )
                let data: Data
                if length > 0 {
                    data = try await client.read(forkRefNum: ref, offset: 0, length: length)
                } else {
                    data = Data()
                }
                try? await client.closeFork(ref)
                WASIAssetRegistry.downloadFile(name: name, data: data)
            } catch {
                session.onError?("Download failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Initial Session & Sample Classic Mac Content

    private func openInitialBrowserSession(
        serverName: String,
        volumeName: String,
        transport: any AFPTransport,
        appState: AppState
    ) async {
        let client = AFPClient(transport: transport)
        do {
            try await client.connect()
            try await client.loginGuest()
            let openedVolID = try await client.openVolume(name: volumeName)
            let session = BrowserSession(
                client: client,
                volumeID: openedVolID,
                volumeName: volumeName,
                serverName: serverName,
                ownsVolume: true,
                isReadOnly: false
            )
            session.onError = { [weak appState] msg in
                appState?.showError(title: "Error", message: msg)
            }
            appState.browserSessions.append(session)
            session.refresh()
        } catch {
            WASIAssetRegistry.log(4, "Failed to open initial browser session: \(error)")
        }
    }

    private func populateQuadraVolume(_ volume: WASIVFSVolume) async {
        let (readMeText, readMeStyl) = Self.buildWelcomeSimpleText()
        let readMeRsrc = Self.buildResourceFork(entries: [
            (type: "styl", id: 128, name: "", data: readMeStyl),
        ])
        await volume.seedFile(
            parentID: 2,
            name: "Read Me First",
            fileType: "TEXT",
            creator: "ttxt",
            dataFork: readMeText,
            resourceFork: readMeRsrc
        )

        let mediaFolder = await volume.seedFolder(parentID: 2, name: "Classic Media")
        let archivesFolder = await volume.seedFolder(parentID: 2, name: "Archives & Disks")
        let scriptsFolder = await volume.seedFolder(parentID: 2, name: "AppleScripts")

        // 1. Standalone PICT v2 file (512-byte header + QuickDraw PICT v2 opcodes)
        let pictResource = Self.buildDemoPICTResource()
        var pictFile = Data(count: 512)
        pictFile.append(pictResource)
        await volume.seedFile(
            parentID: mediaFolder,
            name: "Platinum Banner.pict",
            fileType: "PICT",
            creator: "ttxt",
            dataFork: pictFile
        )

        // 2. Classic Mac System 7/9 Sound Suitcase ('sfil' with playable Format 1 'snd ')
        let soundData = Self.buildDemoSoundResource()
        let soundRsrc = Self.buildResourceFork(entries: [
            (type: "snd ", id: 128, name: "Platinum Chime", data: soundData),
        ])
        await volume.seedFile(
            parentID: mediaFolder,
            name: "Platinum Chime",
            fileType: "sfil",
            creator: "movr",
            dataFork: Data(),
            resourceFork: soundRsrc
        )

        // 3. Rich multi-type Classic Mac Resource Fork file ('Scrapbook File')
        let scrapbookRsrc = Self.buildRichScrapbookResourceFork(
            pict: pictResource,
            sound: soundData,
            styl: readMeStyl,
            text: readMeText
        )
        await volume.seedFile(
            parentID: mediaFolder,
            name: "Scrapbook File",
            fileType: "APPL",
            creator: "AFTK",
            dataFork: Data("AfterTalk Classic Scrapbook Container\r".utf8),
            resourceFork: scrapbookRsrc
        )

        // 4. Real MacBinary III and BinHex 4.0 sample files
        let sampleMacFile = ClassicMacFile(
            filename: "Classic Note",
            fileType: FourCharCode("TEXT"),
            creator: FourCharCode("ttxt"),
            dataFork: Data("This file was encoded with AfterTalk's pure-Swift MacBinary / BinHex codec inside WebAssembly!\r".utf8),
            resourceFork: soundRsrc
        )
        let macBinData = MacBinary.encode(sampleMacFile, version: .v3)
        await volume.seedFile(
            parentID: archivesFolder,
            name: "Classic Note.bin",
            fileType: "BINA",
            creator: "dosa",
            dataFork: macBinData
        )
        let binHexData = BinHex4.encode(sampleMacFile)
        await volume.seedFile(
            parentID: archivesFolder,
            name: "Classic Note.hqx",
            fileType: "TEXT",
            creator: "BnHq",
            dataFork: binHexData
        )

        // 5. Classic AppleScript sample
        let scriptSource = """
        -- Classic Mac OS 9 AppleScript running inside AfterTalk Web
        set greeting to "Hello from Mac OS 9 Platinum in WebAssembly!"
        set itemsList to {"Macintosh Quadra 840AV", "Power Mac G4", "LaserWriter 8500"}
        return greeting & " (" & (count of itemsList) & " AppleTalk devices online)"
        """
        await volume.seedFile(
            parentID: scriptsFolder,
            name: "Hello Classic Mac.applescript",
            fileType: "TEXT",
            creator: "ToyS",
            dataFork: Data(scriptSource.utf8)
        )
    }

    private func populateG4Volume(_ volume: WASIVFSVolume) async {
        let note = """
        Power Mac G4 (AGP Graphics) — Mac OS 9.2.2
        ==========================================
        Served live over AfterTalk's real AFP 2.2 server core inside WebAssembly!
        """
        await volume.seedFile(
            parentID: 2,
            name: "System Read Me.txt",
            fileType: "TEXT",
            creator: "ttxt",
            dataFork: Data(note.utf8)
        )
        let apps = await volume.seedFolder(parentID: 2, name: "Applications (Mac OS 9)")
        await volume.seedFile(
            parentID: apps,
            name: "SimpleText",
            fileType: "APPL",
            creator: "ttxt",
            dataFork: Data("SimpleText 1.4".utf8),
            resourceFork: Self.buildRichScrapbookResourceFork(
                pict: Self.buildDemoPICTResource(),
                sound: Self.buildDemoSoundResource(),
                styl: Self.buildWelcomeSimpleText().styl,
                text: Self.buildWelcomeSimpleText().text
            )
        )
    }

    // MARK: - Spec-Authentic Classic Mac Binary Builders

    private static func appendU16(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8(v & 0xFF))
    }

    private static func appendU32(_ d: inout Data, _ v: UInt32) {
        d.append(UInt8((v >> 24) & 0xFF))
        d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8(v & 0xFF))
    }

    /// Builds a Format 1 stdSH 22,255 Hz 8-bit unsigned PCM `'snd '` resource (damped C5 major chime).
    private static func buildDemoSoundResource() -> Data {
        let sampleRate = 22254.545454545456
        let sampleRateFixed: UInt32 = 0x56EE8BA3
        let count = Int(sampleRate * 0.85)
        var samples = [UInt8](repeating: 0x80, count: count)
        let freqs = [523.25, 659.25, 783.99, 1046.50]
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let attack = min(1.0, t / 0.015)
            let decay = exp(-t * 3.8)
            var v = 0.0
            for (idx, f) in freqs.enumerated() {
                let weight = idx == 0 ? 0.35 : (idx == 3 ? 0.15 : 0.25)
                v += sin(2.0 * .pi * f * t) * weight
            }
            if t >= 0.35 {
                let t2 = t - 0.35
                let env2 = min(1.0, t2 / 0.012) * exp(-t2 * 5.0) * 0.72
                v += (sin(2.0 * .pi * 783.99 * t2) * 0.55 + sin(2.0 * .pi * 1174.66 * t2) * 0.45) * env2
            }
            let scaled = max(-1.0, min(1.0, v * attack * decay))
            let u = Int((scaled * 120.0).rounded()) + 128
            samples[i] = UInt8(max(0, min(255, u)))
        }

        var d = Data()
        appendU16(&d, 1)          // Format 1
        appendU16(&d, 1)          // 1 synthesizer
        appendU16(&d, 5)          // sampledSynth
        appendU32(&d, 0x0080)     // mono
        appendU16(&d, 1)          // 1 command
        appendU16(&d, 0x8051)     // dataOffsetFlag | bufferCmd
        appendU16(&d, 0)
        appendU32(&d, 20)         // SoundHeader offset
        appendU32(&d, 0)          // samplePtr
        appendU32(&d, UInt32(samples.count))
        appendU32(&d, sampleRateFixed)
        appendU32(&d, 0)          // loopStart
        appendU32(&d, 0)          // loopEnd
        d.append(0x00)            // stdSH
        d.append(60)              // baseFrequency
        d.append(contentsOf: samples)
        return d
    }

    /// Builds a 320x200 QuickDraw PICT v2 resource with Platinum gradient, 6-color Apple stripes, and vector frame.
    private static func buildDemoPICTResource() -> Data {
        let w = 320
        let h = 200
        func appendRect(_ d: inout Data, top: Int16, left: Int16, bottom: Int16, right: Int16) {
            appendU16(&d, UInt16(bitPattern: top))
            appendU16(&d, UInt16(bitPattern: left))
            appendU16(&d, UInt16(bitPattern: bottom))
            appendU16(&d, UInt16(bitPattern: right))
        }

        var d = Data()
        appendU16(&d, 0)
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        appendU16(&d, 0x0011)
        appendU16(&d, 0x02FF)
        appendU16(&d, 0x0C00)
        appendU16(&d, 0xFFFE)
        d.append(Data(count: 22))

        appendU16(&d, 0x009A) // DirectBitsRect
        appendU32(&d, 0x000000FF)
        appendU16(&d, UInt16(0x8000 | (w * 4)))
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        appendU16(&d, 0)
        appendU16(&d, 1) // uncompressed
        appendU32(&d, 0)
        appendU32(&d, 0x00480000)
        appendU32(&d, 0x00480000)
        appendU16(&d, 16)
        appendU16(&d, 32)
        appendU16(&d, 3)
        appendU16(&d, 8)
        appendU32(&d, 0)
        appendU32(&d, 0)
        appendU32(&d, 0)
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        appendU16(&d, 0)

        let rainbow: [(UInt8, UInt8, UInt8)] = [
            (97, 187, 70),
            (253, 184, 39),
            (245, 130, 31),
            (224, 58, 62),
            (150, 61, 151),
            (0, 157, 220),
        ]
        var pixels = Data(capacity: w * h * 4)
        for y in 0..<h {
            let fy = Double(y) / Double(h - 1)
            for x in 0..<w {
                let fx = Double(x) / Double(w - 1)
                var r = UInt8(max(0, min(255, Int(228 - fy * 62 + fx * 18))))
                var g = UInt8(max(0, min(255, Int(232 - fy * 52))))
                var b = UInt8(max(0, min(255, Int(248 - fy * 18))))
                if y >= 54 && y < 126 && x >= 24 && x < w - 24 {
                    let idx = min(5, (y - 54) / 12)
                    (r, g, b) = rainbow[idx]
                }
                pixels.append(0xFF)
                pixels.append(r)
                pixels.append(g)
                pixels.append(b)
            }
        }
        d.append(pixels)

        appendU16(&d, 0x001A)
        appendU16(&d, 0x2200); appendU16(&d, 0x2200); appendU16(&d, 0x4400)
        appendU16(&d, 0x0007); appendU16(&d, 2); appendU16(&d, 2)
        appendU16(&d, 0x0030)
        appendRect(&d, top: 6, left: 6, bottom: Int16(h - 6), right: Int16(w - 6))
        appendU16(&d, 0x0030)
        appendRect(&d, top: 52, left: 22, bottom: 128, right: Int16(w - 22))
        appendU16(&d, 0x00FF) // OpEndPic
        return d
    }

    private static func buildWelcomeSimpleText() -> (text: Data, styl: Data) {
        struct Span {
            let text: String
            let fontID: Int16
            let face: UInt8
            let size: Int16
            let r: UInt16
            let g: UInt16
            let b: UInt16
        }
        let spans: [Span] = [
            Span(text: "Welcome to AfterTalk in WebAssembly\r", fontID: 0, face: 0x11, size: 20, r: 0x2222, g: 0x2222, b: 0x6666),
            Span(text: "Real Swift + Dear ImGui + Mac OS 9 Platinum on WebGL2\r\r", fontID: 21, face: 0x06, size: 13, r: 0x9999, g: 0x1111, b: 0x2222),
            Span(text: "You are interacting with the real ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "AfterTalk", fontID: 3, face: 0x01, size: 12, r: 0x0000, g: 0x4444, b: 0xAAAA),
            Span(text: " desktop app compiled to ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "wasm32-unknown-wasip1", fontID: 4, face: 0x01, size: 12, r: 0x7777, g: 0x2222, b: 0x8888),
            Span(text: " and speaking live ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "AFP 2.2", fontID: 3, face: 0x01, size: 12, r: 0x0000, g: 0x6666, b: 0x2222),
            Span(text: " to an in-browser Classic Mac server.\r\r", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "Try these interactive features:\r", fontID: 0, face: 0x04, size: 14, r: 0, g: 0, b: 0),
            Span(text: "  • Open 'Classic Media' to preview QuickDraw PICT v2, play 'snd ' audio via Web Audio API, and inspect multi-type Resource Forks.\r", fontID: 3, face: 0x00, size: 12, r: 0x1111, g: 0x1111, b: 0x1111),
            Span(text: "  • Create folders, rename files, switch between Icon & List views, or open Get Info.\r", fontID: 3, face: 0x00, size: 12, r: 0x1111, g: 0x1111, b: 0x1111),
            Span(text: "  • Drag & drop any .dsk, .img, .sit, .hqx, or .bin file onto the canvas!\r", fontID: 3, face: 0x00, size: 12, r: 0x1111, g: 0x1111, b: 0x1111),
            Span(text: "  • Switch Light/Dark Platinum and classic Appearance color schemes from the AfterTalk menu or Settings.\r", fontID: 3, face: 0x00, size: 12, r: 0x1111, g: 0x1111, b: 0x1111),
        ]

        var textData = Data()
        var stylData = Data()
        appendU16(&stylData, UInt16(spans.count))
        for span in spans {
            let startOffset = Int32(textData.count)
            textData.append(MacRomanCodec.encodeWithReplacement(span.text))
            appendU32(&stylData, UInt32(bitPattern: startOffset))
            appendU16(&stylData, UInt16(bitPattern: span.size + 4))
            appendU16(&stylData, UInt16(bitPattern: span.size))
            appendU16(&stylData, UInt16(bitPattern: span.fontID))
            stylData.append(span.face)
            stylData.append(0)
            appendU16(&stylData, UInt16(bitPattern: span.size))
            appendU16(&stylData, span.r)
            appendU16(&stylData, span.g)
            appendU16(&stylData, span.b)
        }
        return (textData, stylData)
    }

    private static func buildRichScrapbookResourceFork(pict: Data, sound: Data, styl: Data, text: Data) -> Data {
        // 32x32 8-bit Classic Mac icon (icl8) + 1-bit mask (ICN#)
        var icl8 = Data(count: 1024)
        var icnSharp = Data(count: 256)
        for y in 0..<32 {
            for x in 0..<32 {
                let inPage = x >= 5 && x <= 26 && y >= 2 && y <= 29
                let inFold = x >= 20 && y <= 8 && (x - 20) > (y - 2)
                if inPage && !inFold {
                    let onBorder = (x == 5 || x == 26 || y == 2 || y == 29)
                        || (x >= 20 && y == 8) || (x == 20 && y <= 8)
                    icl8[y * 32 + x] = onBorder ? 255 : (y >= 11 && y <= 24 && (y % 3 == 0) && x >= 9 && x <= 22 ? 247 : 0)
                    let byteIdx = y * 4 + (x / 8)
                    let bit: UInt8 = 0x80 >> (x % 8)
                    icnSharp[128 + byteIdx] |= bit
                    if onBorder { icnSharp[byteIdx] |= bit }
                }
            }
        }

        var strList = Data()
        appendU16(&strList, 3)
        for s in ["Macintosh Quadra 840AV", "AfterTalk WebAssembly", "Mac OS 9 Platinum"] {
            let b = Array(s.utf8)
            strList.append(UInt8(b.count))
            strList.append(contentsOf: b)
        }

        var vers = Data()
        vers.append(contentsOf: [0x01, 0x00, 0x80, 0x00, 0x00, 0x00])
        let shortVer = "1.0"
        vers.append(UInt8(shortVer.utf8.count))
        vers.append(contentsOf: shortVer.utf8)
        let longVer = "AfterTalk 1.0 (WebAssembly Platinum Edition)"
        vers.append(UInt8(longVer.utf8.count))
        vers.append(contentsOf: longVer.utf8)

        return buildResourceFork(entries: [
            (type: "snd ", id: 128, name: "Platinum Chime", data: sound),
            (type: "PICT", id: 128, name: "Platinum Banner", data: pict),
            (type: "ICN#", id: 128, name: "App Icon", data: icnSharp),
            (type: "icl8", id: 128, name: "App Color Icon", data: icl8),
            (type: "styl", id: 128, name: "Welcome Style", data: styl),
            (type: "TEXT", id: 128, name: "Welcome Text", data: text),
            (type: "STR#", id: 128, name: "Strings", data: strList),
            (type: "vers", id: 1, name: "Version", data: vers),
        ])
    }

    /// Serializes a spec-compliant Classic Mac Resource Fork (Inside Macintosh: More Macintosh Toolbox, Ch. 1).
    private static func buildResourceFork(entries: [(type: String, id: Int16, name: String, data: Data)]) -> Data {
        var grouped: [String: [(id: Int16, name: String, data: Data)]] = [:]
        var typeOrder: [String] = []
        for e in entries {
            if grouped[e.type] == nil { typeOrder.append(e.type) }
            grouped[e.type, default: []].append((e.id, e.name, e.data))
        }

        var dataSection = Data()
        var nameList = Data()
        var refLists: [String: Data] = [:]

        for type in typeOrder {
            var refList = Data()
            for item in grouped[type] ?? [] {
                let dataOffset = dataSection.count
                appendU32(&dataSection, UInt32(item.data.count))
                dataSection.append(item.data)

                let nameOffset: UInt16
                if item.name.isEmpty {
                    nameOffset = 0xFFFF
                } else {
                    nameOffset = UInt16(nameList.count)
                    let bytes = Array(item.name.utf8.prefix(255))
                    nameList.append(UInt8(bytes.count))
                    nameList.append(contentsOf: bytes)
                }

                appendU16(&refList, UInt16(bitPattern: item.id))
                appendU16(&refList, nameOffset)
                // 1 byte attrs (0) + 3-byte big-endian offset into resource data section
                refList.append(0)
                refList.append(UInt8((dataOffset >> 16) & 0xFF))
                refList.append(UInt8((dataOffset >> 8) & 0xFF))
                refList.append(UInt8(dataOffset & 0xFF))
                appendU32(&refList, 0) // reserved handle
            }
            refLists[type] = refList
        }

        // Resource Map layout: 28-byte map header + 2-byte (typeCount - 1) + typeList + refLists + nameList
        let typeListOffset: UInt16 = 28
        let typeListBytes = 2 + typeOrder.count * 8
        var refListSection = Data()
        var typeList = Data()
        appendU16(&typeList, UInt16(max(0, typeOrder.count - 1)))
        for type in typeOrder {
            let items = grouped[type] ?? []
            let typeBytes = Array(type.utf8.prefix(4))
            for i in 0..<4 { typeList.append(i < typeBytes.count ? typeBytes[i] : 0x20) }
            appendU16(&typeList, UInt16(max(0, items.count - 1)))
            appendU16(&typeList, UInt16(typeListBytes + refListSection.count))
            if let rl = refLists[type] {
                refListSection.append(rl)
            }
        }
        let nameListOffset = UInt16(Int(typeListOffset) + typeList.count + refListSection.count)

        var map = Data()
        map.append(Data(count: 16)) // copy of header (zeroed)
        appendU32(&map, 0)          // next resource map handle
        appendU16(&map, 0)          // file ref number
        appendU16(&map, 0)          // resource file attributes
        appendU16(&map, typeListOffset)
        appendU16(&map, nameListOffset)
        map.append(typeList)
        map.append(refListSection)
        map.append(nameList)

        let dataOffset: UInt32 = 256
        let mapOffset: UInt32 = dataOffset + UInt32(dataSection.count)
        var fork = Data()
        appendU32(&fork, dataOffset)
        appendU32(&fork, mapOffset)
        appendU32(&fork, UInt32(dataSection.count))
        appendU32(&fork, UInt32(map.count))
        fork.append(Data(count: 256 - 16)) // system/app reserved padding
        fork.append(dataSection)
        fork.append(map)
        return fork
    }
}
#endif
