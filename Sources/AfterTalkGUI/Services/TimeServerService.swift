// TimeServerService.swift
// AfterTalkGUI
//
// Unified in-app Network Time Server service managing:
// - TimeLord over AppleTalk ATP (`<name>:TimeLord@*`) for System 6–8.1 / Apple IIgs
// - Local RFC 4330 SNTP/NTP responder (UDP port 123, configurable) for Mac OS 8.5–9

import Foundation
import AFPSession
import AppleTalkCore
import AFPProtocol
import Shared
import TimeServer
import SwiftImGui

private struct PersistedTimeServerConfig: Codable {
    var enableTimeLord: Bool
    var serverName: String
    var selectedInterface: String
    var timeZoneModeRaw: String
    var enableSNTP: Bool
    var sntpPortText: String
    var autoStart: Bool?
}

struct UnifiedTimeSyncRow: Sendable, Equatable, Identifiable {
    let id: String
    let protocolLabel: String
    let clientLabel: String
    let detailLabel: String
    let timestamp: Date
}

@MainActor
final class TimeServerService {
    private static let defaultsKey = "AfterTalkGUI.TimeServerConfig.v1"
    var runToken: UInt64 = 0
    var pendingStopTask: Task<Void, Never>?

    @State var enableTimeLord: Bool = TimeServerServiceConfiguration.Defaults.enableTimeLord
    @State var serverName: String = TimeLordServerConfiguration.defaultServerName()
    @State var selectedInterface: String = ""
    // 0 = GMT / UTC, 1 = Local Time (default matches TimeServerServiceConfiguration.Defaults.timeZoneMode = .local)
    @State var timeZoneModeIndex: Int32 = TimeServerServiceConfiguration.Defaults.timeZoneMode == .local ? 1 : 0

    @State var enableSNTP: Bool = TimeServerServiceConfiguration.Defaults.enableSNTP
    @State var sntpPortText: String = "\(TimeServerServiceConfiguration.Defaults.sntpPort)"
    @State var autoStart: Bool = false

    /// Non-UI advanced options wired to `TimeServerServiceConfiguration` for MCP parity.
    var zone: String = TimeServerServiceConfiguration.Defaults.zone
    var sntpHost: String = TimeServerServiceConfiguration.Defaults.sntpHost
    var timeLordSocket: UInt8? = nil
    var sntpStratum: UInt8 = TimeServerServiceConfiguration.Defaults.sntpStratum

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "Network Time Server is off."
    @State var errorMessage: String = ""

    @State var timeLordRunning: Bool = false
    @State var timeLordAddress: String = ""
    @State var timeLordInterface: String = ""
    @State var timeLordWarning: String = ""
    @State var timeLordRequests: UInt64 = 0

    @State var sntpRunning: Bool = false
    @State var sntpBoundPort: UInt16? = nil
    @State var sntpWarning: String = ""
    @State var sntpRequests: UInt64 = 0

    @State var recentSyncs: [UnifiedTimeSyncRow] = []
    @State var activityFilterIndex: Int32 = 0 // 0 = All, 1 = TimeLord, 2 = SNTP

    var platformRuntime: AnyObject?
    var timeLordServer: TimeLordServer?
    var serviceTask: Task<Void, Never>?

    init() {
        loadPersistedConfig()
    }

    var timeZoneMode: TimeLordTimeZoneMode {
        timeZoneModeIndex == 1 ? .local : .gmt
    }

    var parsedSNTPPort: UInt16? {
        let trimmed = sntpPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(trimmed), port > 0 else { return nil }
        return port
    }

    var totalRequests: UInt64 {
        timeLordRequests &+ sntpRequests
    }

    func persistConfig() {
        let cfg = PersistedTimeServerConfig(
            enableTimeLord: enableTimeLord,
            serverName: serverName,
            selectedInterface: selectedInterface,
            timeZoneModeRaw: timeZoneMode.rawValue,
            enableSNTP: enableSNTP,
            sntpPortText: sntpPortText,
            autoStart: autoStart
        )
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private func loadPersistedConfig() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let cfg = try? JSONDecoder().decode(PersistedTimeServerConfig.self, from: data) else {
            return
        }
        enableTimeLord = cfg.enableTimeLord
        serverName = cfg.serverName
        selectedInterface = cfg.selectedInterface
        timeZoneModeIndex = (cfg.timeZoneModeRaw == TimeLordTimeZoneMode.local.rawValue) ? 1 : 0
        enableSNTP = cfg.enableSNTP
        sntpPortText = cfg.sntpPortText
        autoStart = cfg.autoStart ?? false
    }

    // Platform lifecycle lives in `DesktopServiceBackends+Native.swift` and `WASI/DesktopServiceBackends+WASI.swift`.

    func clearActivityLog() {
        recentSyncs = []
    }

    func updateStatusSummary() {
        var parts: [String] = []
        if timeLordRunning {
            parts.append("TimeLord \(timeLordAddress)")
        }
        if sntpRunning, let port = sntpBoundPort {
            parts.append("SNTP :\(port)")
        }
        if parts.isEmpty {
            statusMessage = "Network Time Server is off."
        } else {
            statusMessage = parts.joined(separator: ", ")
        }
    }


    /// Seed deterministic demo state for visual QA screenshots.
    func seedDemo(interface: String) {
        let now = Date()
        enableTimeLord = true
        serverName = "AfterTalk"
        selectedInterface = interface
        timeZoneModeIndex = 0
        enableSNTP = true
        sntpPortText = "123"
        isStarting = false
        isRunning = true
        timeLordRunning = true
        timeLordInterface = interface
        timeLordAddress = "65280.1.204"
        timeLordWarning = ""
        sntpRunning = true
        sntpBoundPort = 123
        sntpWarning = ""
        errorMessage = ""
        timeLordRequests = 8
        sntpRequests = 6
        statusMessage = "TimeLord 65280.1.204, SNTP :123"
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
        timeLordAddress = ""
        timeLordInterface = ""
        timeLordWarning = ""
        sntpRunning = false
        sntpBoundPort = nil
        sntpWarning = ""
        errorMessage = ""
        timeLordRequests = 0
        sntpRequests = 0
        recentSyncs = []
        statusMessage = "Network Time Server is off."
    }
}
