// PacketMonitorService.swift
// AfterTalkDaemon

#if !os(WASI)

import AFPSession
import AppleTalkCore
import Foundation

/// The packets that the monitor saw last. They stay when the monitor stops.
actor PacketBuffer {
    static let capacity = 2000

    private(set) var snapshot = DaemonSupervisor.PacketBufferSnapshot()
    private var nextID: UInt64 = 1
    /// The monitor that fills this buffer. A second one would mix the packets of two networks.
    private var monitorID: String?

    /// Gives the buffer to a monitor until ``release()``.
    func claim(for id: String) throws {
        if let monitorID {
            throw DaemonError.operationFailed("A packet monitor is already running ('\(monitorID)'). Stop it first.")
        }
        monitorID = id
    }

    func release() {
        monitorID = nil
    }

    func begin(interface: String, modeLabel: String, protocols: Set<AppleTalkPacketProtocol>) {
        snapshot.isCapturing = true
        snapshot.interface = interface
        snapshot.modeLabel = modeLabel
        setFilters(protocols)
    }

    func end() {
        snapshot.isCapturing = false
    }

    func allocateID() -> UInt64 {
        defer { nextID += 1 }
        return nextID
    }

    func append(_ packet: DecodedAppleTalkPacket) {
        snapshot.totalCaptured += 1
        snapshot.packets.append(packet)
        if snapshot.packets.count > Self.capacity {
            snapshot.packets.removeFirst(snapshot.packets.count - Self.capacity)
        }
    }

    func clear() {
        snapshot.packets.removeAll(keepingCapacity: true)
        snapshot.totalCaptured = 0
        // `nextID` goes on: a client that watches the packets asks for those after the last it got.
        snapshot.selectedPacketID = nil
    }

    func select(_ id: UInt64?) {
        snapshot.selectedPacketID = id
    }

    /// - Parameter protocols: Empty for all.
    func setFilters(_ protocols: Set<AppleTalkPacketProtocol>) {
        snapshot.activeProtocolFilter = protocols
    }
}

/// Watches the packets on a network.
final class PacketMonitorService: ManagedService {
    static let kind = DaemonServiceKind.packetMonitor

    let id: String
    private let packets: PacketBuffer
    private let changed: @Sendable (String) async -> Void

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let packets = start.packets
        let protocols = try Self.filter(in: start.config)
        try await packets.claim(for: start.id)
        parts.add { await packets.release() }
        let network = try await start.openAppleTalk(
            try DaemonTransportSpec.decodeChecked(from: start.config["transport"]), socket: 0x20, parts: &parts
        )
        await packets.begin(
            interface: network.interface,
            modeLabel: network.localEtherTalk != nil ? "Raw EtherTalk" : "DDP",
            protocols: protocols
        )
        let task = Task { [weak supervisor = start.supervisor] in
            while !Task.isCancelled {
                guard let supervisor else { break }
                if let etherTalk = network.localEtherTalk {
                    guard let frame = try? await etherTalk.readFrame() else {
                        try? await Task.sleep(for: .milliseconds(5))
                        continue
                    }
                    await etherTalk.clearPendingDatagrams()
                    if let packet = AppleTalkPacketDecoder.decodeFrame(
                        frame, timestamp: Date(), interface: network.interface, id: await packets.allocateID()
                    ) {
                        await supervisor.appendBufferedPacket(packet)
                    }
                } else {
                    guard let datagram = try? await network.io.readDDP() else {
                        try? await Task.sleep(for: .milliseconds(10))
                        continue
                    }
                    await supervisor.appendBufferedPacket(AppleTalkPacketDecoder.decodeDatagram(
                        datagram, timestamp: Date(), interface: network.interface, id: await packets.allocateID()
                    ))
                }
            }
        }
        parts.add {
            task.cancel()
            await packets.end()
        }
        id = start.id
        self.packets = packets
        changed = start.changed
    }

    private static func filter(in values: [String: DaemonValue]) throws -> Set<AppleTalkPacketProtocol> {
        do {
            return try AppleTalkPacketProtocol.filter(
                named: values["protocols"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        } catch {
            throw DaemonError.invalidArgument(error.localizedDescription)
        }
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodePacketBuffer(await packets.snapshot)
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        let fields: [String: DaemonValue]
        switch action.name {
        case "clear":
            await packets.clear()
            fields = ["action": "clear", "ok": true]
        case "select_packet":
            let packetID: UInt64? = try DaemonServiceConfigParser.optionalInteger(
                action.params["packet_id"], "packet_id", in: 0...UInt64(Int.max)
            )
            await packets.select(packetID)
            fields = ["selected_packet_id": packetID.map { .int(Int($0)) } ?? .null]
        case "set_filters":
            await packets.setFilters(try Self.filter(in: action.params))
            let filters = await packets.snapshot.activeProtocolFilter
            fields = [
                "action": "set_filters",
                "active_filters": .array(filters.map(\.displayLabel).sorted().map { .string($0) }),
                "ok": true,
            ]
        default:
            return nil
        }
        await changed("packets")
        return answer(fields)
    }
}

#endif
