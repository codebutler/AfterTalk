// ARAPSharingService.swift
// AfterTalkGUI
//
// In-app unified Dial-In server service (ARAP 1.0/2.0 & PPP RFC 1661/1662/1332)
// wrapping `ARAPServer` for the Settings -> Dial-In Platinum control panel.
// Persists protocol mode, serial/TCP, baud, modem, AppleTalk network/zone,
// PPP IPv4 subnet/DNS, and auth settings across launches and tracks live
// connected ARAP & PPP dial-in client snapshots.

import Foundation
import AppleTalkCore
import AppleTalkRouter
import ARAPServer
import MacIPGateway
import SwiftImGui

/// A single timestamped runtime event recorded for the dedicated `ARAPActivityScreen` log.
struct ARAPActivityLogEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let event: String
    let clientLabel: String
    let detail: String
    let isError: Bool

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        event: String,
        clientLabel: String,
        detail: String,
        isError: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.event = event
        self.clientLabel = clientLabel
        self.detail = detail
        self.isError = isError
    }
}

/// Supported standard async serial baud rates for Classic Mac dial-in links.
enum ARAPBaudRatePreset: Int32, CaseIterable {
    case b9600 = 0
    case b19200 = 1
    case b38400 = 2
    case b57600 = 3
    case b115200 = 4
    case b230400 = 5

    var bps: UInt32 {
        switch self {
        case .b9600: return 9_600
        case .b19200: return 19_200
        case .b38400: return 38_400
        case .b57600: return 57_600
        case .b115200: return 115_200
        case .b230400: return 230_400
        }
    }

    var label: String {
        switch self {
        case .b9600: return "9,600 bps"
        case .b19200: return "19,200 bps"
        case .b38400: return "38,400 bps"
        case .b57600: return "57,600 bps"
        case .b115200: return "115,200 bps"
        case .b230400: return "230,400 bps"
        }
    }
}

@MainActor
final class ARAPSharingService {
    static let settings = StoredSettings<ARAPSharingService>(
        key: "AfterTalkGUI.ARAPConfig.v1",
        fields: [
            .value("protocolModeRaw", get: { $0.selectedProtocolMode.rawValue }, set: {
                if let mode = DialInProtocolMode.parse($1) { $0.setProtocolMode(mode) }
            }),
            .value("enableSerial", \.enableSerial),
            .value("serialDevicePath", \.serialDevicePath),
            .value("baudRateIndex", \.baudRateIndex),
            .value("hardwareFlowControl", \.hardwareFlowControl),
            .value("physicalModemAnswer", \.physicalModemAnswer),
            .value("enableTCP", \.enableTCP),
            .value("tcpPortText", \.tcpPortText),
            .value("tcpBindHost", \.tcpBindHost),
            .value("networkText", \.networkText),
            .value("zoneName", \.zoneName),
            .nonEmpty("pppSubnetCIDR", \.pppSubnetCIDR),
            .nonEmpty("pppPrimaryDNS", \.pppPrimaryDNS),
            .value("pppSecondaryDNS", \.pppSecondaryDNS),
            .value("allowGuest", \.allowGuest),
            .value("registeredUsername", \.registeredUsername),
            .value("autoStart", \.autoStart),
        ]
    )

    private let runner = ServiceRunner()

    // MARK: - User Configuration State

    @State var protocolModeIndex: Int32 = 0 // 0 = Auto, 1 = ARAP Only, 2 = PPP Only

    @State var enableSerial: Bool = false
    @State var serialDevicePath: String = ""
    @State var useCustomSerialPath: Bool = false
    @State var baudRateIndex: Int32 = ARAPBaudRatePreset.b57600.rawValue
    @State var hardwareFlowControl: Bool = ARAPServerConfiguration.Defaults.serialHardwareFlowControl
    @State var physicalModemAnswer: Bool = false

    @State var enableTCP: Bool = true
    @State var autoStart: Bool = false
    @State var tcpPortText: String = "\(ARAPServerConfiguration.Defaults.tcpPort)"

    /// The name to start with, from Settings > Network.
    var computerName: () -> String = { ComputerName.system }
    @State var networkText: String = "\(ARAPServerConfiguration.Defaults.network)"
    @State var zoneName: String = ARAPServerConfiguration.Defaults.zone

    @State var pppSubnetCIDR: String = ARAPServerConfiguration.Defaults.pppSubnetCIDR
    @State var pppPrimaryDNS: String = ARAPServerConfiguration.Defaults.pppPrimaryDNS.description
    @State var pppSecondaryDNS: String = ARAPServerConfiguration.Defaults.pppSecondaryDNS.description

    @State var allowGuest: Bool = false
    @State var registeredUsername: String = ""
    @State var registeredPassword: String = ""

    /// Address the TCP listener binds to. See `acceptsOtherComputers`.
    @State var tcpBindHost: String = ARAPServerConfiguration.Defaults.tcpBindHost

    /// Ports of AfterTalk's own services, reachable at the PPP gateway besides the standard ones.
    var hostPortsProvider: (() -> [UInt16])?

    /// AfterTalk's own AppleTalk router while it runs, which connects callers with the network.
    var routerProvider: (() -> AppleTalkRouter?)?
    /// The latest move to another router. The next one waits for this.
    private var routerMove: Task<Void, Never>?

    /// Non-UI advanced options wired to `ARAPServerConfiguration.build` for MCP parity.
    var physicalModemInit: String = ARAPServerConfiguration.Defaults.physicalModemInit
    var maxConnectTimeSeconds: UInt32 = ARAPServerConfiguration.Defaults.maxConnectTimeSeconds
    var modemModeOverride: ATModemMode? = nil
    var additionalUsers: [ARAPUserAccount] = []
    var pppGatewayIP: String? = nil
    var pppPoolStart: String? = nil
    var pppPoolEnd: String? = nil
    var pppAuthMode: PPPAuthMode = ARAPServerConfiguration.Defaults.pppAuthMode
    var pppMRU: UInt16 = ARAPServerConfiguration.Defaults.pppMRU
    var pppEnableICMPProxy: Bool = ARAPServerConfiguration.Defaults.pppEnableICMPProxy

    // MARK: - Live Service State

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "Dial-In Server is off."
    @State var errorMessage: String = ""
    @State var snapshot: ARAPServerSnapshot = .stopped
    @State var selectedClientIndex: Int32 = -1
    @State var logEntries: [ARAPActivityLogEntry] = []

    /// Password as last read from or written to the credential store, so an unreadable entry is
    /// not erased by the next unrelated settings change.
    private var storedPassword = ""
    /// The server of this platform, while it runs.
    var platformRuntime: AnyObject?
    private var lastClientPhases: [String: ARAPSessionPhase] = [:]
    private var lastClientLabels: [String: String] = [:]
    static let maxLogEntries = 200

    init() {
        loadPersistedConfig()
    }

    var selectedProtocolMode: DialInProtocolMode {
        let all = DialInProtocolMode.allCases
        let idx = Int(protocolModeIndex)
        return (idx >= 0 && idx < all.count) ? all[idx] : .auto
    }

    func setProtocolMode(_ mode: DialInProtocolMode) {
        if let idx = DialInProtocolMode.allCases.firstIndex(of: mode) {
            protocolModeIndex = Int32(idx)
        }
    }

    /// Bind host that makes the TCP listener reachable from other computers.
    static let anyInterfaceHost = "0.0.0.0"

    /// Whether other computers, such as a Mac behind a WiModem232, can reach the TCP listener.
    var acceptsOtherComputers: Bool {
        get { !["127.0.0.1", "::1", "localhost"].contains(tcpBindHost.lowercased()) }
        set {
            tcpBindHost = newValue ? Self.anyInterfaceHost : ARAPServerConfiguration.Defaults.tcpBindHost
        }
    }

    /// Shown instead of starting a server that nobody could sign in to.
    static let noAccessMessage = "Enter a user name and password, or allow guests, before starting the Dial-In Server."

    var selectedBaudRate: UInt32 {
        (ARAPBaudRatePreset(rawValue: baudRateIndex) ?? .b57600).bps
    }

    var parsedTCPPort: UInt16? {
        let trimmed = tcpPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(trimmed), port > 0 else { return nil }
        return port
    }

    var parsedNetwork: UInt16? {
        let trimmed = networkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let net = UInt16(trimmed), net >= 1, net <= 0xFEFF else { return nil }
        return net
    }

    var parsedPPPSubnet: IPv4Subnet? {
        let trimmed = pppSubnetCIDR.trimmingCharacters(in: .whitespacesAndNewlines)
        return IPv4Subnet(cidr: trimmed)
    }

    /// Effective PPP gateway IPv4 address for UI display (live gateway while running,
    /// otherwise explicit override or subnet default gateway).
    var pppGatewayIPDisplay: String {
        if isRunning, let liveGW = snapshot.pppGatewayIP {
            return liveGW.description
        }
        if let override = pppGatewayIP?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty,
           let ip = IPv4Address(override) {
            return ip.description
        }
        if let sub = parsedPPPSubnet {
            return sub.defaultGateway.description
        }
        return PPPIPAddressPool.defaultSubnet.defaultGateway.description
    }

    var parsedPPPPrimaryDNS: IPv4Address? {
        let trimmed = pppPrimaryDNS.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ip = IPv4Address(trimmed), !ip.isZero else { return nil }
        return ip
    }

    var parsedPPPSecondaryDNSValid: Bool {
        let trimmed = pppSecondaryDNS.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        guard let ip = IPv4Address(trimmed), !ip.isZero else { return false }
        return true
    }

    /// Why the registered accounts cannot be used, or `nil` when each has a password.
    var missingPasswordMessage: String? {
        SharingAccounts.firstMissingPassword(
            [(name: registeredUsername, password: registeredPassword)]
                + additionalUsers.map { (name: $0.username, password: $0.password) }
        ).map { SharingAccounts.missingPasswordMessage(account: $0, service: "the Dial-In Server") }
    }

    var canStart: Bool {
        let trimmedSerial = serialDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let serialOK = !enableSerial || !trimmedSerial.isEmpty
        let tcpOK = !enableTCP || parsedTCPPort != nil
        let hasTransport = enableSerial || enableTCP
        let mode = selectedProtocolMode
        let netOK = (mode == .ppp) || (parsedNetwork != nil)
        let pppOK = (mode == .arap) || (parsedPPPSubnet != nil && parsedPPPPrimaryDNS != nil && parsedPPPSecondaryDNSValid)
        // Missing accounts are reported by `start`, because a dimmed button does not say why.
        return hasTransport && serialOK && tcpOK && netOK && pppOK
    }

    /// Keep the account password in the Keychain (or the encrypted vault on Linux), never in preferences.
    private func persistPassword() {
        guard registeredPassword != storedPassword else { return }
        if GUIKeychain.saveServiceSecret(registeredPassword, for: .dialIn) {
            storedPassword = registeredPassword
        }
    }

    func persistConfig() {
        persistPassword()
        Self.settings.save(self)
    }

    private func loadPersistedConfig() {
        guard Self.settings.load(into: self) else { return }
        registeredPassword = GUIKeychain.loadServiceSecret(.dialIn) ?? ""
        storedPassword = registeredPassword
    }

    // MARK: - Starting and Stopping

    /// Starts the server. The server itself is started by `serve`, which each platform has its own
    /// version of in `Backends/ARAP+Native.swift` and `WASI/Backends/ARAP+WASI.swift`.
    func start(allowEphemeralPort: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        let configuration: ARAPServerConfiguration
        do {
            configuration = try configurationForStart(allowEphemeralPort: allowEphemeralPort)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        if Self.startsAgainAtLaunch && !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()
        isStarting = true
        statusMessage = startingStatus(configuration)
        runner.start { [self] run in
            try await serve(run, configuration: configuration, router: routerProvider?())
        } ended: { [self] error in
            showStopped()
            guard let error else {
                appendLog(event: "Stopped", clientLabel: logLabel, detail: "Dial-In transport closed.")
                return
            }
            errorMessage = error.localizedDescription
            statusMessage = "Could not start the Dial-In Server."
            appendLog(event: "Error", clientLabel: logLabel, detail: error.localizedDescription, isError: true)
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        let wasRunning = isRunning || isStarting
        showStopped()
        if wasRunning {
            appendLog(event: "Stopped", clientLabel: logLabel, detail: "Dial-In Server stopped.")
        }
        runner.stop()
    }

    /// Connects callers with AfterTalk's own router if it runs, else with each other only. Call it when
    /// that router has started, and before it closes its ports.
    @discardableResult
    func followRouter() -> Task<Void, Never> {
        let task = Task { [weak self, previous = routerMove] in
            await previous?.value
            guard let self else { return }
            await moveServer(to: routerProvider?())
        }
        routerMove = task
        return task
    }

    /// The settings to start with. Throws a message for the user when one is missing or wrong.
    private func configurationForStart(allowEphemeralPort: Bool) throws -> ARAPServerConfiguration {
        guard enableSerial || enableTCP else {
            throw StartProblem("Enable a serial port and/or TCP listener before starting.")
        }
        let link = try linkForStart()
        var port: UInt16?
        if enableTCP {
            if let parsed = parsedTCPPort {
                port = parsed
            } else if allowEphemeralPort && tcpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                port = link.ephemeralTCPPort
            } else {
                throw StartProblem("Enter a valid TCP port (1–65535).")
            }
        }
        if selectedProtocolMode != .ppp && parsedNetwork == nil {
            throw StartProblem("Enter a valid AppleTalk network number (1–65279).")
        }

        let user = registeredUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let accounts = (user.isEmpty ? [] : [ARAPUserAccount(username: user, password: registeredPassword)])
            + additionalUsers
        guard allowGuest || !accounts.isEmpty else {
            throw StartProblem(Self.noAccessMessage)
        }
        if let message = missingPasswordMessage {
            throw StartProblem(message)
        }

        return try ARAPServerConfiguration.build(
            protocolMode: selectedProtocolMode,
            serialDevicePath: link.serialDevicePath,
            serialBaudRate: selectedBaudRate,
            serialHardwareFlowControl: hardwareFlowControl,
            tcpBindHost: link.tcpBindHost,
            enableTCP: enableTCP,
            tcpPort: port,
            modemMode: modemModeOverride ?? (physicalModemAnswer ? .physicalModemAnswer : .nullModemEmulator),
            physicalModemInit: physicalModemInit,
            network: parsedNetwork ?? ARAPServerConfiguration.Defaults.network,
            zone: zoneName,
            serverName: computerName(),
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
            pppEnableICMPProxy: pppEnableICMPProxy,
            pppServiceTCPPorts: hostPortsProvider?() ?? []
        )
    }

    /// Called by `serve` when the server is up.
    func showStarted(_ snapshot: ARAPServerSnapshot) {
        isStarting = false
        isRunning = true
        applySnapshot(snapshot)
        appendLog(event: "Started", clientLabel: logLabel, detail: statusMessage)
    }

    private func showStopped() {
        platformRuntime = nil
        isStarting = false
        isRunning = false
        snapshot = .stopped
        selectedClientIndex = -1
        lastClientPhases.removeAll()
        lastClientLabels.removeAll()
        statusMessage = "Dial-In Server is off."
    }

    func clearLog() {
        logEntries.removeAll()
    }

    func appendLog(event: String, clientLabel: String, detail: String, isError: Bool = false) {
        logEntries.insert(
            ARAPActivityLogEntry(event: event, clientLabel: clientLabel, detail: detail, isError: isError),
            at: 0
        )
        if logEntries.count > Self.maxLogEntries {
            logEntries.removeLast(logEntries.count - Self.maxLogEntries)
        }
    }

    func applySnapshot(_ snap: ARAPServerSnapshot) {
        snapshot = snap
        var parts: [String] = []
        if snap.serialActive, let dev = snap.serialDevice {
            parts.append(TashTalkConstants.shortDeviceName(for: dev))
        } else if snap.serialProblem != nil, let dev = snap.serialDevice {
            parts.append("\(TashTalkConstants.shortDeviceName(for: dev)) (not open)")
        }
        if let port = snap.tcpBoundPort {
            parts.append("TCP :\(port)")
        }
        let listeners = parts.isEmpty ? "Ready" : parts.joined(separator: " + ")
        switch snap.protocolMode {
        case .auto:
            let pppPart = snap.pppSubnet.map { ", PPP \($0)" } ?? ""
            statusMessage = "\(listeners), Auto, Net \(snap.network)\(pppPart)"
        case .arap:
            statusMessage = "\(listeners), ARAP, Net \(snap.network), Zone \"\(snap.zone)\""
        case .ppp:
            let pppPart = snap.pppSubnet.map { "\($0)" } ?? ARAPServerConfiguration.Defaults.pppSubnetCIDR
            statusMessage = "\(listeners), PPP, \(pppPart)"
        }
        if Int(selectedClientIndex) >= snap.clients.count {
            selectedClientIndex = snap.clients.isEmpty ? -1 : 0
        }

        // Diff client phases to populate the live Dial-In Activity session log.
        var currentPhases: [String: ARAPSessionPhase] = [:]
        var currentLabels: [String: String] = [:]
        for client in snap.clients {
            currentPhases[client.id] = client.phase
            currentLabels[client.id] = "\(client.userDisplay) (\(client.transportDescription))"
            if lastClientPhases[client.id] != client.phase {
                let proto = client.protocolDisplay
                let detail: String
                switch client.phase {
                case .active:
                    let authSuffix = client.authMethod.map { " (\($0))" } ?? ""
                    detail = "\(proto)\(authSuffix) connected, assigned \(client.addressDisplay)"
                case .mnpNegotiation:
                    let speed = client.connectSpeed.map { "\($0) bps" } ?? "carrier up"
                    detail = "Carrier established (\(speed)), AR2/MNP4 LR handshake"
                case .lcpNegotiation:
                    let speed = client.connectSpeed.map { "\($0) bps" } ?? "carrier up"
                    detail = "Carrier established (\(speed)), PPP LCP negotiation"
                case .ipcpNegotiation:
                    detail = "PPP IPCP negotiating IPv4 & DNS"
                case .detectingProtocol:
                    let speed = client.connectSpeed.map { "\($0) bps" } ?? "carrier up"
                    detail = "Carrier established (\(speed)), auto-detecting ARAP vs PPP"
                default:
                    detail = "\(proto), \(client.phase.rawValue)"
                }
                appendLog(
                    event: client.phase.rawValue,
                    clientLabel: client.transportDescription,
                    detail: "\(client.userDisplay): \(detail)"
                )
            }
        }
        for (oldID, _) in lastClientPhases where currentPhases[oldID] == nil {
            let label = lastClientLabels[oldID] ?? "Session \(oldID.prefix(8))"
            appendLog(event: "Disconnected", clientLabel: label, detail: "Dial-In session closed.")
        }
        lastClientPhases = currentPhases
        lastClientLabels = currentLabels
    }

    // MARK: - Demo Seed for Automated Platinum Screenshot QA

    func seedDemo(active: Bool, serialProblem: String? = nil) {
        setProtocolMode(.auto)
        enableSerial = true
        serialDevicePath = "/dev/cu.usbserial-FT232R"
        useCustomSerialPath = false
        baudRateIndex = ARAPBaudRatePreset.b57600.rawValue
        hardwareFlowControl = true
        physicalModemAnswer = false
        enableTCP = true
        tcpPortText = "2323"
        networkText = "500"
        zoneName = "Dial-In"
        pppSubnetCIDR = "192.168.200.0/24"
        pppPrimaryDNS = "1.1.1.1"
        pppSecondaryDNS = "8.8.8.8"
        allowGuest = true
        registeredUsername = "eric"
        registeredPassword = "secret"
        errorMessage = ""

        if active {
            isRunning = true
            isStarting = false
            let now = Date()
            let clients: [ARAPClientSnapshot] = [
                ARAPClientSnapshot(
                    id: "demo-arap-1",
                    transportDescription: "/dev/cu.usbserial-FT232R",
                    phase: .active,
                    username: "eric",
                    isGuest: false,
                    arapVersion: .v2_0,
                    assignedAddress: AppleTalkAddress(network: 500, node: 2, socket: 0),
                    connectSpeed: 57_600,
                    connectedAt: now.addingTimeInterval(-420),
                    rxPackets: 184,
                    txPackets: 219,
                    rxBytes: 42_180,
                    txBytes: 118_940,
                    dialInProtocol: .arap,
                    assignedIPv4: nil,
                    authMethod: "DES"
                ),
                ARAPClientSnapshot(
                    id: "demo-ppp-2",
                    transportDescription: "tcp://127.0.0.1:51422",
                    phase: .active,
                    username: "Guest",
                    isGuest: true,
                    arapVersion: nil,
                    assignedAddress: nil,
                    connectSpeed: 57_600,
                    connectedAt: now.addingTimeInterval(-95),
                    rxPackets: 312,
                    txPackets: 428,
                    rxBytes: 64_520,
                    txBytes: 389_120,
                    dialInProtocol: .ppp,
                    assignedIPv4: IPv4Address(192, 168, 200, 10),
                    authMethod: "Guest"
                ),
            ]
            snapshot = ARAPServerSnapshot(
                isRunning: true,
                startedAt: now.addingTimeInterval(-600),
                protocolMode: .auto,
                serialDevice: "/dev/cu.usbserial-FT232R",
                serialActive: serialProblem == nil,
                tcpBoundAddress: "\(tcpBindHost):2323",
                tcpBoundPort: 2323,
                network: 500,
                zone: "Dial-In",
                pppSubnet: IPv4Subnet(cidr: "192.168.200.0/24"),
                pppGatewayIP: IPv4Address(192, 168, 200, 1),
                pppPrimaryDNS: IPv4Address(1, 1, 1, 1),
                pppSecondaryDNS: IPv4Address(8, 8, 8, 8),
                clients: serialProblem == nil ? clients : [],
                totalSessionsServed: 2,
                serialProblem: serialProblem
            )
            statusMessage = "cu.usbserial-FT232R\(serialProblem == nil ? "" : " (not open)") + TCP :2323, Auto, Net 500, PPP 192.168.200.0/24"
            selectedClientIndex = 0
            logEntries = [
                ARAPActivityLogEntry(
                    timestamp: now.addingTimeInterval(-95),
                    event: "Connected",
                    clientLabel: "tcp://127.0.0.1:51422",
                    detail: "Guest: PPP (Guest) connected, assigned 192.168.200.10 (DNS 1.1.1.1)"
                ),
                ARAPActivityLogEntry(
                    timestamp: now.addingTimeInterval(-96),
                    event: "LCP Handshake",
                    clientLabel: "tcp://127.0.0.1:51422",
                    detail: "Auto-detected PPP (0x7E) after ATDT (57,600 bps), LCP & IPCP open"
                ),
                ARAPActivityLogEntry(
                    timestamp: now.addingTimeInterval(-420),
                    event: "Connected",
                    clientLabel: "/dev/cu.usbserial-FT232R",
                    detail: "eric: ARAP 2.0 (DES) connected, assigned 500.2 (Zone \"Dial-In\")"
                ),
                ARAPActivityLogEntry(
                    timestamp: now.addingTimeInterval(-421),
                    event: "MNP4 Handshake",
                    clientLabel: "/dev/cu.usbserial-FT232R",
                    detail: "Auto-detected ARAP AR2 (57,600 bps), MNP4 LR k=8 N401=256"
                ),
                ARAPActivityLogEntry(
                    timestamp: now.addingTimeInterval(-600),
                    event: "Started",
                    clientLabel: "Server",
                    detail: "cu.usbserial-FT232R + TCP :2323, Auto, Net 500, PPP 192.168.200.0/24"
                ),
            ]
        } else {
            isRunning = false
            isStarting = false
            snapshot = .stopped
            statusMessage = "Dial-In Server is off."
            selectedClientIndex = -1
            logEntries = []
        }
    }

    func clearDemo() {
        isRunning = false
        isStarting = false
        snapshot = .stopped
        statusMessage = "Dial-In Server is off."
        selectedClientIndex = -1
        logEntries = []
        errorMessage = ""
        useCustomSerialPath = false
    }
}
