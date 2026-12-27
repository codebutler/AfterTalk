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

/// AppleTalkDatagramIO that proxies all DDP I/O through XPC
public actor XPCDDPDatagramIO: AppleTalkSelfAddressingIO {
    private let socket: UInt8
    private var xpcConnection: XPCConnection<any AfterTalkDDPProtocol>?
    private var localAddress: AppleTalkAddress?
    private var isBound = false

    public init(socket: UInt8 = 244) {
        self.socket = socket
    }

    public func acquiredLocalAddress() async -> AppleTalkAddress? {
        localAddress
    }

    public func open(interface: String, promiscuous: Bool) async throws {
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

        localAddress = AppleTalkAddress(
            network: result.network,
            node: result.node,
            socket: result.socket
        )
        isBound = true

        logger.info("XPC DDP bound: \(result.network).\(result.node).\(result.socket) on \(interface)")
    }

    public func close() async {
        let wasBound = isBound
        isBound = false
        localAddress = nil
        guard let conn = xpcConnection else { return }
        xpcConnection = nil
        if wasBound {
            try? await conn.callVoid { proxy, reply in
                proxy.unbind(reply: reply)
            }
        }
        conn.invalidate()
    }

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
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        guard let xpcConnection else {
            throw XPCError.connectionInvalidated
        }
        let packet: XPCDDPPacket = try await xpcConnection.call { proxy, reply in
            proxy.recvPacket(reply: reply)
        }

        return AppleTalkDatagram(
            sourceNet: packet.sourceNetwork,
            sourceNode: packet.sourceNode,
            sourceSocket: packet.sourceSocket,
            destinationNet: localAddress?.network ?? 0,
            destinationNode: localAddress?.node ?? 0,
            destinationSocket: localAddress?.socket ?? 0,
            protocolType: packet.ddpType,
            payload: packet.data
        )
    }
}
#endif
