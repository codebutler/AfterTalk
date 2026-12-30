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

private struct PersistedMacIPConfig: Codable {
    var gatewayName: String
    var selectedInterface: String
    var subnetCIDR: String
    var dnsServer: String
    var autoStart: Bool?
}

@MainActor
final class MacIPGatewayService {
    private static let defaultsKey = "AfterTalkGUI.MacIPGatewayConfig.v1"
    var runToken: UInt64 = 0
    var pendingStopTask: Task<Void, Never>?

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

    var platformRuntime: AnyObject?
    var gatewayTask: Task<Void, Never>?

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
        let cfg = PersistedMacIPConfig(
            gatewayName: gatewayName,
            selectedInterface: selectedInterface,
            subnetCIDR: subnetCIDR,
            dnsServer: dnsServer,
            autoStart: autoStart
        )
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        if let sub = parsedSubnet {
            gatewayIPDisplay = sub.defaultGateway.description
        }
    }

    private func loadPersistedConfig() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let cfg = try? JSONDecoder().decode(PersistedMacIPConfig.self, from: data) else {
            return
        }
        gatewayName = cfg.gatewayName
        selectedInterface = cfg.selectedInterface
        subnetCIDR = cfg.subnetCIDR
        dnsServer = cfg.dnsServer
        autoStart = cfg.autoStart ?? false
    }

    // Platform lifecycle lives in `DesktopServiceBackends+Native.swift` and `WASI/DesktopServiceBackends+WASI.swift`.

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
