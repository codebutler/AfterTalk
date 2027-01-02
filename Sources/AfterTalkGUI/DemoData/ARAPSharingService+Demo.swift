// ARAPSharingService+Demo.swift
// AfterTalkGUI
//
// Made-up dial-in callers for screenshots.

import Foundation
import AppleTalkCore
import ARAPServer
import MacIPGateway

extension ARAPSharingService {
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
