// WASIWebSerialBridge.swift
// AfterTalkGUI
//
// Browser WebSerial (`navigator.serial`) host bridge, `SerialByteStream` adapter,
// and WASI `WASIARAPServer` wiring AfterTalk's real `ARAPSession` / `DialInAutoSession`
// / `ARAPRouterPort` / `AppleTalkRouter` stack to physical or virtual serial modems
// in Chromium-based browsers, plus TashTalk hardware bridge status synchronization.
//
// All `#if os(WASI)` code stays strictly inside `Sources/AfterTalkGUI/WASI/`.
//
// Authoritative Specifications:
// - W3C Web Serial API (`navigator.serial`, `SerialPort.open/readable/writable`)
// - Apple Open Transport Remote Access 3.1.3 (`OTLib_AR2.pef`, `OTLib_ARAP.pef`,
//   `OTLib_ServerFwd.pef`, documented in `docs/reverse-engineering/03-arap.md`)
// - Apple Computer, "Inside AppleTalk, Second Edition" (1990), Ch. 4, 5, 7, 8

#if os(WASI)

import Foundation
import AppleTalkCore
import AppleTalkRouter
import ARAPServer
import Logging
import MacIPGateway
import SwiftImGui
import HostPolledExecutor

private let wasiSerialLogger = Logger(label: "com.codebutler.aftertalk.wasi.webserial")

// MARK: - Browser Host Imports ("aftertalk_gui")

/// Returns `1` if `navigator.serial` is available in the host browser, `0` otherwise.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_serial_is_supported")
func aftertalk_serial_is_supported() -> Int32

/// Requests the browser host to pick and open a WebSerial port for ARAP Dial-In.
/// Completion arrives asynchronously via `aftertalk_serial_open_result`.
/// Returns `1` if initiated, `0` if WebSerial is unsupported.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_serial_open")
func aftertalk_serial_open(_ baudRate: Int32, _ hardwareFlowControl: Int32) -> Int32

/// Writes raw outbound ARAP serial bytes from WASM linear memory to the open WebSerial port.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_serial_tx")
func aftertalk_serial_tx(_ dataPtr: UnsafeRawPointer?, _ dataLen: Int32)

/// Opens the port of the last `aftertalk_serial_open` again, without asking the user. The page may use a port for as
/// long as it lives. Completion arrives as for `aftertalk_serial_open`. Returns `0` when there is no such port.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_serial_reopen")
func aftertalk_serial_reopen(_ baudRate: Int32, _ hardwareFlowControl: Int32) -> Int32

/// Closes the active ARAP WebSerial port in the browser host.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_serial_close")
func aftertalk_serial_close()

/// Requests the browser host to pick and open a TashTalk USB-serial LocalTalk adapter
/// and bridge its LLAP frames onto `l2-switch.mjs`. Completion arrives via
/// `aftertalk_tashtalk_open_result`. Returns `1` if initiated, `0` if unsupported.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_tashtalk_open")
func aftertalk_tashtalk_open(_ baudRate: Int32) -> Int32

/// Closes the active TashTalk WebSerial hardware bridge in the browser host.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_tashtalk_close")
func aftertalk_tashtalk_close()

// MARK: - Errors

/// Errors raised by `WASIWebSerialByteStream`, `WASIVNetTCPByteStream`, and `WASIARAPServer`.
enum WASIWebSerialError: Error, LocalizedError, Sendable {
    case unsupportedBrowser
    case openFailed(String)
    case pppUnsupportedInBrowser

    var errorDescription: String? {
        switch self {
        case .unsupportedBrowser:
            return WASIWebSerialBridge.unsupportedBrowserMessage
        case .openFailed(let message):
            return message.isEmpty ? "Could not open WebSerial port." : message
        case .pppUnsupportedInBrowser:
            return "PPP IPv4 NAT requires the native desktop app. Select ARAP Only or Auto for browser Dial-In."
        }
    }
}

// MARK: - Shared WebSerial State & Registry

/// Keeps track of the serial ports that the browser has opened.
///
/// Single-threaded WASI coordinator tracking browser WebSerial ARAP & TashTalk ports,
/// live byte counters, open continuations, and JSON diagnostics for `aftertalk_demo_status_json`.
enum WASIWebSerialBridge {
    /// Synthetic path shown in `SerialDevicePicker` for browser WebSerial port selection.
    static let virtualPortPath = "webserial://browser-port"

    /// Friendly notice displayed in unsupported browsers (Firefox, Safari, etc.).
    static let unsupportedBrowserMessage =
        "Dial-In over WebSerial requires a Chromium-based browser (Chrome, Edge, Brave)."

    /// Friendly notice displayed for TashTalk in unsupported browsers.
    static let tashTalkUnsupportedMessage =
        "TashTalk over WebSerial requires a Chromium-based browser (Chrome, Edge, Brave)."

    /// Live feature detection against the browser host (`'serial' in navigator`).
    nonisolated static var isSupported: Bool {
        aftertalk_serial_is_supported() != 0
    }

    // Live runtime flags and counters. They need no lock: the browser module has one thread.
    nonisolated(unsafe) static var arapPortOpen: Bool = false
    nonisolated(unsafe) static var arapPortLabel: String = ""
    nonisolated(unsafe) static var arapRxBytes: UInt64 = 0
    nonisolated(unsafe) static var arapTxBytes: UInt64 = 0

    nonisolated(unsafe) static var tashtalkPortOpen: Bool = false
    nonisolated(unsafe) static var tashtalkPortLabel: String = ""
    nonisolated(unsafe) static var tashtalkRxBytes: UInt64 = 0
    nonisolated(unsafe) static var tashtalkTxBytes: UInt64 = 0
    nonisolated(unsafe) static var tashtalkFramesRx: UInt64 = 0
    nonisolated(unsafe) static var tashtalkFramesTx: UInt64 = 0

    nonisolated(unsafe) static weak var activeArapStream: WASIWebSerialByteStream?
    nonisolated(unsafe) static var pendingArapOpen: CheckedContinuation<String, any Error>?
    /// Everyone who waits for the adapter. The browser is asked for it only once.
    nonisolated(unsafe) static var pendingTashTalkOpens: [CheckedContinuation<String, any Error>] = []
    /// Whether the app, and not the page's serial menu, opened the adapter.
    nonisolated(unsafe) static var appUsesTashTalk = false
    nonisolated(unsafe) static weak var appState: AppState?

    /// Returns the synthetic WebSerial device entry for `SerialDevicePicker` when supported.
    nonisolated static func availableSerialDevices() -> [SerialPortDevice] {
        guard isSupported else { return [] }
        return [
            SerialPortDevice(
                path: virtualPortPath,
                name: "Browser WebSerial Port",
                kind: .usbModem
            ),
        ]
    }

    /// Configures browser-appropriate defaults on `AppState` when booting in WebAssembly.
    @MainActor static func configureDefaults(appState: AppState) {
        self.appState = appState
        let arap = appState.arapService
        arap.enableSerial = false
        arap.enableTCP = true
        let trimmed = arap.serialDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.hasPrefix("/dev/") {
            arap.serialDevicePath = virtualPortPath
            arap.useCustomSerialPath = false
        }
        let trimmedTT = appState.links.tashTalkDevice.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTT.isEmpty || trimmedTT.hasPrefix("/dev/") {
            appState.links.tashTalkDevice = virtualPortPath
            appState.links.useCustomTashTalkPath = false
        }
        appState.refreshSerialDevices()

        // The adapter stays open for as long as it is turned on, also while no search runs.
        let links = appState.links
        let onChange = links.onChange
        var wasOn = links.tashTalkInterface != nil
        links.onChange = { [weak links] scopeChanged in
            let isOn = links?.tashTalkInterface != nil
            if wasOn, !isOn {
                closeTashTalkBridge()
            } else if !wasOn, isOn, isSupported {
                // Now, because the browser lets a page ask for a port only right after a click.
                Task { _ = try? await openTashTalkBridge() }
            }
            wasOn = isOn
            onChange?(scopeChanged)
        }
    }

    /// Opens the TashTalk adapter for the app, or waits until it is open.
    nonisolated static func openTashTalkBridge(baudRate: UInt32 = TashTalkConstants.defaultBaudRate) async throws -> String {
        guard isSupported else {
            throw WASIWebSerialError.openFailed(tashTalkUnsupportedMessage)
        }
        if tashtalkPortOpen { return tashtalkPortLabel }
        return try await withCheckedThrowingContinuation { cont in
            pendingTashTalkOpens.append(cont)
            guard pendingTashTalkOpens.count == 1 else { return }
            appUsesTashTalk = true
            if aftertalk_tashtalk_open(Int32(clamping: baudRate)) == 0 {
                finishOpeningTashTalk(.failure(WASIWebSerialError.openFailed(tashTalkUnsupportedMessage)))
            }
        }
    }

    nonisolated static func finishOpeningTashTalk(_ result: Result<String, any Error>) {
        let waiting = pendingTashTalkOpens
        pendingTashTalkOpens = []
        for open in waiting { open.resume(with: result) }
    }

    /// Closes the adapter when the user turns it off. One that was opened from the page's serial menu stays.
    nonisolated static func closeTashTalkBridge() {
        guard appUsesTashTalk else { return }
        appUsesTashTalk = false
        finishOpeningTashTalk(.failure(CancellationError()))
        tashtalkPortOpen = false
        aftertalk_tashtalk_close()
    }

    /// Structured `"webSerial"` status snapshot embedded in `aftertalk_demo_status_json`.
    struct ARAPClientSnapshot: Encodable {
        let id: String
        let phase: String
        let `protocol`: String
        let user: String
        let address: String
        let rxBytes: UInt64
        let txBytes: UInt64
    }

    struct StatusSnapshot: Encodable {
        let supported: Bool
        let arapPortOpen: Bool
        let tashtalkPortOpen: Bool
        let arapLabel: String
        let tashtalkLabel: String
        let arapRxBytes: UInt64
        let arapTxBytes: UInt64
        let tashtalkRxBytes: UInt64
        let tashtalkTxBytes: UInt64
        let rxBytes: UInt64
        let txBytes: UInt64
        let tashtalkFramesRx: UInt64
        let tashtalkFramesTx: UInt64
        let arapServerRunning: Bool
        let arapTCPBoundAddress: WASIExplicitNull<String>
        let arapTCPBoundPort: WASIExplicitNull<UInt16>
        let arapStatusMessage: String
        let arapErrorMessage: String
        let arapClients: [ARAPClientSnapshot]
    }

    @MainActor static func statusSnapshot(appState: AppState?) -> StatusSnapshot {
        let arap = appState?.arapService
        let clients = (arap?.snapshot.clients ?? []).map { c in
            ARAPClientSnapshot(
                id: c.id,
                phase: c.phase.rawValue,
                protocol: c.protocolDisplay,
                user: c.userDisplay,
                address: c.addressDisplay,
                rxBytes: c.rxBytes,
                txBytes: c.txBytes
            )
        }
        return StatusSnapshot(
            supported: isSupported,
            arapPortOpen: arapPortOpen,
            tashtalkPortOpen: tashtalkPortOpen,
            arapLabel: arapPortLabel,
            tashtalkLabel: tashtalkPortLabel,
            arapRxBytes: arapRxBytes,
            arapTxBytes: arapTxBytes,
            tashtalkRxBytes: tashtalkRxBytes,
            tashtalkTxBytes: tashtalkTxBytes,
            rxBytes: arapRxBytes &+ tashtalkRxBytes,
            txBytes: arapTxBytes &+ tashtalkTxBytes,
            tashtalkFramesRx: tashtalkFramesRx,
            tashtalkFramesTx: tashtalkFramesTx,
            arapServerRunning: arap?.isRunning ?? false,
            arapTCPBoundAddress: WASIExplicitNull(arap?.snapshot.tcpBoundAddress),
            arapTCPBoundPort: WASIExplicitNull(arap?.snapshot.tcpBoundPort),
            arapStatusMessage: arap?.statusMessage ?? "",
            arapErrorMessage: arap?.errorMessage ?? "",
            arapClients: clients
        )
    }

    /// Formats the `"webSerial"` JSON sub-object embedded in `aftertalk_demo_status_json`.
    @MainActor static func statusJSON(appState: AppState?) -> String {
        guard let data = try? JSONEncoder().encode(statusSnapshot(appState: appState)) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - WASI `SerialByteStream` Backed by Browser WebSerial

/// A serial port that the browser has opened.
///
/// `AppleTalkCore.SerialByteStream` implementation streaming raw bytes between
/// AfterTalk's `ARAPSession` / `DialInAutoSession` and the browser's WebSerial API
/// (`aftertalk_serial_tx` / `aftertalk_serial_rx`).
final class WASIWebSerialByteStream: SerialByteStream, @unchecked Sendable { // The browser module has one thread.
    let baudRate: UInt32
    let hardwareFlowControl: Bool

    private(set) var deviceDescription: String
    private var isOpen = false
    private var isClosed = false
    /// Whether the port itself went away, instead of a call that ended.
    private(set) var wasUnplugged = false
    private let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    init(baudRate: UInt32, hardwareFlowControl: Bool) {
        self.baudRate = baudRate
        self.hardwareFlowControl = hardwareFlowControl
        self.deviceDescription = "WebSerial (\(baudRate) bps)"
        var cont: AsyncStream<Data>.Continuation!
        self.incoming = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(512)) { c in
            cont = c
        }
        self.continuation = cont
    }

    /// Opens the browser WebSerial port picker and configures baud/flow control.
    /// Idempotent so `WASIARAPServer` can acquire the port during user gesture activation
    /// before handing the already-open stream to `ARAPSession` / `DialInAutoSession`.
    func open() async throws { try await open(again: false) }

    /// `again` takes the port that was open before instead of asking for one.
    func open(again: Bool) async throws {
        if isOpen { return }
        if isClosed { throw SerialPortError.notOpen }
        guard WASIWebSerialBridge.isSupported else {
            throw WASIWebSerialError.unsupportedBrowser
        }

        if let stale = WASIWebSerialBridge.pendingArapOpen {
            WASIWebSerialBridge.pendingArapOpen = nil
            stale.resume(throwing: CancellationError())
        }
        WASIWebSerialBridge.activeArapStream = self

        let label: String = try await withCheckedThrowingContinuation { cont in
            WASIWebSerialBridge.pendingArapOpen = cont
            let baud = Int32(clamping: baudRate), flowControl: Int32 = hardwareFlowControl ? 1 : 0
            let initiated = again ? aftertalk_serial_reopen(baud, flowControl) : aftertalk_serial_open(baud, flowControl)
            if initiated == 0 {
                WASIWebSerialBridge.pendingArapOpen = nil
                WASIWebSerialBridge.activeArapStream = nil
                cont.resume(throwing: WASIWebSerialError.unsupportedBrowser)
            }
        }

        guard !isClosed else {
            aftertalk_serial_close()
            throw SerialPortError.notOpen
        }

        self.isOpen = true
        if !label.isEmpty {
            self.deviceDescription = label
        }
        WASIWebSerialBridge.arapPortOpen = true
        WASIWebSerialBridge.arapPortLabel = self.deviceDescription
    }

    func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        guard isOpen, !isClosed else { throw SerialPortError.notOpen }
        WASIWebSerialBridge.arapTxBytes &+= UInt64(data.count)
        data.withUnsafeBytes { buf in
            aftertalk_serial_tx(buf.baseAddress, Int32(buf.count))
        }
    }

    func incomingBytes() async -> AsyncStream<Data> {
        incoming
    }

    /// Called from `aftertalk_serial_rx` when the browser WebSerial reader yields bytes.
    func deliverIncoming(_ data: Data) {
        guard !isClosed, !data.isEmpty else { return }
        WASIWebSerialBridge.arapRxBytes &+= UInt64(data.count)
        continuation.yield(data)
    }

    /// Called from `aftertalk_serial_disconnected` on USB unplug or stream close.
    func handleDisconnected(reason: String) {
        _ = reason
        guard !isClosed else { return }
        wasUnplugged = true
        isOpen = false
        isClosed = true
        if WASIWebSerialBridge.activeArapStream === self {
            WASIWebSerialBridge.activeArapStream = nil
        }
        WASIWebSerialBridge.arapPortOpen = false
        continuation.finish()
    }

    func close() async {
        guard !isClosed else { return }
        let wasOpen = isOpen
        isOpen = false
        isClosed = true
        if WASIWebSerialBridge.activeArapStream === self {
            WASIWebSerialBridge.activeArapStream = nil
        }
        WASIWebSerialBridge.arapPortOpen = false
        continuation.finish()
        if wasOpen {
            aftertalk_serial_close()
        }
    }
}

// MARK: - WASI `SerialByteStream` Backed by Virtual TCP (`WASIVNetTCPConnection`)

/// A dialed-in caller that is connected over TCP in the browser build.
///
/// `AppleTalkCore.SerialByteStream` implementation wrapping an accepted ``WASIVNetTCPConnection``
/// so `ARAPSession` and `DialInAutoSession` accept ARAP dial-in connections over virtual TCP
/// (`10.0.2.1:<port>`, default `2323`) from Classic Mac emulators, WiModem232 bridges, or Wisp peers.
final class WASIVNetTCPByteStream: SerialByteStream, @unchecked Sendable { // The browser module has one thread.
    let deviceDescription: String

    private let connection: WASIVNetTCPConnection
    private let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var readTask: Task<Void, Never>?
    private var isOpen = false
    private var isClosed = false

    init(connection: WASIVNetTCPConnection) {
        self.connection = connection
        let host = connection.remoteHost.isEmpty ? "10.0.2.x" : connection.remoteHost
        self.deviceDescription = "TCP \(host):\(connection.remotePort)"
        var cont: AsyncStream<Data>.Continuation!
        self.incoming = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(512)) { c in
            cont = c
        }
        self.continuation = cont
    }

    /// Starts pumping incoming virtual TCP chunks into ``incomingBytes()`` (idempotent).
    func open() async throws {
        if isOpen { return }
        if isClosed { throw SerialPortError.notOpen }
        isOpen = true
        let conn = connection
        let cont = continuation
        readTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let chunk = await conn.read() else {
                    break
                }
                if !chunk.isEmpty {
                    cont.yield(chunk)
                }
            }
            // The caller hung up. Closing answers that, so the connection doesn't stay half open.
            await self?.close()
        }
    }

    func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        guard !isClosed else { throw SerialPortError.notOpen }
        try connection.write(data)
    }

    func incomingBytes() async -> AsyncStream<Data> {
        incoming
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        isOpen = false
        readTask?.cancel()
        readTask = nil
        continuation.finish()
        connection.close()
    }
}

// MARK: - WASI Dial-In Server Coordinator (Real `ARAPSession` + `ARAPRouterPort` + `AppleTalkRouter`)

/// The dial-in server of the browser build.
///
/// WASI equivalent of `ARAPServer` (`Sources/ARAPServer/ARAPTransport.swift`), executing
/// AfterTalk's real `ARAPSession` / `DialInAutoSession`, `ARAPRouterPort` (`OTLib_ServerFwd`),
/// and `AppleTalkRouter` over a browser WebSerial port and/or virtual TCP listener
/// (`10.0.2.1:<port>`) bridged directly into `WASIVirtualEnvironment`'s virtual EtherTalk Phase 2 LAN.
actor WASIARAPServer {
    private enum SessionHandle: Sendable {
        case arap(ARAPSession)
        case auto(DialInAutoSession)

        func stop(reason: ARAPResultCode, message: String) async {
            switch self {
            case .arap(let s): await s.stop(reason: reason, message: message)
            case .auto(let s): await s.stop(reason: reason, message: message)
            }
        }
    }

    /// Dedicated locally administered MAC for the WASI ARAP router's EtherTalk LAN port.
    private static let routerLANMAC: [UInt8] = [0x02, 0xAF, 0x7A, 0x00, 0x00, 0x02]

    let configuration: ARAPServerConfiguration
    let routerPort: ARAPRouterPort

    private weak var externalRouter: AppleTalkRouter?
    private var ownedRouter: AppleTalkRouter?
    private var lanBridgeTapID: UUID?
    private let onUpdate: (@Sendable (ARAPServerSnapshot) -> Void)?
    private let onPortClosed: (@Sendable () -> Void)?

    private var activeSerialStream: WASIWebSerialByteStream?
    /// The session that answers, or waits for, a call on the serial port.
    private var serialSessionID: String?
    private var tcpListener: WASIVNetTCPListener?
    private var tcpAcceptTask: Task<Void, Never>?
    private var tcpBoundAddress: String?
    private var tcpBoundPort: UInt16?
    private var activeSessions: [String: SessionHandle] = [:]
    private var clientSnapshots: [String: ARAPClientSnapshot] = [:]
    private var totalSessionsServed: UInt64 = 0
    /// Open sessions that someone has called.
    private var calledSessions: Set<String> = []
    private var isRunning = false
    private var serialActive = false
    private var activeSerialLabel: String?
    private var startedAt: Date?

    init(
        configuration: ARAPServerConfiguration,
        router: AppleTalkRouter? = nil,
        onUpdate: (@Sendable (ARAPServerSnapshot) -> Void)? = nil,
        onPortClosed: (@Sendable () -> Void)? = nil
    ) {
        self.configuration = configuration
        self.routerPort = ARAPRouterPort(
            id: "arap:\(configuration.network)",
            network: configuration.network,
            zone: configuration.zone
        )
        self.externalRouter = router
        self.onUpdate = onUpdate
        self.onPortClosed = onPortClosed
    }

    func snapshot() -> ARAPServerSnapshot {
        let sortedClients = clientSnapshots.values.sorted { $0.connectedAt < $1.connectedAt }
        return ARAPServerSnapshot(
            isRunning: isRunning,
            startedAt: startedAt,
            protocolMode: configuration.protocolMode,
            serialDevice: serialActive ? (activeSerialLabel ?? configuration.serialDevicePath) : nil,
            serialActive: serialActive,
            tcpBoundAddress: tcpBoundAddress,
            tcpBoundPort: tcpBoundPort,
            network: configuration.network,
            zone: configuration.zone,
            pppSubnet: nil,
            pppGatewayIP: nil,
            pppPrimaryDNS: nil,
            pppSecondaryDNS: nil,
            clients: sortedClients,
            totalSessionsServed: totalSessionsServed
        )
    }

    func start() async throws {
        guard !isRunning else { return }

        let wantsSerial = (configuration.serialDevicePath?.isEmpty == false)
        let wantsTCP = (configuration.tcpPort != nil)
        guard wantsSerial || wantsTCP else {
            throw ARAPServerError.noTransportsConfigured
        }

        // 1. Open WebSerial immediately while browser user-gesture activation is fresh (if enabled).
        var serialStream: WASIWebSerialByteStream?
        if wantsSerial {
            let stream = WASIWebSerialByteStream(
                baudRate: configuration.serialBaudRate,
                hardwareFlowControl: configuration.serialHardwareFlowControl
            )
            try await stream.open()
            self.activeSerialStream = stream
            self.activeSerialLabel = stream.deviceDescription
            self.serialActive = true
            serialStream = stream
        }

        do {
            // 2. Attach `ARAPRouterPort` to external router or start a WASI `AppleTalkRouter`
            //    bridging `ARAPRouterPort` <-> `EtherTalkRouterPort` on `WASIVirtualEnvironment`.
            if let externalRouter {
                try await externalRouter.attachPort(routerPort)
            } else {
                let lanNet: UInt16 = (configuration.network == 1) ? 2 : 1
                let lanCfg = RouterPortConfig(
                    id: "ethertalk:wasm0",
                    kind: .etherTalk,
                    interface: "wasm0",
                    seedMode: .softSeed,
                    networkRange: AppleTalkNetworkRange(start: lanNet, end: lanNet),
                    zones: ["AfterTalk LAN"],
                    defaultZone: "AfterTalk LAN",
                    preferredNode: 1
                )
                let (tapID, tapDevice) = WASIVirtualEnvironment.attachRouterFrameTap(
                    mac: Self.routerLANMAC,
                    capacity: 512
                )
                self.lanBridgeTapID = tapID

                let lanPort = EtherTalkRouterPort(
                    config: lanCfg,
                    device: tapDevice,
                    mac: Self.routerLANMAC,
                    probeCount: 3,
                    probeInterval: .milliseconds(15),
                    aarpTimeout: .milliseconds(120)
                )
                let routerCfg = AppleTalkRouterConfig(
                    ports: [routerPort.config, lanCfg],
                    softSeedProbeTimeout: .milliseconds(250)
                )
                let router = AppleTalkRouter(config: routerCfg, ports: [routerPort, lanPort])
                self.ownedRouter = router
                try await router.start()
            }

            // 3. Start virtual TCP listener on `10.0.2.1:<port>` if enabled.
            if let requestedPort = configuration.tcpPort {
                let effectivePort: UInt16 = requestedPort == 0 ? ARAPServerConfiguration.Defaults.tcpPort : requestedPort
                let listener = try WASIVNetTCPListener.listen(port: effectivePort)
                self.tcpListener = listener
                self.tcpBoundAddress = "10.0.2.1"
                self.tcpBoundPort = effectivePort
                self.tcpAcceptTask = Task { [weak self] in
                    for await conn in listener.incoming {
                        guard let self, !Task.isCancelled else {
                            conn.close()
                            break
                        }
                        let tcpStream = WASIVNetTCPByteStream(connection: conn)
                        do {
                            try await self.acceptStream(tcpStream, forTCP: true)
                        } catch {
                            await tcpStream.close()
                        }
                    }
                }
            }

            // 4. Start the real `ARAPSession` (or `DialInAutoSession`) over the WebSerial stream if enabled.
            isRunning = true
            startedAt = Date()
            if let serialStream {
                try await acceptStream(serialStream, forTCP: false)
            }
            wasiSerialLogger.info(
                "WASI Dial-In started (serial=\(serialActive ? (activeSerialLabel ?? "on") : "off"), tcp=\(tcpBoundPort.map { "10.0.2.1:\($0)" } ?? "off"), mode=\(configuration.protocolMode.rawValue), net=\(configuration.network), zone='\(configuration.zone)')"
            )
            notifyUpdate()
        } catch {
            await stop()
            throw error
        }
    }

    func stop() async {
        let hadState = isRunning || activeSerialStream != nil || tcpListener != nil || ownedRouter != nil || !activeSessions.isEmpty
        guard hadState else { return }

        isRunning = false
        serialActive = false
        startedAt = nil

        tcpAcceptTask?.cancel()
        tcpAcceptTask = nil
        tcpListener?.close()
        tcpListener = nil
        tcpBoundAddress = nil
        tcpBoundPort = nil

        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        clientSnapshots.removeAll()
        calledSessions.removeAll()
        for session in sessions {
            await session.stop(reason: .serverDisconnect, message: "Dial-In server stopped.")
        }

        if let stream = activeSerialStream {
            activeSerialStream = nil
            await stream.close()
        }

        if let externalRouter {
            await externalRouter.detachPort(id: routerPort.id)
        } else if let ownedRouter {
            self.ownedRouter = nil
            await ownedRouter.stop()
        }

        if let tapID = lanBridgeTapID {
            WASIVirtualEnvironment.detachRouterFrameTap(id: tapID)
            lanBridgeTapID = nil
        }

        notifyUpdate()
    }

    @discardableResult
    func disconnectClient(
        id: String,
        message: String = "Disconnected by administrator."
    ) async -> Bool {
        guard let session = activeSessions.removeValue(forKey: id) else {
            return false
        }
        clientSnapshots.removeValue(forKey: id)
        calledSessions.remove(id)
        await session.stop(reason: .serverDisconnect, message: message)
        notifyUpdate()
        return true
    }

    private func acceptStream(_ stream: any SerialByteStream, forTCP: Bool) async throws {
        let sessionID = UUID().uuidString
        if !forTCP { serialSessionID = sessionID }
        let arapCfg = configuration.makeSessionConfiguration(forTCP: forTCP)
        let pppCfg = configuration.makePPPSessionConfiguration(forTCP: forTCP)
        let onClientUpdate: @Sendable (ARAPClientSnapshot) -> Void = { [weak self] clientSnap in
            Task { await self?.recordClientUpdate(clientSnap) }
        }
        let onClientEnded: @Sendable (String) -> Void = { [weak self] endedID in
            Task { await self?.recordClientEnded(endedID) }
        }

        switch configuration.protocolMode {
        case .arap:
            let session = ARAPSession(
                id: sessionID,
                stream: stream,
                configuration: arapCfg,
                routerBridge: routerPort,
                onUpdate: onClientUpdate,
                onEnded: onClientEnded
            )
            activeSessions[sessionID] = .arap(session)
            try await session.start()

        case .auto:
            let session = DialInAutoSession(
                id: sessionID,
                stream: stream,
                arapConfig: arapCfg,
                pppConfig: pppCfg,
                routerBridge: routerPort,
                pppBridge: nil,
                onUpdate: onClientUpdate,
                onEnded: onClientEnded
            )
            activeSessions[sessionID] = .auto(session)
            try await session.start()

        case .ppp:
            throw WASIWebSerialError.pppUnsupportedInBrowser
        }
    }

    private func recordClientUpdate(_ clientSnap: ARAPClientSnapshot) {
        if clientSnap.phase == .disconnected {
            clientSnapshots.removeValue(forKey: clientSnap.id)
        } else {
            clientSnapshots[clientSnap.id] = clientSnap
            // On a serial port a session waits for its call from the start.
            if clientSnap.phase != .awaitingCarrier, calledSessions.insert(clientSnap.id).inserted {
                totalSessionsServed &+= 1
            }
        }
        notifyUpdate()
    }

    private func recordClientEnded(_ sessionID: String) async {
        activeSessions.removeValue(forKey: sessionID)
        clientSnapshots.removeValue(forKey: sessionID)
        calledSessions.remove(sessionID)
        notifyUpdate()
        guard sessionID == serialSessionID else { return }
        serialSessionID = nil
        await waitForNextSerialCall()
    }

    /// Opens the serial port again after a call, as `ARAPServer` does. When it is gone, the server goes on for TCP
    /// callers, or ends if there is no TCP.
    private func waitForNextSerialCall() async {
        guard isRunning, let ended = activeSerialStream else { return }
        await ended.close()
        // Lets the modem hang up.
        try? await Task.sleep(for: .milliseconds(250))
        guard isRunning, activeSerialStream === ended else { return }
        activeSerialStream = nil
        if !ended.wasUnplugged {
            let stream = WASIWebSerialByteStream(
                baudRate: configuration.serialBaudRate,
                hardwareFlowControl: configuration.serialHardwareFlowControl
            )
            do {
                try await stream.open(again: true)
                guard isRunning else { return await stream.close() }
                activeSerialStream = stream
                try await acceptStream(stream, forTCP: false)
                return notifyUpdate()
            } catch {
                wasiSerialLogger.warning("The serial port could not be opened again: \(error.localizedDescription)")
                activeSerialStream = nil
                await stream.close()
            }
        }
        guard isRunning else { return }
        serialActive = false
        notifyUpdate()
        if tcpListener == nil {
            await stop()
            onPortClosed?()
        }
    }

    private func notifyUpdate() {
        onUpdate?(snapshot())
    }
}

// MARK: - C ABI Exports (Browser Host -> WASI)

private func decodeWASIUTF8(_ ptr: UnsafeRawPointer?, _ len: Int32) -> String {
    guard let ptr, len > 0 else { return "" }
    return String(decoding: UnsafeRawBufferPointer(start: ptr, count: Int(len)), as: UTF8.self)
}

/// Resolves or rejects a pending `aftertalk_serial_open` request from the browser host.
@_expose(wasm, "aftertalk_serial_open_result")
@_cdecl("aftertalk_serial_open_result")
func aftertalk_serial_open_result(_ ok: Int32, _ textPtr: UnsafeRawPointer?, _ textLen: Int32) {
    let text = decodeWASIUTF8(textPtr, textLen)
    if let cont = WASIWebSerialBridge.pendingArapOpen {
        WASIWebSerialBridge.pendingArapOpen = nil
        if ok != 0 {
            cont.resume(returning: text)
        } else {
            WASIWebSerialBridge.activeArapStream = nil
            WASIWebSerialBridge.arapPortOpen = false
            cont.resume(throwing: WASIWebSerialError.openFailed(text))
        }
    }
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

/// Delivers raw incoming WebSerial modem bytes from `port.readable` into the active
/// `WASIWebSerialByteStream` and pumps `ReactorExecutor` so AT / AR2 / ARAP replies
/// leave promptly.
@_expose(wasm, "aftertalk_serial_rx")
@_cdecl("aftertalk_serial_rx")
func aftertalk_serial_rx(_ dataPtr: UnsafeRawPointer?, _ dataLen: Int32) {
    guard let dataPtr, dataLen > 0, let stream = WASIWebSerialBridge.activeArapStream else { return }
    let data = Data(bytes: dataPtr, count: Int(dataLen))
    stream.deliverIncoming(data)
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

/// Notifies WASI that the active ARAP WebSerial port disconnected or was unplugged.
@_expose(wasm, "aftertalk_serial_disconnected")
@_cdecl("aftertalk_serial_disconnected")
func aftertalk_serial_disconnected(_ reasonPtr: UnsafeRawPointer?, _ reasonLen: Int32) {
    let reason = decodeWASIUTF8(reasonPtr, reasonLen)
    if let pending = WASIWebSerialBridge.pendingArapOpen {
        WASIWebSerialBridge.pendingArapOpen = nil
        pending.resume(throwing: WASIWebSerialError.openFailed(reason.isEmpty ? "Serial port disconnected." : reason))
    }
    WASIWebSerialBridge.activeArapStream?.handleDisconnected(reason: reason)
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

/// Resolves or rejects a pending `aftertalk_tashtalk_open` request from the browser host.
@_expose(wasm, "aftertalk_tashtalk_open_result")
@_cdecl("aftertalk_tashtalk_open_result")
func aftertalk_tashtalk_open_result(_ ok: Int32, _ textPtr: UnsafeRawPointer?, _ textLen: Int32) {
    let text = decodeWASIUTF8(textPtr, textLen)
    if !WASIWebSerialBridge.appUsesTashTalk {
        // Turned off while the browser still asked for the port.
        if ok != 0 { aftertalk_tashtalk_close() }
    } else if ok != 0 {
        WASIWebSerialBridge.tashtalkPortOpen = true
        WASIWebSerialBridge.tashtalkPortLabel = text
        WASIWebSerialBridge.finishOpeningTashTalk(.success(text))
    } else {
        WASIWebSerialBridge.tashtalkPortOpen = false
        WASIWebSerialBridge.finishOpeningTashTalk(.failure(WASIWebSerialError.openFailed(text)))
    }
    _ = ReactorExecutor.shared.poll(budget: 1_000)
}

/// Synchronizes live TashTalk hardware bridge open state and byte/frame counters from
/// `webserial-bridge.mjs` into `aftertalk_demo_status_json`.
@_expose(wasm, "aftertalk_serial_set_tashtalk_status")
@_cdecl("aftertalk_serial_set_tashtalk_status")
func aftertalk_serial_set_tashtalk_status(
    _ isOpen: Int32,
    _ rxBytes: Int32,
    _ txBytes: Int32,
    _ framesRx: Int32,
    _ framesTx: Int32,
    _ labelPtr: UnsafeRawPointer?,
    _ labelLen: Int32
) {
    WASIWebSerialBridge.tashtalkPortOpen = (isOpen != 0)
    WASIWebSerialBridge.tashtalkRxBytes = UInt64(max(0, rxBytes))
    WASIWebSerialBridge.tashtalkTxBytes = UInt64(max(0, txBytes))
    WASIWebSerialBridge.tashtalkFramesRx = UInt64(max(0, framesRx))
    WASIWebSerialBridge.tashtalkFramesTx = UInt64(max(0, framesTx))
    if labelPtr != nil && labelLen > 0 {
        WASIWebSerialBridge.tashtalkPortLabel = decodeWASIUTF8(labelPtr, labelLen)
    } else if isOpen == 0 {
        WASIWebSerialBridge.tashtalkPortLabel = ""
    }
}

/// Opens AfterTalk's Settings window directly on the Dial-In (ARAP) tab (tab index 8).
@_expose(wasm, "aftertalk_open_arap_settings")
@_cdecl("aftertalk_open_arap_settings")
func aftertalk_open_arap_settings() {
    MainActor.assumeIsolated {
        WASIWebSerialBridge.appState?.openSettingsWindow(.dialIn)
    }
    _ = ReactorExecutor.shared.poll(budget: 1_000)
}

#endif // os(WASI)
