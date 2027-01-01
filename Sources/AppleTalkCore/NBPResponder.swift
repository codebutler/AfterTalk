// NBPResponder.swift
// AppleTalkCore
//
// The answering half of the Name Binding Protocol, shared by every server that listens on the
// names information socket (NIS, DDP socket 2): `AppleTalkNode`, and the file, print, time, MacIP
// and Apple II boot servers when they run on a transport of their own.
//
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (pp. 7-1 to 7-17)
// - Inside AppleTalk, Second Edition (1990), Chapter 8: Zone Information Protocol (p. 8-20)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Logging

private let nbpLogger = Logger(label: "com.codebutler.aftertalk.nbp")

/// An entity in a node's names table: a name and the socket that it is registered on
/// (*Inside AppleTalk*, 2nd Ed., Ch. 7 pp. 7-5 & 7-9). The node's own address is added when a
/// lookup is answered.
public struct NBPRegisteredName: Equatable, Hashable, Sendable {
    /// Object name, at most 32 MacRoman bytes. See ``NBPNameMatcher/fitted(_:)``.
    public let object: String
    /// Type name, at most 32 MacRoman bytes.
    public let type: String
    /// Zone that the entity is registered in. `"*"` or empty means the node's own zone (p. 7-5).
    public let zone: String
    /// DDP socket that the entity listens on.
    public let socket: UInt8
    /// Tells apart several names on one socket (p. 7-9 & Fig. 7-2 p. 7-15).
    public let enumerator: UInt8
    /// Whether only nodes on the same cable can use the entity, so that it is no use to them on another
    /// cable of the zone.
    public let isForCableOnly: Bool

    public init(
        object: String, type: String, zone: String, socket: UInt8, enumerator: UInt8 = 0, isForCableOnly: Bool = false
    ) {
        self.object = object
        self.type = type
        self.zone = zone
        self.socket = socket
        self.enumerator = enumerator
        self.isForCableOnly = isForCableOnly
    }

    /// Whether the object and type match a lookup: `=` is any name, `≈` any run of characters, and
    /// case is ignored per Table D-2 (Ch. 7 pp. 7-5 to 7-6).
    public func matches(object: String, type: String) -> Bool {
        AppleTalkNameCodec.matchesNBPField(pattern: object, value: self.object)
            && AppleTalkNameCodec.matchesNBPField(pattern: type, value: self.type)
    }

    /// Whether the entity is in the zone that a lookup asks for.
    /// - Parameters:
    ///   - pattern: The zone in the lookup.
    ///   - localZone: The name of the node's own zone, if a router told it.
    ///   - scope: How far the zone in the lookup can be trusted to mean something.
    public func isInZone(_ pattern: String, localZone: String?, scope: NBPZoneScope) -> Bool {
        switch scope {
        case .singleZoneLink:
            return true
        case .forwarded where zone.isEmpty || zone == "*":
            return true
        case .forwarded, .link:
            return AppleTalkNameCodec.matchesNBPZone(pattern: pattern, entityZone: zone, localZone: localZone)
        }
    }

    /// The reply tuple for this entity. Its zone is always `"*"` (Ch. 7 p. 7-17).
    public func tuple(network: UInt16, node: UInt8) -> NBPTuple {
        NBPTuple(
            network: network, node: node, socket: socket, enumerator: enumerator,
            object: object, type: type, zone: "*"
        )
    }
}

/// How a lookup reached this node, which decides what its zone field means.
public enum NBPZoneScope: Equatable, Sendable {
    /// Received on an extended network, which can hold several zones: the zone has to match.
    case link
    /// Received on a non-extended LocalTalk link, which has at most one zone, so any zone name means
    /// this one (*Inside AppleTalk*, 2nd Ed., Ch. 4 p. 4-7 & Ch. 7 p. 7-11). The System 6 Chooser
    /// relies on this: on a link without a router it sends its `STR -4096` placeholder text as the zone.
    case singleZoneLink
    /// A `FwdReq`. The router has already picked the zone, and an entity in "this zone" may not
    /// know that zone's name yet (Ch. 8 p. 8-20).
    case forwarded
}

/// The answer to one lookup, ready to send from the names information socket.
public struct NBPReply: Equatable, Sendable {
    /// The socket that asked.
    public let destination: AppleTalkAddress
    /// One or more `LkUp-Reply` packets.
    public let packets: [Data]
    /// The asking node's hardware address, if the lookup came straight from it over this link.
    /// Answering there needs no AARP. `nil` if a router passed the lookup on.
    public let linkDestination: [UInt8]?
}

/// Decides what a names information socket answers to a datagram.
///
/// Sending is left to the caller, so the rule can be tested without a transport. Most servers use
/// ``AppleTalkDatagramIO/answerNBPLookup(_:at:localZone:names:)``, which does both.
public enum NBPResponder {
    /// Answer a `LkUp` or `FwdReq` from a names table.
    /// - Parameters:
    ///   - datagram: A datagram received on socket 2.
    ///   - address: This node. The socket is ignored: each name carries its own.
    ///   - localZone: The name of the node's own zone, if known.
    ///   - isNonExtendedLink: Whether the datagram came over non-extended LocalTalk.
    ///   - names: The names table.
    /// - Returns: `nil` if the datagram is not a lookup, nothing matches, or no address in it can
    ///   receive a reply.
    public static func reply(
        to datagram: AppleTalkDatagram,
        at address: AppleTalkAddress,
        localZone: String?,
        isNonExtendedLink: Bool,
        names: [NBPRegisteredName]
    ) -> NBPReply? {
        reply(to: datagram, at: address, localZone: localZone, isNonExtendedLink: isNonExtendedLink) { request in
            names.filter { $0.matches(object: request.object, type: request.type) }
        }
    }

    /// Answer a `LkUp` or `FwdReq` with names chosen by the caller, for servers whose names depend on
    /// the question. A MacIP gateway, for example, answers for every address outside its subnet.
    /// - Parameter candidates: Returns the entities whose object and type answer the lookup. The
    ///   zone is checked afterwards.
    public static func reply(
        to datagram: AppleTalkDatagram,
        at address: AppleTalkAddress,
        localZone: String?,
        isNonExtendedLink: Bool,
        candidates: (_ request: NBPTuple) -> [NBPRegisteredName]
    ) -> NBPReply? {
        guard let (id, request, isForwarded) = NBPParser.parseAnswerableLookup(datagram.payload) else { return nil }

        let scope: NBPZoneScope = isNonExtendedLink ? .singleZoneLink : (isForwarded ? .forwarded : .link)
        let tuples = candidates(request)
            .filter { $0.isInZone(request.zone, localZone: localZone, scope: scope) }
            .map { $0.tuple(network: address.network, node: address.node) }
        guard !tuples.isEmpty, let requester = NBPParser.replyAddress(for: request, in: datagram) else { return nil }

        // The datagram's hardware address is the requester's own only if no router was in between.
        let isOnThisLink = requester.node == datagram.sourceNode
            && (requester.network == datagram.sourceNet || requester.network == 0)
        return NBPReply(
            destination: requester,
            // At most 15 tuples and 586 bytes per packet (Ch. 7 p. 7-15 & Ch. 4 p. 4-13).
            packets: NBPBuilder.lookupReplyPackets(id: id, tuples: tuples),
            linkDestination: isOnThisLink ? datagram.linkSource : nil
        )
    }
}

extension AppleTalkDatagramIO {
    /// Answer a lookup received on this transport from a names table.
    /// - Parameters:
    ///   - datagram: A datagram received on socket 2. Anything but a `LkUp` or `FwdReq` is ignored.
    ///   - address: The address that the server started with.
    ///   - localZone: The name of the node's own zone, if the server learned it.
    ///   - names: The names table.
    public func answerNBPLookup(
        _ datagram: AppleTalkDatagram,
        at address: AppleTalkAddress,
        localZone: String?,
        names: [NBPRegisteredName]
    ) async {
        await answerNBPLookup(datagram, at: address, localZone: localZone) { request in
            names.filter { $0.matches(object: request.object, type: request.type) }
        }
    }

    /// Answer a lookup received on this transport with names chosen by the caller.
    /// See ``NBPResponder/reply(to:at:localZone:isNonExtendedLink:candidates:)``.
    public func answerNBPLookup(
        _ datagram: AppleTalkDatagram,
        at address: AppleTalkAddress,
        localZone: String?,
        candidates: @Sendable (_ request: NBPTuple) -> [NBPRegisteredName]
    ) async {
        guard let reply = NBPResponder.reply(
            to: datagram,
            at: await liveAddress(startedAs: address),
            localZone: await liveZone(learned: localZone),
            isNonExtendedLink: isNonExtendedLocalTalk,
            candidates: candidates
        ) else { return }

        for packet in reply.packets {
            do {
                if let local = self as? any AppleTalkSocketDirectReplying, let hardwareAddress = reply.linkDestination {
                    try await local.sendDDP(
                        destination: reply.destination,
                        sourceSocket: NBPConstants.nisSocket,
                        protocolType: DDPConstants.protocolNBP,
                        payload: packet,
                        replyingTo: hardwareAddress
                    )
                } else {
                    try await sendDDP(
                        destination: reply.destination,
                        sourceSocket: NBPConstants.nisSocket,
                        protocolType: DDPConstants.protocolNBP,
                        payload: packet
                    )
                }
            } catch {
                nbpLogger.debug("NBP reply to \(reply.destination) failed: \(error)")
                return
            }
        }
    }

    /// The address to put in reply tuples. A LocalTalk node starts on network 0 and learns its
    /// network number later, from a router's RTMP broadcast (*Inside AppleTalk*, 2nd Ed., Ch. 4
    /// p. 4-7 & Ch. 5). A tuple that still says network 0 is useless to a Mac behind that router.
    private func liveAddress(startedAs address: AppleTalkAddress) async -> AppleTalkAddress {
        guard let transport = self as? any AppleTalkSelfAddressingIO,
              let live = await transport.acquiredLocalAddress(),
              live.network != 0 else {
            return address
        }
        return live
    }

    /// The name of the node's own zone: what the server learned when it started, or else what the
    /// transport knows by now.
    private func liveZone(learned: String?) async -> String? {
        if let learned, !learned.isEmpty { return learned }
        if let transport = self as? any AppleTalkSelfAddressingIO,
           let zone = await transport.localZoneName(), !zone.isEmpty {
            return zone
        }
        return await (self as? LocalAppleTalkService)?.activeRouter?.defaultZone
    }
}
