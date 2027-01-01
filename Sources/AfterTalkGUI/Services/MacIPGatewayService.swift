// MacIPGatewayService.swift
// AfterTalkGUI
//
// In-app MacIP Gateway service advertising IPGATEWAY over AppleTalk and bridging
// DDP type 22 IPv4 traffic from Classic Macs through the zero-root userspace NAT.

import Foundation
import AFPSession
import AppleTalkCore
import AFPProtocol
import MacIPGateway
import Shared
import SwiftImGui

@MainActor
final class MacIPGatewayService {
    static let settings = StoredSettings<MacIPGatewayService>(
        key: "AfterTalkGUI.MacIPGatewayConfig.v1",
        fields: [
            .value("subnetCIDR", \.subnetCIDR),
            .value("dnsServer", \.dnsServer),
            .value("connectsDirectly", \.connectsDirectly),
            .value("directRange", \.directRange),
            .value("autoStart", \.autoStart),
        ]
    )

    private let runner = ServiceRunner()

    /// The name to start with, from Settings > Network.
    var computerName: () -> String = { ComputerName.system }
    /// The name that the gateway was last started with.
    @State var gatewayName: String = ""
    @State var subnetCIDR: String = MacIPGatewayConfiguration.Defaults.subnetCIDR
    @State var dnsServer: String = ""
    /// Macs get addresses of the local network, instead of sharing this computer's.
    @State var connectsDirectly: Bool = false
    /// Addresses of the local network for the Macs, such as `192.168.1.200-192.168.1.220`. Empty: from its
    /// DHCP server.
    @State var directRange: String = ""
    @State var autoStart: Bool = false

    /// Ports of AfterTalk's own services, reachable at the gateway address besides the standard ones.
    var hostPortsProvider: (() -> [UInt16])?
    /// Whether the privileged helper opens an interface, for a direct connection to the network.
    var usesHelper: ((String) -> Bool)?

    /// Non-UI advanced options wired to `MacIPGatewayConfiguration.build` for MCP parity.
    var zone: String = MacIPGatewayConfiguration.Defaults.zone
    var socket: UInt8 = MacIPGatewayConfiguration.Defaults.socket
    var gatewayIPOverride: String = ""
    var poolStart: String = ""
    var poolEnd: String = ""
    var secondaryDNSServer: String = ""
    var mtu: Int = MacIPGatewayConfiguration.Defaults.mtu
    var leaseDuration: TimeInterval = MacIPGatewayConfiguration.Defaults.leaseDuration
    var enableICMPProxy: Bool = MacIPGatewayConfiguration.Defaults.enableICMPProxy

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "MacIP Gateway is off."
    @State var errorMessage: String = ""
    @State var networks: [AppleTalkServedNetwork] = []
    /// Why the gateway does not run on some networks.
    @State var networkWarning: String = ""
    @State var gatewayIPDisplay: String = "192.168.199.1"

    @State var leases: [MacIPLease] = []
    @State var activeTCPConnections: Int = 0
    @State var activeUDPFlows: Int = 0
    @State var totalPacketsRx: UInt64 = 0
    @State var totalPacketsTx: UInt64 = 0
    @State var totalBytesRx: UInt64 = 0
    @State var totalBytesTx: UInt64 = 0


    init() {
        self.dnsServer = SystemDNSResolver.defaultDNSServer().description
        loadPersistedConfig()
        #if !os(WASI) // The web demo fills an empty field with its own DNS server.
        if self.dnsServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.dnsServer = SystemDNSResolver.defaultDNSServer().description
        }
        #endif
        if let sub = parsedSubnet {
            self.gatewayIPDisplay = sub.defaultGateway.description
        }
    }

    var parsedSubnet: IPv4Subnet? {
        IPv4Subnet(cidr: subnetCIDR)
    }

    var parsedDNS: IPv4Address? {
        IPv4Address(dnsServer)
    }

    /// The state of the running gateways.
    private(set) var liveSnapshot: (@Sendable () async -> MacIPGatewaySnapshot)?

    var activeConnections: Int {
        activeTCPConnections + activeUDPFlows
    }

    /// Read-only live snapshot of the MacIP Gateway (or `.stopped` when inactive).
    var snapshot: MacIPGatewaySnapshot {
        guard isRunning else { return .stopped }
        let subnet = parsedSubnet ?? .defaultMacIP
        let gwIP = IPv4Address(gatewayIPDisplay) ?? subnet.defaultGateway
        let dns = parsedDNS ?? IPv4Address(1, 1, 1, 1)
        return MacIPGatewaySnapshot(
            isRunning: true,
            gatewayName: gatewayName,
            networks: networks,
            subnet: subnet,
            gatewayIP: gwIP,
            dnsServer: dns,
            leases: leases,
            activeTCPConnections: activeTCPConnections,
            activeUDPFlows: activeUDPFlows,
            totalPacketsRx: totalPacketsRx,
            totalPacketsTx: totalPacketsTx,
            totalBytesRx: totalBytesRx,
            totalBytesTx: totalBytesTx,
            startedAt: nil
        )
    }

    /// Whether the settings can be used.
    var canStart: Bool {
        guard connectsDirectly else { return parsedSubnet != nil && parsedDNS != nil }
        do {
            _ = try MacIPDirectSettings.bounds(ofRange: directRange)
            return true
        } catch {
            return false
        }
    }

    func persistConfig() {
        Self.settings.save(self)
        if let sub = parsedSubnet {
            gatewayIPDisplay = sub.defaultGateway.description
        }
    }

    private func loadPersistedConfig() {
        Self.settings.load(into: self)
    }

    // `start` lives in `Backends/MacIP+Native.swift` and `WASI/Backends/MacIP+WASI.swift`.

    /// Runs a gateway until the service is stopped.
    ///
    /// - Parameter serve: Starts the gateway, calls `showStarted`
    ///   and returns when the run is over.
    func run(
        gatewayIP: IPv4Address?,
        startingStatus: String,
        serve: @escaping @MainActor (ServiceRunner.Run) async throws -> Void
    ) {
        isStarting = true
        if let gatewayIP { gatewayIPDisplay = gatewayIP.description }
        statusMessage = startingStatus
        runner.start(serve) { [self] error in
            showStopped()
            if let error {
                errorMessage = PlatinumForm.friendlyError(error)
            }
            statusMessage = errorMessage.isEmpty ? "MacIP Gateway is off." : "MacIP Gateway stopped."
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        statusMessage = runner.isActive ? "Stopping MacIP Gateway..." : "MacIP Gateway is off."
        showStopped()
        runner.stop { [self] in statusMessage = "MacIP Gateway is off." }
    }

    func showStarted(
        gatewayIP: IPv4Address,
        snapshot: @escaping @Sendable () async -> MacIPGatewaySnapshot
    ) {
        liveSnapshot = snapshot
        isStarting = false
        isRunning = true
        gatewayIPDisplay = gatewayIP.description
        statusMessage = "MacIP Gateway is on."
    }

    private func showStopped() {
        liveSnapshot = nil
        isStarting = false
        isRunning = false
        networks = []
        networkWarning = ""
        leases = []
        activeTCPConnections = 0
        activeUDPFlows = 0
        totalPacketsRx = 0
        totalPacketsTx = 0
        totalBytesRx = 0
        totalBytesTx = 0
    }

    func applySnapshot(_ snap: MacIPGatewaySnapshot) {
        networks = snap.networks
        networkWarning = snap.problem ?? NetworkInterfaceDisplay.problems(of: networks)
        gatewayIPDisplay = snap.gatewayIP.description
        statusMessage = NetworkInterfaceDisplay.status(of: networks)
        leases = snap.leases
        activeTCPConnections = snap.activeTCPConnections
        activeUDPFlows = snap.activeUDPFlows
        totalPacketsRx = snap.totalPacketsRx
        totalPacketsTx = snap.totalPacketsTx
        totalBytesRx = snap.totalBytesRx
        totalBytesTx = snap.totalBytesTx
    }

    /// Seed deterministic demo leases and counters for visual QA screenshots.
    func seedDemo(interfaces: [String]) {
        let now = Date()
        gatewayName = computerName()
        subnetCIDR = "192.168.199.0/24"
        dnsServer = "1.1.1.1"
        isStarting = false
        isRunning = true
        networks = interfaces.enumerated().map { index, interface in
            AppleTalkServedNetwork(
                interface: interface, address: AppleTalkAddress(network: 65280, node: UInt8(index + 1), socket: 72)
            )
        }
        gatewayIPDisplay = "192.168.199.1"
        errorMessage = ""
        statusMessage = NetworkInterfaceDisplay.status(of: networks)
        leases = [
            MacIPLease(
                ipAddress: IPv4Address(192, 168, 199, 10),
                appleTalkAddress: AppleTalkAddress(network: 65280, node: 42, socket: 72),
                kind: .dynamic,
                assignedAt: now.addingTimeInterval(-2400),
                lastSeen: now.addingTimeInterval(-3),
                expiresAt: now.addingTimeInterval(3597),
                bytesTx: 418_240,
                bytesRx: 64_120,
                packetsTx: 892,
                packetsRx: 314
            ),
            MacIPLease(
                ipAddress: IPv4Address(192, 168, 199, 11),
                appleTalkAddress: AppleTalkAddress(network: 65280, node: 88, socket: 72),
                kind: .dynamic,
                assignedAt: now.addingTimeInterval(-910),
                lastSeen: now.addingTimeInterval(-12),
                expiresAt: now.addingTimeInterval(3588),
                bytesTx: 96_512,
                bytesRx: 18_432,
                packetsTx: 215,
                packetsRx: 98
            ),
            MacIPLease(
                ipAddress: IPv4Address(192, 168, 199, 50),
                appleTalkAddress: AppleTalkAddress(network: 65280, node: 142, socket: 72),
                kind: .static,
                assignedAt: now.addingTimeInterval(-5400),
                lastSeen: now.addingTimeInterval(-1),
                expiresAt: nil,
                bytesTx: 1_248_768,
                bytesRx: 214_528,
                packetsTx: 2_614,
                packetsRx: 1_105
            ),
        ]
        activeTCPConnections = 4
        activeUDPFlows = 2
        totalPacketsRx = 1_517
        totalPacketsTx = 3_721
        totalBytesRx = 297_080
        totalBytesTx = 1_763_520
    }

    func clearDemo() {
        isRunning = false
        isStarting = false
        networks = []
        networkWarning = ""
        leases = []
        activeTCPConnections = 0
        activeUDPFlows = 0
        totalPacketsRx = 0
        totalPacketsTx = 0
        totalBytesRx = 0
        totalBytesTx = 0
        statusMessage = "MacIP Gateway is off."
    }
}
