// MacIPGatewayService+Demo.swift
// AfterTalkGUI
//
// Made-up MacIP leases and counters for screenshots.

import Foundation
import AppleTalkCore
import MacIPGateway

extension MacIPGatewayService {
    /// Seed deterministic demo leases and counters for visual QA screenshots.
    func seedDemo(interfaces: [String]) {
        let now = Date()
        gatewayName = computerName()
        subnetCIDR = "192.168.199.0/24"
        dnsServer = ""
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
