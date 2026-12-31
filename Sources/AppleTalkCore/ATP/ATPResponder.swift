// ATPResponder.swift
// AppleTalkCore
//
// The answering half of the AppleTalk Transaction Protocol, for any server that takes requests over
// ATP: it finds the requests in the received packets, and answers repeats of a request that must be
// carried out only once from the replies it keeps.
//
// - Inside AppleTalk, Second Edition (1990), Chapter 9: AppleTalk Transaction Protocol
//   (at-least-once pp. 9-5 to 9-6, exactly-once pp. 9-6 to 9-8, the responder's part pp. 9-24 to 9-25)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// A transaction request (TReq) as a server received it.
public struct ATPRequest: Sendable, Equatable, Identifiable {
    /// The packet: transaction ID, bitmap, user bytes and data.
    public let packet: ATPHeader
    /// The socket that asked. The answer goes there.
    public let requester: AppleTalkAddress
    /// The hardware address that the request came from, if the link has them.
    public let linkSource: [UInt8]?

    /// Names one transaction: a transaction ID is only unique for one requesting socket (Ch. 9 p. 9-8).
    public struct ID: Hashable, Sendable {
        let requester: AppleTalkAddress
        let transactionID: UInt16
    }

    public var id: ID { ID(requester: requester, transactionID: packet.transactionID) }

    public init(packet: ATPHeader, requester: AppleTalkAddress, linkSource: [UInt8]? = nil) {
        self.packet = packet
        self.requester = requester
        self.linkSource = linkSource
    }
}

/// The state that a server keeps for the transactions of one socket.
///
/// It is a plain value without I/O, to be kept in the server's actor:
///
/// ```swift
/// switch responder.receive(datagram) {
/// case .request(let request):
///     let answer = await work(on: request.packet)
///     await send(responder.reply(to: request, userBytes: 0, payload: answer), to: request)
/// case .repeated(let request, let packets):
///     await send(packets, to: request)
/// case .none:
///     break
/// }
/// ```
///
/// Every `.request` must end in ``reply(to:userBytes:payload:now:)``, ``reply(to:packets:now:)`` or
/// ``abandon(_:)``. Until then, its repeats are dropped.
///
/// Only exactly-once (XO) requests are remembered. An at-least-once request is handed over each time
/// that it arrives, even if its transaction ID is that of a kept reply (Ch. 9 p. 9-25). A server whose
/// replies take several packets and change over time needs `atLeastOnceHold`: after a loss, the repeat
/// asks only for the missing packets, which must belong to the ones that did arrive.
public struct ATPResponder: Sendable {
    /// What to do about a received packet.
    public enum Event: Sendable, Equatable {
        /// A new request, to be carried out and answered.
        case request(ATPRequest)
        /// A repeat of a request that was answered already: send these packets again. They are the
        /// ones that the repeat asks for.
        case repeated(ATPRequest, packets: [Data])
    }

    /// A reply that is kept until its TRel arrives or its release timer runs out. *Inside AppleTalk*
    /// calls it a response control block (RspCB).
    private struct KeptReply {
        let packets: [Data]
        /// The request's user bytes and data. An at-least-once requester never says that it is done, so
        /// its transaction ID may come back with another request.
        let userBytes: UInt32
        let data: Data
        let isExactlyOnce: Bool
        let hold: Duration
        /// When it was last sent.
        var lastSent: ContinuousClock.Instant

        func isExpired(at now: ContinuousClock.Instant) -> Bool { now - lastSent >= hold }
    }

    private var kept: [ATPRequest.ID: KeptReply] = [:]
    private var inProgress: Set<ATPRequest.ID> = []
    private let limit: Int
    private let extraHold: Duration
    private let atLeastOnceHold: Duration?

    /// - Parameters:
    ///   - limit: The most replies to keep. Anyone can send requests and never release them, so the
    ///     oldest reply makes room for a new one. Exactly-once and at-least-once requests are counted
    ///     separately: many polls must not push out the reply that keeps a request from being done twice.
    ///   - extraHold: How much longer than the requester's release timer to keep a reply.
    ///   - atLeastOnceHold: How long to keep the replies to at-least-once requests, to answer repeats of
    ///     the same request from them. `nil` hands the repeats over as new requests.
    public init(limit: Int = 256, extraHold: Duration = .zero, atLeastOnceHold: Duration? = nil) {
        self.limit = max(1, limit)
        self.extraHold = extraHold
        self.atLeastOnceHold = atLeastOnceHold
    }

    /// How many replies are kept now.
    public var keptReplyCount: Int { kept.count }

    /// Take a datagram that arrived on the server's socket. `nil` if there is nothing to do: it is not
    /// a request, or it repeats one that is still being carried out.
    ///
    /// A TRel frees the kept reply (Ch. 9 p. 9-25).
    public mutating func receive(_ datagram: AppleTalkDatagram, now: ContinuousClock.Instant = .now) -> Event? {
        guard datagram.protocolType == DDPConstants.protocolATP,
              let packet = ATPHeader(data: datagram.payload) else { return nil }
        let requester = AppleTalkAddress(
            network: datagram.sourceNet, node: datagram.sourceNode, socket: datagram.sourceSocket
        )
        if packet.isRelease {
            kept.removeValue(forKey: ATPRequest.ID(requester: requester, transactionID: packet.transactionID))
            return nil
        }
        guard packet.isRequest else { return nil }
        return receive(ATPRequest(packet: packet, requester: requester, linkSource: datagram.linkSource), now: now)
    }

    /// Take a request that the server has parsed and checked itself.
    public mutating func receive(_ request: ATPRequest, now: ContinuousClock.Instant = .now) -> Event? {
        let key = request.id
        guard request.packet.isExactlyOnce || atLeastOnceHold != nil else { return .request(request) }
        if var reply = kept[key], !reply.isExpired(at: now), request.packet.isExactlyOnce
            || (reply.userBytes == request.packet.userBytes && reply.data == request.packet.payload) {
            // Each repeat restarts the release timer (Ch. 9 pp. 9-24 to 9-25).
            reply.lastSent = now
            kept[key] = reply
            // Packet n is wanted if bit n of the bitmap is set (Ch. 9 p. 9-10).
            let wanted = reply.packets.enumerated().filter { index, _ in
                index < 8 && request.packet.bitmapOrSeq & (1 << UInt8(index)) != 0
            }.map(\.element)
            return .repeated(request, packets: wanted.isEmpty ? reply.packets : wanted)
        }
        guard request.packet.isExactlyOnce else { return .request(request) }
        guard inProgress.insert(key).inserted else { return nil }
        return .request(request)
    }

    /// Answer a request: returns the packets to send, and keeps them for repeats.
    ///
    /// The payload is split into packets of 578 bytes. The user bytes go into the first one only, the
    /// others have zeros.
    /// - Precondition: The payload fits in 8 packets (4,624 bytes).
    public mutating func reply(
        to request: ATPRequest, userBytes: UInt32, payload: Data, now: ContinuousClock.Instant = .now
    ) -> [Data] {
        let packets = ATPPacketBuilder.responsePackets(
            transactionID: request.packet.transactionID, userBytes: userBytes, payload: payload
        )
        return reply(to: request, packets: packets, now: now)
    }

    /// Answer a request with packets that the server built itself. Returns them.
    @discardableResult
    public mutating func reply(
        to request: ATPRequest, packets: [Data], now: ContinuousClock.Instant = .now
    ) -> [Data] {
        let hold = request.packet.isExactlyOnce
            ? .seconds(request.packet.releaseTimeout.seconds) + extraHold : atLeastOnceHold
        guard let hold else { return packets }
        let key = request.id
        inProgress.remove(key)
        if kept.count >= limit, kept[key] == nil {
            removeExpired(now: now)
            let sameKind = kept.filter { $0.value.isExactlyOnce == request.packet.isExactlyOnce }
            if sameKind.count >= limit, let oldest = sameKind.min(by: { $0.value.lastSent < $1.value.lastSent }) {
                kept.removeValue(forKey: oldest.key)
            }
        }
        kept[key] = KeptReply(
            packets: packets, userBytes: request.packet.userBytes, data: request.packet.payload,
            isExactlyOnce: request.packet.isExactlyOnce, hold: hold, lastSent: now
        )
        return packets
    }

    /// Give up on a request without an answer. A repeat of it counts as a new request.
    public mutating func abandon(_ request: ATPRequest) {
        guard request.packet.isExactlyOnce else { return }
        inProgress.remove(request.id)
    }

    /// Drop everything about one request, for example when what it opened has ended. A request with the
    /// same transaction ID counts as new from then on.
    public mutating func forget(_ id: ATPRequest.ID) {
        kept[id] = nil
        inProgress.remove(id)
    }

    /// Drop everything, for a server that stops.
    public mutating func removeAll() {
        kept.removeAll()
        inProgress.removeAll()
    }

    /// Free the memory of replies whose release timer has run out. They are never sent again, whether
    /// this is called or not.
    public mutating func removeExpired(now: ContinuousClock.Instant = .now) {
        kept = kept.filter { !$0.value.isExpired(at: now) }
    }
}
