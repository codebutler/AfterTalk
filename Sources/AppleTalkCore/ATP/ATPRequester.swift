// ATPRequester.swift
// AppleTalkCore
//
// The asking half of the AppleTalk Transaction Protocol, for the many protocols whose answers fit in
// one packet. ASP and PAP, whose answers take up to eight, have their own.
//
// - Inside AppleTalk, Second Edition (1990), Chapter 9: AppleTalk Transaction Protocol
//   (retries pp. 9-5 to 9-6, TRel pp. 9-6 to 9-7, the requester's part pp. 9-22 to 9-23)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Why a transaction got no answer.
public enum ATPRequesterError: Error, Sendable, Equatable {
    /// No answer arrived in time, however often the request was sent.
    case timeout
    /// The packet to send is not a transaction request.
    case notARequest
}

extension AppleTalkDatagramIO {
    /// Ask a server something that it answers with one packet, and return that packet.
    ///
    /// The request is sent again every `retryInterval`, with the same transaction ID, until the answer
    /// arrives (Ch. 9 p. 9-5). An answer counts only if it comes from the socket that was asked and
    /// carries the ID of the request: anyone on the network can send a TResp.
    /// - Parameters:
    ///   - request: A TReq from ``ATPPacketBuilder/requestPacket(transactionID:userBytes:payload:exactlyOnce:bitmap:)``.
    ///     If it is exactly-once, the server is told with a TRel that the answer arrived.
    ///   - server: The server's socket.
    ///   - localSocket: The socket to send from. No one else may read from this transport meanwhile.
    ///   - retryInterval: How long to wait for an answer before sending the request again.
    ///   - timeout: How long to try in all.
    /// - Throws: ``ATPRequesterError/timeout``, `CancellationError`, or the transport's error.
    public func atpRequest(
        _ request: Data,
        to server: AppleTalkAddress,
        from localSocket: UInt8,
        retryInterval: Duration = .seconds(1),
        timeout: Duration
    ) async throws -> ATPHeader {
        guard let sent = ATPHeader(data: request), sent.isRequest else { throw ATPRequesterError.notARequest }
        func send(_ packet: Data) async throws {
            try await sendDDP(
                destination: server, sourceSocket: localSocket, protocolType: DDPConstants.protocolATP, payload: packet
            )
        }

        try await send(request)
        let deadline = ContinuousClock.now + timeout
        var retryAt = ContinuousClock.now + retryInterval
        while true {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            guard now < deadline else { throw ATPRequesterError.timeout }
            if now >= retryAt {
                // A retry that can't be sent is like one that got lost.
                try? await send(request)
                retryAt = now + retryInterval
            }
            guard let datagram = try await nextDatagram(before: min(deadline, retryAt)) else {
                // Some transports answer "nothing yet" at once.
                try await Task.sleep(for: .milliseconds(2))
                continue
            }
            guard datagram.protocolType == DDPConstants.protocolATP,
                  // 0: the transport did not say.
                  datagram.destinationSocket == localSocket || datagram.destinationSocket == 0,
                  datagram.sourceNode == server.node, datagram.sourceSocket == server.socket,
                  // Network 0 means "this network" (Ch. 4 p. 4-7).
                  datagram.sourceNet == server.network || datagram.sourceNet == 0 || server.network == 0,
                  let response = ATPHeader(data: datagram.payload), response.isResponse,
                  response.transactionID == sent.transactionID,
                  response.bitmapOrSeq == 0
            else { continue }

            if sent.isExactlyOnce {
                try? await send(ATPPacketBuilder.releasePacket(transactionID: sent.transactionID))
            }
            return response
        }
    }

    /// The next datagram, or `nil` if none arrives before the deadline. Also for transports whose
    /// `readDDP()` waits as long as it takes.
    public func nextDatagram(before deadline: ContinuousClock.Instant) async throws -> AppleTalkDatagram? {
        if let local = self as? LocalAppleTalkService {
            return try await local.readDDP(until: deadline)
        }
        return try await withThrowingTaskGroup(of: AppleTalkDatagram?.self) { group in
            group.addTask { try await self.readDDP() }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }
}
