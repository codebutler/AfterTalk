#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

public struct MacAddress: Equatable, Hashable, Sendable {
    public let bytes: [UInt8]

    public init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    public var data: Data {
        Data(bytes)
    }
}

/// The address mapping table (AMT), with Inside AppleTalk ch. 2's aging.
///
/// An entry is trusted while it is fresh: confirmed (by an AARP Request or
/// Response, or a gleaned data packet, from the same MAC) within `maxAge`,
/// and not marked suspect. A suspect or stale entry is still used, but the
/// next send verifies it with an AARP Request first; only an answer to that
/// request may move the address to another MAC. Nothing a third station
/// broadcasts can rebind a live mapping by itself.
final class AARPCache {
    struct Entry {
        var mac: MacAddress
        var confirmed: ContinuousClock.Instant
        var suspect = false
        /// When a verification last went unanswered (don't retry at once).
        var failedVerification: ContinuousClock.Instant?
    }

    /// AARP aging, method 1: an entry not confirmed for this long is
    /// verified before it is trusted again.
    static let maxAge: Duration = .seconds(300)
    /// After an unanswered verification the entry is used as is for this
    /// long before asking again.
    static let verifyBackoff: Duration = .seconds(10)
    /// Entries kept; past it the least recently confirmed is dropped.
    static let capacity = 1024

    private var entries: [AppleTalkAddress: Entry] = [:]

    // Three tiers, each evicting only its own kind:
    // - Untrusted mappings (`entries`: gleaned, unsolicited, first answers
    //   used for sending): capped at `capacity`; the least recently
    //   confirmed is dropped.
    // - Pinned bindings (`pinned`): the hardware address behind a LIVE
    //   session (a server session's workstation, a client session's
    //   server). Created when the session is accepted, removed when it ends
    //   (the binding then stays as an unbound trusted one until it ages
    //   out). Never evicted; bounded by the session limits.
    // - Unbound trusted bindings (`trusted`): verified (a full window, one
    //   consistent answer) but backing no live session. At most
    //   `trustedCapacity`, least recently heard evicted first, and at most
    //   `trustedPerMac` per hardware address (a station owns one address),
    //   so one station cannot fill the table. A new one is never refused:
    //   expired entries go first, then the least recently heard. Refusing
    //   when full would let a flood of consistent forged answers lock
    //   genuine stations out; evicting means that under table pressure an
    //   attacker can make an idle, session-less address lose its remembered
    //   binding. It cannot affect an address with a live session (pinned),
    //   and it cannot skip verification: the address is merely unknown
    //   again and a new claimant must pass a full window.
    // A live pinned or unbound binding is never replaced by another MAC.
    // Trust originates only in a verification (`confirmAnswered`); a pin
    // only promotes an existing verified binding, never creates one.
    struct Trust {
        var mac: MacAddress
        var heard: ContinuousClock.Instant
    }
    private var trusted: [AppleTalkAddress: Trust] = [:]
    private var pinned: [AppleTalkAddress: (mac: MacAddress, sessions: Int)] = [:]
    static let trustedCapacity = 512
    static let trustedPerMac = 4

    var count: Int { entries.count }

    func mac(for address: AppleTalkAddress) -> MacAddress? {
        entries[address]?.mac
    }

    func entry(for address: AppleTalkAddress) -> Entry? {
        entries[address]
    }

    func isTrusted(_ address: AppleTalkAddress, now: ContinuousClock.Instant = .now) -> Bool {
        guard let entry = entries[address] else { return false }
        return !entry.suspect && now - entry.confirmed < Self.maxAge
    }

    /// Set or confirm `address` → `mac`, trusted from now.
    func confirm(_ address: AppleTalkAddress, mac: MacAddress, now: ContinuousClock.Instant = .now) {
        if entries[address] == nil, entries.count >= Self.capacity,
           let oldest = entries.min(by: { $0.value.confirmed < $1.value.confirmed })?.key {
            entries[oldest] = nil
        }
        entries[address] = Entry(mac: mac, confirmed: now)
    }

    /// Set `address` → `mac` as trusted (a full window, one answer). False
    /// only when another MAC is still trusted or pinned for it.
    @discardableResult
    func confirmAnswered(_ address: AppleTalkAddress, mac: MacAddress, now: ContinuousClock.Instant = .now) -> Bool {
        if let live = trustedMac(for: address, now: now), live != mac { return false }
        confirm(address, mac: mac, now: now)
        if pinned[address] != nil { return true }
        insertUnbound(address, mac: mac, now: now)
        return true
    }

    private func insertUnbound(_ address: AppleTalkAddress, mac: MacAddress, now: ContinuousClock.Instant) {
        if trusted[address] == nil {
            trusted = trusted.filter { now - $0.value.heard < trustLifetime }
            let sameMac = trusted.filter { $0.value.mac == mac }
            if sameMac.count >= Self.trustedPerMac, let oldest = sameMac.min(by: { $0.value.heard < $1.value.heard })?.key {
                trusted[oldest] = nil
            }
            if trusted.count >= Self.trustedCapacity, let oldest = trusted.min(by: { $0.value.heard < $1.value.heard })?.key {
                trusted[oldest] = nil
            }
        }
        trusted[address] = Trust(mac: mac, heard: now)
    }

    /// A session bound to `address` at `mac` was accepted. False if another
    /// MAC is trusted or pinned for the address.
    /// Only an existing verified binding for the same MAC can be pinned.
    func pin(_ address: AppleTalkAddress, mac: MacAddress, now: ContinuousClock.Instant = .now) -> Bool {
        if let pin = pinned[address] {
            guard pin.mac == mac else { return false }
            pinned[address] = (mac, pin.sessions + 1)
            return true
        }
        guard let trust = trusted[address], trust.mac == mac, now - trust.heard < trustLifetime else { return false }
        pinned[address] = (mac, 1)
        trusted[address] = nil
        return true
    }

    /// A session bound to `address` ended: when it was the last, the
    /// binding becomes an unbound trusted one (heard now) until it ages out.
    func unpin(_ address: AppleTalkAddress, now: ContinuousClock.Instant = .now) {
        guard let pin = pinned[address] else { return }
        if pin.sessions > 1 {
            pinned[address] = (pin.mac, pin.sessions - 1)
            return
        }
        pinned[address] = nil
        // It was verified before it was pinned: back to the unbound tier.
        insertUnbound(address, mac: pin.mac, now: now)
    }

    var trustedCount: Int { trusted.count }
    var pinnedCount: Int { pinned.count }

    /// How long a trusted MAC stays trusted after its owner was last heard.
    var trustLifetime: Duration = AARPCache.defaultTrustLifetime
    static let defaultTrustLifetime: Duration = .seconds(300)
    static let minimumTrustLifetime: Duration = .seconds(30)

    /// The trusted MAC for `address`, if it has not aged out.
    func trustedMac(for address: AppleTalkAddress, now: ContinuousClock.Instant = .now) -> MacAddress? {
        if let pin = pinned[address] { return pin.mac }
        guard let trust = trusted[address], now - trust.heard < trustLifetime else { return nil }
        return trust.mac
    }

    /// The trusted owner was heard (from `mac`): its trust is renewed.
    func trustedOwnerHeard(_ address: AppleTalkAddress, mac: MacAddress, now: ContinuousClock.Instant = .now) {
        guard trustedMac(for: address, now: now) == mac else { return }
        trusted[address]?.heard = now
    }

    /// Trusted, and learned from an answer to our own request.
    func isTrustedAnswer(_ address: AppleTalkAddress, now: ContinuousClock.Instant = .now) -> Bool {
        guard let entry = entries[address] else { return false }
        return trustedMac(for: address, now: now) == entry.mac && isTrusted(address, now: now)
    }

    func update(_ address: AppleTalkAddress, mac: MacAddress) {
        confirm(address, mac: mac)
    }

    /// Keep the mapping but verify it before trusting it again.
    func markSuspect(_ address: AppleTalkAddress) {
        entries[address]?.suspect = true
    }

    func verificationFailed(_ address: AppleTalkAddress, now: ContinuousClock.Instant = .now) {
        entries[address]?.failedVerification = now
    }

    func remove(_ address: AppleTalkAddress) {
        entries[address] = nil
    }
}

public enum EtherTalkConstants {
    public static let dsap: UInt8 = 0xAA
    public static let ssap: UInt8 = 0xAA
    public static let control: UInt8 = 0x03
    public static let appleTalkOUI: [UInt8] = [0x08, 0x00, 0x07]
    public static let aarpOUI: [UInt8] = [0x00, 0x00, 0x00]
    public static let appleTalkPID: UInt16 = 0x809B
    public static let aarpPID: UInt16 = 0x80F3
    public static let vlanEtherType: UInt16 = 0x8100
    public static let max8023Length: UInt16 = 1500
    public static let broadcastMac = MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
}

public enum DDPConstants {
    public static let shortHeaderSize = 5
    public static let longHeaderSize = 13
    public static let lengthMask: UInt16 = 0x03FF
    public static let protocolRTMPData: UInt8 = 0x01
    public static let protocolNBP: UInt8 = 0x02
    public static let protocolATP: UInt8 = 0x03
    public static let protocolAEP: UInt8 = 0x04
    public static let protocolRTMPRequest: UInt8 = 0x05
    public static let protocolZIP: UInt8 = 0x06
    public static let protocolADSP: UInt8 = 0x07
    public static let protocolIP: UInt8 = 0x16 // 22 (MacIP / KIP IP over AppleTalk)
    public static let maxPayloadSize = 586
    public static let rtmpSocket: UInt8 = 1
    public static let nisSocket: UInt8 = 2
    public static let aepSocket: UInt8 = 4
    public static let zisSocket: UInt8 = 6
}

/// Wire-level Name Binding Protocol (NBP) constants per *Inside AppleTalk,
/// Second Edition*, Chapter 7, Figures 7-1 & 7-2 (pp. 7-14–7-17) and Appendix C (p. C-9).
///
/// NBP runs over DDP protocol type `2` (`DDPConstants.protocolNBP`) using the
/// statically assigned Names Information Socket (`NIS = 2`).
public enum NBPConstants {
    /// NBP `BrRq` (Broadcast Request, function `1`): sent unicast to `A-ROUTER`'s NIS (Ch. 7 p. 7-11).
    public static let brRq: UInt8 = 0x01
    /// NBP `LkUp` (LookUp, function `2`): broadcast on a single network or zone-multicast on an extended network (Ch. 7 pp. 7-9–7-11).
    public static let lookup: UInt8 = 0x02
    /// NBP `LkUp-Reply` (LookUp-Reply, function `3`): unicast directly to the tuple's requester socket address (Ch. 7 p. 7-16).
    public static let lookupReply: UInt8 = 0x03
    /// NBP `FwdReq` (Forward Request, function `4`): router-to-router forwarded lookup to `net=rangeStart, node=0, socket=2` (Ch. 7 p. 7-11, Ch. 8 p. 8-19).
    public static let fwdReq: UInt8 = 0x04
    /// Statically Assigned Socket (SAS) for the Names Information Socket (NIS = `2`, Ch. 7 p. 7-14).
    public static let nisSocket: UInt8 = 2
    /// Maximum length in bytes of each NBP `object`, `type`, or `zone` Pascal string (32 bytes; Ch. 7 p. 7-15, App. C p. C-9).
    public static let maxNameLength = 32
}

/// A single NBP address/name tuple per *Inside AppleTalk, Second Edition*, Chapter 7,
/// Figure 7-2 (pp. 7-15–7-17).
///
/// Wire layout (packed, max 104 bytes):
/// - Bytes 0–1: Network number (`UInt16`, big-endian)
/// - Byte 2: Node ID (`UInt8`)
/// - Byte 3: Socket number (`UInt8`)
/// - Byte 4: Enumerator (`UInt8`, `0...255`; distinguishes aliases registered on the same socket)
/// - Bytes 5+: Three 1-byte length-prefixed MacRoman strings (`object`, `type`, `zone`), each `<= 32` bytes.
public struct NBPTuple: Equatable, Hashable, Sendable {
    /// AppleTalk internet network number (`UInt16`).
    public let network: UInt16
    /// AppleTalk node ID (`UInt8`).
    public let node: UInt8
    /// DDP socket number (`UInt8`).
    public let socket: UInt8
    /// Per-socket alias enumerator (`0...255`, Ch. 7 p. 7-9 & Fig. 7-2 p. 7-15). Zero is a valid enumerator.
    public let enumerator: UInt8
    /// Entity object name (`<= 32` MacRoman bytes; `=` or `≈` wildcards allowed in requests).
    public let object: String
    /// Entity type name (`<= 32` MacRoman bytes; `=` or `≈` wildcards allowed in requests).
    public let type: String
    /// AppleTalk zone name (`<= 32` MacRoman bytes; `*` denotes "this node's zone", Ch. 7 p. 7-5).
    public let zone: String

    /// Create an NBP tuple with explicit address, enumerator, and entity name fields.
    public init(
        network: UInt16,
        node: UInt8,
        socket: UInt8,
        enumerator: UInt8 = 0,
        object: String,
        type: String,
        zone: String
    ) {
        self.network = network
        self.node = node
        self.socket = socket
        self.enumerator = enumerator
        self.object = object
        self.type = type
        self.zone = zone
    }
}

/// Wire packet encoders for NBP `BrRq`, `LkUp`, `FwdReq`, and `LkUp-Reply` packets
/// per *Inside AppleTalk, Second Edition*, Chapter 7, Figures 7-1 & 7-2 (pp. 7-14–7-17).
public enum NBPBuilder {
    /// Build an NBP `BrRq` (Broadcast Request, function `1`, tuple count `1`) packet addressed to
    /// `A-ROUTER`'s NIS (*Inside AppleTalk*, 2nd Ed., Ch. 7 p. 7-11).
    ///
    /// On extended (Phase 2) networks, callers must substitute the node's actual zone name for `*`
    /// before transmitting `BrRq` to `A-ROUTER`.
    public static func broadcastRequestPacket(
        object: String,
        type: String,
        zone: String,
        id: UInt8,
        address: AppleTalkAddress
    ) -> Data {
        singleTuplePacket(
            function: NBPConstants.brRq,
            object: object,
            type: type,
            zone: zone,
            id: id,
            address: address
        )
    }

    /// Build an NBP `LkUp` (LookUp, function `2`, tuple count `1`) packet (*Inside AppleTalk*,
    /// 2nd Ed., Ch. 7 pp. 7-9, 7-14–7-16). Used for local broadcasts on routerless networks and
    /// router-originated zone multicast lookups.
    public static func lookupPacket(
        object: String,
        type: String,
        zone: String,
        id: UInt8,
        address: AppleTalkAddress
    ) -> Data {
        singleTuplePacket(
            function: NBPConstants.lookup,
            object: object,
            type: type,
            zone: zone,
            id: id,
            address: address
        )
    }

    /// Build an NBP `FwdReq` (Forward Request, function `4`, tuple count `1`) packet sent
    /// router-to-router on NIS socket 2 (*Inside AppleTalk*, 2nd Ed., Ch. 7 p. 7-11 & Ch. 8 p. 8-19).
    public static func forwardRequestPacket(
        object: String,
        type: String,
        zone: String,
        id: UInt8,
        address: AppleTalkAddress
    ) -> Data {
        singleTuplePacket(
            function: NBPConstants.fwdReq,
            object: object,
            type: type,
            zone: zone,
            id: id,
            address: address
        )
    }

    /// Rewrite the 4-bit NBP function code (high nibble of byte 0) while preserving tuple count,
    /// NBP ID, and payload tuples (*Inside AppleTalk*, 2nd Ed., Ch. 7 Fig. 7-1 p. 7-14).
    public static func rewriteFunction(_ data: Data, to function: UInt8) -> Data? {
        guard data.count >= 2 else { return nil }
        var copy = Data(data)
        // Byte 0: high nibble = function (1..4), low nibble = tuple count (0..15).
        copy[copy.startIndex] = (function << 4) | (copy[copy.startIndex] & 0x0F)
        return copy
    }

    private static func singleTuplePacket(
        function: UInt8,
        object: String,
        type: String,
        zone: String,
        id: UInt8,
        address: AppleTalkAddress
    ) -> Data {
        var data = Data()
        // Ch. 7 Fig. 7-1 (p. 7-14): Byte 0 = [function: 4 bits][tupleCount = 1: 4 bits], Byte 1 = NBP ID.
        data.append((function << 4) | 1)
        data.append(id)

        // Ch. 7 Fig. 7-2 (p. 7-15): Requester socket address (net BE16, node, socket) + ignored enumerator (0).
        data.append(UInt8((address.network >> 8) & 0xFF))
        data.append(UInt8(address.network & 0xFF))
        data.append(address.node)
        data.append(address.socket)
        data.append(0)

        // Ch. 7 Fig. 7-2 (p. 7-15): Packed Pascal strings (1-byte length <= 32 + MacRoman bytes).
        let objectBytes = AppleTalkNameCodec.encode(object)
        data.append(UInt8(objectBytes.count))
        data.append(contentsOf: objectBytes)

        let typeBytes = AppleTalkNameCodec.encode(type)
        data.append(UInt8(typeBytes.count))
        data.append(contentsOf: typeBytes)

        let zoneBytes = AppleTalkNameCodec.encode(zone)
        data.append(UInt8(zoneBytes.count))
        data.append(contentsOf: zoneBytes)

        return data
    }

    /// Build an NBP `LkUp-Reply` (function `3`) packet containing up to 15 tuples
    /// (*Inside AppleTalk*, 2nd Ed., Ch. 7 Figs. 7-1 & 7-2, pp. 7-14–7-17).
    ///
    /// Preserves each tuple's supplied `enumerator` verbatim (`0...255`, where `0` is a valid
    /// enumerator per Ch. 7 p. 7-9); callers allocating multiple aliases on a single socket
    /// must assign distinct enumerators when registering or constructing tuples.
    public static func lookupReplyPacket(id: UInt8, tuples: [NBPTuple]) -> Data {
        var data = Data()
        // Ch. 7 Fig. 7-1 (p. 7-14): Function = 3 (LkUp-Reply) in high nibble, 4-bit tuple count (max 15) in low nibble.
        let count = UInt8(min(tuples.count, 15))
        data.append((NBPConstants.lookupReply << 4) | count)
        data.append(id)

        for tuple in tuples.prefix(15) {
            // Ch. 7 Fig. 7-2 (p. 7-15): Matching entity address (net BE16, node, socket) + verbatim enumerator.
            data.append(UInt8((tuple.network >> 8) & 0xFF))
            data.append(UInt8(tuple.network & 0xFF))
            data.append(tuple.node)
            data.append(tuple.socket)
            data.append(tuple.enumerator)

            // Packed Pascal strings (1-byte length <= 32 + MacRoman bytes).
            let objectBytes = AppleTalkNameCodec.encode(tuple.object)
            data.append(UInt8(objectBytes.count))
            data.append(contentsOf: objectBytes)

            let typeBytes = AppleTalkNameCodec.encode(tuple.type)
            data.append(UInt8(typeBytes.count))
            data.append(contentsOf: typeBytes)

            let zoneBytes = AppleTalkNameCodec.encode(tuple.zone)
            data.append(UInt8(zoneBytes.count))
            data.append(contentsOf: zoneBytes)
        }

        return data
    }
}

/// Wire packet decoders for NBP requests (`BrRq`, `LkUp`, `FwdReq`) and `LkUp-Reply` packets
/// per *Inside AppleTalk, Second Edition*, Chapter 7, Figures 7-1 & 7-2 (pp. 7-14–7-17).
public enum NBPParser {
    /// Parse an NBP single-tuple request (`BrRq` = 1, `LkUp` = 2, or `FwdReq` = 4),
    /// returning its function code, 8-bit NBP ID, and decoded tuple (including enumerator).
    public static func parseSingleTupleRequest(_ data: Data) -> (function: UInt8, id: UInt8, tuple: NBPTuple)? {
        guard data.count >= 2 else { return nil }
        let base = data.startIndex
        // Byte 0: high nibble = function (1=BrRq, 2=LkUp, 4=FwdReq), low nibble = tuple count.
        let function = data[base] >> 4
        let count = Int(data[base] & 0x0F)

        guard (function == NBPConstants.brRq || function == NBPConstants.lookup || function == NBPConstants.fwdReq),
              count >= 1 else { return nil }

        let id = data[base + 1]
        var offset = base + 2

        guard offset + 5 <= data.endIndex else { return nil }

        // Tuple fixed header: 2-byte BE network, 1-byte node, 1-byte socket, 1-byte enumerator.
        let network = UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
        let node = data[offset + 2]
        let socket = data[offset + 3]
        let enumerator = data[offset + 4]
        offset += 5

        guard offset < data.endIndex else { return nil }
        let objectLen = Int(data[offset])
        offset += 1
        guard offset + objectLen <= data.endIndex else { return nil }
        let object = AppleTalkNameCodec.decode(data[offset..<(offset + objectLen)])
        offset += objectLen

        guard offset < data.endIndex else { return nil }
        let typeLen = Int(data[offset])
        offset += 1
        guard offset + typeLen <= data.endIndex else { return nil }
        let type = AppleTalkNameCodec.decode(data[offset..<(offset + typeLen)])
        offset += typeLen

        guard offset < data.endIndex else { return nil }
        let zoneLen = Int(data[offset])
        offset += 1
        guard offset + zoneLen <= data.endIndex else { return nil }
        let zone = AppleTalkNameCodec.decode(data[offset..<(offset + zoneLen)])

        let tuple = NBPTuple(network: network, node: node, socket: socket, enumerator: enumerator, object: object, type: type, zone: zone)
        return (function: function, id: id, tuple: tuple)
    }

    /// Parse an NBP `LkUp` (function `2`) request packet, returning the NBP ID and lookup tuple.
    public static func parseLookupRequest(_ data: Data) -> (id: UInt8, tuple: NBPTuple)? {
        guard let parsed = parseSingleTupleRequest(data),
              parsed.function == NBPConstants.lookup else { return nil }
        return (id: parsed.id, tuple: parsed.tuple)
    }

    /// Parse an NBP `LkUp-Reply` (function `3`) packet into its constituent tuples
    /// (*Inside AppleTalk*, 2nd Ed., Ch. 7 Fig. 7-2 pp. 7-15–7-17).
    ///
    /// Note: per Ch. 7 p. 7-17, responders may populate `zone` with `"*"` even when responding
    /// to a named-zone lookup; callers correlate the NBP ID to recover the queried zone name.
    public static func parseLookupReply(_ data: Data) -> [NBPTuple] {
        guard data.count >= 2 else { return [] }
        let base = data.startIndex
        // Byte 0: high nibble must be 3 (LkUp-Reply); low nibble is tuple count (0..15).
        let function = data[base] >> 4
        let count = Int(data[base] & 0x0F)

        guard function == NBPConstants.lookupReply else { return [] }

        var tuples: [NBPTuple] = []
        var offset = base + 2

        for _ in 0..<count {
            guard offset + 5 <= data.endIndex else { break }

            let network = UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
            let node = data[offset + 2]
            let socket = data[offset + 3]
            let enumerator = data[offset + 4]
            offset += 5

            // Parse three packed length-prefixed MacRoman strings: object, type, zone.
            guard offset < data.endIndex else { break }
            let objectLen = Int(data[offset])
            offset += 1
            guard offset + objectLen <= data.endIndex else { break }
            let object = AppleTalkNameCodec.decode(data[offset..<(offset + objectLen)])
            offset += objectLen

            guard offset < data.endIndex else { break }
            let typeLen = Int(data[offset])
            offset += 1
            guard offset + typeLen <= data.endIndex else { break }
            let type = AppleTalkNameCodec.decode(data[offset..<(offset + typeLen)])
            offset += typeLen

            guard offset < data.endIndex else { break }
            let zoneLen = Int(data[offset])
            offset += 1
            guard offset + zoneLen <= data.endIndex else { break }
            let zone = AppleTalkNameCodec.decode(data[offset..<(offset + zoneLen)])
            offset += zoneLen

            tuples.append(NBPTuple(network: network, node: node, socket: socket, enumerator: enumerator, object: object, type: type, zone: zone))
        }

        return tuples
    }
}

public struct DDPDatagram: Equatable, Sendable {
    public let source: AppleTalkAddress
    public let destination: AppleTalkAddress
    public let protocolType: UInt8
    public let payload: Data
    public let hopCount: UInt8
    public let checksum: UInt16
    public let isShortHeader: Bool

    public init(
        source: AppleTalkAddress,
        destination: AppleTalkAddress,
        protocolType: UInt8,
        payload: Data,
        hopCount: UInt8 = 0,
        checksum: UInt16 = 0,
        isShortHeader: Bool = false
    ) {
        self.source = source
        self.destination = destination
        self.protocolType = protocolType
        self.payload = payload
        self.hopCount = hopCount
        self.checksum = checksum
        self.isShortHeader = isShortHeader
    }
}

public enum EtherTalkFramer {
    public static func buildAppleTalkFrame(destination: MacAddress, source: MacAddress, payload: Data) -> Data {
        buildEthernetFrame(destination: destination, source: source, oui: EtherTalkConstants.appleTalkOUI, pid: EtherTalkConstants.appleTalkPID, payload: payload)
    }

    public static func buildAARPFrame(destination: MacAddress, source: MacAddress, payload: Data) -> Data {
        buildEthernetFrame(destination: destination, source: source, oui: EtherTalkConstants.aarpOUI, pid: EtherTalkConstants.aarpPID, payload: payload)
    }

    public static func parse(_ frame: Data) -> (isAppleTalk: Bool, payload: Data)? {
        parseEthernetFrame(frame)
    }

    public static func parseFull(_ frame: Data) -> (destination: MacAddress, source: MacAddress, isAppleTalk: Bool, payload: Data)? {
        guard frame.count >= 14, let parsed = parseEthernetFrame(frame) else { return nil }
        let base = frame.startIndex
        let dst = MacAddress(bytes: Array(frame[base..<(base + 6)]))
        let src = MacAddress(bytes: Array(frame[(base + 6)..<(base + 12)]))
        return (dst, src, parsed.isAppleTalk, parsed.payload)
    }

    private static func parseEthernetFrame(_ frame: Data) -> (isAppleTalk: Bool, payload: Data)? {
        guard frame.count >= 14 else { return nil }
        let base = frame.startIndex
        var typeOffset = 12
        var typeOrLength = UInt16(frame[base + typeOffset]) << 8 | UInt16(frame[base + typeOffset + 1])

        // Support single IEEE 802.1Q VLAN tag (EtherType 0x8100 + 2-byte TCI)
        if typeOrLength == EtherTalkConstants.vlanEtherType {
            typeOffset += 4
            guard frame.count >= typeOffset + 2 else { return nil }
            typeOrLength = UInt16(frame[base + typeOffset]) << 8 | UInt16(frame[base + typeOffset + 1])
        }

        let l2PayloadStart = typeOffset + 2

        // Ethernet II framing (EtherTalk Phase 1 / AARP Ethernet II)
        if typeOrLength == EtherTalkConstants.appleTalkPID {
            let payload = Data(frame[(base + l2PayloadStart)..<(base + frame.count)])
            return (true, payload)
        }
        if typeOrLength == EtherTalkConstants.aarpPID {
            let payload = Data(frame[(base + l2PayloadStart)..<(base + frame.count)])
            return (false, payload)
        }

        // IEEE 802.3 + LLC/SNAP framing (EtherTalk Phase 2)
        let snapLength = Int(typeOrLength)
        guard typeOrLength >= 8,
              typeOrLength <= EtherTalkConstants.max8023Length,
              l2PayloadStart + snapLength <= frame.count else {
            return nil
        }

        let dsap = frame[base + l2PayloadStart]
        let ssap = frame[base + l2PayloadStart + 1]
        let control = frame[base + l2PayloadStart + 2]
        guard dsap == EtherTalkConstants.dsap,
              ssap == EtherTalkConstants.ssap,
              control == EtherTalkConstants.control else {
            return nil
        }
        let oui = [
            frame[base + l2PayloadStart + 3],
            frame[base + l2PayloadStart + 4],
            frame[base + l2PayloadStart + 5]
        ]
        let pid = UInt16(frame[base + l2PayloadStart + 6]) << 8 | UInt16(frame[base + l2PayloadStart + 7])

        // Trim any trailing Ethernet 60-byte minimum frame padding using the 802.3 length field
        let payloadStart = base + l2PayloadStart + 8
        let payloadEnd = base + l2PayloadStart + snapLength
        let payload = Data(frame[payloadStart..<payloadEnd])

        if oui == EtherTalkConstants.appleTalkOUI && pid == EtherTalkConstants.appleTalkPID {
            return (true, payload)
        }
        if oui == EtherTalkConstants.aarpOUI && pid == EtherTalkConstants.aarpPID {
            return (false, payload)
        }
        return nil
    }

    private static func buildEthernetFrame(
        destination: MacAddress,
        source: MacAddress,
        oui: [UInt8],
        pid: UInt16,
        payload: Data
    ) -> Data {
        var frame = Data()
        frame.append(destination.data)
        frame.append(source.data)

        let llcLength = UInt16(3 + 5 + payload.count)
        frame.append(UInt8((llcLength >> 8) & 0xFF))
        frame.append(UInt8(llcLength & 0xFF))

        frame.append(EtherTalkConstants.dsap)
        frame.append(EtherTalkConstants.ssap)
        frame.append(EtherTalkConstants.control)
        frame.append(contentsOf: oui)
        frame.append(UInt8((pid >> 8) & 0xFF))
        frame.append(UInt8(pid & 0xFF))
        frame.append(payload)

        if frame.count < 60 {
            frame.append(contentsOf: [UInt8](repeating: 0, count: 60 - frame.count))
        }
        return frame
    }
}

public enum DDPHelper {
    public static func buildShortHeader(
        destination: AppleTalkAddress,
        source: AppleTalkAddress,
        protocolType: UInt8,
        payload: Data
    ) -> Data {
        let length = UInt16(DDPConstants.shortHeaderSize + payload.count)
        let lengthWord = length & DDPConstants.lengthMask
        var data = Data()
        data.append(UInt8((lengthWord >> 8) & 0xFF))
        data.append(UInt8(lengthWord & 0xFF))
        data.append(destination.socket)
        data.append(source.socket)
        data.append(protocolType)
        data.append(payload)
        return data
    }

    public static func buildLongHeader(
        destination: AppleTalkAddress,
        source: AppleTalkAddress,
        protocolType: UInt8,
        payload: Data,
        hopCount: UInt8 = 0,
        checksum: UInt16 = 0
    ) -> Data {
        let length = UInt16(DDPConstants.longHeaderSize + payload.count)
        let hopBits = UInt16(hopCount & 0x0F) << 10
        let lengthWord = hopBits | (length & DDPConstants.lengthMask)
        var data = Data(capacity: DDPConstants.longHeaderSize + payload.count)
        data.append(UInt8((lengthWord >> 8) & 0xFF))
        data.append(UInt8(lengthWord & 0xFF))
        data.append(UInt8((checksum >> 8) & 0xFF))
        data.append(UInt8(checksum & 0xFF))
        data.append(UInt8((destination.network >> 8) & 0xFF))
        data.append(UInt8(destination.network & 0xFF))
        data.append(UInt8((source.network >> 8) & 0xFF))
        data.append(UInt8(source.network & 0xFF))
        data.append(destination.node)
        data.append(source.node)
        data.append(destination.socket)
        data.append(source.socket)
        data.append(protocolType)
        data.append(payload)
        return data
    }

    /// Compute the Inside AppleTalk Ch. 4 16-bit DDP checksum over bytes 4..<length
    /// of a long DDP packet (starting at Destination Network, excluding hop/length/checksum).
    public static func computeChecksum(forLongPacket packet: Data) -> UInt16 {
        guard packet.count >= DDPConstants.longHeaderSize else { return 0 }
        let base = packet.startIndex
        var cksum: UInt16 = 0
        for idx in (base + 4)..<packet.endIndex {
            let sum = UInt32(cksum) + UInt32(packet[idx])
            let wrapped = UInt16(sum & 0xFFFF)
            cksum = (wrapped << 1) | (wrapped >> 15)
        }
        return cksum == 0 ? 0xFFFF : cksum
    }

    /// Verify a parsed `DDPDatagram`'s checksum. Returns `true` if checksum is 0 (disabled)
    /// or matches the computed DDP checksum over the long header fields + payload.
    public static func verifyChecksum(_ datagram: DDPDatagram) -> Bool {
        guard !datagram.isShortHeader, datagram.checksum != 0 else { return true }
        let packet = buildLongHeader(
            destination: datagram.destination,
            source: datagram.source,
            protocolType: datagram.protocolType,
            payload: datagram.payload,
            hopCount: datagram.hopCount,
            checksum: datagram.checksum
        )
        return computeChecksum(forLongPacket: packet) == datagram.checksum
    }

    public static func parse(_ data: Data) -> DDPDatagram? {
        // Auto-detect based on length (original behavior)
        parse(data, lapType: nil)
    }

    public static func parse(_ data: Data, lapType: UInt8?) -> DDPDatagram? {
        guard data.count >= DDPConstants.shortHeaderSize else { return nil }
        let base = data.startIndex
        let lengthWord = UInt16(data[base]) << 8 | UInt16(data[base + 1])
        let length = Int(lengthWord & DDPConstants.lengthMask)
        guard length >= DDPConstants.shortHeaderSize,
              length <= data.count else {
            return nil
        }

        // LAP type 1 = short DDP, LAP type 2 = long DDP
        // If lapType provided, use it; otherwise fall back to length-based detection
        let useLongHeader: Bool
        if let lapType = lapType {
            useLongHeader = (lapType == 2)
        } else {
            useLongHeader = (length >= DDPConstants.longHeaderSize && data.count >= DDPConstants.longHeaderSize)
        }

        if useLongHeader {
            guard length >= DDPConstants.longHeaderSize, data.count >= DDPConstants.longHeaderSize else { return nil }
            let hopCount = UInt8((lengthWord >> 10) & 0x0F)
            let checksum = UInt16(data[base + 2]) << 8 | UInt16(data[base + 3])
            let destNet = UInt16(data[base + 4]) << 8 | UInt16(data[base + 5])
            let srcNet = UInt16(data[base + 6]) << 8 | UInt16(data[base + 7])
            let destNode = data[base + 8]
            let srcNode = data[base + 9]
            let destSocket = data[base + 10]
            let srcSocket = data[base + 11]
            let type = data[base + 12]
            let payload = Data(data[(base + 13)..<(base + length)])
            let source = AppleTalkAddress(network: srcNet, node: srcNode, socket: srcSocket)
            let destination = AppleTalkAddress(network: destNet, node: destNode, socket: destSocket)
            return DDPDatagram(
                source: source,
                destination: destination,
                protocolType: type,
                payload: payload,
                hopCount: hopCount,
                checksum: checksum,
                isShortHeader: false
            )
        } else {
            let destSocket = data[base + 2]
            let srcSocket = data[base + 3]
            let type = data[base + 4]
            let payload = Data(data[(base + 5)..<(base + length)])
            let source = AppleTalkAddress(network: 0, node: 0, socket: srcSocket)
            let destination = AppleTalkAddress(network: 0, node: 0, socket: destSocket)
            return DDPDatagram(
                source: source,
                destination: destination,
                protocolType: type,
                payload: payload,
                hopCount: 0,
                checksum: 0,
                isShortHeader: true
            )
        }
    }

    /// Human-readable name for DDP protocol type
    public static func protocolTypeName(_ type: UInt8) -> String {
        switch type {
        case 1: return "RTMP"
        case 2: return "NBP"
        case 3: return "ATP"
        case 4: return "AEP"
        case 5: return "RTMP-Req"
        case 6: return "ZIP"
        case 7: return "ADSP"
        case 22: return "MacIP"
        default: return "?"
        }
    }

    /// Human-readable name for an ATP control byte (*Inside AppleTalk, 2nd Ed.* Ch. 9
    /// Fig. 9-7 pp. 9-14–9-16; Classic `.ATP` `DRVR:10` `0x854..0x86a`; Open Transport 1.1.2
    /// `OTLib$atp` `CD25:25` `FUN_10001568`/`FUN_10002188`).
    ///
    /// Decodes function bits `7..6` (`TReq`/`TResp`/`TRel`), `XO` (`0x20`), `EOM` (`0x10`),
    /// `STS` (`0x08`), and non-default `TRel` timeout indicator bits `2..0` on `TReq`
    /// (`1 = 1m`, `2 = 2m`, `3 = 4m`, `4 = 8m`; `0 = 30s` default omitted for compactness).
    public static func atpControlName(_ control: UInt8) -> String {
        let ctrlBits = control & 0xC0
        var name: String
        switch ctrlBits {
        case 0x40: name = "TReq"
        case 0x80: name = "TResp"
        case 0xC0: name = "TRel"
        default: name = "?"
        }
        if control & 0x20 != 0 { name += "+XO" }
        if control & 0x10 != 0 { name += "+EOM" }
        if control & 0x08 != 0 { name += "+STS" }
        // Classic .ATP (DRVR:10, 0x854..0x86a) & OTLib$atp (FUN_10002188): TReq bits 2..0
        // encode responder TRel timeout (0=30s default, 1=1m, 2=2m, 3=4m, 4=8m).
        if ctrlBits == 0x40 {
            let tRelBits = control & 0x07
            if tRelBits != 0 {
                name += "+TRel=\(atpReleaseTimeoutName(tRelBits))"
            }
        }
        return name
    }

    /// Human-readable label for the 3-bit ATP `TRel` timeout indicator (bits `2..0` of `TReq`).
    /// Matches *Inside AppleTalk, 2nd Ed.* Ch. 9 pp. 9-15–9-16, Classic `.ATP` (`DRVR:10`
    /// `0x854..0x86a`), and `OTLib$atp` (`CD25:25` `FUN_10002188`).
    public static func atpReleaseTimeoutName(_ indicator: UInt8) -> String {
        switch indicator & 0x07 {
        case 0: return "30s"
        case 1: return "1m"
        case 2: return "2m"
        case 3: return "4m"
        case 4: return "8m"
        default: return "reserved(\(indicator & 0x07))"
        }
    }

    /// Human-readable name for ASP function code
    public static func aspFunctionName(_ function: UInt8) -> String {
        switch function {
        case 1: return "CloseSess"
        case 2: return "Command"
        case 3: return "GetStatus"
        case 4: return "OpenSess"
        case 5: return "Tickle"
        case 6: return "Write"
        case 7: return "WriteCont"
        case 8: return "Attention"
        default: return "?"
        }
    }
}

public extension Data {
    /// Hex dump of data for logging
    var hexDump: String {
        self.hex(separator: " ")
    }
}

public enum AARPHelper {
    public static func buildProbe(sourceMac: MacAddress, sourceProto: [UInt8]) -> Data {
        buildPacket(function: 3, sourceMac: sourceMac, sourceProto: sourceProto, targetMac: MacAddress(bytes: [0, 0, 0, 0, 0, 0]), targetProto: sourceProto)
    }

    public static func buildRequest(sourceMac: MacAddress, sourceProto: [UInt8], targetProto: [UInt8]) -> Data {
        buildPacket(function: 1, sourceMac: sourceMac, sourceProto: sourceProto, targetMac: MacAddress(bytes: [0, 0, 0, 0, 0, 0]), targetProto: targetProto)
    }

    public static func buildResponse(sourceMac: MacAddress, sourceProto: [UInt8], targetMac: MacAddress, targetProto: [UInt8]) -> Data {
        buildPacket(function: 2, sourceMac: sourceMac, sourceProto: sourceProto, targetMac: targetMac, targetProto: targetProto)
    }

    public static func buildPacket(function: UInt16, sourceMac: MacAddress, sourceProto: [UInt8], targetMac: MacAddress, targetProto: [UInt8]) -> Data {
        var data = Data()
        data.append(0x00)
        data.append(0x01)
        data.append(0x80)
        data.append(0x9B)
        data.append(0x06)
        data.append(0x04)
        data.append(UInt8((function >> 8) & 0xFF))
        data.append(UInt8(function & 0xFF))
        data.append(sourceMac.data)
        data.append(contentsOf: sourceProto)
        data.append(targetMac.data)
        data.append(contentsOf: targetProto)
        return data
    }

    public static func parse(_ data: Data) -> (function: UInt16, sourceMac: MacAddress, sourceProto: [UInt8], targetMac: MacAddress, targetProto: [UInt8])? {
        guard data.count >= 28 else { return nil }
        let base = data.startIndex
        let hwType = UInt16(data[base]) << 8 | UInt16(data[base + 1])
        let protoType = UInt16(data[base + 2]) << 8 | UInt16(data[base + 3])
        let hwLen = data[base + 4]
        let protoLen = data[base + 5]
        let function = UInt16(data[base + 6]) << 8 | UInt16(data[base + 7])
        guard hwType == 0x0001, protoType == 0x809B, hwLen == 6, protoLen == 4,
              (1...3).contains(function) else {
            return nil
        }
        let sourceMac = MacAddress(bytes: Array(data[(base + 8)..<(base + 14)]))
        let sourceProto = Array(data[(base + 14)..<(base + 18)])
        let targetMac = MacAddress(bytes: Array(data[(base + 18)..<(base + 24)]))
        let targetProto = Array(data[(base + 24)..<(base + 28)])
        return (function, sourceMac, sourceProto, targetMac, targetProto)
    }
}
