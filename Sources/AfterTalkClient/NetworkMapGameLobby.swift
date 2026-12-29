// NetworkMapGameLobby.swift
// AfterTalkClient
//
// Shared Classic Mac AppleTalk LAN game lobby model, live AEP Echo RTT/jitter
// metrics, lockstep stall risk detection, and zero-idle-CPU periodic AEP latency
// monitor shared across AfterTalk's Network Map GUI, CLI (`aft talk discover --games`),
// and MCP (`talk_discover` / `talk_probe`).
//
// Protocol references (*Inside AppleTalk, Second Edition*, 1990):
// - Chapter 6 (AppleTalk Echo Protocol, pp. 6-1–6-4, Fig. 6-1 p. 6-3):
//   Every AppleTalk node hosts an always-on Echoer on statically assigned socket 4
//   (DDP type 4), allowing non-intrusive RTT and jitter measurement without any game-side
//   modification.
// - Chapter 7 (Name Binding Protocol, pp. 7-3–7-17):
//   Classic Mac LAN games (Marathon, Marathon 2, Marathon Infinity, Bolo, Spectre Supreme,
//   NetTrek, MazeWars+, Warcraft II, Myth, Strategic Conquest, etc.) advertise active game
//   lobbies by registering NBP tuples (`object:GameType@zone`) on their hosting Mac.
// - Classic Mac lockstep DDP timing:
//   Token-ring / lockstep games such as Bungie's Marathon (30 ticks/s -> 33.3 ms tick budget)
//   stall visibly when round-trip latency exceeds ~60 ms or inter-packet jitter exceeds ~15 ms.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
public import AppleTalkCore

// MARK: - Live AEP Latency & Jitter Metrics

/// Live AppleTalk Echo Protocol (AEP, *Inside AppleTalk*, 2nd Ed., Ch. 6) round-trip
/// latency and jitter metrics for a Mac or P2P/routed link hosting an active LAN game lobby.
public struct NetworkMapGameLatencyMetrics: Equatable, Hashable, Sendable, Codable {
    /// Round-trip latency threshold (ms) above which lockstep AppleTalk LAN games
    /// (such as Marathon's 30 Hz DDP token ring) experience noticeable input stalls.
    public static let lockstepStallRTTThresholdMs: Double = 60.0

    /// Consecutive-sample jitter threshold (ms) above which lockstep frame pacing stutters.
    public static let lockstepStallJitterThresholdMs: Double = 15.0

    /// Packet loss percentage threshold above which DDP game sessions risk dropped turns/desync.
    public static let lockstepStallLossThresholdPercent: Double = 5.0

    /// Mean (or latest smoothed) AEP Echo round-trip time in milliseconds.
    public let rttMs: Double
    /// Mean absolute consecutive RTT delta (`|rtt[i] - rtt[i-1]|`) in milliseconds.
    public let jitterMs: Double
    /// Minimum observed AEP RTT in the current sliding window (ms).
    public let minRttMs: Double
    /// Maximum observed AEP RTT in the current sliding window (ms).
    public let maxRttMs: Double
    /// Observed AEP Echo packet loss percentage (`0.0...100.0`).
    public let packetLossPercent: Double
    /// Number of successful RTT samples included in these statistics.
    public let sampleCount: Int

    /// Creates an explicit latency snapshot.
    public init(
        rttMs: Double,
        jitterMs: Double,
        minRttMs: Double? = nil,
        maxRttMs: Double? = nil,
        packetLossPercent: Double = 0.0,
        sampleCount: Int = 1
    ) {
        let clampedRTT = max(0.0, rttMs)
        let clampedJitter = max(0.0, jitterMs)
        self.rttMs = clampedRTT
        self.jitterMs = clampedJitter
        self.minRttMs = max(0.0, minRttMs ?? clampedRTT)
        self.maxRttMs = max(self.minRttMs, maxRttMs ?? clampedRTT)
        self.packetLossPercent = min(100.0, max(0.0, packetLossPercent))
        self.sampleCount = max(0, sampleCount)
    }

    /// True when measured AEP RTT, jitter, or packet loss risks lockstep stalls
    /// (e.g., Marathon's DDP token ring: RTT > 60 ms, jitter > 15 ms, or loss >= 5%).
    public var isLockstepStallRisk: Bool {
        rttMs > Self.lockstepStallRTTThresholdMs
            || jitterMs > Self.lockstepStallJitterThresholdMs
            || packetLossPercent >= Self.lockstepStallLossThresholdPercent
    }

    /// Rounded whole-millisecond RTT for crisp Platinum UI labels.
    public var roundedRTTMs: Int {
        Int(rttMs.rounded())
    }

    /// Rounded whole-millisecond jitter for crisp Platinum UI labels.
    public var roundedJitterMs: Int {
        Int(jitterMs.rounded())
    }

    /// Concise 1-line latency readout for tooltips & Get Info (e.g., `"12 ms (±2 ms)"`).
    public var compactSummary: String {
        "\(roundedRTTMs) ms (±\(roundedJitterMs) ms)"
    }

    /// Ultra-compact link label rendered beside P2P/routed game wires (e.g., `"18 ms ±2"`).
    public var compactLinkLabel: String {
        "\(roundedRTTMs) ms ±\(roundedJitterMs)"
    }

    /// Computes AEP RTT, jitter, min/max, and packet loss from an ordered series of
    /// round-trip samples in milliseconds and timeout count.
    ///
    /// Jitter is computed as the mean absolute difference between consecutive successful
    /// RTT samples (`sum(|rtt[i] - rtt[i-1]|) / (n - 1)`), matching RFC 3550 inter-sample
    /// dispersion semantics and remaining 0 ms when only one sample has arrived.
    public static func compute(
        fromSamplesMs samples: [Double],
        timeouts: Int = 0
    ) -> NetworkMapGameLatencyMetrics? {
        let valid = samples.filter { $0.isFinite && $0 >= 0.0 }
        guard !valid.isEmpty else { return nil }

        var sum = 0.0
        var minVal = valid[0]
        var maxVal = valid[0]
        for sample in valid {
            sum += sample
            if sample < minVal { minVal = sample }
            if sample > maxVal { maxVal = sample }
        }
        let mean = sum / Double(valid.count)

        let jitter: Double
        if valid.count >= 2 {
            var deltaSum = 0.0
            for i in 1..<valid.count {
                deltaSum += abs(valid[i] - valid[i - 1])
            }
            jitter = deltaSum / Double(valid.count - 1)
        } else {
            jitter = 0.0
        }

        let cleanTimeouts = max(0, timeouts)
        let totalAttempts = valid.count + cleanTimeouts
        let lossPercent = totalAttempts > 0
            ? (Double(cleanTimeouts) / Double(totalAttempts)) * 100.0
            : 0.0

        return NetworkMapGameLatencyMetrics(
            rttMs: mean,
            jitterMs: jitter,
            minRttMs: minVal,
            maxRttMs: maxVal,
            packetLossPercent: lossPercent,
            sampleCount: valid.count
        )
    }

    /// Computes live game latency & jitter directly from ``AEPPingReply`` records returned
    /// by ``AEPPingClient`` (*Inside AppleTalk*, 2nd Ed., Ch. 6).
    public static func compute(from replies: [AEPPingReply]) -> NetworkMapGameLatencyMetrics? {
        var rtts: [Double] = []
        rtts.reserveCapacity(replies.count)
        var timeouts = 0
        for reply in replies {
            if let ms = reply.roundTripMilliseconds {
                rtts.append(ms)
            } else {
                timeouts += 1
            }
        }
        return compute(fromSamplesMs: rtts, timeouts: timeouts)
    }

    /// Returns the worse (higher stall risk, then higher RTT, then higher jitter) of two metrics.
    public static func worst(
        _ lhs: NetworkMapGameLatencyMetrics?,
        _ rhs: NetworkMapGameLatencyMetrics?
    ) -> NetworkMapGameLatencyMetrics? {
        switch (lhs, rhs) {
        case (nil, let r): return r
        case (let l, nil): return l
        case (let l?, let r?):
            if l.isLockstepStallRisk != r.isLockstepStallRisk {
                return l.isLockstepStallRisk ? l : r
            }
            if l.rttMs != r.rttMs {
                return l.rttMs >= r.rttMs ? l : r
            }
            return l.jitterMs >= r.jitterMs ? l : r
        }
    }
}

// MARK: - Discovered Game Lobby Model

/// An active Classic Mac AppleTalk LAN game lobby discovered via NBP
/// (*Inside AppleTalk*, 2nd Ed., Ch. 7) and optionally enriched with live AEP latency metrics.
public struct NetworkMapGameLobby: Identifiable, Equatable, Hashable, Sendable, Codable {
    /// Stable deduplication key combining host socket address, NBP type, and object name.
    public let id: String
    /// Canonical human-friendly game title (e.g., `"Marathon 2"`, `"Bolo"`, `"Spectre Supreme"`).
    public let gameTitle: String
    /// Raw NBP object name advertised by the hosting Mac (e.g., `"Quadra 800"` or `"Bob's Game"`).
    public let lobbyName: String
    /// Raw NBP entity type string registered on the wire (e.g., `"Marathon 2"`).
    public let nbpType: String
    /// AppleTalk zone name (`"*"` on routerless cables).
    public let zone: String
    /// Host 16-bit AppleTalk network number.
    public let network: UInt16
    /// Host 8-bit AppleTalk node ID.
    public let node: UInt8
    /// Registered DDP socket number where the game lobby listens.
    public let socket: UInt8
    /// Local capture/transport interface where this lobby was observed.
    public let interfaceName: String
    /// Latest live AEP Echo RTT/jitter measurement for this host, if available.
    public let latency: NetworkMapGameLatencyMetrics?

    /// Creates a game lobby descriptor from NBP discovery fields and optional AEP latency.
    public init(
        gameTitle: String,
        lobbyName: String,
        nbpType: String,
        zone: String = "*",
        network: UInt16,
        node: UInt8,
        socket: UInt8,
        interfaceName: String = "",
        latency: NetworkMapGameLatencyMetrics? = nil
    ) {
        let normalizedZone = zone.isEmpty ? "*" : zone
        let normalizedTitle = gameTitle.isEmpty ? NBPZoneEntity.friendlyTypeName(forType: nbpType) : gameTitle
        self.id = "\(network).\(node).\(socket):\(nbpType.lowercased()):\(lobbyName.lowercased())"
        self.gameTitle = normalizedTitle
        self.lobbyName = lobbyName
        self.nbpType = nbpType
        self.zone = normalizedZone
        self.network = network
        self.node = node
        self.socket = socket
        self.interfaceName = interfaceName
        self.latency = latency
    }

    /// Creates a game lobby descriptor directly from a classified ``NBPZoneEntity``.
    public init(entity: NBPZoneEntity, latency: NetworkMapGameLatencyMetrics? = nil) {
        self.init(
            gameTitle: entity.friendlyTypeName,
            lobbyName: entity.object,
            nbpType: entity.type,
            zone: entity.zone,
            network: entity.network,
            node: entity.node,
            socket: entity.socket,
            interfaceName: entity.interface,
            latency: latency
        )
    }

    /// Full `net.node.socket` DDP internet socket address string.
    public var addressString: String {
        "\(network).\(node).\(socket)"
    }

    /// Short `net.node` key used to look up per-host AEP Echo latency measurements.
    public var nodeAddressKey: String {
        "\(network).\(node)"
    }

    /// True when live AEP latency indicates lockstep stall risk on this host's link.
    public var isLockstepStallRisk: Bool {
        latency?.isLockstepStallRisk ?? false
    }

    /// Crisp 1-line Classic Mac Platinum tooltip text combining game title, optional zone,
    /// and live AEP RTT/jitter (e.g., `"Marathon 2 — 12 ms (±2 ms)"` or
    /// `"Marathon 2 (Alice Lab) — 18 ms (±2 ms)"`).
    public var tooltipLine: String {
        let zoneSuffix = (!zone.isEmpty && zone != "*") ? " (\(zone))" : ""
        if let latency {
            let riskSuffix = latency.isLockstepStallRisk ? " · Lockstep risk" : ""
            return "\(gameTitle)\(zoneSuffix) — \(latency.compactSummary)\(riskSuffix)"
        }
        return "\(gameTitle)\(zoneSuffix)"
    }
}

// MARK: - Zero-Idle-CPU Periodic AEP Game Latency Monitor

/// Pure-Swift, non-blocking periodic AEP Echo latency & jitter monitor for active LAN game lobbies.
///
/// Design invariants:
/// - **0% idle CPU:** When no game lobbies are active (`targets.isEmpty`), no background `Task`
///   runs and no timers fire.
/// - **Cooperative-pool safe:** Uses `Task.sleep(for:)` and an async `probe` closure (defaulting
///   to ``AEPPingClient`` over non-blocking `AppleTalkDatagramIO`), never blocking POSIX threads.
/// - **Sliding window:** Retains the last `maxWindowSize` probe outcomes per `net.node` host so
///   mean RTT, consecutive-delta jitter, and packet loss track live link conditions smoothly.
public actor NetworkMapGameLatencyMonitor {
    /// A unique game-hosting AppleTalk node targeted by AEP Echo monitoring (SAS socket 4).
    public struct Target: Hashable, Sendable {
        /// Stable `net.node` lookup key matching ``NetworkMapGameLobby/nodeAddressKey``.
        public let nodeKey: String
        /// Host 16-bit AppleTalk network number.
        public let network: UInt16
        /// Host 8-bit AppleTalk node ID.
        public let node: UInt8
        /// Interface/transport spec used to reach this host (e.g., `"en0"`, `"p2p:peer-id"`).
        public let interfaceName: String

        /// Echoer destination address (`net.node.4`, *Inside AppleTalk*, 2nd Ed., Ch. 6 p. 6-2).
        public var echoAddress: AppleTalkAddress {
            AppleTalkAddress(network: network, node: node, socket: AEPConstants.echoerSocket)
        }

        public init(network: UInt16, node: UInt8, interfaceName: String = "") {
            self.nodeKey = "\(network).\(node)"
            self.network = network
            self.node = node
            self.interfaceName = interfaceName
        }
    }

    private struct WindowSample: Sendable {
        /// Measured RTT in milliseconds, or `nil` when the AEP Echo Request timed out.
        let rttMs: Double?
    }

    /// Async single-ping probe returning RTT in milliseconds on Echo Reply, or `nil` on timeout.
    public typealias ProbeHandler = @Sendable (Target) async -> Double?

    /// Notification callback fired whenever aggregated latency metrics change.
    public typealias UpdateHandler = @Sendable ([String: NetworkMapGameLatencyMetrics]) -> Void

    private let pollInterval: Duration
    private let maxWindowSize: Int
    private let probe: ProbeHandler
    private var onUpdate: UpdateHandler?

    private var activeTargets: [String: Target] = [:]
    private var sampleWindows: [String: [WindowSample]] = [:]
    private var cachedMetrics: [String: NetworkMapGameLatencyMetrics] = [:]
    private var pollTask: Task<Void, Never>?

    /// Creates a new latency monitor. Starts completely idle until non-empty targets are supplied.
    ///
    /// - Parameters:
    ///   - pollInterval: Delay between periodic AEP Echo sweeps while game lobbies are active (default 3s).
    ///   - maxWindowSize: Number of recent probes retained per host for RTT/jitter/loss computation (default 8).
    ///   - probe: Non-blocking async AEP Echo probe implementation.
    ///   - onUpdate: Optional callback invoked whenever the metrics dictionary updates.
    public init(
        pollInterval: Duration = .seconds(3),
        maxWindowSize: Int = 8,
        probe: @escaping ProbeHandler,
        onUpdate: UpdateHandler? = nil
    ) {
        self.pollInterval = pollInterval
        self.maxWindowSize = max(2, maxWindowSize)
        self.probe = probe
        self.onUpdate = onUpdate
    }

    /// True while a background polling loop is active (strictly `false` when no games are active).
    public var isMonitoring: Bool {
        pollTask != nil
    }

    /// Installs or replaces the metrics update callback.
    public func setUpdateHandler(_ handler: UpdateHandler?) {
        self.onUpdate = handler
    }

    /// Replaces the set of active game-lobby host targets.
    ///
    /// - When `targets` is empty, immediately cancels the polling loop (guaranteeing 0% idle CPU)
    ///   and clears stale sample windows.
    /// - When `targets` is non-empty, prunes vanished hosts and starts the periodic AEP Echo loop
    ///   if it is not already running.
    public func updateTargets(_ targets: [Target]) {
        var nextTargets: [String: Target] = [:]
        for target in targets {
            nextTargets[target.nodeKey] = target
        }

        guard !nextTargets.isEmpty else {
            let hadState = !activeTargets.isEmpty || !cachedMetrics.isEmpty || pollTask != nil
            pollTask?.cancel()
            pollTask = nil
            activeTargets.removeAll()
            sampleWindows.removeAll()
            cachedMetrics.removeAll()
            if hadState {
                onUpdate?([:])
            }
            return
        }

        // Prune hosts whose game lobbies disappeared.
        let activeKeys = Set(nextTargets.keys)
        var metricsChanged = false
        for key in Array(sampleWindows.keys) where !activeKeys.contains(key) {
            sampleWindows.removeValue(forKey: key)
            if cachedMetrics.removeValue(forKey: key) != nil {
                metricsChanged = true
            }
        }
        activeTargets = nextTargets
        if metricsChanged {
            onUpdate?(cachedMetrics)
        }

        // Start polling loop only when transitioning from idle -> active.
        if pollTask == nil {
            let interval = pollInterval
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { break }
                    await self.probeAllActiveTargetsOnce()
                    if Task.isCancelled { break }
                    guard await self.hasTargets() else { break }
                    try? await Task.sleep(for: interval)
                }
                await self?.clearTaskIfFinished()
            }
        }
    }

    /// Runs a single non-blocking AEP Echo sweep across all currently active game targets.
    public func probeAllActiveTargetsOnce() async {
        let targets = Array(activeTargets.values).sorted { $0.nodeKey < $1.nodeKey }
        guard !targets.isEmpty else { return }

        var changed = false
        for target in targets {
            if Task.isCancelled { break }
            // Confirm target is still active before dispatching probe.
            guard activeTargets[target.nodeKey] != nil else { continue }
            let rttMs = await probe(target)
            if Task.isCancelled { break }
            guard activeTargets[target.nodeKey] != nil else { continue }
            if recordSampleInternal(nodeKey: target.nodeKey, rttMs: rttMs) {
                changed = true
            }
        }
        if changed {
            onUpdate?(cachedMetrics)
        }
    }

    /// Manually records a single AEP Echo outcome (`rttMs` or `nil` for timeout) for `nodeKey`.
    public func recordSample(nodeKey: String, rttMs: Double?) {
        if recordSampleInternal(nodeKey: nodeKey, rttMs: rttMs) {
            onUpdate?(cachedMetrics)
        }
    }

    /// Seeds deterministic latency metrics (e.g., for offline demo/screenshot capture)
    /// without starting any background polling task.
    public func seedMetrics(_ metrics: [String: NetworkMapGameLatencyMetrics]) {
        pollTask?.cancel()
        pollTask = nil
        activeTargets.removeAll()
        sampleWindows.removeAll()
        cachedMetrics = metrics
        onUpdate?(cachedMetrics)
    }

    /// Returns the latest computed latency metrics for a `(network, node)` pair, if available.
    public func metrics(forNetwork network: UInt16, node: UInt8) -> NetworkMapGameLatencyMetrics? {
        cachedMetrics["\(network).\(node)"]
    }

    /// Returns a snapshot of all currently tracked game-host AEP latency metrics.
    public func allMetrics() -> [String: NetworkMapGameLatencyMetrics] {
        cachedMetrics
    }

    /// Stops monitoring immediately and releases all cached state (0% idle CPU).
    public func stop() {
        pollTask?.cancel()
        pollTask = nil
        activeTargets.removeAll()
        sampleWindows.removeAll()
        cachedMetrics.removeAll()
    }

    private func hasTargets() -> Bool {
        !activeTargets.isEmpty
    }

    private func clearTaskIfFinished() {
        if activeTargets.isEmpty {
            pollTask = nil
        }
    }

    @discardableResult
    private func recordSampleInternal(nodeKey: String, rttMs: Double?) -> Bool {
        var window = sampleWindows[nodeKey] ?? []
        window.append(WindowSample(rttMs: rttMs))
        if window.count > maxWindowSize {
            window.removeFirst(window.count - maxWindowSize)
        }
        sampleWindows[nodeKey] = window

        let successes = window.compactMap(\.rttMs)
        let timeouts = window.count - successes.count
        let updated = NetworkMapGameLatencyMetrics.compute(fromSamplesMs: successes, timeouts: timeouts)
        let previous = cachedMetrics[nodeKey]
        if let updated {
            cachedMetrics[nodeKey] = updated
        } else {
            cachedMetrics.removeValue(forKey: nodeKey)
        }
        return previous != cachedMetrics[nodeKey]
    }
}
