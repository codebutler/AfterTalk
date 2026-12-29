#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.handlers")

// MARK: - AEP Handler

/// Handles AEP Echo Requests (DDP type 4)
public struct AEPHandler: BackgroundPacketHandler {
    public init() {}

    public func handle(_ packet: IncomingPacket, using dispatcher: AppleTalkPacketDispatcher) async -> PacketHandlerResult {
        let datagram = packet.datagram

        // Inside AppleTalk Ch. 6: Echoer only responds on DDP socket 4
        guard datagram.destinationSocket == AEPConstants.echoerSocket else {
            return .ignored
        }

        // Use AEPPacketBuilder for validation (pure logic)
        let validation = AEPPacketBuilder.validateEchoRequest(datagram)
        guard case .echoRequest(let echoData) = validation else {
            return .ignored
        }

        // Calculate reply destination (pure logic)
        let serverNode = await dispatcher.serverNode
        let destination = AEPPacketBuilder.replyDestination(for: datagram, localNode: serverNode)

        logger.trace("AEP: Echo Request, responding to node \(destination.node):\(destination.socket)")

        // Build the reply packet (pure logic)
        let reply = AEPPacketBuilder.echoReplyPacket(echoData: echoData)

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

/// Handles inbound ASP `SPTickle` requests (function `5`) per *Inside AppleTalk, Second Edition*,
/// Chapter 11 ("Session Maintenance", pp. 11-34–11-35, Fig. 11-14) and verified against Classic
/// Mac OS System 7.6.1 `.XPP` (`DRVR:40`, `0xaa0..0xae2`).
///
/// Receiving a valid `SPTickle` from the open session's server session socket (SSS) refreshes the
/// local 120-second session maintenance timer (`0x1c20` = 7,200 VBL ticks in `.XPP` `0xaca`) and
/// **MUST NOT** send an ATP `TResp`. Classic Mac OS AppleShare servers transmit Tickles via a
/// single infinite-retry ATP `NSendRequest` (`bitmap = 0x00`, `retryCount = 0xFFFF`, `30 s`);
/// transmitting an ATP `TResp` terminates the server's tickle loop.
public struct TickleHandler: BackgroundPacketHandler {
    public init() {}

    /// Validate an inbound ASP `SPTickle` request, refresh the session idle timer, and consume it
    /// without transmitting an ATP `TResp` (*Inside AppleTalk, 2nd Ed.* Ch. 11 p. 11-35; System 7.6.1
    /// `.XPP` `DRVR:40` `0xaa0..0xae2`).
    public func handle(_ packet: IncomingPacket, using dispatcher: AppleTalkPacketDispatcher) async -> PacketHandlerResult {
        guard let atpHeader = packet.atpHeader,
              ATPPacketBuilder.functionType(from: atpHeader.control) == .request else {
            return .ignored
        }

        let function = ASPPacketBuilder.functionCode(from: atpHeader.userBytes)
        guard function == ASPPacketBuilder.FunctionCode.tickle.rawValue else {
            return .ignored
        }

        // Extract session ID from ATP user byte 1 (Inside AppleTalk Ch. 11 Fig. 11-14).
        let reqSessionID = ASPPacketBuilder.sessionID(from: atpHeader.userBytes)
        let currentSession = await dispatcher.sessionID

        // Inside AppleTalk, 2nd Ed., Ch. 9 p. 9-17 & Ch. 11 pp. 11-9, 11-35: ASP fixes the
        // destination socket (`WSS`) for server-to-workstation Tickles, not the source socket
        // they leave from (real Classic Mac servers often send from `SLS` or ephemeral ATP
        // requesting sockets while `SSS` differs). Enforce server net/node (+ bound hardware
        // MAC checked in `AppleTalkPacketDispatcher.dispatch`) via `isFromServerNode`.
        guard currentSession != 0, reqSessionID == currentSession,
              await dispatcher.isFromServerNode(packet.datagram) else {
            logger.trace("-> Ignoring Tickle (not our session's server, ours=\(currentSession))")
            return .consumed
        }

        // System 7.6.1 .XPP (DRVR:40, 0xaa0..0xae2): reset the 120 s (0x1c20 VBL ticks)
        // session maintenance timer and do NOT emit an ATP TResp.
        await dispatcher.refreshLastHeardFromServer()
        logger.trace("-> Received Tickle for session \(reqSessionID); refreshed session idle timer (no TResp)")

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
        // Inside AppleTalk, 2nd Ed., Ch. 9 p. 9-17 & Ch. 11 p. 11-8 (Fig. 11-3): server-initiated
        // CloseSess targets the workstation's WSS, but may originate from the server's SLS or an
        // ephemeral ATP requesting socket rather than SSS. Validate server node + bound link MAC
        // via `isFromServerNode` so forged packets from third stations are still rejected.
        let currentSession = await dispatcher.sessionID
        guard currentSession != 0, reqSessionID == currentSession,
              await dispatcher.isFromServerNode(datagram) else {
            logger.debug("-> Ignoring CloseSession for session \(reqSessionID) from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")
            return .consumed
        }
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

        // The server closed our session (ASP: the workstation closes it at
        // once and tells its client).
        await dispatcher.peerClosedSession()

        return .consumed
    }
}

// MARK: - Attention Handler

/// Handles ASP Attention requests (function 8, Inside AppleTalk 11-36): an
/// ATP ALO request whose user bytes are the function, the session ID and the
/// 2-byte attention code. Accepted only for our session and from its server
/// session socket, as CloseSess is; anyone else's is dropped without a
/// reply. Every accepted one is answered (AttentionReply: an ATP response
/// with zero user bytes), retransmissions included; the dispatcher reports
/// each attention once.
public struct AttentionHandler: BackgroundPacketHandler {
    public static let function: UInt8 = 8

    public init() {}

    public func handle(_ packet: IncomingPacket, using dispatcher: AppleTalkPacketDispatcher) async -> PacketHandlerResult {
        guard let atpHeader = packet.atpHeader,
              ATPPacketBuilder.functionType(from: atpHeader.control) == .request else {
            return .ignored
        }
        guard ASPPacketBuilder.functionCode(from: atpHeader.userBytes) == Self.function else {
            return .ignored
        }
        let reqSessionID = ASPPacketBuilder.sessionID(from: atpHeader.userBytes)
        let datagram = packet.datagram
        // Inside AppleTalk, 2nd Ed., Ch. 9 p. 9-17 & Ch. 11 p. 11-36: SPAttention targets the
        // workstation's WSS, while the server may transmit from SLS or an ephemeral ATP requesting
        // socket (`PSendRequest`). Validate server node + bound hardware MAC via `isFromServerNode`.
        let currentSession = await dispatcher.sessionID
        guard currentSession != 0, reqSessionID == currentSession,
              await dispatcher.isFromServerNode(datagram) else {
            logger.debug("-> Ignoring Attention for session \(reqSessionID) from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")
            return .consumed
        }
        let code = UInt16(truncatingIfNeeded: atpHeader.userBytes)
        let serverNode = await dispatcher.serverNode
        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode != 0 ? datagram.sourceNode : serverNode,
            socket: datagram.sourceSocket
        )
        let response = buildATPResponse(transactionID: atpHeader.transactionID, userBytes: 0, payload: Data(), endOfMessage: true)
        do {
            try await dispatcher.sendDDP(
                destination: destination,
                sourceSocket: dispatcher.sourceSocket,
                protocolType: ATPConstants.protocolType,
                payload: response
            )
        } catch {
            logger.warning("Attention: Failed to send AttentionReply: \(error)")
        }
        let isNew = await dispatcher.attentionArrived(transactionID: atpHeader.transactionID, code: code)
        logger.debug("-> Attention 0x\(String(code, radix: 16)) for session \(reqSessionID)\(isNew ? "" : " (retransmission)")")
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
