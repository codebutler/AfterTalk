// PacketFirewall.swift
// AppleTalkCore
//
// Checks datagrams from other people's networks before an old Mac sees them, and remembers what was
// blocked. Only clear violations and documented attacks are blocked, because some old software bends
// the rules. WASI-safe: the web demo links its Macs to peers as well.
//
// References:
// - Formats: *Inside AppleTalk, 2nd Ed.*, Ch. 4 (DDP), 5 (RTMP), 6 (AEP), 7 (NBP), 8 (ZIP), 9 (ATP),
//   12 (ADSP), and RFC 791, 768 and 793 for IP inside DDP type 22 (MacIP).
// - Attacks: CVE-2009-1236 (ZIP Notify), CVE-1999-0128 (ping of death, crashes System 7:
//   https://insecure.org/sploits/ping-o-death.html), CVE-1999-0016 (LAND, crashes MacTCP and Mac OS 8.0:
//   https://insecure.org/sploits/land.ip.DOS.html), and MacTCP's crash under many SYN packets
//   (https://insecure.org/sploits/mac.tcp.syn.html).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Logging
import Utilities

private let firewallLogger = Logger(label: "com.codebutler.aftertalk.firewall")

/// Why the ``PacketFirewall`` blocked a datagram.
public enum PacketFirewallRule: String, CaseIterable, Codable, Sendable {
    // Broken formats.
    case malformedDDP = "malformed_ddp"
    case malformedNBP = "malformed_nbp"
    case malformedRTMP = "malformed_rtmp"
    case malformedZIP = "malformed_zip"
    case malformedAEP = "malformed_aep"
    case malformedATP = "malformed_atp"
    case malformedADSP = "malformed_adsp"
    case malformedIP = "malformed_ip"
    // Attacks that use valid packets, or that are known by name.
    /// The sender says it is on a cable here, but the datagram came from elsewhere.
    case forgedSender = "forged_sender"
    /// The sender is the receiver, which makes a Mac answer itself (LAND).
    case sentToItself = "sent_to_itself"
    /// RTMP Data for a single cable, which would give a Mac another router.
    case remoteRouting = "remote_routing"
    /// ZIP Notify or a GetNetInfo Reply for a single cable, which would move a Mac to another zone.
    case remoteZoneChange = "remote_zone_change"
    /// An echo request or name lookup that makes every Mac on a cable answer (smurf).
    case broadcastEcho = "broadcast_echo"
    /// An IP fragment that ends beyond the largest IP packet.
    case pingOfDeath = "ping_of_death"
    /// Too many new TCP connections in a second.
    case synFlood = "syn_flood"
    /// A connection or request from the internet that the Mac did not ask for.
    case unsolicitedFromInternet = "unsolicited_from_internet"

    /// The reason in the words shown to people.
    public var displayName: String {
        switch self {
        case .malformedDDP: "Malformed DDP packet"
        case .malformedNBP: "Malformed name lookup"
        case .malformedRTMP: "Malformed routing packet"
        case .malformedZIP: "Malformed zone packet"
        case .malformedAEP: "Malformed echo packet"
        case .malformedATP: "Malformed ATP packet"
        case .malformedADSP: "Malformed ADSP packet"
        case .malformedIP: "Malformed IP packet"
        case .forgedSender: "Forged sender"
        case .sentToItself: "Sender same as receiver"
        case .remoteRouting: "Routing change from outside"
        case .remoteZoneChange: "Zone change from outside"
        case .broadcastEcho: "Echo to a whole network"
        case .pingOfDeath: "Ping of death"
        case .synFlood: "Connection flood"
        case .unsolicitedFromInternet: "Uninvited from the internet"
        }
    }
}

/// Checks datagrams that come from another network, such as a peer's or GlobalTalk.
///
/// The checks of one datagram are `static` and keep nothing. An instance also counts new TCP
/// connections, which takes more than one datagram.
public final class PacketFirewall: Sendable {
    /// New TCP connections to one Mac in a second. Browsing with several connections at once stays far
    /// below it, and a port scan, which crashes MacTCP, goes far above it.
    static let maxNewConnectionsPerSecond = 100
    /// One sender may use only a part of them, so that it does not keep the others out.
    static let maxNewConnectionsPerSender = 50
    /// Receivers, and pairs of sender and receiver, that are counted at once, so that a flood to many addresses
    /// cannot fill the memory. Further receivers share one count until the second is over.
    static let maxCounted = 4096

    private struct State {
        /// New connections since `countStart` to each receiver, and from each sender to each receiver.
        var receiverCounts: [[UInt8]: Int] = [:]
        var senderCounts: [[UInt8]: Int] = [:]
        var countStart = ContinuousClock.now
    }

    private let state = Locked(State())

    public init() {}

    /// The rule that a DDP datagram from another network breaks, or `nil` when it may pass.
    public func violation(in datagram: DDPDatagram, now: ContinuousClock.Instant = .now) -> PacketFirewallRule? {
        if let rule = Self.violation(in: datagram) { return rule }
        guard datagram.protocolType == DDPConstants.protocolIP else { return nil }
        return isFlood([UInt8](datagram.payload), now: now) ? .synFlood : nil
    }

    /// The rule that an IPv4 packet to an old Mac breaks, or `nil` when it may pass.
    public func violation(inIPv4 packet: Data, now: ContinuousClock.Instant = .now) -> PacketFirewallRule? {
        let bytes = [UInt8](packet)
        return Self.violation(inIPv4: bytes) ?? (isFlood(bytes, now: now) ? .synFlood : nil)
    }

    // MARK: - DDP

    /// The check of one datagram on its own. See ``violation(in:now:)``.
    public static func violation(in datagram: DDPDatagram) -> PacketFirewallRule? {
        let source = datagram.source, destination = datagram.destination
        // Sockets 0 and 255 are reserved (Ch. 4 p. 4-5), and DDP carries at most 586 bytes (p. 4-15).
        guard source.socket != 0, source.socket != 0xFF, destination.socket != 0, destination.socket != 0xFF,
              datagram.payload.count <= DDPConstants.maxPayloadSize else { return .malformedDDP }
        if source == destination { return .sentToItself }

        let bytes = [UInt8](datagram.payload)
        switch datagram.protocolType {
        case DDPConstants.protocolNBP: return violation(inNBP: bytes)
        case DDPConstants.protocolRTMPData:
            // Routers send their tables only on their own cable, to socket 1 (Ch. 5, "RTMP Data packets").
            // Answers to a Route Data Request go to the asker's own socket and may come from afar.
            if destination.socket == DDPConstants.rtmpSocket { return .remoteRouting }
            return isRTMPData(bytes) ? nil : .malformedRTMP
        case DDPConstants.protocolAEP:
            // Function 1 is a request and 2 a reply (Ch. 6, Fig. 6-1).
            guard let function = bytes.first, function == 1 || function == 2 else { return .malformedAEP }
            return function == 1 && destination.node == 0xFF ? .broadcastEcho : nil
        case DDPConstants.protocolATP:
            return violation(inATP: bytes, isFromZIP: source.socket == DDPConstants.zisSocket)
        case DDPConstants.protocolZIP: return violation(inZIP: bytes, to: destination.socket)
        case DDPConstants.protocolADSP: return isADSP(bytes) ? nil : .malformedADSP
        case DDPConstants.protocolIP: return violation(inIPv4: bytes)
        default: return nil
        }
    }

    /// Function and tuple count (4 bits each), ID, then the tuples: address (4), enumerator (1), and the
    /// object, type and zone with up to 32 characters each (Ch. 7, Figs. 7-1 and 7-2, pp. 7-14 to 7-17).
    private static func violation(inNBP bytes: [UInt8]) -> PacketFirewallRule? {
        guard bytes.count >= 2 else { return .malformedNBP }
        let function = bytes[0] >> 4
        // Later versions have more functions, which an old Mac ignores.
        guard (NBPConstants.brRq...NBPConstants.fwdReq).contains(function) else { return nil }
        let count = Int(bytes[0] & 0x0F)
        // A request asks for one name (p. 7-16).
        guard count > 0 || function == NBPConstants.lookupReply else { return .malformedNBP }
        var offset = 2
        for _ in 0..<count {
            guard offset + 5 <= bytes.count else { return .malformedNBP }
            let node = bytes[offset + 2]
            // Everyone who has the name answers to this address.
            if function != NBPConstants.lookupReply, node == 0xFF { return .broadcastEcho }
            offset += 5
            for _ in 0..<3 {
                guard let next = endOfName(in: bytes, at: offset) else { return .malformedNBP }
                offset = next
            }
        }
        return nil
    }

    /// The offset after a length byte and a name of up to 32 characters, or `nil` when it does not fit.
    private static func endOfName(in bytes: [UInt8], at offset: Int) -> Int? {
        guard offset < bytes.count else { return nil }
        let length = Int(bytes[offset]), end = offset + 1 + length
        return length <= NBPConstants.maxNameLength && end <= bytes.count ? end : nil
    }

    /// The sender's network (2), the length of its node ID in bits, and the node ID (Ch. 5, Fig. 5-5).
    private static func isRTMPData(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 4 && bytes[2] == 8
    }

    /// Control, bitmap or sequence number, transaction ID (2) and user bytes (4) (Ch. 9, "ATP packet format").
    private static func violation(inATP bytes: [UInt8], isFromZIP: Bool) -> PacketFirewallRule? {
        // The function is 01 for a request, 10 for a response and 11 for a release.
        guard bytes.count >= 8, bytes[0] >> 6 != 0 else { return .malformedATP }
        guard bytes[0] >> 6 == 2 else { return nil }
        // A response is packet 0 to 7 of its message (p. 9-10), and a Mac puts it in the buffer with this number.
        guard bytes[1] <= 7 else { return .malformedATP }
        // GetZoneList, GetLocalZones and GetMyZone: the last two user bytes count the zone names in the data
        // (Ch. 8, Figs. 8-2 and 8-3).
        guard isFromZIP else { return nil }
        var offset = 8
        for _ in 0..<(Int(bytes[6]) << 8 | Int(bytes[7])) {
            guard let next = endOfName(in: bytes, at: offset) else { return .malformedZIP }
            offset = next
        }
        return nil
    }

    /// Function (1), then what belongs to it (Ch. 8, Figs. 8-1, 8-4 and 8-5).
    private static func violation(inZIP bytes: [UInt8], to socket: UInt8) -> PacketFirewallRule? {
        guard bytes.count >= 2 else { return .malformedZIP }
        switch bytes[0] {
        case 2, 8:
            // Reply and Extended Reply: a count, then a network number (2) and a zone name for each. The count of
            // an Extended Reply is that of all its packets, so the packet's end decides.
            var offset = 2
            while offset < bytes.count {
                // Some senders pad to an even length.
                if offset == bytes.count - 1, bytes[offset] == 0 { return nil }
                guard let next = endOfName(in: bytes, at: offset + 2) else { return .malformedZIP }
                offset = next
            }
            return nil
        case 7:
            // Notify is for the Macs on the router's own cable (p. 8-22). Mac OS X 10.5.6 and older also
            // crash on a broken one (CVE-2009-1236), so none may pass.
            return .remoteZoneChange
        case 6:
            // So is a GetNetInfo Reply. A program that asked a far router gets it on its own socket (p. 8-17).
            return socket == DDPConstants.zisSocket ? .remoteZoneChange : nil
        default:
            return nil
        }
    }

    /// Connection ID (2), two sequence numbers (4 each), window (2) and descriptor (Ch. 12, Fig. 12-2). The
    /// descriptor's highest bit marks a control packet; codes 1 to 4 open a connection and have 8 more bytes.
    private static func isADSP(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= ADSPConstants.headerSize else { return false }
        let descriptor = bytes[12]
        guard descriptor & 0x80 != 0, (1...4).contains(descriptor & 0x0F) else { return true }
        return bytes.count >= ADSPConstants.openPacketSize
    }

    // MARK: - IPv4

    /// The check of one IPv4 packet or fragment on its own. See ``violation(inIPv4:now:)``.
    public static func violation(inIPv4 packet: Data) -> PacketFirewallRule? {
        violation(inIPv4: [UInt8](packet))
    }

    private static func violation(inIPv4 bytes: [UInt8]) -> PacketFirewallRule? {
        func word(_ offset: Int) -> Int { Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) }

        // Version and header length, total length, flags and fragment offset (RFC 791 section 3.1).
        guard bytes.count >= 20, bytes[0] >> 4 == 4 else { return .malformedIP }
        let headerLength = Int(bytes[0] & 0x0F) * 4, totalLength = word(2)
        guard headerLength >= 20, totalLength >= headerLength, totalLength <= bytes.count else { return .malformedIP }
        let offset = (word(6) & 0x1FFF) * 8, hasMore = word(6) & 0x2000 != 0
        // The packet that the fragments make may have 65,535 bytes with its header.
        if offset + totalLength > 65_535 { return .pingOfDeath }
        if bytes[12..<16] == bytes[16..<20] { return .sentToItself }
        // Loopback, multicast and broadcast addresses never send (RFC 1122 section 3.2.1.3).
        if bytes[12] == 127 || bytes[12] >= 224 { return .forgedSender }

        // The transport header must be in the first fragment. A TCP fragment at offset 8 would overwrite the
        // flags of one that was already checked (RFC 1858 section 3).
        let length = totalLength - headerLength
        switch bytes[9] {
        case 6:
            if offset == 8 { return .malformedIP }
            guard offset == 0 else { return nil }
            guard length >= 20 else { return .malformedIP }
            let tcpHeader = Int(bytes[headerLength + 12] >> 4) * 4
            return tcpHeader >= 20 && tcpHeader <= length ? nil : .malformedIP
        case 17:
            guard offset == 0 else { return nil }
            guard length >= 8 else { return .malformedIP }
            let udpLength = word(headerLength + 4)
            return udpLength >= 8 && (hasMore || udpLength <= length) ? nil : .malformedIP
        case 1:
            return offset > 0 || length >= 4 ? nil : .malformedIP
        default:
            return nil
        }
    }

    /// Counts a new TCP connection: SYN without ACK (RFC 793 section 3.1). `bytes` passed the check above.
    private func isFlood(_ bytes: [UInt8], now: ContinuousClock.Instant) -> Bool {
        let headerLength = Int(bytes[0] & 0x0F) * 4
        let isFirstFragment = bytes[6] & 0x1F == 0 && bytes[7] == 0
        guard bytes[9] == 6, isFirstFragment, bytes[headerLength + 13] & 0x12 == 0x02 else { return false }
        let receiver = Array(bytes[16..<20]), pair = Array(bytes[12..<20])
        return state.withLock { state in
            if now - state.countStart >= .seconds(1) {
                state.receiverCounts.removeAll(keepingCapacity: true)
                state.senderCounts.removeAll(keepingCapacity: true)
                state.countStart = now
            }
            // What one sender sends above its part does not count against the others.
            if state.senderCounts[pair] != nil || state.senderCounts.count < Self.maxCounted {
                state.senderCounts[pair, default: 0] += 1
                if state.senderCounts[pair, default: 0] > Self.maxNewConnectionsPerSender { return true }
            }
            let key = state.receiverCounts[receiver] != nil || state.receiverCounts.count < Self.maxCounted ? receiver : []
            state.receiverCounts[key, default: 0] += 1
            return state.receiverCounts[key, default: 0] > Self.maxNewConnectionsPerSecond
        }
    }
}

// MARK: - Uninvited from the internet

/// Keeps the internet from starting connections to old Macs that have an address of the local network.
///
/// A router at home that translates addresses does this already. One that doesn't, such as at a university
/// where every computer has a public address, would leave a Mac without any protection. So packets that start
/// something only pass from the local network, and from hosts that the Mac itself talked to lately. The latter
/// keeps active FTP working, whose server opens the data connection (RFC 959 section 3.2).
public final class InternetGuard: Sendable {
    /// How long a host that a Mac sent something to may start connections to it.
    static let contactLifetime: Duration = .seconds(600)
    static let maxContacts = 4096

    private struct Contact: Hashable {
        let mac: UInt32, host: UInt32
    }

    private let localNetwork: (address: UInt32, mask: UInt32)
    private let contacts = Locked<[Contact: ContinuousClock.Instant]>([:])

    /// - Parameter localNetwork: In host byte order.
    public init(localNetwork: (address: UInt32, mask: UInt32)) { self.localNetwork = localNetwork }

    /// Whether `address` is in the local network or in a range that the internet does not carry: private use
    /// (RFC 1918), carrier NAT (RFC 6598), link-local (RFC 3927) and loopback.
    func isLocal(_ address: UInt32) -> Bool {
        address & localNetwork.mask == localNetwork.address & localNetwork.mask
            || address >> 24 == 10 || address >> 20 == 0xAC1 || address >> 16 == 0xC0A8
            || address >> 22 == 0x6440_0000 >> 22 || address >> 16 == 0xA9FE || address >> 24 == 127
    }

    /// The Mac with the address `mac` sent something to `host`.
    public func noteContact(from mac: UInt32, to host: UInt32, now: ContinuousClock.Instant = .now) {
        guard !isLocal(host) else { return }
        contacts.withLock { contacts in
            if contacts.count >= Self.maxContacts, contacts[Contact(mac: mac, host: host)] == nil {
                contacts = contacts.filter { now - $0.value < Self.contactLifetime }
                if contacts.count >= Self.maxContacts, let oldest = contacts.min(by: { $0.value < $1.value })?.key {
                    contacts[oldest] = nil
                }
            }
            contacts[Contact(mac: mac, host: host)] = now
        }
    }

    /// Checks a whole IPv4 packet, not a fragment, that passed ``PacketFirewall/violation(inIPv4:)``.
    public func violation(inIPv4 packet: Data, now: ContinuousClock.Instant = .now) -> PacketFirewallRule? {
        let bytes = [UInt8](packet)
        guard bytes.count >= 20 else { return .malformedIP }
        func address(_ offset: Int) -> UInt32 { bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        let host = address(12), header = Int(bytes[0] & 0x0F) * 4
        guard !isLocal(host) else { return nil }

        let startsSomething = switch bytes[9] {
        case 6: bytes.count > header + 13 && bytes[header + 13] & 0x12 == 0x02 // SYN without ACK (RFC 9293 section 3.5)
        case 17: true
        // Echo, timestamp, information and address mask requests (RFC 792, RFC 950).
        case 1: bytes.count > header && [8, 13, 15, 17].contains(bytes[header])
        default: true
        }
        guard startsSomething else { return nil }
        let last = contacts.withLock { $0[Contact(mac: address(16), host: host)] }
        if let last, now - last < Self.contactLifetime { return nil }
        return .unsolicitedFromInternet
    }
}

// MARK: - What was blocked

/// Datagrams that were blocked for the same reason, from the same sender.
public struct BlockedTraffic: Identifiable, Equatable, Sendable {
    /// Where the datagrams came in, such as the router port, and who sent them.
    public let origin: String
    public let source: String
    public let rule: PacketFirewallRule
    /// Where the last one was going.
    public fileprivate(set) var destination: String
    public fileprivate(set) var count: Int
    public fileprivate(set) var firstSeen: Date
    public fileprivate(set) var lastSeen: Date

    public var id: String { "\(origin)|\(source)|\(rule.rawValue)" }

    public init(
        origin: String, source: String, destination: String, rule: PacketFirewallRule,
        count: Int = 1, firstSeen: Date = Date(), lastSeen: Date = Date()
    ) {
        self.origin = origin
        self.source = source
        self.destination = destination
        self.rule = rule
        self.count = count
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
    }
}

/// What the firewall blocked since this program started. Peers, the router, MacIP and dial-in all write to
/// ``shared``, so that the app can show it in one place.
public final class PacketFirewallLog: Sendable {
    public static let shared = PacketFirewallLog()

    /// Rows kept. The sender of a flood can change its address each time, so the oldest row goes.
    static let maxEntries = 200
    /// Log lines for new rows in a minute. A flood with changing senders would otherwise hide everything else.
    static let maxNoticesPerMinute = 20

    private struct State {
        var entries: [String: BlockedTraffic] = [:]
        var notices: (start: ContinuousClock.Instant, count: Int)?

        /// The number of this new row within its minute.
        mutating func nextNotice(now: ContinuousClock.Instant) -> Int {
            var current = notices ?? (now, 0)
            if now - current.start >= .seconds(60) { current = (now, 0) }
            current.count += 1
            notices = current
            return current.count
        }
    }

    private let state = Locked(State())

    public init() {}

    public func record(
        _ rule: PacketFirewallRule, origin: String, source: String, destination: String, at date: Date = Date()
    ) {
        let now = ContinuousClock.now
        let new = BlockedTraffic(
            origin: origin, source: source, destination: destination, rule: rule, firstSeen: date, lastSeen: date
        )
        let notice: Int? = state.withLock { state in
            if var old = state.entries[new.id] {
                old.count += 1
                old.lastSeen = date
                old.destination = destination
                state.entries[new.id] = old
                return nil
            }
            if state.entries.count >= Self.maxEntries,
               let oldest = state.entries.min(by: { $0.value.lastSeen < $1.value.lastSeen })?.key {
                state.entries[oldest] = nil
            }
            state.entries[new.id] = new
            return state.nextNotice(now: now)
        }
        // Once for each row, so that a flood does not fill the log.
        guard let notice, notice <= Self.maxNoticesPerMinute else { return }
        let rest = notice == Self.maxNoticesPerMinute ? ". More is blocked, but not logged for a minute" : ""
        firewallLogger.notice("Blocked on \(origin): \(rule.displayName), from \(source) to \(destination)\(rest)")
    }

    /// The number of a new row within its minute.
    func nextNotice(now: ContinuousClock.Instant) -> Int { state.withLock { $0.nextNotice(now: now) } }

    public func record(_ rule: PacketFirewallRule, origin: String, datagram: DDPDatagram) {
        func name(_ address: AppleTalkAddress) -> String { "\(address.network).\(address.node).\(address.socket)" }
        // Without the sender's socket, which a scan would change each time.
        record(
            rule, origin: origin, source: "\(datagram.source.network).\(datagram.source.node)",
            destination: name(datagram.destination)
        )
    }

    /// The newest first.
    public func snapshot() -> [BlockedTraffic] {
        state.withLock { state in state.entries.values.sorted { ($0.lastSeen, $0.id) > ($1.lastSeen, $1.id) } }
    }

    public func clear() {
        state.withLock { $0.entries.removeAll() }
    }
}
