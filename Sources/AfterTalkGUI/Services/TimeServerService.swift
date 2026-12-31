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

struct UnifiedTimeSyncRow: Sendable, Equatable, Identifiable {
    let id: String
    let protocolLabel: String
    let clientLabel: String
    let detailLabel: String
    let timestamp: Date
}

@MainActor
final class TimeServerService {
    static let settings = StoredSettings<TimeServerService>(
        key: "AfterTalkGUI.TimeServerConfig.v1",
        fields: [
            .value("enableTimeLord", \.enableTimeLord),
            .value("serverName", \.serverName),
            .value("selectedInterface", \.selectedInterface),
            .value("timeZoneModeRaw", get: { $0.timeZoneMode.rawValue }, set: {
                $0.timeZoneModeIndex = $1 == TimeLordTimeZoneMode.local.rawValue ? 1 : 0
            }),
            .value("enableSNTP", \.enableSNTP),
            .value("sntpPortText", \.sntpPortText),
            .value("autoStart", \.autoStart),
        ]
    )

    private let runner = ServiceRunner()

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

    /// The running SNTP server of this platform.
    var platformRuntime: AnyObject?
    var timeLordServer: TimeLordServer?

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
        Self.settings.save(self)
    }

    private func loadPersistedConfig() {
        Self.settings.load(into: self)
    }

    // MARK: - Starting and Stopping

    /// Starts the enabled servers. The servers themselves are started by `serve`, which each
    /// platform has its own version of in `Backends/TimeServer+Native.swift` and
    /// `WASI/Backends/TimeServer+WASI.swift`.
    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        timeLordWarning = ""
        sntpWarning = ""
        guard let interface = interfaceForStart(availableInterfaces),
              let configuration = configurationForStart(allowEphemeralPort: allowEphemeralPort)
        else { return }

        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()
        isStarting = true
        statusMessage = "Starting Network Time Server..."
        runner.start { [self] run in
            try await serve(run, configuration: configuration, interface: interface, useXPC: useXPC)
        } ended: { [self] error in
            showStopped()
            if let error {
                errorMessage = PlatinumForm.friendlyError(error)
            }
            statusMessage = errorMessage.isEmpty ? "Network Time Server is off." : "Network Time Server stopped."
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        statusMessage = runner.isActive ? "Stopping Network Time Server..." : "Network Time Server is off."
        showStopped()
        runner.stop { [self] in statusMessage = "Network Time Server is off." }
    }

    /// The interface for TimeLord, or "" when only SNTP is enabled. `nil` after setting `errorMessage`.
    private func interfaceForStart(_ availableInterfaces: [String]) -> String? {
        guard enableTimeLord || enableSNTP else {
            errorMessage = "Enable TimeLord and/or SNTP before starting."
            return nil
        }
        guard enableTimeLord else { return "" }
        let valid = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        if !valid.contains(selectedInterface) {
            guard let first = valid.first ?? Self.fallbackInterface else {
                errorMessage = "No active AppleTalk interface is available for TimeLord."
                return nil
            }
            selectedInterface = first
        }
        if let problem = Self.problem(withInterface: selectedInterface) {
            errorMessage = problem
            return nil
        }
        return selectedInterface
    }

    /// The settings to start with. `nil` after setting `errorMessage`.
    private func configurationForStart(allowEphemeralPort: Bool) -> TimeServerServiceConfiguration? {
        var port = TimeServerServiceConfiguration.Defaults.sntpPort
        if enableSNTP {
            if let parsed = parsedSNTPPort {
                port = parsed
            } else if allowEphemeralPort && sntpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                port = 0
            } else {
                errorMessage = "Enter a valid UDP port (1–65535) for SNTP."
                return nil
            }
        }
        return TimeServerServiceConfiguration(
            enableTimeLord: enableTimeLord,
            enableSNTP: enableSNTP,
            serverName: serverName,
            zone: zone,
            timeZoneMode: timeZoneMode,
            socket: timeLordSocket,
            sntpHost: sntpHost,
            sntpPort: port,
            sntpStratum: sntpStratum
        )
    }

    /// Called by `serve` when a TimeLord server is up.
    func showTimeLord(_ server: TimeLordServer, address: AppleTalkAddress, interface: String) {
        timeLordServer = server
        timeLordRunning = true
        timeLordInterface = interface
        timeLordAddress = "\(address.network).\(address.node).\(address.socket)"
    }

    /// Called by `serve` when the SNTP server is up.
    func showSNTP(port: UInt16) {
        sntpRunning = true
        sntpBoundPort = port
    }

    /// Called by `serve` once it has tried to start every enabled server. `false` if none is up.
    func showStarted() -> Bool {
        guard timeLordRunning || sntpRunning else {
            errorMessage = !sntpWarning.isEmpty
                ? sntpWarning
                : (!timeLordWarning.isEmpty ? timeLordWarning : "Failed to start Network Time Server.")
            return false
        }
        isStarting = false
        isRunning = true
        updateStatusSummary()
        return true
    }

    /// Called by `serve` with the current counters and the clients that asked for the time lately.
    func showActivity(timeLord: TimeLordServerSnapshot?, sntpRequests: UInt64, sntpSyncs: [UnifiedTimeSyncRow]) {
        timeLordRequests = timeLord?.requestsServed ?? 0
        self.sntpRequests = sntpRequests
        let timeLordSyncs = (timeLord?.recentSyncs ?? []).map { record in
            UnifiedTimeSyncRow(
                id: "tl-\(record.id)",
                protocolLabel: "TimeLord",
                clientLabel: record.clientName.map { "\($0) (\(record.clientAddress))" } ?? record.clientAddress,
                detailLabel: "ATP, " + (record.context?.rawValue ?? timeLord?.timeZoneMode.displayName ?? ""),
                timestamp: record.timestamp
            )
        }
        recentSyncs = Array((timeLordSyncs + sntpSyncs).sorted { $0.timestamp > $1.timestamp }.prefix(50))
        updateStatusSummary()
    }

    private func showStopped() {
        timeLordServer = nil
        platformRuntime = nil
        isStarting = false
        isRunning = false
        timeLordRunning = false
        timeLordAddress = ""
        timeLordInterface = ""
        sntpRunning = false
        sntpBoundPort = nil
        timeLordRequests = 0
        sntpRequests = 0
        recentSyncs = []
    }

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
