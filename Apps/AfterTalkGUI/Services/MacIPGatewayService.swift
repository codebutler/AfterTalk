// MacIPGatewayService.swift
// AfterTalkGUI
//
// In-app MacIP Gateway service advertising IPGATEWAY over AppleTalk and bridging
// DDP type 22 IPv4 traffic from Classic Macs through the zero-root userspace NAT.

import Foundation
import AppleTalkCore
import AFPProtocol
import MacIPGateway
import SwiftImGui

private struct PersistedMacIPConfig: Codable {
    var gatewayName: String
    var selectedInterface: String
    var subnetCIDR: String
    var dnsServer: String
}

@MainActor
final class MacIPGatewayService {
    private static let defaultsKey = "AfterTalkGUI.MacIPGatewayConfig.v1"

    @State var gatewayName: String = "AfterTalk MacIP"
    @State var selectedInterface: String = ""
    @State var subnetCIDR: String = "192.168.199.0/24"
    @State var dnsServer: String = ""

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

    private var gateway: MacIPGateway?
    private var gatewayTask: Task<Void, Never>?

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
            dnsServer: dnsServer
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
    }

    func start(availableInterfaces: [String], useXPC: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        guard let subnet = parsedSubnet else {
            errorMessage = "Enter a valid CIDR subnet such as 192.168.199.0/24."
            return
        }
        guard let dns = parsedDNS else {
            errorMessage = "Enter a valid IPv4 DNS server address."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
        } else if let first = validInterfaces.first {
            interfaceName = first
            selectedInterface = first
        } else {
            errorMessage = "No active network interface is available."
            return
        }

        let cleanName = gatewayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = cleanName.isEmpty ? "AfterTalk MacIP" : cleanName
        persistConfig()

        let config = MacIPGatewayConfiguration(
            gatewayName: effectiveName,
            subnet: subnet,
            dnsServer: dns
        )
        let ifaceLabel = NetworkInterfaceDisplay.shortLabel(for: interfaceName)
        isStarting = true
        gatewayIPDisplay = config.gatewayIP.description
        statusMessage = "Starting \"\(effectiveName)\" on \(ifaceLabel)..."

        let io: AppleTalkDatagramIO
        let lowerIface = interfaceName.lowercased()
        if TashTalkConstants.isTashTalkInterface(interfaceName) {
            guard let devPath = TashTalkConstants.parseSpec(interfaceName) else {
                isStarting = false
                errorMessage = "Invalid TashTalk serial device: \(interfaceName)"
                return
            }
            io = TashTalkService(devicePath: devPath, isServerNode: true)
        } else if lowerIface.hasPrefix(LToUDPConstants.interfacePrefix) {
            let spec = LToUDPConstants.parseSpec(interfaceName)
            io = LToUDPService(
                group: spec?.group ?? LToUDPConstants.defaultMulticastGroup,
                port: spec?.port ?? LToUDPConstants.defaultPort,
                isServerNode: true
            )
        } else if lowerIface.hasPrefix(AURPConstants.interfacePrefix) {
            guard let spec = AURPConstants.parseSpec(interfaceName) else {
                isStarting = false
                errorMessage = "Invalid AURP peer address: \(interfaceName)"
                return
            }
            io = AURPTunnelService(
                peerHost: spec.peerHost,
                peerPort: spec.peerPort,
                localPort: spec.localPort
            )
        } else {
            #if os(macOS)
            io = useXPC
                ? XPCDDPDatagramIO(socket: config.socket)
                : LocalAppleTalkService()
            #else
            io = LocalAppleTalkService()
            #endif
        }

        gatewayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let gw = MacIPGateway(
                io: io,
                interface: interfaceName,
                ownsIO: true,
                configuration: config
            )
            self.gateway = gw
            do {
                let bound = try await gw.start()
                self.isStarting = false
                self.isRunning = true
                self.boundInterface = interfaceName
                self.boundAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                self.gatewayIPDisplay = config.gatewayIP.description
                self.statusMessage = "Active on \(ifaceLabel) · \(self.boundAddress)"

                while !Task.isCancelled && self.isRunning {
                    let snap = await gw.snapshot()
                    self.applySnapshot(snap)
                    try? await Task.sleep(for: .milliseconds(500))
                }
            } catch is CancellationError {
                // Normal stop
            } catch {
                self.errorMessage = PlatinumForm.friendlyError(error)
            }

            await gw.stop()
            self.gateway = nil
            self.isStarting = false
            self.isRunning = false
            self.boundInterface = ""
            self.boundAddress = ""
            self.leases = []
            self.activeTCPConnections = 0
            self.activeUDPFlows = 0
            self.totalPacketsRx = 0
            self.totalPacketsTx = 0
            self.totalBytesRx = 0
            self.totalBytesTx = 0
            if self.errorMessage.isEmpty {
                self.statusMessage = "MacIP Gateway is off."
            } else {
                self.statusMessage = "MacIP Gateway stopped."
            }
        }
    }

    func stop() {
        guard isRunning || isStarting || gateway != nil else {
            statusMessage = "MacIP Gateway is off."
            return
        }
        statusMessage = "Stopping MacIP Gateway..."
        isRunning = false
        isStarting = false
        gatewayTask?.cancel()
        gatewayTask = nil
        if let active = gateway {
            gateway = nil
            Task { await active.stop() }
        }
        leases = []
        activeTCPConnections = 0
        activeUDPFlows = 0
    }

    private func applySnapshot(_ snap: MacIPGatewaySnapshot) {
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
        statusMessage = "Active on \(NetworkInterfaceDisplay.shortLabel(for: interface)) · 65280.1.72"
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
