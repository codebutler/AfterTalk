// AppleTalkInspectorService.swift
// AfterTalkGUI
//
// InterPoll-style AppleTalk Network Inspector service:
// - Discovers all AppleTalk zones via ZIP GetZoneList and queries NBP entities (`=:=`)
//   across every discovered zone (supporting EtherTalk Direct/XPC, LToUDP, and AURP)
// - Filters and sorts entities by zone, entity type, and search text
// - Runs live AEP Echo / Ping tests (`AEPPingClient`) against any selected node

import Foundation
import AFPSession
import AppleTalkCore
import AFPProtocol
import Shared
import SwiftImGui
import Utilities

/// A zone in the pop-up menu of the Zones & NBP tab.
struct InspectorZoneOption: Identifiable, Equatable {
    var id: String { zone }
    let zone: String
    let displayName: String
    let entityCount: Int
    let isDefaultZone: Bool

    var rowLabel: String {
        if zone == NBPZoneInspectionResult.allZonesSentinel {
            return "All Zones (*)  (\(entityCount))"
        }
        let suffix = isDefaultZone ? " •" : ""
        return "\(displayName)\(suffix)  (\(entityCount))"
    }
}

/// Lists the zones of a network and the names in them.
@MainActor
final class AppleTalkInspectorService {
    /// Sentinel value meaning "All Types (=)" in the entity type filter picker.
    static let allTypesLabel = "All Types (=)"
    /// Maximum number of recent AEP ping replies retained in memory for GUI display.
    /// Aggregate statistics remain accurate across the entire continuous ping run in O(1) space.
    static let maxRetainedPingReplies = 200

    // MARK: - NBP & Zone Inspection State

    @State var isScanning: Bool = false
    @State var watchMode: Bool = false
    @State var inspection: NBPZoneInspectionResult = .empty
    @State var selectedZone: String = NBPZoneInspectionResult.allZonesSentinel
    @State var selectedTypeFilter: String = "="
    @State var searchText: String = ""
    @State var sortField: NBPEntitySortField = .name
    @State var sortAscending: Bool = true
    @State var selectedEntityID: String?
    @State var statusMessage: String = ""
    @State var errorMessage: String = ""
    @State var lastScannedInterface: String = ""

    private var scanTask: Task<Void, Never>?
    private var scanGeneration: UInt64 = 0

    // MARK: - Live AEP Ping / Echo Test State

    @State var isPinging: Bool = false
    @State var pingTargetLabel: String = ""
    @State var pingTargetAddress: AppleTalkAddress?
    @State var pingReplies: [AEPPingReply] = []
    @State var pingStatistics: AEPPingStatistics?
    @State var pingStatus: String = ""
    @State var pingError: String = ""

    private var pingTask: Task<Void, Never>?
    private var pingGeneration: UInt64 = 0
    private var pingTransmittedCount: Int = 0
    private var pingReceivedCount: Int = 0
    private var pingMinRTT: Duration?
    private var pingMaxRTT: Duration?
    private var pingTotalRTTSeconds: Double = 0

    // MARK: - Derived View Models

    var zoneOptions: [InspectorZoneOption] {
        var options: [InspectorZoneOption] = [
            InspectorZoneOption(
                zone: NBPZoneInspectionResult.allZonesSentinel,
                displayName: "All Zones (*)",
                entityCount: inspection.entities.count,
                isDefaultZone: false
            )
        ]
        for z in inspection.zones {
            let isDefault = inspection.myZone.map { AppleTalkNameCodec.equalsCaseInsensitive($0, z) } ?? false
            options.append(InspectorZoneOption(
                zone: z,
                displayName: z,
                entityCount: inspection.entityCount(inZone: z),
                isDefaultZone: isDefault
            ))
        }
        return options
    }

    var selectedZoneIndex: Int32 {
        let opts = zoneOptions
        if let idx = opts.firstIndex(where: { AppleTalkNameCodec.equalsCaseInsensitive($0.zone, selectedZone) }) {
            return Int32(idx)
        }
        return 0
    }

    /// Available type filter choices (`"All Types (=)"` plus distinct types in the active zone).
    var typeFilterChoices: [String] {
        var types = inspection.distinctTypes(inZone: selectedZone)
        if selectedTypeFilter != "=",
           !types.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, selectedTypeFilter) }) {
            types.append(selectedTypeFilter)
            types.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
        return [Self.allTypesLabel] + types
    }

    var selectedTypeFilterIndex: Int32 {
        guard selectedTypeFilter != "=" else { return 0 }
        let choices = typeFilterChoices
        if let idx = choices.dropFirst().firstIndex(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, selectedTypeFilter) }) {
            return Int32(idx)
        }
        return 0
    }

    var filteredEntities: [NBPZoneEntity] {
        inspection.filterAndSort(
            zone: selectedZone,
            typeFilter: selectedTypeFilter,
            searchText: searchText,
            sortBy: sortField,
            ascending: sortAscending
        )
    }

    var selectedEntity: NBPZoneEntity? {
        guard let id = selectedEntityID else { return nil }
        if let match = filteredEntities.first(where: { $0.id == id }) {
            return match
        }
        return inspection.entities.first(where: { $0.id == id })
    }

    var routerSummaryText: String {
        guard let router = inspection.router else {
            return lastScannedInterface.isEmpty ? "" : "Local link (no router)"
        }
        let range = router.networkRange.start == router.networkRange.end
            ? "\(router.networkRange.start)"
            : "\(router.networkRange.start)–\(router.networkRange.end)"
        var parts = ["Router \(router.address.network).\(router.address.node)", "Net \(range)"]
        if let myZone = inspection.myZone, !myZone.isEmpty {
            parts.append("My Zone: \(myZone)")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: - Selection & Filter Actions

    func selectZone(at index: Int32) {
        let opts = zoneOptions
        let i = Int(index)
        guard i >= 0, i < opts.count else { return }
        selectedZone = opts[i].zone
    }

    func selectTypeFilter(at index: Int32) {
        let choices = typeFilterChoices
        let i = Int(index)
        guard i >= 0, i < choices.count else { return }
        selectedTypeFilter = (i == 0) ? "=" : choices[i]
    }

    // MARK: - Live Multi-Zone NBP Scan

    func startScan(interface: String, availableInterfaces: [String], useXPC: Bool) {
        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let iface: String
        if !interface.isEmpty && validInterfaces.contains(interface) {
            iface = interface
        } else if let first = validInterfaces.first {
            iface = first
        } else {
            errorMessage = "No active network interface is available."
            return
        }

        let ifaceLabel = NetworkInterfaceDisplay.shortLabel(for: iface)
        scanTask?.cancel()
        scanGeneration &+= 1
        let gen = scanGeneration
        isScanning = true
        errorMessage = ""
        lastScannedInterface = iface
        statusMessage = watchMode ? "Watching \(ifaceLabel)..." : "Scanning zones & NBP entities on \(ifaceLabel)..."

        scanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let replySocket: UInt8 = 0x26
            guard let io = Self.makeDatagramIO(forInterface: iface, replySocket: replySocket, useXPC: useXPC) else {
                guard self.scanGeneration == gen else { return }
                self.errorMessage = "Invalid network interface: \(iface)"
                self.statusMessage = "Scan failed."
                self.isScanning = false
                return
            }

            do {
                try await withCleanup({ await io.close() }) {
                    try await io.open(interface: iface, promiscuous: true)
                    guard !Task.isCancelled && self.scanGeneration == gen else { return }

                    // Initial Phase 2 router/zone discovery + full NBP sweep across all zones
                    let (localAddress, initialResult) = try await AppleTalkZoneDiscovery.inspectNetwork(
                        interface: iface,
                        io: io,
                        replySocket: replySocket,
                        object: "=",
                        type: "=",
                        targetZone: nil,
                        queryAllZones: true,
                        probeTimeout: .milliseconds(400),
                        queryTimeout: .milliseconds(1000),
                        lookupTimeout: .milliseconds(2600),
                        retryInterval: .milliseconds(900)
                    )

                    guard !Task.isCancelled && self.scanGeneration == gen else {
                        return
                    }

                    self.applyInspectionResult(initialResult)
                    self.updateScanStatus(for: initialResult, watching: self.watchMode, ifaceLabel: ifaceLabel)

                    var activeRouter = initialResult.router
                    var activeZones = initialResult.zones

                    // Keep refreshing periodically while Watch is checked
                    while !Task.isCancelled && self.scanGeneration == gen && self.watchMode {
                        try await Task.sleep(for: .seconds(2))
                        guard !Task.isCancelled && self.scanGeneration == gen && self.watchMode else { break }

                        if let router = activeRouter {
                            let refreshed = await AppleTalkZoneDiscovery.fetchZones(
                                from: router,
                                io: io,
                                replySocket: replySocket,
                                timeout: .milliseconds(700)
                            )
                            if let updated = refreshed.router { activeRouter = updated }
                            if !refreshed.zones.isEmpty { activeZones = refreshed.zones }
                        }

                        guard !Task.isCancelled && self.scanGeneration == gen && self.watchMode else { break }

                        let entities = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
                            io: io,
                            localAddress: localAddress,
                            replySocket: replySocket,
                            router: activeRouter,
                            zones: activeZones,
                            object: "=",
                            type: "=",
                            targetZone: nil,
                            interface: iface,
                            timeout: .milliseconds(2000),
                            retryInterval: .milliseconds(800)
                        )

                        guard !Task.isCancelled && self.scanGeneration == gen else { break }

                        let updated = NBPZoneInspectionResult(
                            router: activeRouter,
                            myZone: activeRouter?.defaultZone ?? self.inspection.myZone,
                            zones: activeZones,
                            entities: entities
                        )
                        self.applyInspectionResult(updated)
                        self.updateScanStatus(for: updated, watching: self.watchMode, ifaceLabel: ifaceLabel)
                    }

                    if self.scanGeneration == gen && !self.watchMode {
                        self.updateScanStatus(for: self.inspection, watching: false, ifaceLabel: ifaceLabel)
                    }
                }
            } catch is CancellationError {
                if self.scanGeneration == gen {
                    self.statusMessage = "Scan stopped."
                }
            } catch {
                if self.scanGeneration == gen {
                    self.errorMessage = PlatinumForm.friendlyError(error)
                    self.statusMessage = "Scan failed."
                }
            }

            if self.scanGeneration == gen {
                self.isScanning = false
            }
        }
    }

    func stopScan() {
        scanGeneration &+= 1
        scanTask?.cancel()
        scanTask = nil
        if isScanning {
            statusMessage = "Scan stopped."
        }
        isScanning = false
    }

    private func applyInspectionResult(_ result: NBPZoneInspectionResult) {
        inspection = result
        // Keep selectedZone valid if zones disappeared
        if selectedZone != NBPZoneInspectionResult.allZonesSentinel,
           !result.zones.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, selectedZone) }) {
            selectedZone = NBPZoneInspectionResult.allZonesSentinel
        }
        // Preserve selection if still present, or default to first entity when none selected
        if let selID = selectedEntityID,
           !result.entities.contains(where: { $0.id == selID }) {
            selectedEntityID = filteredEntities.first?.id
        } else if selectedEntityID == nil {
            selectedEntityID = filteredEntities.first?.id
        }
    }

    private func updateScanStatus(for result: NBPZoneInspectionResult, watching: Bool, ifaceLabel: String) {
        let entityCount = PlatinumForm.plural(result.entities.count, "entity", "entities")
        let zonePart = result.zones.isEmpty
            ? "local link"
            : PlatinumForm.plural(result.zones.count, "zone")
        if watching {
            statusMessage = "Watching \(ifaceLabel) — \(entityCount) across \(zonePart)."
        } else {
            statusMessage = "Found \(entityCount) across \(zonePart) on \(ifaceLabel)."
        }
    }

    // MARK: - Live AEP Ping / Echo Test

    func startPing(
        entity: NBPZoneEntity,
        interface: String,
        useXPC: Bool,
        count: Int? = 4
    ) {
        let iface = entity.interface.isEmpty ? interface : entity.interface
        guard !iface.isEmpty && iface != "(none)" else {
            pingError = "No active network interface is available."
            return
        }

        pingTask?.cancel()
        pingGeneration &+= 1
        let gen = pingGeneration
        isPinging = true
        pingError = ""
        pingReplies = []
        pingStatistics = nil
        pingTransmittedCount = 0
        pingReceivedCount = 0
        pingMinRTT = nil
        pingMaxRTT = nil
        pingTotalRTTSeconds = 0
        pingTargetAddress = entity.echoAddress
        pingTargetLabel = "\(entity.object) (\(entity.echoAddress))"
        pingStatus = "Pinging \(entity.echoAddress)..."

        let targetAddress = entity.echoAddress
        let config = AEPPingConfiguration(
            count: count,
            interval: .milliseconds(750),
            timeout: .seconds(2),
            payloadSize: AEPConstants.defaultPingPayloadSize,
            sourceSocket: AEPConstants.defaultClientSocket
        )

        pingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let io = Self.makeDatagramIO(
                forInterface: iface,
                replySocket: config.sourceSocket,
                useXPC: useXPC
            ) else {
                guard self.pingGeneration == gen else { return }
                self.pingError = "Invalid network interface: \(iface)"
                self.pingStatus = "Ping failed."
                self.isPinging = false
                return
            }

            do {
                try await withAppleTalkClient(io, interface: iface, replySocket: config.sourceSocket) { client in
                    let pinger = AEPPingClient(io: client.io)
                    for try await reply in pinger.pingStream(target: targetAddress, configuration: config) {
                        guard !Task.isCancelled && self.pingGeneration == gen else { break }
                        self.recordPingReply(reply, target: targetAddress)
                        if reply.succeeded {
                            self.pingStatus = "Echo reply from \(targetAddress) (seq \(reply.sequence))."
                        } else {
                            self.pingStatus = "Request timeout for seq \(reply.sequence)."
                        }
                    }
                }

                if self.pingGeneration == gen, let stats = self.pingStatistics {
                    self.pingStatus = stats.received > 0
                        ? "Completed: \(stats.received)/\(stats.transmitted) replies received."
                        : "No echo replies received from \(targetAddress)."
                }
            } catch is CancellationError {
                if self.pingGeneration == gen {
                    self.pingStatus = "Ping stopped."
                }
            } catch {
                if self.pingGeneration == gen {
                    self.pingError = PlatinumForm.friendlyError(error)
                    self.pingStatus = "Ping failed."
                }
            }

            if self.pingGeneration == gen {
                self.isPinging = false
            }
        }
    }

    /// Record a single AEP echo reply into the bounded display ring buffer and update
    /// O(1) incremental aggregate statistics across the entire ping run.
    private func recordPingReply(_ reply: AEPPingReply, target: AppleTalkAddress) {
        pingReplies.append(reply)
        if pingReplies.count > Self.maxRetainedPingReplies {
            pingReplies.removeFirst(pingReplies.count - Self.maxRetainedPingReplies)
        }

        pingTransmittedCount += 1
        if let rtt = reply.roundTripTime {
            pingReceivedCount += 1
            if let existingMin = pingMinRTT {
                if rtt < existingMin { pingMinRTT = rtt }
            } else {
                pingMinRTT = rtt
            }
            if let existingMax = pingMaxRTT {
                if rtt > existingMax { pingMaxRTT = rtt }
            } else {
                pingMaxRTT = rtt
            }
            pingTotalRTTSeconds += AEPPingStatistics.milliseconds(from: rtt) / 1_000.0
        }

        let avgRTT: Duration? = pingReceivedCount > 0
            ? .nanoseconds(Int64(((pingTotalRTTSeconds / Double(pingReceivedCount)) * 1_000_000_000.0).rounded()))
            : nil

        pingStatistics = AEPPingStatistics(
            target: target,
            transmitted: pingTransmittedCount,
            received: pingReceivedCount,
            minRTT: pingMinRTT,
            avgRTT: avgRTT,
            maxRTT: pingMaxRTT
        )
    }

    func stopPing() {
        pingGeneration &+= 1
        pingTask?.cancel()
        pingTask = nil
        if isPinging {
            pingStatus = "Ping stopped."
        }
        isPinging = false
    }

    func clearPing() {
        stopPing()
        pingTargetLabel = ""
        pingTargetAddress = nil
        pingReplies = []
        pingStatistics = nil
        pingTransmittedCount = 0
        pingReceivedCount = 0
        pingMinRTT = nil
        pingMaxRTT = nil
        pingTotalRTTSeconds = 0
        pingStatus = ""
        pingError = ""
    }

    func stopAll() {
        stopScan()
        stopPing()
    }

    func formatPingReplyLine(_ reply: AEPPingReply) -> String {
        if let responder = reply.responder, let rttMs = reply.roundTripMilliseconds {
            return "\(reply.ddpPayloadSize) bytes from \(responder): aep_seq=\(reply.sequence) time=\(String(format: "%.2f", rttMs)) ms"
        }
        return "Request timeout for aep_seq \(reply.sequence)"
    }

    func formatPingStatsSummary(_ stats: AEPPingStatistics) -> String {
        var summary = "Sent: \(stats.transmitted), Received: \(stats.received), Loss: \(String(format: "%.1f", stats.packetLossPercent))%"
        if let minMs = stats.minRTTMilliseconds,
           let avgMs = stats.avgRTTMilliseconds,
           let maxMs = stats.maxRTTMilliseconds {
            summary += ", RTT min/avg/max: \(String(format: "%.2f", minMs)) / \(String(format: "%.2f", avgMs)) / \(String(format: "%.2f", maxMs)) ms"
        }
        return summary
    }

    // MARK: - Transport Helper

    private static func makeDatagramIO(
        forInterface iface: String,
        replySocket: UInt8,
        useXPC: Bool
    ) -> (any AppleTalkDatagramIO)? {
        PlatformBridge.makeOptionalAppleTalkDatagramIO(interface: iface, replySocket: replySocket, useXPC: useXPC)
    }
}
