import Foundation
import AppleTalkCore
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.handlers")

// MARK: - AEP Handler

/// Handles AEP Echo Requests (DDP type 4)
public struct AEPHandler: BackgroundPacketHandler {
    public init() {}

    public func handle(_ packet: IncomingPacket, using dispatcher: AppleTalkPacketDispatcher) async -> PacketHandlerResult {
        let datagram = packet.datagram

        guard datagram.protocolType == AEPConstants.protocolType,
              datagram.payload.count >= 1,
              datagram.payload[0] == AEPConstants.echoRequest else {
            return .ignored
        }

        let serverNode = await dispatcher.serverNode
        let destNode = datagram.sourceNode != 0 ? datagram.sourceNode : serverNode

        logger.trace("AEP: Echo Request, responding to node \(destNode):\(datagram.sourceSocket)")

        var reply = Data([AEPConstants.echoReply])
        if datagram.payload.count > 1 {
            reply.append(datagram.payload.subdata(in: 1..<datagram.payload.count))
        }

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: destNode,
            socket: datagram.sourceSocket
        )

        do {
            try await dispatcher.sendDDP(
                destination: destination,
                sourceSocket: AEPConstants.echoerSocket,
                protocolType: AEPConstants.protocolType,
                payload: reply
            )
        } catch {
            logger.warning("AEP: Failed to send echo reply: \(error)")
        }

        return .consumed
    }
}

// MARK: - Tickle Handler

/// Handles ASP Tickle requests (function 5)
public struct TickleHandler: BackgroundPacketHandler {
    public init() {}

    public func handle(_ packet: IncomingPacket, using dispatcher: AppleTalkPacketDispatcher) async -> PacketHandlerResult {
        guard let atpHeader = packet.atpHeader,
              ATPPacketBuilder.functionType(from: atpHeader.control) == .request else {
            return .ignored
        }

        let function = ASPPacketBuilder.functionCode(from: atpHeader.userBytes)
        guard function == ASPPacketBuilder.FunctionCode.tickle.rawValue else {
            return .ignored
        }

        // Use ASPPacketBuilder for session ID extraction (no code duplication)
        let reqSessionID = ASPPacketBuilder.sessionID(from: atpHeader.userBytes)
        let currentSession = await dispatcher.sessionID
        let serverNode = await dispatcher.serverNode
        let sourceSocket = dispatcher.sourceSocket

        // Only respond to tickles for our session (or session 0 before established)
        guard reqSessionID == currentSession || currentSession == 0 else {
            logger.trace("-> Ignoring Tickle (wrong session, ours=\(currentSession))")
            return .ignored
        }

        let datagram = packet.datagram
        let destNode = datagram.sourceNode != 0 ? datagram.sourceNode : serverNode

        logger.trace("-> Responding to Tickle for session \(reqSessionID)")

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: destNode,
            socket: datagram.sourceSocket
        )

        // FIX: Echo back the userBytes (this was the bug - ASPClient was zeroing it)
        let response = buildATPResponse(
            transactionID: atpHeader.transactionID,
            userBytes: atpHeader.userBytes,
            payload: Data(),
            endOfMessage: true
        )

        do {
            try await dispatcher.sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: ATPConstants.protocolType,
                payload: response
            )
        } catch {
            logger.warning("Tickle: Failed to send response: \(error)")
        }

        return .consumed
    }
}

// MARK: - CloseSession Handler

/// Handles ASP CloseSession requests (function 1)
public struct CloseSessionHandler: BackgroundPacketHandler {
    public init() {}

    public func handle(_ packet: IncomingPacket, using dispatcher: AppleTalkPacketDispatcher) async -> PacketHandlerResult {
        guard let atpHeader = packet.atpHeader,
              ATPPacketBuilder.functionType(from: atpHeader.control) == .request else {
            return .ignored
        }

        let function = ASPPacketBuilder.functionCode(from: atpHeader.userBytes)
        guard function == ASPPacketBuilder.FunctionCode.closeSession.rawValue else {
            return .ignored
        }

        // Use ASPPacketBuilder for session ID extraction (no code duplication)
        let reqSessionID = ASPPacketBuilder.sessionID(from: atpHeader.userBytes)
        let datagram = packet.datagram
        let serverNode = await dispatcher.serverNode
        let sourceSocket = dispatcher.sourceSocket
        let destNode = datagram.sourceNode != 0 ? datagram.sourceNode : serverNode

        logger.trace("-> Responding to CloseSession for session \(reqSessionID)")

        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: destNode,
            socket: datagram.sourceSocket
        )

        let response = buildATPResponse(
            transactionID: atpHeader.transactionID,
            userBytes: 0,
            payload: Data(),
            endOfMessage: true
        )

        do {
            try await dispatcher.sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: ATPConstants.protocolType,
                payload: response
            )
        } catch {
            logger.warning("CloseSession: Failed to send response: \(error)")
        }

        return .consumed
    }
}

// MARK: - Helper

/// Build an ATP response packet using ATPPacketBuilder (no code duplication)
func buildATPResponse(transactionID: UInt16, userBytes: UInt32, payload: Data, endOfMessage: Bool) -> Data {
    return ATPPacketBuilder.responsePacket(
        transactionID: transactionID,
        sequenceNumber: 0,
        userBytes: userBytes,
        payload: payload,
        endOfMessage: endOfMessage
    )
}
