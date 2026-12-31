// TimeServer+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `TimeServerService` (matched by `WASI/Backends/TimeServer+WASI.swift`).

#if !os(WASI)

import Foundation
import AFPSession
import AppleTalkCore
import Logging
import TimeServer

// MARK: - TimeServerService Native Backend

private final class TimeServerNativeState {
    var sntpServer: SNTPServer?
}

extension TimeServerService {
    private var nativeState: TimeServerNativeState {
        if let existing = platformRuntime as? TimeServerNativeState { return existing }
        let created = TimeServerNativeState()
        platformRuntime = created
        return created
    }

    var sntpServer: SNTPServer? {
        get { nativeState.sntpServer }
        set { nativeState.sntpServer = newValue }
    }

    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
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

        runToken &+= 1
        let myToken = runToken
        let priorStop = pendingStopTask

        serviceTask = Task { @MainActor [weak self] in
            if let priorStop {
                await priorStop.value
            }
            guard let self, self.runToken == myToken, !Task.isCancelled else {
                if let io = timeLordIO { await io.close() }
                return
            }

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
                    guard self.runToken == myToken, !Task.isCancelled else {
                        await server.stop()
                        return
                    }
                    activeTL = server
                    self.timeLordServer = server
                    self.timeLordRunning = true
                    self.timeLordInterface = effectiveInterface
                    self.timeLordAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                } catch {
                    await server.stop()
                    if self.runToken == myToken {
                        self.timeLordWarning = PlatinumForm.friendlyError(error)
                    }
                }
            }

            if startSNTP && self.runToken == myToken && !Task.isCancelled {
                let server = SNTPServer(configuration: sntpConfig)
                do {
                    let boundPort = try await server.start()
                    guard self.runToken == myToken, !Task.isCancelled else {
                        await server.stop()
                        await activeTL?.stop()
                        return
                    }
                    activeSNTP = server
                    self.sntpServer = server
                    self.sntpRunning = true
                    self.sntpBoundPort = boundPort
                } catch {
                    await server.stop()
                    if self.runToken == myToken {
                        self.sntpWarning = error.localizedDescription
                    }
                }
            }

            guard self.runToken == myToken, !Task.isCancelled else {
                await activeSNTP?.stop()
                await activeTL?.stop()
                return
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

            while !Task.isCancelled && self.runToken == myToken && self.isRunning {
                let tlSnap = await activeTL?.snapshot()
                let sntpSnap = await activeSNTP?.snapshot()
                guard !Task.isCancelled, self.runToken == myToken, self.isRunning else { break }
                self.applySnapshots(timeLord: tlSnap, sntp: sntpSnap)
                try? await Task.sleep(for: .milliseconds(500))
            }

            await activeSNTP?.stop()
            await activeTL?.stop()
            guard self.runToken == myToken else { return }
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
    }

    func stop(persistStop: Bool = true) {
        runToken &+= 1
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
            pendingStopTask = Task {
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
    }

    private func applySnapshots(timeLord: TimeLordServerSnapshot?, sntp: SNTPServerSnapshot?) {
        timeLordRequests = timeLord?.requestsServed ?? 0
        sntpRequests = sntp?.requestsServed ?? 0

        var merged: [UnifiedTimeSyncRow] = []
        if let tl = timeLord {
            for rec in tl.recentSyncs {
                let client = rec.clientName.map { "\($0) (\(rec.clientAddress))" } ?? rec.clientAddress
                let detail = rec.context.map { "ATP, \($0.rawValue)" } ?? "ATP, \(tl.timeZoneMode.displayName)"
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
                    detailLabel: "NTPv\(rec.ntpVersion), UDP",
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
}

#endif
