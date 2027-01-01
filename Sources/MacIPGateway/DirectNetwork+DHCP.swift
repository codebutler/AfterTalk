// DirectNetwork+DHCP.swift
// MacIPGateway
//
// One DHCP client (RFC 2131) for each Mac.
//
// The Ethernet header has this computer's hardware address, since Wi-Fi carries no other, and the DHCP message
// has one made up for the Mac (`chaddr`), by which the server tells them apart. The server can't send to that one,
// so the message asks for broadcast answers (the BROADCAST flag, section 4.1).

#if !os(WASI)
import AppleTalkCore
import Foundation
import Logging
import Utilities

extension DirectNetwork {
    enum Renewal {
        case renewed(DirectHolding.Lease)
        case refused
        case unanswered
    }

    /// A made-up hardware address that is the same each time the Mac asks, so that it gets the same IP address.
    func hardwareAddress(of client: DirectClient) -> [UInt8] {
        var seed = Data(host?.hardwareAddress ?? [])
        seed.append(Data("\(uplinks[client.uplink]?.interface ?? "")|\(client.network)|\(client.node)".utf8))
        var address = Array(SHA1Hash.hash(seed).prefix(6))
        // Locally administered, for one station (IEEE 802-2014 section 8.4).
        address[0] = address[0] & 0xFC | 0x02
        return address
    }

    // MARK: - Messages

    private func message(
        _ type: DHCPMessageType, for client: DirectClient, transaction: UInt32, options: [DHCPRawOption] = []
    ) -> BOOTPPacket {
        var all = [DHCPRawOption(code: .dhcpMessageType, value: Data([type.rawValue]))] + options
        if [.discover, .request].contains(type) {
            all.append(DHCPRawOption(code: .hostName, value: Data("classic-mac-\(client.node)".utf8)))
            let wanted: [DHCPOptionCode] = [.subnetMask, .router, .dnsServer, .leaseTime]
            all.append(DHCPRawOption(code: .parameterRequestList, value: Data(wanted.map(\.rawValue))))
        }
        return BOOTPPacket(
            op: .bootRequest, xid: transaction, flags: BOOTPConstants.broadcastFlag,
            chaddr: Data(hardwareAddress(of: client)), options: all
        )
    }

    private func packet(_ message: BOOTPPacket, from source: IPv4Address, to destination: IPv4Address) -> IPv4Packet {
        let udp = UDPPacket(
            sourcePort: BOOTPConstants.clientPort, destinationPort: BOOTPConstants.serverPort, payload: message.encode()
        )
        return IPv4Packet(
            identification: .random(in: 1...UInt16.max), ttl: 64, protocolNumber: IPProtocol.udp.rawValue,
            source: source, destination: destination,
            payload: udp.serialize(sourceIP: source, destinationIP: destination)
        )
    }

    /// Sends a request until there is an answer of one of the types, waiting longer each time.
    private func exchange(
        _ request: BOOTPPacket, from source: IPv4Address = .zero, to destination: IPv4Address = .broadcast,
        expecting types: Set<DHCPMessageType>, waits: [Duration]
    ) async -> BOOTPPacket? {
        dhcpReplies[request.xid] = []
        defer { dhcpReplies[request.xid] = nil }
        for wait in waits {
            await send(packet(request, from: source, to: destination))
            let end = ContinuousClock.now + wait
            while let reply = await nextReply(to: request.xid, until: end) {
                if let type = reply.dhcpMessageType, types.contains(type) { return reply }
            }
        }
        return nil
    }

    private func nextReply(to transaction: UInt32, until end: ContinuousClock.Instant) async -> BOOTPPacket? {
        if dhcpReplies[transaction]?.isEmpty == false { return dhcpReplies[transaction]?.removeFirst() }
        guard .now < end else { return nil }
        let timer = Task {
            guard (try? await Task.sleep(until: end, clock: .continuous)) != nil else { return }
            dhcpWaiters.removeValue(forKey: transaction)?.resume(returning: nil)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { dhcpWaiters[transaction] = $0 }
    }

    func receiveDHCP(_ payload: Data) {
        // The answers to this computer's own requests, and to other computers, come by here too.
        guard let reply = try? BOOTPPacket.parse(payload), reply.op == .bootReply,
              dhcpReplies[reply.xid] != nil else { return }
        if let waiter = dhcpWaiters.removeValue(forKey: reply.xid) {
            waiter.resume(returning: reply)
        } else {
            dhcpReplies[reply.xid]?.append(reply)
        }
    }

    // MARK: - Leases

    private static func option(_ code: DHCPOptionCode, _ address: IPv4Address) -> DHCPRawOption {
        DHCPRawOption(code: code, value: address.bigEndianData)
    }

    /// The lease that a DHCPACK gives. `fallback` is the server, for an answer that doesn't name it.
    private func lease(from reply: BOOTPPacket, fallback: IPv4Address = .zero) -> DirectHolding.Lease {
        if let servers = reply.optionValue(.dnsServer), let server = IPv4Address(bigEndianBytes: servers), !server.isZero {
            noteDNS(server)
        }
        let time = reply.optionValue(.leaseTime).flatMap { IPv4Address(bigEndianBytes: $0)?.rawValue } ?? 3600
        // All ones means for ever (RFC 2131 section 3.3). A year does as well.
        let seconds = Double(min(max(time, 60), 31_536_000))
        let now = ContinuousClock.now
        return DirectHolding.Lease(
            server: reply.serverIdentifier.map { IPv4Address(rawValue: $0.rawValue) } ?? fallback,
            renewAt: now + .seconds(seconds * 0.5), rebindAt: now + .seconds(seconds * 0.875),
            expiresAt: now + .seconds(seconds)
        )
    }

    /// A new lease (RFC 2131 section 3.1).
    func obtainLease(for client: DirectClient) async -> (address: IPv4Address, lease: DirectHolding.Lease)? {
        let transaction = UInt32.random(in: 1...UInt32.max)
        // Some servers check that an address is free before they offer it, which takes a second or more.
        guard let offer = await exchange(
            message(.discover, for: client, transaction: transaction), expecting: [.offer],
            waits: [.seconds(2), .seconds(3), .seconds(4)]
        ), let server = offer.serverIdentifier else {
            directLogger.warning("No DHCP server answers, so a Mac gets no address")
            return nil
        }
        let address = IPv4Address(rawValue: offer.yiaddr.rawValue)
        let options = [Self.option(.requestedIPAddress, address), Self.option(.serverIdentifier, IPv4Address(rawValue: server.rawValue))]
        guard let answer = await exchange(
            message(.request, for: client, transaction: transaction, options: options), expecting: [.ack, .nak],
            waits: [.seconds(1), .seconds(2), .seconds(2)]
        ), answer.dhcpMessageType == .ack else { return nil }
        return (IPv4Address(rawValue: answer.yiaddr.rawValue), lease(from: answer, fallback: IPv4Address(rawValue: server.rawValue)))
    }

    /// Asks whether an address that a Mac already uses is leased to it (section 3.2).
    func confirmLease(of address: IPv4Address, for client: DirectClient) async -> DirectHolding.Lease? {
        let request = message(
            .request, for: client, transaction: .random(in: 1...UInt32.max),
            options: [Self.option(.requestedIPAddress, address)]
        )
        guard let answer = await exchange(request, expecting: [.ack, .nak], waits: [.seconds(1), .seconds(1)]),
              answer.dhcpMessageType == .ack, answer.yiaddr.rawValue == address.rawValue else { return nil }
        return lease(from: answer)
    }

    /// Asks the server itself, or after T2 any server, for more time (section 4.4.5).
    func renew(
        _ address: IPv4Address, _ lease: DirectHolding.Lease, for client: DirectClient, now: ContinuousClock.Instant
    ) async -> Renewal {
        var request = message(.request, for: client, transaction: .random(in: 1...UInt32.max))
        request.ciaddr = NetBootIPv4(rawValue: address.rawValue)
        let isLate = now >= lease.rebindAt || lease.server.isZero
        guard let answer = await exchange(
            request, from: address, to: isLate ? .broadcast : lease.server, expecting: [.ack, .nak],
            waits: [.seconds(2), .seconds(3)]
        ) else { return .unanswered }
        guard answer.dhcpMessageType == .ack else { return .refused }
        return .renewed(self.lease(from: answer, fallback: lease.server))
    }

    /// Gives a lease back (section 4.4.6).
    func releaseLease(_ address: IPv4Address, _ lease: DirectHolding.Lease, for client: DirectClient) async {
        guard !lease.server.isZero else { return }
        var release = message(
            .release, for: client, transaction: .random(in: 1...UInt32.max),
            options: [Self.option(.serverIdentifier, lease.server)]
        )
        release.flags = 0
        release.ciaddr = NetBootIPv4(rawValue: address.rawValue)
        await send(packet(release, from: address, to: lease.server))
    }

    /// Tells the server that another computer uses the address it gave (section 4.4.4, table 5).
    func declineLease(_ address: IPv4Address, _ lease: DirectHolding.Lease, for client: DirectClient) async {
        var decline = message(
            .decline, for: client, transaction: .random(in: 1...UInt32.max),
            options: [Self.option(.requestedIPAddress, address), Self.option(.serverIdentifier, lease.server)]
        )
        decline.flags = 0
        await send(packet(decline, from: .zero, to: .broadcast))
    }
}
#endif
