// TimeServer+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly backend for `TimeServerService` backed by
// `TimeLordServer` on `WASIVirtualEnvironment.node` (`wasm0`) and
// RFC 4330 SNTP over `WASIVNetUDPSocket` (`10.0.2.1:123`).

#if os(WASI)

import Foundation
import AppleTalkCore
import TimeServer

// MARK: - TimeServerService WASI Backend (TimeLord DDP + SNTP Virtual UDP :123)

private final class WASITimeServerRuntime {
    var sntpSocket: WASIVNetUDPSocket?
    var sntpTask: Task<Void, Never>?
    var sntpRecentSyncs: [UnifiedTimeSyncRow] = []
    var nextSNTPRecordID: UInt64 = 1
}

extension TimeServerService {
    /// Starts the genuine AppleTalk ATP `TimeLordServer` (`<name>:TimeLord@<zone>`) on
    /// `WASIVirtualEnvironment.node` (`wasm0`) AND (when enabled) the RFC 4330 SNTP/NTP
    /// UDP responder on `10.0.2.1:<port>` via `WASIVNetUDPSocket`
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 7 & Ch. 9; RFC 4330).
    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        _ = useXPC
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        timeLordWarning = ""
        sntpWarning = ""

        guard enableTimeLord || enableSNTP else {
            errorMessage = "Enable TimeLord over AppleTalk or SNTP over virtual UDP to start Network Time Server."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let effectiveInterface: String
        if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            effectiveInterface = selectedInterface
        } else if let first = validInterfaces.first {
            effectiveInterface = first
            selectedInterface = first
        } else {
            effectiveInterface = "wasm0"
            selectedInterface = "wasm0"
        }

        if enableTimeLord && effectiveInterface != "wasm0" {
            errorMessage = "Network Time Server on \(effectiveInterface) requires the native desktop app."
            return
        }

        let requestedSNTPPort = parsedSNTPPort ?? TimeServerServiceConfiguration.Defaults.sntpPort
        let serviceConfig = TimeServerServiceConfiguration(
            enableTimeLord: enableTimeLord,
            enableSNTP: enableSNTP,
            serverName: serverName,
            zone: zone,
            timeZoneMode: timeZoneMode,
            socket: timeLordSocket,
            sntpHost: sntpHost,
            sntpPort: requestedSNTPPort,
            sntpStratum: sntpStratum
        )
        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        isStarting = true
        statusMessage = "Starting Network Time Server..."

        let tlConfig = serviceConfig.buildTimeLordConfiguration()
        let wantsTimeLord = enableTimeLord
        let wantsSNTP = enableSNTP
        let runtime = WASITimeServerRuntime()
        platformRuntime = runtime

        serviceTask = Task { @MainActor [weak self] in
            guard let self else { return }

            var activeTimeLord: TimeLordServer?
            if wantsTimeLord {
                do {
                    _ = try await WASIVirtualEnvironment.node.start()
                    let server = TimeLordServer(
                        node: WASIVirtualEnvironment.node,
                        configuration: tlConfig
                    )
                    let bound = try await server.start()
                    guard !Task.isCancelled else {
                        await server.stop()
                        return
                    }
                    activeTimeLord = server
                    self.timeLordServer = server
                    self.timeLordRunning = true
                    self.timeLordInterface = effectiveInterface
                    self.timeLordAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                    WASIVirtualEnvironment.shared.triggerNBPRefresh()
                } catch {
                    self.timeLordWarning = PlatinumForm.friendlyError(error)
                }
            }

            if wantsSNTP {
                do {
                    let udpSock = try WASIVNetUDPSocket.open(port: requestedSNTPPort)
                    runtime.sntpSocket = udpSock
                    self.sntpRunning = true
                    self.sntpBoundPort = requestedSNTPPort
                    runtime.sntpTask = Task { [weak self] in
                        for await dg in udpSock.incoming {
                            guard let req = SNTPPacket.parse(dg.data) else { continue }
                            let now = Date()
                            guard let reply = SNTPPacket.makeServerReply(
                                to: req,
                                receiveTime: now,
                                transmitTime: now
                            ) else { continue }
                            udpSock.send(to: dg.sourceHost, port: dg.sourcePort, data: reply.encode())
                            await MainActor.run { [weak self] in
                                guard let self else { return }
                                self.sntpRequests &+= 1
                                let recID = runtime.nextSNTPRecordID
                                runtime.nextSNTPRecordID &+= 1
                                let row = UnifiedTimeSyncRow(
                                    id: "sntp-\(recID)",
                                    protocolLabel: "SNTP",
                                    clientLabel: dg.sourceHost.isEmpty ? "10.0.2.x" : dg.sourceHost,
                                    detailLabel: "NTPv\(req.version) · UDP",
                                    timestamp: now
                                )
                                runtime.sntpRecentSyncs.insert(row, at: 0)
                                if runtime.sntpRecentSyncs.count > 50 {
                                    runtime.sntpRecentSyncs.removeLast(runtime.sntpRecentSyncs.count - 50)
                                }
                                self.mergeRecentSyncs(timeLord: nil, sntpRows: runtime.sntpRecentSyncs)
                            }
                        }
                    }
                } catch {
                    self.sntpWarning = PlatinumForm.friendlyError(error)
                }
            }

            guard activeTimeLord != nil || runtime.sntpSocket != nil else {
                self.isStarting = false
                self.isRunning = false
                self.errorMessage = !self.timeLordWarning.isEmpty ? self.timeLordWarning : self.sntpWarning
                self.statusMessage = "Network Time Server stopped."
                return
            }

            self.isStarting = false
            self.isRunning = true
            self.updateStatusSummary()

            while !Task.isCancelled && self.isRunning {
                if let server = activeTimeLord {
                    guard self.timeLordServer === server else { break }
                    let snap = await server.snapshot()
                    guard self.timeLordServer === server else { break }
                    self.applyTimeLordSnapshot(snap, sntpRows: runtime.sntpRecentSyncs)
                }
                try? await Task.sleep(for: .milliseconds(500))
            }

            runtime.sntpTask?.cancel()
            runtime.sntpSocket?.close()
            if let server = activeTimeLord {
                await server.stop()
                if self.timeLordServer === server {
                    self.timeLordServer = nil
                }
            }
            if self.platformRuntime === runtime {
                self.platformRuntime = nil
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
                WASIVirtualEnvironment.shared.triggerNBPRefresh()
            }
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || timeLordServer != nil || platformRuntime != nil else {
            statusMessage = "Network Time Server is off."
            return
        }
        statusMessage = "Stopping Network Time Server..."
        isRunning = false
        isStarting = false
        serviceTask?.cancel()
        serviceTask = nil

        let runtime = platformRuntime as? WASITimeServerRuntime
        platformRuntime = nil
        runtime?.sntpTask?.cancel()
        runtime?.sntpSocket?.close()

        let tl = timeLordServer
        timeLordServer = nil
        if let tl {
            Task {
                await tl.stop()
                await MainActor.run {
                    WASIVirtualEnvironment.shared.triggerNBPRefresh()
                }
            }
        }

        timeLordRunning = false
        timeLordAddress = ""
        timeLordInterface = ""
        sntpRunning = false
        sntpBoundPort = nil
        timeLordRequests = 0
        sntpRequests = 0
        recentSyncs = []
        errorMessage = ""
        statusMessage = "Network Time Server is off."
    }

    private func applyTimeLordSnapshot(_ timeLord: TimeLordServerSnapshot, sntpRows: [UnifiedTimeSyncRow]) {
        timeLordRequests = timeLord.requestsServed
        mergeRecentSyncs(timeLord: timeLord, sntpRows: sntpRows)
    }

    private func mergeRecentSyncs(timeLord: TimeLordServerSnapshot?, sntpRows: [UnifiedTimeSyncRow]) {
        var rows: [UnifiedTimeSyncRow] = []
        if let timeLord {
            for rec in timeLord.recentSyncs {
                let client = rec.clientName.map { "\($0) (\(rec.clientAddress))" } ?? rec.clientAddress
                let detail = rec.context.map { "ATP · \($0.rawValue)" } ?? "ATP · \(timeLord.timeZoneMode.displayName)"
                rows.append(UnifiedTimeSyncRow(
                    id: "tl-\(rec.id)",
                    protocolLabel: "TimeLord",
                    clientLabel: client,
                    detailLabel: detail,
                    timestamp: rec.timestamp
                ))
            }
        } else {
            rows.append(contentsOf: recentSyncs.filter { $0.protocolLabel == "TimeLord" })
        }
        rows.append(contentsOf: sntpRows)
        rows.sort { $0.timestamp > $1.timestamp }
        if rows.count > 50 {
            rows.removeLast(rows.count - 50)
        }
        recentSyncs = rows
    }
}

#endif
