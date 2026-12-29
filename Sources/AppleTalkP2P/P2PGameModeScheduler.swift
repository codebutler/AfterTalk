// P2PGameModeScheduler.swift
// AppleTalkP2P
//
// Always-on low-latency DDP priority classification and anti-starvation bounded
// priority queue for AfterTalk P2P egress (GitHub Issue #350).
//
// Protocol references (*Inside AppleTalk, Second Edition*, 1990):
// - Chapter 4 (Datagram Delivery Protocol, pp. 4-5–4-17) & Appendix C
//   (Fig. C-3 *DDP type field values*, p. C-7; Fig. C-4 *DDP socket numbers*, p. C-8):
//   - DDP type 1 (RTMP Data, SAS 1), type 5 (RTMP Request), type 2 (NBP, SAS 2),
//     and type 6 (ZIP, SAS 6) carry periodic routing, zone, and name-lookup chatter.
//   - DDP type 4 (AEP Echo, SAS 4) measures live round-trip latency and jitter.
//   - Classic Mac AppleTalk LAN multiplayer games (Marathon's DDP token ring using
//     application DDP types / DAS sockets 128...254, Bolo, Spectre, NetTrek, MazeWars+,
//     Warcraft II, Myth) transmit unbatched real-time DDP datagrams that stall visibly
//     if queued behind bursty NBP/RTMP/ZIP/printer background traffic over WAN WebRTC.
//
// Scheduling invariant:
// - Real-time game datagrams and AEP Echo probes always jump ahead of interactive
//   (ATP/ASP/AFP, ADSP, MacIP) and background (RTMP, NBP, ZIP, printer) datagrams.
// - Anti-starvation: after dispatching `maxConsecutiveHighPriorityBeforeBackground`
//   (default 8) consecutive non-background packets while `.background` is non-empty,
//   the scheduler yields 1 `.background` packet so RTMP/NBP/ZIP keepalives can never
//   starve even under a saturated AFP transfer or continuous game stream.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
public import AppleTalkCore

/// Priority class assigned to an egress AppleTalk DDP datagram on P2P links.
///
/// Lower raw values are dispatched ahead of higher raw values while preserving
/// strict FIFO ordering within each tier and bounded anti-starvation for `.background`.
public enum P2PDDPPriority: Int, Comparable, CaseIterable, Codable, Sendable {
    /// Unbatched real-time LAN game DDP datagrams (custom/app DDP types, active game lobby
    /// sockets) and AEP Echo probes (DDP type 4) used for live game latency tracking.
    case realtimeGame = 0
    /// Interactive session protocols (ATP/ASP/AFP, ADSP, MacIP).
    case interactive = 1
    /// Background control-plane and discovery chatter (RTMP, NBP, ZIP, printer spooling).
    case background = 2

    public static func < (lhs: P2PDDPPriority, rhs: P2PDDPPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Stateless classifier mapping an AppleTalk DDP datagram to its ``P2PDDPPriority`` tier
/// per *Inside AppleTalk, Second Edition* (1990), Appendix C Figs. C-3 & C-4.
public enum P2PGameModeClassifier {
    /// Classifies `datagram` for always-on low-latency P2P egress scheduling.
    ///
    /// Classification rules:
    /// 1. Background routing/discovery chatter (`RTMP` types 1/5, `NBP` type 2, `ZIP` type 6)
    ///    always maps to `.background` so periodic broadcasts never delay game ticks.
    /// 2. `AEP` Echo (DDP type 4, Ch. 6) and any datagram whose source or destination socket
    ///    matches a registered active `gameLobbySockets` entry maps to `.realtimeGame`.
    /// 3. Application-defined / custom DDP protocol types (`protocolType >= 8` except MacIP `22`,
    ///    e.g., Marathon's DDP token-ring protocol) map to `.realtimeGame` (App. C Fig. C-3:
    ///    types 1–7 are Apple-defined core protocols, 16+ are application/experimental).
    /// 4. `ATP` (type 3, including PAP/ASP/AFP), `ADSP` (type 7), and `MacIP` (type 22)
    ///    map to `.interactive`, unless explicitly targeted at a registered game socket or
    ///    known printer socket when deprioritized.
    public static func classify(
        _ datagram: DDPDatagram,
        gameLobbySockets: Set<UInt8> = [],
        printerSockets: Set<UInt8> = []
    ) -> P2PDDPPriority {
        // 1. Core AppleTalk control-plane chatter (Inside AppleTalk App. C Fig. C-3 p. C-7).
        switch datagram.protocolType {
        case DDPConstants.protocolRTMPData,
             DDPConstants.protocolRTMPRequest,
             DDPConstants.protocolNBP,
             DDPConstants.protocolZIP:
            return .background
        default:
            break
        }

        // 2. AEP Echo (DDP type 4, Ch. 6) -> always real-time so game latency stays accurate.
        if datagram.protocolType == DDPConstants.protocolAEP {
            return .realtimeGame
        }

        // 3. Explicit active game lobby socket match (registered from discovered NBP game entities).
        if !gameLobbySockets.isEmpty,
           (gameLobbySockets.contains(datagram.destination.socket)
            || gameLobbySockets.contains(datagram.source.socket)) {
            return .realtimeGame
        }

        // 4. Explicit printer socket deprioritization (PAP print spooling over ATP type 3).
        if datagram.protocolType == DDPConstants.protocolATP,
           !printerSockets.isEmpty,
           (printerSockets.contains(datagram.destination.socket)
            || printerSockets.contains(datagram.source.socket)) {
            return .background
        }

        // 5. Custom/application DDP protocol types (Marathon DDP, Bolo, Spectre, etc.):
        //    Inside AppleTalk App. C Fig. C-3 reserves 1..7 for core AppleTalk protocols;
        //    type 22 is MacIP. Other types >= 8 are application-level datagram protocols.
        if datagram.protocolType >= 8 && datagram.protocolType != DDPConstants.protocolIP {
            return .realtimeGame
        }

        // 6. Standard interactive session protocols (ATP/ASP/AFP, ADSP, MacIP).
        return .interactive
    }

    /// Convenience predicate returning `true` when `datagram` classifies as `.realtimeGame`.
    public static func isRealtimeGameDatagram(
        _ datagram: DDPDatagram,
        gameLobbySockets: Set<UInt8> = []
    ) -> Bool {
        classify(datagram, gameLobbySockets: gameLobbySockets) == .realtimeGame
    }
}

/// Telemetry counters recorded by ``P2PGameModePriorityQueue``.
public struct P2PGameModeQueueStats: Equatable, Sendable {
    public var realtimeDispatched: UInt64 = 0
    public var interactiveDispatched: UInt64 = 0
    public var backgroundDispatched: UInt64 = 0
    public var backgroundAntiStarvationDispatched: UInt64 = 0
    public var droppedBackground: UInt64 = 0

    public init(
        realtimeDispatched: UInt64 = 0,
        interactiveDispatched: UInt64 = 0,
        backgroundDispatched: UInt64 = 0,
        backgroundAntiStarvationDispatched: UInt64 = 0,
        droppedBackground: UInt64 = 0
    ) {
        self.realtimeDispatched = realtimeDispatched
        self.interactiveDispatched = interactiveDispatched
        self.backgroundDispatched = backgroundDispatched
        self.backgroundAntiStarvationDispatched = backgroundAntiStarvationDispatched
        self.droppedBackground = droppedBackground
    }

    /// Combines two telemetry snapshots (e.g., datagram service + attached router ports).
    public static func + (lhs: P2PGameModeQueueStats, rhs: P2PGameModeQueueStats) -> P2PGameModeQueueStats {
        P2PGameModeQueueStats(
            realtimeDispatched: lhs.realtimeDispatched &+ rhs.realtimeDispatched,
            interactiveDispatched: lhs.interactiveDispatched &+ rhs.interactiveDispatched,
            backgroundDispatched: lhs.backgroundDispatched &+ rhs.backgroundDispatched,
            backgroundAntiStarvationDispatched: lhs.backgroundAntiStarvationDispatched &+ rhs.backgroundAntiStarvationDispatched,
            droppedBackground: lhs.droppedBackground &+ rhs.droppedBackground
        )
    }
}

/// Bounded three-tier priority queue with anti-starvation for always-on P2P DDP egress.
///
/// Guarantees:
/// - `.realtimeGame` frames dequeue ahead of `.interactive`, which dequeue ahead of `.background`.
/// - Strict FIFO order is preserved within each priority tier.
/// - **Anti-starvation:** after `maxConsecutiveHighPriorityBeforeBackground` (default `8`)
///   consecutive non-background dispatches while `.background` is non-empty, 1 `.background`
///   frame is dispatched so RTMP/NBP/ZIP keepalives can never starve under saturated transfers.
/// - When the queue is saturated (`count >= maxDepth`), `.background` frames are shed first so
///   real-time game packets never stall behind NBP/RTMP/printer bursts.
public struct P2PGameModePriorityQueue<Element: Sendable>: Sendable {
    /// Default burst cap of consecutive non-background packets before guaranteeing 1 background slot.
    public static var defaultAntiStarvationBurstLimit: Int { 8 }

    public let maxDepth: Int
    public let maxConsecutiveHighPriorityBeforeBackground: Int
    private var realtime: [Element] = []
    private var interactive: [Element] = []
    private var background: [Element] = []
    private var consecutiveHigherPriorityDispatches: Int = 0
    public private(set) var stats = P2PGameModeQueueStats()

    public init(
        maxDepth: Int = 256,
        maxConsecutiveHighPriorityBeforeBackground: Int = P2PGameModePriorityQueue.defaultAntiStarvationBurstLimit
    ) {
        self.maxDepth = max(8, maxDepth)
        self.maxConsecutiveHighPriorityBeforeBackground = max(1, maxConsecutiveHighPriorityBeforeBackground)
    }

    /// Total number of queued elements across all three tiers.
    public var count: Int {
        realtime.count + interactive.count + background.count
    }

    /// True when no elements are queued in any tier.
    public var isEmpty: Bool {
        realtime.isEmpty && interactive.isEmpty && background.isEmpty
    }

    /// Enqueues `element` at `priority`, shedding the oldest `.background` item if saturated.
    ///
    /// Returns `true` if enqueued, or `false` if dropped because the queue is full of equal
    /// or higher-priority traffic.
    @discardableResult
    public mutating func enqueue(_ element: Element, priority: P2PDDPPriority) -> Bool {
        if count >= maxDepth {
            switch priority {
            case .realtimeGame:
                if !background.isEmpty {
                    background.removeFirst()
                    stats.droppedBackground &+= 1
                } else if !interactive.isEmpty {
                    interactive.removeFirst()
                } else {
                    realtime.removeFirst()
                }
            case .interactive:
                if !background.isEmpty {
                    background.removeFirst()
                    stats.droppedBackground &+= 1
                } else {
                    return false
                }
            case .background:
                stats.droppedBackground &+= 1
                return false
            }
        }

        switch priority {
        case .realtimeGame:
            realtime.append(element)
        case .interactive:
            interactive.append(element)
        case .background:
            background.append(element)
        }
        return true
    }

    /// Dequeues the next pending element respecting priority tiers, FIFO within each tier,
    /// and bounded anti-starvation for `.background` packets.
    public mutating func dequeue() -> (element: Element, priority: P2PDDPPriority)? {
        // Anti-starvation: after dispatching a bounded burst of higher-priority packets while
        // background control traffic is waiting, guarantee 1 background dispatch for RTMP/NBP/ZIP.
        if !background.isEmpty,
           consecutiveHigherPriorityDispatches >= maxConsecutiveHighPriorityBeforeBackground {
            consecutiveHigherPriorityDispatches = 0
            stats.backgroundDispatched &+= 1
            stats.backgroundAntiStarvationDispatched &+= 1
            return (background.removeFirst(), .background)
        }

        if !realtime.isEmpty {
            stats.realtimeDispatched &+= 1
            consecutiveHigherPriorityDispatches = background.isEmpty ? 0 : (consecutiveHigherPriorityDispatches + 1)
            return (realtime.removeFirst(), .realtimeGame)
        }
        if !interactive.isEmpty {
            stats.interactiveDispatched &+= 1
            consecutiveHigherPriorityDispatches = background.isEmpty ? 0 : (consecutiveHigherPriorityDispatches + 1)
            return (interactive.removeFirst(), .interactive)
        }
        if !background.isEmpty {
            consecutiveHigherPriorityDispatches = 0
            stats.backgroundDispatched &+= 1
            return (background.removeFirst(), .background)
        }
        return nil
    }

    /// Drains every queued element in priority + anti-starvation dispatch order.
    public mutating func drainAll() -> [(element: Element, priority: P2PDDPPriority)] {
        var out: [(element: Element, priority: P2PDDPPriority)] = []
        out.reserveCapacity(count)
        while let next = dequeue() {
            out.append(next)
        }
        return out
    }

    /// Removes all queued elements without resetting cumulative dispatch statistics.
    public mutating func removeAll() {
        realtime.removeAll(keepingCapacity: false)
        interactive.removeAll(keepingCapacity: false)
        background.removeAll(keepingCapacity: false)
        consecutiveHigherPriorityDispatches = 0
    }
}
