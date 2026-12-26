// VirtualEthernetHub.swift
// WebBridge
//
// IEEE 802.1D-style transparent learning Layer-2 Ethernet switch/hub for
// connecting WebSocket browser stations (`AfterTalkEmbed.wasm`), embedded
// AFP servers, and LToUDP/AURP uplink bridges on an isolated virtual segment.
//
// Specification references:
// - IEEE 802.1D-2004, Clause 7.7 & 7.8 (Transparent Bridging: Learning & Forwarding)
// - Inside AppleTalk, Second Edition, Chapter 3 (EtherTalk Phase 2 multicast
//   09:00:07:FF:FF:FF and IEEE 802.3 framing)

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore

/// Snapshot of traffic and membership statistics for a `VirtualEthernetHub`.
public struct VirtualHubStats: Equatable, Sendable {
    /// Logical hub room name (default `"default"`).
    public let hubName: String
    /// Number of currently attached ports (WebSocket clients + uplinks + local servers).
    public let portCount: Int
    /// Number of currently learned unicast MAC entries in the forwarding database.
    public let learnedMACCount: Int
    /// Total valid Ethernet frames ingested across all ports.
    public let framesReceived: UInt64
    /// Total frame deliveries dispatched to destination ports.
    public let framesDelivered: UInt64
    /// Total frames dropped due to invalid length (< 14 or > 2048 bytes).
    public let framesDropped: UInt64

    public init(
        hubName: String,
        portCount: Int,
        learnedMACCount: Int,
        framesReceived: UInt64,
        framesDelivered: UInt64,
        framesDropped: UInt64
    ) {
        self.hubName = hubName
        self.portCount = portCount
        self.learnedMACCount = learnedMACCount
        self.framesReceived = framesReceived
        self.framesDelivered = framesDelivered
        self.framesDropped = framesDropped
    }
}

/// Transparent learning Layer-2 Ethernet switch (IEEE 802.1D Clause 7.7–7.8)
/// connecting arbitrary virtual stations in memory with zero root privileges.
///
/// ### Forwarding Invariants
/// 1. **Source Learning (Clause 7.8):** Every valid unicast source MAC learned from
///    an ingress frame is associated with its ingress `PortID`.
/// 2. **Unicast Forwarding (Clause 7.7):** If the destination MAC is unicast and
///    present in the forwarding database on a port other than the source port, the
///    frame is delivered **exclusively** to that destination port (unicast isolation).
/// 3. **Multicast / Unknown-Unicast Flooding:** If the destination MAC has the I/G
///    multicast/broadcast bit set (e.g., EtherTalk `09:00:07:FF:FF:FF` or Ethernet
///    broadcast `FF:FF:FF:FF:FF:FF`) or is unknown, the frame is flooded to every
///    other port (never echoed back to the ingress port).
/// 4. **Hub Isolation:** Independent `VirtualEthernetHub` instances (or distinct hub
///    names managed by `VirtualHubRegistry`) never leak traffic across segments.
public actor VirtualEthernetHub {
    /// Unique identifier for a port attached to this virtual Ethernet hub.
    public typealias PortID = UUID

    private struct Port {
        let id: PortID
        let label: String
        let deliver: @Sendable (Data) -> Void
    }

    /// Logical name of this virtual Ethernet segment.
    public nonisolated let name: String

    /// Maximum entries kept in the MAC learning table (prevents unbounded growth under spoof floods).
    public static let maxLearnedMACs = 1024

    private var ports: [PortID: Port] = [:]
    private var macTable: [MacAddress: PortID] = [:]
    private var framesReceived: UInt64 = 0
    private var framesDelivered: UInt64 = 0
    private var framesDropped: UInt64 = 0

    /// Create a new virtual Ethernet hub.
    ///
    /// - Parameter name: Logical segment name (default `"default"`).
    public init(name: String = "default") {
        self.name = name
    }

    /// Attach a station, WebSocket client, or bridge uplink to this virtual segment.
    ///
    /// - Parameters:
    ///   - label: Human-readable diagnostic label (e.g. `"ws-client"`, `"ltoudp"`, `"afp-server"`).
    ///   - deliver: Non-blocking callback invoked whenever a frame is forwarded to this port.
    /// - Returns: The assigned `PortID` used when transmitting frames and detaching.
    public func attach(
        label: String = "station",
        deliver: @escaping @Sendable (Data) -> Void
    ) -> PortID {
        let id = PortID()
        ports[id] = Port(id: id, label: label, deliver: deliver)
        return id
    }

    /// Detach a port and flush every MAC table entry previously learned on it.
    public func detach(_ portID: PortID) {
        ports.removeValue(forKey: portID)
        macTable = macTable.filter { $0.value != portID }
    }

    /// Submit an Ethernet frame from `sourcePortID` into the learning switch.
    ///
    /// Frames shorter than `14` bytes or longer than `WebBridgeFrameConstants.maxEthernetFrameSize`
    /// are dropped and counted in `framesDropped`.
    ///
    /// - Parameters:
    ///   - frame: Raw IEEE 802.3 / Ethernet frame bytes.
    ///   - sourcePortID: The port that transmitted the frame (excluded from delivery).
    public func forward(_ frame: Data, from sourcePortID: PortID) {
        guard ports[sourcePortID] != nil,
              let header = ParsedEthernetHeader.parse(frame) else {
            framesDropped &+= 1
            return
        }

        framesReceived &+= 1

        // IEEE 802.1D Clause 7.8: learn unicast source MAC → ingress port mapping.
        if header.isValidUnicastSource {
            if macTable[header.source] == nil, macTable.count >= Self.maxLearnedMACs {
                // Evict one entry when the table is full to keep memory strictly bounded.
                if let victim = macTable.keys.first {
                    macTable.removeValue(forKey: victim)
                }
            }
            macTable[header.source] = sourcePortID
        }

        // IEEE 802.1D Clause 7.7: deliver unicast directly when known; flood multicast/unknown.
        if !header.isMulticastDestination,
           let targetPortID = macTable[header.destination] {
            // Never echo a frame back onto its ingress port.
            if targetPortID != sourcePortID, let target = ports[targetPortID] {
                framesDelivered &+= 1
                target.deliver(frame)
            }
            return
        }

        // Flood multicast, broadcast, or unknown-unicast frames to all other attached ports.
        for (portID, port) in ports where portID != sourcePortID {
            framesDelivered &+= 1
            port.deliver(frame)
        }
    }

    /// Deliver a synthesized frame (such as an AARP proxy reply) directly to a single
    /// destination port without learning or flooding.
    public func deliverDirect(_ frame: Data, to portID: PortID) {
        guard let port = ports[portID],
              ParsedEthernetHeader.parse(frame) != nil else {
            framesDropped &+= 1
            return
        }
        framesDelivered &+= 1
        port.deliver(frame)
    }

    /// Return a point-in-time snapshot of hub membership and traffic statistics.
    public func stats() -> VirtualHubStats {
        VirtualHubStats(
            hubName: name,
            portCount: ports.count,
            learnedMACCount: macTable.count,
            framesReceived: framesReceived,
            framesDelivered: framesDelivered,
            framesDropped: framesDropped
        )
    }

    /// Create a `QueuedFrameDevice` attached as a port on this hub so a native Swift
    /// `AppleTalkNode` or `AFPServerCore` can participate directly on the same LAN as
    /// browser-hosted `AfterTalkEmbed.wasm` stations.
    ///
    /// - Parameter label: Diagnostic port label (e.g. `"afp-server"`).
    /// - Returns: The attached `PortID` and its wired `QueuedFrameDevice`.
    public func makeQueuedFrameDevice(label: String = "local-station") -> (portID: PortID, device: QueuedFrameDevice) {
        var assignedPortID: PortID?
        let box = PortIDBox()
        let device = QueuedFrameDevice { [weak self] frame in
            guard let self, let pid = box.get() else { return }
            Task { await self.forward(frame, from: pid) }
        }
        let pid = attach(label: label) { frame in
            device.deliver(frame)
        }
        assignedPortID = pid
        box.set(pid)
        return (assignedPortID!, device)
    }
}

/// Small lock-free-compatible box for safely initializing the circular reference
/// between `QueuedFrameDevice`'s transmit closure and its assigned `PortID`.
private final class PortIDBox: @unchecked Sendable {
    #if os(WASI)
    private var value: VirtualEthernetHub.PortID?
    func set(_ id: VirtualEthernetHub.PortID) { value = id }
    func get() -> VirtualEthernetHub.PortID? { value }
    #else
    private let lock = NSLock()
    private var value: VirtualEthernetHub.PortID?
    func set(_ id: VirtualEthernetHub.PortID) { lock.withLock { value = id } }
    func get() -> VirtualEthernetHub.PortID? { lock.withLock { value } }
    #endif
}

/// Registry managing one or more named `VirtualEthernetHub` segments so multiple
/// isolated virtual AppleTalk LANs can coexist on the same bridge server (e.g.
/// `/ws` uses `"default"`, `/ws?hub=lab` uses `"lab"`).
public actor VirtualHubRegistry {
    /// Maximum length of a hub name identifier.
    public static let maxHubNameLength = 32

    private var hubs: [String: VirtualEthernetHub] = [:]

    /// Create a registry pre-populated with a default hub.
    public init(defaultHub: VirtualEthernetHub = VirtualEthernetHub(name: "default")) {
        self.hubs[defaultHub.name] = defaultHub
    }

    /// Validate and normalize a hub identifier using explicit ASCII character checks
    /// (letters, digits, `-`, `_`, length 1..32; no regexes).
    public static func sanitizeHubName(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty, raw.count <= maxHubNameLength else {
            return "default"
        }
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            let isAllowed = (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A)          // A-Z
                || (v >= 0x61 && v <= 0x7A)          // a-z
                || v == 0x2D                         // -
                || v == 0x5F                         // _
            if !isAllowed { return "default" }
        }
        return raw.lowercased()
    }

    /// Return the hub for `name`, creating a fresh isolated hub if one does not exist yet.
    public func hub(named rawName: String? = nil) -> VirtualEthernetHub {
        let key = Self.sanitizeHubName(rawName)
        if let existing = hubs[key] {
            return existing
        }
        let created = VirtualEthernetHub(name: key)
        hubs[key] = created
        return created
    }

    /// Return statistics across all active hubs in deterministic name order.
    public func allStats() async -> [VirtualHubStats] {
        var result: [VirtualHubStats] = []
        for key in hubs.keys.sorted() {
            if let hub = hubs[key] {
                result.append(await hub.stats())
            }
        }
        return result
    }
}
