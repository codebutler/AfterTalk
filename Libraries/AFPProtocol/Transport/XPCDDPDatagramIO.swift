// XPCDDPDatagramIO.swift
// AFPProtocol
//
// AppleTalkDatagramIO implementation that proxies DDP packet I/O
// through the AfterTalkHelper daemon via XPC.
// This allows AppleTalkTransport (and the full ATP/ASP/NBP stack)
// to work transparently over XPC without any changes.

#if os(macOS)
import Foundation
import AppleTalkCore
import Shared
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.xpcddp")

/// AppleTalkDatagramIO that proxies all DDP I/O through XPC
public actor XPCDDPDatagramIO: AppleTalkDatagramIO {
    private let xpcConnection: XPCConnection<AfterTalkDDPProtocol>
    private var localAddress: AppleTalkAddress?
    private var isBound = false

    public init() {
        self.xpcConnection = XPCConnection<AfterTalkDDPProtocol>(
            serviceName: AfterTalkHelperServiceName,
            interface: AfterTalkDDPXPC.interface()
        )
    }

    public func open(interface: String, promiscuous: Bool) async throws {
        // Bind to the interface via XPC
        // The helper handles BPF/raw socket access and AARP
        let result: XPCDDPBindResult = try await xpcConnection.call { proxy, reply in
            proxy.bind(interface: interface, socket: 244, reply: reply)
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
        guard isBound else { return }
        try? await xpcConnection.callVoid { proxy, reply in
            proxy.unbind(reply: reply)
        }
        isBound = false
        xpcConnection.invalidate()
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        // Already set during bind - the helper handles AARP
        // Just update our local copy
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
        // Send each payload individually via XPC
        for payload in payloads {
            try await sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            )
        }
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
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
