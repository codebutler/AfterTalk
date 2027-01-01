// LANFrames.swift
// MacIPGateway
//
// What MacIP sends and receives on the local network when Macs are connected directly to it.

import Foundation

/// An Ethernet II frame (RFC 894): destination, source, type, data.
struct EthernetFrame: Equatable, Sendable {
    static let typeIPv4: UInt16 = 0x0800, typeARP: UInt16 = 0x0806
    static let broadcast = [UInt8](repeating: 0xFF, count: 6)
    /// Shorter frames are filled up with zeros (RFC 894). 60 bytes without the check sequence.
    private static let minimumLength = 60

    var destination: [UInt8]
    var source: [UInt8]
    var type: UInt16
    var payload: Data

    init(destination: [UInt8], source: [UInt8], type: UInt16, payload: Data) {
        self.destination = destination
        self.source = source
        self.type = type
        self.payload = payload
    }

    init?(_ data: Data) {
        guard data.count >= 14 else { return nil }
        let header = [UInt8](data.prefix(14))
        self.init(
            destination: Array(header[0..<6]), source: Array(header[6..<12]),
            type: UInt16(header[12]) << 8 | UInt16(header[13]), payload: Data(data.dropFirst(14))
        )
    }

    func serialize() -> Data {
        var data = Data(destination + source + [UInt8(type >> 8), UInt8(type & 0xFF)])
        data.append(payload)
        if data.count < Self.minimumLength { data.append(Data(count: Self.minimumLength - data.count)) }
        return data
    }

    /// The address that carries an IPv4 multicast group (RFC 1112 section 6.4): its low 23 bits.
    static func multicast(_ group: IPv4Address) -> [UInt8] {
        let bytes = group.bigEndianBytes
        return [0x01, 0x00, 0x5E, bytes[1] & 0x7F, bytes[2], bytes[3]]
    }
}

/// An ARP packet for IPv4 over Ethernet (RFC 826).
struct ARPPacket: Equatable, Sendable {
    static let request: UInt16 = 1, reply: UInt16 = 2
    /// Hardware type 1 (Ethernet), protocol type 0x0800 (IPv4), and the lengths of their addresses.
    private static let header: [UInt8] = [0, 1, 0x08, 0x00, 6, 4]

    var operation: UInt16
    var senderHardware: [UInt8]
    var senderIP: IPv4Address
    var targetHardware = [UInt8](repeating: 0, count: 6)
    var targetIP: IPv4Address

    init(
        operation: UInt16, senderHardware: [UInt8], senderIP: IPv4Address,
        targetHardware: [UInt8] = [UInt8](repeating: 0, count: 6), targetIP: IPv4Address
    ) {
        self.operation = operation
        self.senderHardware = senderHardware
        self.senderIP = senderIP
        self.targetHardware = targetHardware
        self.targetIP = targetIP
    }

    init?(_ data: Data) {
        let bytes = [UInt8](data.prefix(28))
        guard bytes.count == 28, Array(bytes[0..<6]) == Self.header,
              let sender = IPv4Address(bigEndianBytes: Data(bytes), at: 14),
              let target = IPv4Address(bigEndianBytes: Data(bytes), at: 24) else { return nil }
        self.init(
            operation: UInt16(bytes[6]) << 8 | UInt16(bytes[7]), senderHardware: Array(bytes[8..<14]),
            senderIP: sender, targetHardware: Array(bytes[18..<24]), targetIP: target
        )
    }

    func serialize() -> Data {
        var bytes = Self.header + [UInt8(operation >> 8), UInt8(operation & 0xFF)]
        bytes += senderHardware + senderIP.bigEndianBytes + targetHardware + targetIP.bigEndianBytes
        return Data(bytes)
    }
}

extension IPv4Packet {
    /// The packet with a whole TCP or UDP checksum.
    ///
    /// A packet from a program or virtual machine on the same computer may come without: the system leaves the
    /// sum to the network card, and keeps only that of the pseudo header in the field (Linux,
    /// `Documentation/networking/checksum-offloads.rst`). A Mac would drop such a packet.
    func completingChecksum() -> IPv4Packet {
        let field: Int
        switch protocolNumber {
        case IPProtocol.tcp.rawValue: field = 16
        case IPProtocol.udp.rawValue: field = 6
        default: return self
        }
        guard !isFragmented, payload.count >= field + 2 else { return self }
        // RFC 9293 section 3.1: addresses, protocol and length.
        func checksum(_ segment: Data) -> UInt16 {
            IPChecksum.transportChecksum(
                source: source, destination: destination, protocolNumber: protocolNumber, segment: segment
            )
        }
        let partial = ~checksum(Data(count: payload.count))
        var bytes = [UInt8](payload)
        guard UInt16(bytes[field]) << 8 | UInt16(bytes[field + 1]) == partial else { return self }
        bytes[field] = 0
        bytes[field + 1] = 0
        var whole = checksum(Data(bytes))
        // Zero means "no checksum" in UDP (RFC 768).
        if whole == 0, protocolNumber == IPProtocol.udp.rawValue { whole = 0xFFFF }
        bytes[field] = UInt8(whole >> 8)
        bytes[field + 1] = UInt8(whole & 0xFF)
        var completed = self
        completed.payload = Data(bytes)
        return completed
    }

    /// The TCP segments of this packet, each at most `mtu` bytes long as a packet. Anything else stays whole.
    ///
    /// Linux joins segments that arrive in a row before it hands them on (`segmentation-offloads.rst`, GRO). Split
    /// into IP fragments instead, one lost DDP packet would cost the Mac all of them.
    func splittingTCP(mtu: Int) -> [IPv4Packet] {
        guard protocolNumber == IPProtocol.tcp.rawValue, !isFragmented, 20 + options.count + payload.count > mtu,
              let tcp = TCPPacket.parse(
                  payload, sourceIP: source, destinationIP: destination, validateChecksum: false
              ) else { return [self] }
        let size = mtu - 20 - options.count - 20 - tcp.options.count
        guard size > 0, tcp.payload.count > size else { return [self] }
        return stride(from: 0, to: tcp.payload.count, by: size).enumerated().map { index, offset in
            var segment = tcp
            segment.sequenceNumber &+= UInt32(offset)
            segment.payload = Data(tcp.payload.dropFirst(offset).prefix(size))
            // Only the last segment ends the data (RFC 9293 section 3.10.7.4).
            if offset + size < tcp.payload.count { segment.flags.subtract([.fin, .psh]) }
            var packet = self
            packet.identification &+= UInt16(truncatingIfNeeded: index)
            packet.payload = segment.serialize(sourceIP: source, destinationIP: destination)
            return packet
        }
    }
}
