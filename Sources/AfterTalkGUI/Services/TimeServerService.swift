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

    private var timeLordServer: TimeLordServer?
    #if !os(WASI)
    private var sntpServer: SNTPServer?
    #endif
    private var serviceTask: Task<Void, Never>?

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

    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        #if os(WASI)
        errorMessage = "Network Time Server requires the native desktop app."
        #else
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        timeLordWarning = ""
        sntpWarning = ""

        guard enableTimeLord || enableSNTP else {
            errorMessage = "Enable TimeLord and/or SNTP before starting."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        var effectiveInterface = ""
        if enableTimeLord {
            if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
                effectiveInterface = selectedInterface
            } else if let first = validInterfaces.first {
                effectiveInterface = first
                selectedInterface = first
            } else {
                errorMessage = "No active AppleTalk interface is available for TimeLord."
                return
            }
        }

        var effectiveSNTPPort: UInt16 = TimeServerServiceConfiguration.Defaults.sntpPort
        if enableSNTP {
            if let parsed = parsedSNTPPort {
                effectiveSNTPPort = parsed
            } else if allowEphemeralPort && sntpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                effectiveSNTPPort = 0
            } else {
                errorMessage = "Enter a valid UDP port (1–65535) for SNTP."
                return
            }
        }

        let serviceConfig = TimeServerServiceConfiguration(
            enableTimeLord: enableTimeLord,
            enableSNTP: enableSNTP,
            serverName: serverName,
            zone: zone,
            timeZoneMode: timeZoneMode,
            socket: timeLordSocket,
            sntpHost: sntpHost,
            sntpPort: effectiveSNTPPort,
            sntpStratum: sntpStratum
        )
        let startTimeLord = serviceConfig.enableTimeLord
        let startSNTP = serviceConfig.enableSNTP
        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        isStarting = true
        statusMessage = "Starting Network Time Server..."

        let timeLordIO: (any AppleTalkDatagramIO)?
        if startTimeLord {
            do {
                let transport = try AppleTalkDatagramOpener.resolveTransport(interface: effectiveInterface)
                let mode: RuntimeMode
                #if os(macOS)
                mode = useXPC ? .xpc : .standalone
                #else
                _ = useXPC
                mode = .standalone
                #endif
                timeLordIO = try AppleTalkDatagramOpener.make(
                    transport: transport,
                    mode: mode,
                    replySocket: serviceConfig.resolvedTimeLordSocket,
                    isServerNode: true
                ).io
            } catch {
                isStarting = false
                errorMessage = error.localizedDescription
                return
            }
        } else {
            timeLordIO = nil
        }

        let tlConfig = serviceConfig.buildTimeLordConfiguration()
        let sntpConfig = serviceConfig.buildSNTPConfiguration()

        serviceTask = Task { @MainActor [weak self] in
            guard let self else { return }

            var activeTL: TimeLordServer?
            var activeSNTP: SNTPServer?

            if let io = timeLordIO {
                let server = TimeLordServer(
                    io: io,
                    interface: effectiveInterface,
                    ownsIO: true,
                    configuration: tlConfig
                )
                do {
                    let bound = try await server.start()
                    activeTL = server
                    self.timeLordServer = server
                    self.timeLordRunning = true
                    self.timeLordInterface = effectiveInterface
                    self.timeLordAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                } catch {
                    await server.stop()
                    self.timeLordWarning = PlatinumForm.friendlyError(error)
                }
            }

            if startSNTP {
                let server = SNTPServer(configuration: sntpConfig)
                do {
                    let boundPort = try await server.start()
                    activeSNTP = server
                    self.sntpServer = server
                    self.sntpRunning = true
                    self.sntpBoundPort = boundPort
                } catch {
                    await server.stop()
                    self.sntpWarning = error.localizedDescription
                }
            }

            if activeTL == nil && activeSNTP == nil {
                self.isStarting = false
                self.isRunning = false
                self.errorMessage = !self.sntpWarning.isEmpty
                    ? self.sntpWarning
                    : (!self.timeLordWarning.isEmpty ? self.timeLordWarning : "Failed to start Network Time Server.")
                self.statusMessage = "Network Time Server stopped."
                return
            }

            self.isStarting = false
            self.isRunning = true
            self.updateStatusSummary()

            while !Task.isCancelled && self.isRunning {
                let tlSnap = await activeTL?.snapshot()
                let sntpSnap = await activeSNTP?.snapshot()
                self.applySnapshots(timeLord: tlSnap, sntp: sntpSnap)
                try? await Task.sleep(for: .milliseconds(500))
            }

            await activeSNTP?.stop()
            await activeTL?.stop()
            self.timeLordServer = nil
            self.sntpServer = nil
            self.isStarting = false
            self.isRunning = false
            self.timeLordRunning = false
            self.timeLordAddress = ""
            self.timeLordInterface = ""
            self.sntpRunning = false
            self.sntpBoundPort = nil
            self.timeLordRequests = 0
            self.sntpRequests = 0
            self.recentSyncs = []
            if self.errorMessage.isEmpty {
                self.statusMessage = "Network Time Server is off."
            } else {
                self.statusMessage = "Network Time Server stopped."
            }
        }
        #endif
    }

    func stop(persistStop: Bool = true) {
        #if os(WASI)
        isRunning = false
        isStarting = false
        statusMessage = "Network Time Server is off."
        #else
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || timeLordServer != nil || sntpServer != nil else {
            statusMessage = "Network Time Server is off."
            return
        }
        statusMessage = "Stopping Network Time Server..."
        isRunning = false
        isStarting = false
        serviceTask?.cancel()
        serviceTask = nil

        let tl = timeLordServer
        let sntp = sntpServer
        timeLordServer = nil
        sntpServer = nil
        if tl != nil || sntp != nil {
            Task {
                await sntp?.stop()
                await tl?.stop()
            }
        }

        timeLordRunning = false
        timeLordAddress = ""
        timeLordInterface = ""
        sntpRunning = false
        sntpBoundPort = nil
        recentSyncs = []
        #endif
    }

    private func updateStatusSummary() {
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
            statusMessage = parts.joined(separator: " · ")
        }
    }

    #if !os(WASI)
    private func applySnapshots(timeLord: TimeLordServerSnapshot?, sntp: SNTPServerSnapshot?) {
        timeLordRequests = timeLord?.requestsServed ?? 0
        sntpRequests = sntp?.requestsServed ?? 0

        var merged: [UnifiedTimeSyncRow] = []
        if let tl = timeLord {
            for rec in tl.recentSyncs {
                let client = rec.clientName.map { "\($0) (\(rec.clientAddress))" } ?? rec.clientAddress
                let detail = rec.context.map { "ATP · \($0.rawValue)" } ?? "ATP · \(tl.timeZoneMode.displayName)"
                merged.append(UnifiedTimeSyncRow(
                    id: "tl-\(rec.id)",
                    protocolLabel: "TimeLord",
                    clientLabel: client,
                    detailLabel: detail,
                    timestamp: rec.timestamp
                ))
            }
        }
        if let sn = sntp {
            for rec in sn.recentSyncs {
                merged.append(UnifiedTimeSyncRow(
                    id: "sntp-\(rec.id)",
                    protocolLabel: "SNTP",
                    clientLabel: rec.clientAddress,
                    detailLabel: "NTPv\(rec.ntpVersion) · UDP",
                    timestamp: rec.timestamp
                ))
            }
        }
        merged.sort { $0.timestamp > $1.timestamp }
        if merged.count > 50 {
            merged.removeLast(merged.count - 50)
        }
        recentSyncs = merged
        updateStatusSummary()
    }
    #endif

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
        statusMessage = "TimeLord 65280.1.204 · SNTP :123"
        recentSyncs = [
            UnifiedTimeSyncRow(
                id: "demo-1",
                protocolLabel: "SNTP",
                clientLabel: "192.168.199.10:123",
                detailLabel: "NTPv3 · UDP",
                timestamp: now.addingTimeInterval(-8)
            ),
            UnifiedTimeSyncRow(
                id: "demo-2",
                protocolLabel: "TimeLord",
                clientLabel: "Quadra 800 (65280.42.250)",
                detailLabel: "ATP · at boot",
                timestamp: now.addingTimeInterval(-45)
            ),
            UnifiedTimeSyncRow(
                id: "demo-3",
                protocolLabel: "TimeLord",
                clientLabel: "Macintosh SE/30 (65280.19.248)",
                detailLabel: "ATP · in chooser",
                timestamp: now.addingTimeInterval(-210)
            ),
            UnifiedTimeSyncRow(
                id: "demo-4",
                protocolLabel: "SNTP",
                clientLabel: "192.168.1.84:123",
                detailLabel: "NTPv4 · UDP",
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
