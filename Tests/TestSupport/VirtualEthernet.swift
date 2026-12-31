// VirtualEthernet.swift
// TestSupport

public import AppleTalkCore
public import Foundation

/// An in-memory Ethernet segment that joins AppleTalk stations in one process.
///
/// A port with a MAC address behaves like a switch port: it gets frames sent to that address and
/// every multicast or broadcast frame. A port without one behaves like a hub port and gets every
/// frame, leaving the station to filter. No port gets its own frames back.
public final class VirtualEthernet: @unchecked Sendable {
    private struct Port {
        let id: Int
        let mac: [UInt8]?
        let deliver: @Sendable (Data) -> Void
        let close: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var nextID = 0
    private var ports: [Port] = []
    private var taps: [@Sendable (Data) -> Void] = []
    private var shouldDrop: (@Sendable (Data) -> Bool)?
    private var forwarded = 0

    public init() {}

    // MARK: - Stations

    /// Plugs in a device. Pass its MAC address for a switch port, or nothing for a hub port.
    public func attach(mac: [UInt8]? = nil, capacity: Int = 512) -> QueuedFrameDevice {
        let id = takeID()
        let device = QueuedFrameDevice(capacity: capacity) { [weak self] frame in
            self?.send(frame, fromPort: id, mac: mac)
        }
        add(Port(id: id, mac: mac, deliver: { device.deliver($0) }, close: { device.close() }))
        return device
    }

    /// Plugs in a receiver that is not a `QueuedFrameDevice`. It sends with `forward(_:from:)`.
    public func add(mac: [UInt8], deliver: @escaping @Sendable (Data) -> Void) {
        add(Port(id: takeID(), mac: mac, deliver: deliver, close: {}))
    }

    /// An AppleTalk node with the MAC address `02:00:00:00:00:<last>`. Unless `limits` sets its own
    /// address probe interval, the node probes fast so that tests do not wait for it.
    public func node(_ last: UInt8, limits: AppleTalkNode.Limits = .init()) -> AppleTalkNode {
        let mac: [UInt8] = [0x02, 0, 0, 0, 0, last]
        var limits = limits
        if limits.aarpProbeIntervalSeconds == AppleTalkNode.Limits().aarpProbeIntervalSeconds {
            limits.aarpProbeIntervalSeconds = 0.005
        }
        return AppleTalkNode(device: attach(mac: mac), mac: mac, limits: limits)
    }

    /// Closes every attached device.
    public func closeAll() {
        for port in lock.withLock({ ports }) { port.close() }
    }

    // MARK: - Traffic

    /// Sends a frame as the station with MAC address `source`, which need not be attached.
    public func forward(_ frame: Data, from source: [UInt8]) {
        send(frame, fromPort: nil, mac: source)
    }

    /// Sees every frame that is sent, whatever its destination.
    public func tap(_ observe: @escaping @Sendable (Data) -> Void) {
        lock.withLock { taps.append(observe) }
    }

    /// Loses each frame for which `predicate` is true. Nil makes the cable reliable again.
    public func setDropPredicate(_ predicate: (@Sendable (Data) -> Bool)?) {
        lock.withLock { shouldDrop = predicate }
    }

    /// How many frames were sent so far, not counting lost ones.
    public var frameCount: Int {
        lock.withLock { forwarded }
    }

    // MARK: - Forwarding

    private func takeID() -> Int {
        lock.withLock {
            nextID += 1
            return nextID
        }
    }

    private func add(_ port: Port) {
        lock.withLock { ports.append(port) }
    }

    private func send(_ frame: Data, fromPort id: Int?, mac source: [UInt8]?) {
        // Shorter than an Ethernet header (6 + 6 + 2 bytes).
        guard frame.count >= 14 else { return }
        if let shouldDrop = lock.withLock({ shouldDrop }), shouldDrop(frame) { return }

        let destination = Array(frame.prefix(6))
        // IEEE 802.3: the low bit of the first address byte marks a group address.
        let isGroup = destination[0] & 0x01 != 0
        let (targets, observers) = lock.withLock {
            forwarded += 1
            let targets = ports.filter { port in
                guard port.id != id else { return false }
                guard let mac = port.mac else { return true }
                return mac != source && (isGroup || mac == destination)
            }
            return (targets, taps)
        }
        // Outside the lock: a receiver may answer at once.
        for observe in observers { observe(frame) }
        for port in targets { port.deliver(frame) }
    }
}
