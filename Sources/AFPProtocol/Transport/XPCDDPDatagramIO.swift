// XPCDDPDatagramIO.swift
// AFPProtocol
//
// AppleTalkDatagramIO implementation that proxies DDP packet I/O
// through the AfterTalkHelper daemon via XPC.
// This allows AppleTalkTransport (and the full ATP/ASP/NBP stack)
// to work transparently over XPC without any changes.

#if os(macOS)
public import Foundation
public import AppleTalkCore
import Shared
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.xpcddp")

/// Sends and receives DDP packets through AfterTalkHelper, which has the rights that this needs on macOS.
public actor XPCDDPDatagramIO: AppleTalkSelfAddressingIO {
    private let socket: UInt8
    private var xpcConnection: XPCConnection<any AfterTalkDDPProtocol>?
    private var localAddress: AppleTalkAddress?
    private var localZone: String?
    private var trackedInterface: String?
    private var isBound = false
    private var pump: DatagramPump?

    public init(socket: UInt8 = 244) {
        self.socket = socket
    }

    deinit {
        // Also ends the read that the pump leaves waiting at the helper.
        xpcConnection?.invalidate()
    }

    public func acquiredLocalAddress() async -> AppleTalkAddress? {
        localAddress
    }

    /// The zone that the helper learned from a router while it bound the socket.
    public func localZoneName() async -> String? { localZone }

    public func open(interface: String, promiscuous: Bool) async throws {
        pump = nil
        if let existing = xpcConnection {
            xpcConnection = nil
            existing.invalidate()
        }

        let conn = XPCConnection<any AfterTalkDDPProtocol>(
            serviceName: AfterTalkHelperServiceName,
            interface: AfterTalkDDPXPC.interface()
        )
        xpcConnection = conn

        // Bind to the interface via XPC
        // The helper handles BPF/raw socket access, UDP tunnel binding, and AARP
        let bindSocket = self.socket
        let result: XPCDDPBindResult
        do {
            result = try await conn.call { proxy, reply in
                proxy.bind(interface: interface, socket: bindSocket, reply: reply)
            }
        } catch {
            if xpcConnection === conn {
                xpcConnection = nil
            }
            conn.invalidate()
            throw error
        }

        guard xpcConnection === conn else {
            conn.invalidate()
            throw XPCError.connectionInvalidated
        }

        localAddress = AppleTalkAddress(
            network: result.network,
            node: result.node,
            socket: result.socket
        )
        localZone = result.zoneName
        trackedInterface = interface
        isBound = true
        pump = DatagramPump { try await Self.receive(from: conn, interface: interface) }

        logger.info("XPC DDP bound: \(result.network).\(result.node).\(result.socket) on \(interface)")
    }

    public func close() async {
        let wasBound = isBound
        isBound = false
        localAddress = nil
        localZone = nil
        trackedInterface = nil
        pump = nil
        guard let conn = xpcConnection else { return }
        xpcConnection = nil
        if wasBound {
            try? await conn.callVoid { proxy, reply in
                proxy.unbind(reply: reply)
            }
        }
        conn.invalidate()
    }

    public nonisolated var isSingleSocketBound: Bool { true }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        // Already set during bind - the helper handles AARP / UDP binding
        if let existing = localAddress {
            localAddress = AppleTalkAddress(network: network, node: node, socket: existing.socket)
        }
    }

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard let xpcConnection else {
            throw XPCError.connectionInvalidated
        }
        let dest = XPCDDPAddress(
            network: destination.network,
            node: destination.node,
            socket: destination.socket
        )
        try await xpcConnection.callVoid { proxy, reply in
            proxy.sendPacket(dest: dest, ddpType: protocolType, data: payload, reply: reply)
        }
        if let trackedInterface {
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: trackedInterface,
                destinationNetwork: destination.network,
                destinationNode: destination.node
            )
        }
    }

    public func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        guard !payloads.isEmpty else { return }
        guard let xpcConnection else {
            throw XPCError.connectionInvalidated
        }
        let dest = XPCDDPAddress(
            network: destination.network,
            node: destination.node,
            socket: destination.socket
        )
        try await xpcConnection.callVoid { proxy, reply in
            proxy.sendPackets(dest: dest, ddpType: protocolType, payloads: payloads, reply: reply)
        }
        if let trackedInterface {
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: trackedInterface,
                destinationNetwork: destination.network,
                destinationNode: destination.node,
                count: UInt64(payloads.count)
            )
        }
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        guard let pump else {
            throw XPCError.connectionInvalidated
        }
        guard let datagram = try await pump.next() else { return nil }
        return AppleTalkDatagram(
            sourceNet: datagram.sourceNet,
            sourceNode: datagram.sourceNode,
            sourceSocket: datagram.sourceSocket,
            destinationNet: localAddress?.network ?? 0,
            destinationNode: localAddress?.node ?? 0,
            destinationSocket: localAddress?.socket ?? 0,
            protocolType: datagram.protocolType,
            payload: datagram.payload,
            linkSource: datagram.linkSource
        )
    }

    /// Asks the helper for one datagram. It answers when there is one, however long that takes.
    private static func receive(
        from connection: XPCConnection<any AfterTalkDDPProtocol>, interface: String
    ) async throws -> AppleTalkDatagram {
        let packet: XPCDDPPacket = try await connection.call { proxy, reply in
            proxy.recvPacket(reply: reply)
        }
        AppleTalkInterfaceTrafficRegistry.shared.recordRx(
            interface: interface,
            sourceNetwork: packet.sourceNetwork,
            sourceNode: packet.sourceNode
        )
        return AppleTalkDatagram(
            sourceNet: packet.sourceNetwork,
            sourceNode: packet.sourceNode,
            sourceSocket: packet.sourceSocket,
            // The helper only passes on what was sent to the bound socket. `readDDP()` fills this in.
            destinationNet: 0,
            destinationNode: 0,
            destinationSocket: 0,
            protocolType: packet.ddpType,
            payload: packet.data,
            linkSource: packet.linkSource.map { Array($0) }
        )
    }
}
#endif
