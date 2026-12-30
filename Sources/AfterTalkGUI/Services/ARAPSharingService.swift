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

private struct PersistedARAPConfig: Codable {
    var protocolModeRaw: String?
    var enableSerial: Bool
    var serialDevicePath: String
    var baudRateIndex: Int32
    var hardwareFlowControl: Bool
    var physicalModemAnswer: Bool
    var enableTCP: Bool
    var tcpPortText: String
    /// Missing in settings from older versions, which always listened on every interface.
    var tcpBindHost: String?
    var serverName: String
    var networkText: String
    var zoneName: String
    var pppSubnetCIDR: String?
    var pppPrimaryDNS: String?
    var pppSecondaryDNS: String?
    var allowGuest: Bool
    var registeredUsername: String
    var autoStart: Bool?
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
    static let defaultsKey = "AfterTalkGUI.ARAPConfig.v1"
    var runToken: UInt64 = 0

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

    @State var serverName: String = ARAPServerConfiguration.Defaults.serverName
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

    /// Non-UI advanced options wired to `ARAPServerConfiguration.build` for MCP parity.
    var physicalModemInit: String = ARAPServerConfiguration.Defaults.physicalModemInit
    var banner: String = ARAPServerConfiguration.Defaults.banner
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
    var platformRuntime: AnyObject?
    var serviceTask: Task<Void, Never>?
    var lastClientPhases: [String: ARAPSessionPhase] = [:]
    var lastClientLabels: [String: String] = [:]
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
    static let noAccessMessage = "Enter a username and password, or allow guests, before starting the Dial-In Server."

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
        let cfg = PersistedARAPConfig(
            protocolModeRaw: selectedProtocolMode.rawValue,
            enableSerial: enableSerial,
            serialDevicePath: serialDevicePath,
            baudRateIndex: baudRateIndex,
            hardwareFlowControl: hardwareFlowControl,
            physicalModemAnswer: physicalModemAnswer,
            enableTCP: enableTCP,
            tcpPortText: tcpPortText,
            tcpBindHost: tcpBindHost,
            serverName: serverName,
            networkText: networkText,
            zoneName: zoneName,
            pppSubnetCIDR: pppSubnetCIDR,
            pppPrimaryDNS: pppPrimaryDNS,
            pppSecondaryDNS: pppSecondaryDNS,
            allowGuest: allowGuest,
            registeredUsername: registeredUsername,
            autoStart: autoStart
        )
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private func loadPersistedConfig() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let cfg = try? JSONDecoder().decode(PersistedARAPConfig.self, from: data) else {
            return
        }
        registeredPassword = GUIKeychain.loadServiceSecret(.dialIn) ?? ""
        storedPassword = registeredPassword
        if let raw = cfg.protocolModeRaw, let mode = DialInProtocolMode.parse(raw) {
            setProtocolMode(mode)
        }
        enableSerial = cfg.enableSerial
        serialDevicePath = cfg.serialDevicePath
        baudRateIndex = cfg.baudRateIndex
        hardwareFlowControl = cfg.hardwareFlowControl
        physicalModemAnswer = cfg.physicalModemAnswer
        enableTCP = cfg.enableTCP
        tcpPortText = cfg.tcpPortText
        tcpBindHost = cfg.tcpBindHost ?? Self.anyInterfaceHost
        serverName = cfg.serverName
        networkText = cfg.networkText
        zoneName = cfg.zoneName
        if let sub = cfg.pppSubnetCIDR, !sub.isEmpty { pppSubnetCIDR = sub }
        if let dns = cfg.pppPrimaryDNS, !dns.isEmpty { pppPrimaryDNS = dns }
        if let sec = cfg.pppSecondaryDNS { pppSecondaryDNS = sec }
        allowGuest = cfg.allowGuest
        registeredUsername = cfg.registeredUsername
        autoStart = cfg.autoStart ?? false
    }

    // Platform lifecycle lives in `DesktopServiceBackends+Native.swift` and `WASI/DesktopServiceBackends+WASI.swift`.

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
            appendLog(event: "Disconnected", clientLabel: label, detail: "Dial-in session closed.")
        }
        lastClientPhases = currentPhases
        lastClientLabels = currentLabels
    }

    // MARK: - Demo Seed for Automated Platinum Screenshot QA

    func seedDemo(active: Bool) {
        setProtocolMode(.auto)
        enableSerial = true
        serialDevicePath = "/dev/cu.usbserial-FT232R"
        useCustomSerialPath = false
        baudRateIndex = ARAPBaudRatePreset.b57600.rawValue
        hardwareFlowControl = true
        physicalModemAnswer = false
        enableTCP = true
        tcpPortText = "2323"
        serverName = "AfterTalk Dial-In"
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
                serialActive: true,
                tcpBoundAddress: "\(tcpBindHost):2323",
                tcpBoundPort: 2323,
                network: 500,
                zone: "Dial-In",
                pppSubnet: IPv4Subnet(cidr: "192.168.200.0/24"),
                pppGatewayIP: IPv4Address(192, 168, 200, 1),
                pppPrimaryDNS: IPv4Address(1, 1, 1, 1),
                pppSecondaryDNS: IPv4Address(8, 8, 8, 8),
                clients: clients,
                totalSessionsServed: 2
            )
            statusMessage = "cu.usbserial-FT232R + TCP :2323, Auto, Net 500, PPP 192.168.200.0/24"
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
