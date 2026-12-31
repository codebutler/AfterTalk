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
            .value("gatewayName", \.gatewayName),
            .value("selectedInterface", \.selectedInterface),
            .value("subnetCIDR", \.subnetCIDR),
            .value("dnsServer", \.dnsServer),
            .value("autoStart", \.autoStart),
        ]
    )

    private let runner = ServiceRunner()

    @State var gatewayName: String = MacIPGatewayConfiguration.Defaults.gatewayName
    @State var selectedInterface: String = ""
    @State var subnetCIDR: String = MacIPGatewayConfiguration.Defaults.subnetCIDR
    @State var dnsServer: String = ""
    @State var autoStart: Bool = false

    /// Ports of AfterTalk's own services, reachable at the gateway address besides the standard ones.
    var hostPortsProvider: (() -> [UInt16])?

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
    @State var boundInterface: String = ""
    @State var boundAddress: String = ""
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
        if self.dnsServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.dnsServer = SystemDNSResolver.defaultDNSServer().description
        }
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

    /// The gateway while it runs.
    private(set) var gateway: MacIPGateway?

    var activeConnections: Int {
        activeTCPConnections + activeUDPFlows
    }

    /// Read-only live snapshot of the MacIP Gateway (or `.stopped` when inactive).
    var snapshot: MacIPGatewaySnapshot {
        guard isRunning else { return .stopped }
        let parsedAddr = try? PlatinumForm.parseAppleTalkAddress(boundAddress)
        let subnet = parsedSubnet ?? .defaultMacIP
        let gwIP = IPv4Address(gatewayIPDisplay) ?? subnet.defaultGateway
        let dns = parsedDNS ?? IPv4Address(1, 1, 1, 1)
        return MacIPGatewaySnapshot(
            isRunning: true,
            gatewayName: gatewayName,
            interface: boundInterface.isEmpty ? selectedInterface : boundInterface,
            boundAddress: parsedAddr,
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
        gatewayIP: IPv4Address,
        startingStatus: String,
        serve: @escaping @MainActor (ServiceRunner.Run) async throws -> Void
    ) {
        isStarting = true
        gatewayIPDisplay = gatewayIP.description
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
        _ gateway: MacIPGateway,
        address: AppleTalkAddress,
        gatewayIP: IPv4Address,
        interface: String,
        status: String
    ) {
        self.gateway = gateway
        isStarting = false
        isRunning = true
        boundInterface = interface
        boundAddress = "\(address.network).\(address.node).\(address.socket)"
        gatewayIPDisplay = gatewayIP.description
        statusMessage = status
    }

    private func showStopped() {
        gateway = nil
        isStarting = false
        isRunning = false
        boundInterface = ""
        boundAddress = ""
        leases = []
        activeTCPConnections = 0
        activeUDPFlows = 0
        totalPacketsRx = 0
        totalPacketsTx = 0
        totalBytesRx = 0
        totalBytesTx = 0
    }

    func applySnapshot(_ snap: MacIPGatewaySnapshot) {
        leases = snap.leases
        activeTCPConnections = snap.activeTCPConnections
        activeUDPFlows = snap.activeUDPFlows
        totalPacketsRx = snap.totalPacketsRx
        totalPacketsTx = snap.totalPacketsTx
        totalBytesRx = snap.totalBytesRx
        totalBytesTx = snap.totalBytesTx
    }

    /// Seed deterministic demo leases and counters for visual QA screenshots.
    func seedDemo(interface: String) {
        let now = Date()
        gatewayName = "AfterTalk MacIP"
        selectedInterface = interface
        subnetCIDR = "192.168.199.0/24"
        dnsServer = "1.1.1.1"
        isStarting = false
        isRunning = true
        boundInterface = interface
        boundAddress = "65280.1.72"
        gatewayIPDisplay = "192.168.199.1"
        errorMessage = ""
        statusMessage = "Active on \(NetworkInterfaceDisplay.shortLabel(for: interface)), 65280.1.72"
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
        boundInterface = ""
        boundAddress = ""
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
