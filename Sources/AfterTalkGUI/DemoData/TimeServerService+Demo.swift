// TimeServerService+Demo.swift
// AfterTalkGUI
//
// Made-up time requests for screenshots.

import Foundation
import AppleTalkCore
import TimeServer

extension TimeServerService {
    /// Seed deterministic demo state for visual QA screenshots.
    func seedDemo(interfaces: [String]) {
        let now = Date()
        enableTimeLord = true
        timeZoneModeIndex = 0
        enableSNTP = true
        sntpPortText = "123"
        isStarting = false
        isRunning = true
        timeLordRunning = true
        timeLordNetworks = interfaces.enumerated().map { index, interface in
            AppleTalkServedNetwork(
                interface: interface, address: AppleTalkAddress(network: 65280, node: UInt8(index + 1), socket: 204)
            )
        }
        timeLordWarning = ""
        sntpRunning = true
        sntpBoundPort = 123
        sntpWarning = ""
        errorMessage = ""
        timeLordRequests = 8
        sntpRequests = 6
        updateStatusSummary()
        recentSyncs = [
            UnifiedTimeSyncRow(
                id: "demo-1",
                protocolLabel: "SNTP",
                clientLabel: "192.168.199.10:123",
                detailLabel: "NTPv3, UDP",
                timestamp: now.addingTimeInterval(-8)
            ),
            UnifiedTimeSyncRow(
                id: "demo-2",
                protocolLabel: "TimeLord",
                clientLabel: "Quadra 800 (65280.42.250)",
                detailLabel: "ATP, at boot",
                timestamp: now.addingTimeInterval(-45)
            ),
            UnifiedTimeSyncRow(
                id: "demo-3",
                protocolLabel: "TimeLord",
                clientLabel: "Macintosh SE/30 (65280.19.248)",
                detailLabel: "ATP, in chooser",
                timestamp: now.addingTimeInterval(-210)
            ),
            UnifiedTimeSyncRow(
                id: "demo-4",
                protocolLabel: "SNTP",
                clientLabel: "192.168.1.84:123",
                detailLabel: "NTPv4, UDP",
                timestamp: now.addingTimeInterval(-620)
            ),
        ]
    }

    func clearDemo() {
        isRunning = false
        isStarting = false
        timeLordRunning = false
        timeLordNetworks = []
        timeLordWarning = ""
        sntpRunning = false
        sntpBoundPort = nil
        sntpWarning = ""
        errorMessage = ""
        timeLordRequests = 0
        sntpRequests = 0
        recentSyncs = []
        statusMessage = "Time Server is off."
    }
}
