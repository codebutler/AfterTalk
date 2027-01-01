// IPPacket.swift
// MacIPGateway
//
// Pure-Swift IPv4, ICMP, UDP, and TCP packet parsing, serialization, RFC 1071
// checksums, IPv4 fragmentation/reassembly for the 586-byte AppleTalk DDP MTU,
// and TCP MSS clamping (<= 536 bytes) so Classic Mac TCP flows cleanly over DDP.

public import Foundation

// MARK: - Protocol Numbers & MTU Constants

/// Protocol number in the IPv4 header (RFC 791, Section 3.1) of the protocols the gateway handles.
public enum IPProtocol: UInt8, Sendable {
    case icmp = 1
    case tcp = 6
    case udp = 17
}

/// Largest packets that fit through MacIP, where one IP packet travels in one DDP datagram.
public enum MacIPMTU {
    /// Hard AppleTalk DDP payload limit (Inside AppleTalk Ch. 4).
    public static let maxDDPPayload = 586
    /// Conventional IPv4 MTU over MacIP (RFC 791 minimum reassembly buffer / MacIP-1 §3.5).
    public static let defaultMTU = 576
    /// Maximum TCP MSS clamped on SYN / SYN-ACK (`576 - 20 IP - 20 TCP = 536`).
    public static let clampedTCPMSS: UInt16 = 536
}

// MARK: - RFC 1071 Internet Checksum

/// The Internet checksum of IPv4, ICMP, UDP and TCP (RFC 1071).
public enum IPChecksum {
    /// Accumulate 16-bit big-endian words from `data` into `sum`.
    public static func accumulate(_ data: Data, into sum: inout UInt32) {
        let base = data.startIndex
        let count = data.count
        var i = 0
        while i + 1 < count {
            let word = (UInt32(data[base + i]) << 8) | UInt32(data[base + i + 1])
            sum &+= word
            i += 2
        }
        if i < count {
            sum &+= UInt32(data[base + i]) << 8
        }
    }

    /// Fold 32-bit carry sum into 16-bit one's complement checksum.
    public static func finalize(_ sum: UInt32) -> UInt16 {
        var folded = sum
        while (folded >> 16) != 0 {
            folded = (folded & 0xFFFF) + (folded >> 16)
        }
        return ~UInt16(folded & 0xFFFF)
    }

    /// Standard RFC 1071 16-bit one's complement checksum over `data`.
    public static func compute(_ data: Data) -> UInt16 {
        var sum: UInt32 = 0
        accumulate(data, into: &sum)
        return finalize(sum)
    }

    /// Verify an IPv4 header checksum (RFC 1071: sum of header including checksum folds to `0xFFFF`,
    /// so `compute(header)` is `0x0000`).
    public static func verify(_ data: Data) -> Bool {
        compute(data) == 0
    }

    /// Compute TCP or UDP transport checksum including the 12-byte IPv4 pseudo-header.
    public static func transportChecksum(
        source: IPv4Address,
        destination: IPv4Address,
        protocolNumber: UInt8,
        segment: Data
    ) -> UInt16 {
        var sum: UInt32 = 0
        sum &+= (source.rawValue >> 16) & 0xFFFF
        sum &+= source.rawValue & 0xFFFF
        sum &+= (destination.rawValue >> 16) & 0xFFFF
        sum &+= destination.rawValue & 0xFFFF
        sum &+= UInt32(protocolNumber)
        sum &+= UInt32(segment.count)
        accumulate(segment, into: &sum)
        return finalize(sum)
    }
}

// MARK: - IPv4 Packet

/// A parsed IPv4 packet (RFC 791, Section 3.1).
public struct IPv4Packet: Sendable, Equatable {
    public var ihlBytes: Int
    public var dscpECN: UInt8
    public var identification: UInt16
    public var dontFragment: Bool
    public var moreFragments: Bool
    public var fragmentOffsetBytes: Int
    public var ttl: UInt8
    public var protocolNumber: UInt8
    public var source: IPv4Address
    public var destination: IPv4Address
    public var options: Data
    public var payload: Data

    public init(
        identification: UInt16 = 0,
        dontFragment: Bool = false,
        moreFragments: Bool = false,
        fragmentOffsetBytes: Int = 0,
        ttl: UInt8 = 64,
        protocolNumber: UInt8,
        source: IPv4Address,
        destination: IPv4Address,
        dscpECN: UInt8 = 0,
        options: Data = Data(),
        payload: Data
    ) {
        let paddedOptionLen = ((options.count + 3) / 4) * 4
        var padded = options
        if paddedOptionLen > options.count {
            padded.append(Data(count: paddedOptionLen - options.count))
        }
        self.ihlBytes = 20 + padded.count
        self.dscpECN = dscpECN
        self.identification = identification
        self.dontFragment = dontFragment
        self.moreFragments = moreFragments
        self.fragmentOffsetBytes = fragmentOffsetBytes
        self.ttl = ttl
        self.protocolNumber = protocolNumber
        self.source = source
        self.destination = destination
        self.options = padded
        self.payload = payload
    }

    public var isFragmented: Bool {
        moreFragments || fragmentOffsetBytes != 0
    }

    /// Parse an IPv4 packet and validate version, lengths, and header checksum.
    public static func parse(_ data: Data, validateChecksum: Bool = true) -> IPv4Packet? {
        guard data.count >= 20 else { return nil }
        let base = data.startIndex
        let versionIHL = data[base]
        let version = versionIHL >> 4
        let ihlWords = Int(versionIHL & 0x0F)
        let ihlBytes = ihlWords * 4
        guard version == 4, ihlWords >= 5, ihlBytes <= data.count else { return nil }

        let totalLength = (Int(data[base + 2]) << 8) | Int(data[base + 3])
        guard totalLength >= ihlBytes, totalLength <= data.count else { return nil }

        if validateChecksum {
            let headerSlice = data[base..<(base + ihlBytes)]
            guard IPChecksum.verify(Data(headerSlice)) else { return nil }
        }

        let dscpECN = data[base + 1]
        let identification = (UInt16(data[base + 4]) << 8) | UInt16(data[base + 5])
        let flagsAndOffset = (UInt16(data[base + 6]) << 8) | UInt16(data[base + 7])
        let dontFragment = (flagsAndOffset & 0x4000) != 0
        let moreFragments = (flagsAndOffset & 0x2000) != 0
        let fragmentOffsetBytes = Int(flagsAndOffset & 0x1FFF) * 8
        let ttl = data[base + 8]
        let proto = data[base + 9]

        guard let src = IPv4Address(bigEndianBytes: data, at: 12),
              let dst = IPv4Address(bigEndianBytes: data, at: 16) else {
            return nil
        }

        let options = ihlBytes > 20 ? Data(data[(base + 20)..<(base + ihlBytes)]) : Data()
        let payload = Data(data[(base + ihlBytes)..<(base + totalLength)])

        var pkt = IPv4Packet(
            identification: identification,
            dontFragment: dontFragment,
            moreFragments: moreFragments,
            fragmentOffsetBytes: fragmentOffsetBytes,
            ttl: ttl,
            protocolNumber: proto,
            source: src,
            destination: dst,
            dscpECN: dscpECN,
            options: options,
            payload: payload
        )
        pkt.ihlBytes = ihlBytes
        return pkt
    }

    /// Serialize this IPv4 packet with a freshly computed header checksum.
    public func serialize() -> Data {
        let headerLen = 20 + options.count
        let totalLen = headerLen + payload.count
        var out = Data(capacity: totalLen)
        out.append(UInt8(0x40 | ((headerLen / 4) & 0x0F)))
        out.append(dscpECN)
        out.append(UInt8((totalLen >> 8) & 0xFF))
        out.append(UInt8(totalLen & 0xFF))
        out.append(UInt8((identification >> 8) & 0xFF))
        out.append(UInt8(identification & 0xFF))

        var flagsAndOffset: UInt16 = UInt16((fragmentOffsetBytes / 8) & 0x1FFF)
        if dontFragment { flagsAndOffset |= 0x4000 }
        if moreFragments { flagsAndOffset |= 0x2000 }
        out.append(UInt8((flagsAndOffset >> 8) & 0xFF))
        out.append(UInt8(flagsAndOffset & 0xFF))

        out.append(ttl)
        out.append(protocolNumber)
        out.append(0) // checksum placeholder
        out.append(0)
        out.append(contentsOf: source.bigEndianBytes)
        out.append(contentsOf: destination.bigEndianBytes)
        if !options.isEmpty {
            out.append(options)
        }

        let csum = IPChecksum.compute(out)
        out[10] = UInt8((csum >> 8) & 0xFF)
        out[11] = UInt8(csum & 0xFF)

        out.append(payload)
        return out
    }

    /// Fragment this IPv4 packet so every emitted datagram is `<= mtu` bytes
    /// (at least 68, RFC 791 §3.2). Non-first fragments align to 8-byte boundaries.
    public func fragment(mtu: Int = MacIPMTU.defaultMTU) -> [Data] {
        let effectiveMTU = max(68, mtu)
        let headerLen = 20 + options.count
        if headerLen + payload.count <= effectiveMTU {
            return [serialize()]
        }

        // First fragment carries header + options; subsequent fragments use 20-byte header.
        let maxFirstPayload = ((effectiveMTU - headerLen) / 8) * 8
        let maxNextPayload = ((effectiveMTU - 20) / 8) * 8
        guard maxFirstPayload >= 8, maxNextPayload >= 8 else { return [] }

        var fragments: [Data] = []
        var offset = 0
        let totalPayload = payload.count
        let baseStart = payload.startIndex

        while offset < totalPayload {
            let isFirst = (offset == 0)
            let maxChunk = isFirst ? maxFirstPayload : maxNextPayload
            let remaining = totalPayload - offset
            let chunkLen = remaining > maxChunk ? maxChunk : remaining
            let hasMore = (offset + chunkLen) < totalPayload || moreFragments

            let frag = IPv4Packet(
                identification: identification,
                dontFragment: false,
                moreFragments: hasMore,
                fragmentOffsetBytes: fragmentOffsetBytes + offset,
                ttl: ttl,
                protocolNumber: protocolNumber,
                source: source,
                destination: destination,
                dscpECN: dscpECN,
                options: isFirst ? options : Data(),
                payload: Data(payload[(baseStart + offset)..<(baseStart + offset + chunkLen)])
            )
            fragments.append(frag.serialize())
            offset += chunkLen
        }
        return fragments
    }
}

// MARK: - Lightweight IPv4 Fragment Reassembler

/// Reassembles fragmented IPv4 packets received from Classic Macs over DDP.
public struct IPv4Reassembler: Sendable {
    private struct Key: Hashable, Sendable {
        let source: IPv4Address
        let destination: IPv4Address
        let identification: UInt16
        let protocolNumber: UInt8
    }

    private struct Buffer: Sendable {
        var firstHeader: IPv4Packet
        var chunks: [Int: Data] = [:]
        /// The size of all `chunks` together.
        var storedBytes = 0
        var totalLength: Int?
        var createdAt: Date
    }

    private var pending: [Key: Buffer] = [:]
    private let timeout: TimeInterval
    private let maxPending: Int
    private let maxReassembledSize: Int

    public init(timeout: TimeInterval = 15, maxPending: Int = 64, maxReassembledSize: Int = 16_384) {
        self.timeout = timeout
        self.maxPending = maxPending
        self.maxReassembledSize = maxReassembledSize
    }

    /// Feed a parsed IPv4 packet. Returns a complete IPv4 packet immediately if unfragmented,
    /// or once all fragments arrive; returns `nil` while waiting for remaining fragments.
    public mutating func process(_ packet: IPv4Packet, now: Date = Date()) -> IPv4Packet? {
        guard packet.isFragmented else { return packet }
        purgeExpired(now: now)

        let endOffset = packet.fragmentOffsetBytes + packet.payload.count
        guard endOffset <= maxReassembledSize else { return nil }

        let key = Key(
            source: packet.source,
            destination: packet.destination,
            identification: packet.identification,
            protocolNumber: packet.protocolNumber
        )

        // Taken out while it changes. A second reference would copy all parts for each fragment.
        let known = pending.removeValue(forKey: key)
        if known == nil, pending.count >= maxPending,
           let oldest = pending.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
            pending.removeValue(forKey: oldest)
        }
        var buf = known ?? Buffer(firstHeader: packet, chunks: [:], totalLength: nil, createdAt: now)
        if packet.fragmentOffsetBytes == 0 {
            buf.firstHeader = packet
        }
        let replaced = buf.chunks.updateValue(packet.payload, forKey: packet.fragmentOffsetBytes)
        buf.storedBytes += packet.payload.count - (replaced?.count ?? 0)
        // The parts of a real packet don't overlap, so together they are never larger than the packet.
        guard buf.storedBytes <= maxReassembledSize else { return nil }
        if !packet.moreFragments {
            buf.totalLength = endOffset
        }

        // Parts that don't overlap fill the packet exactly when their sizes add up to its length, so there is
        // no need to look at all of them for each fragment.
        if let expectedTotal = buf.totalLength, buf.storedBytes >= expectedTotal {
            var assembled = Data(capacity: expectedTotal)
            var cursor = 0
            while cursor < expectedTotal {
                // Enough bytes, but with a gap: some parts overlap. That is no real packet, so it goes.
                guard let chunk = buf.chunks[cursor], !chunk.isEmpty else { return nil }
                assembled.append(chunk)
                cursor += chunk.count
            }
            return IPv4Packet(
                identification: buf.firstHeader.identification,
                dontFragment: buf.firstHeader.dontFragment,
                moreFragments: false,
                fragmentOffsetBytes: 0,
                ttl: buf.firstHeader.ttl,
                protocolNumber: buf.firstHeader.protocolNumber,
                source: buf.firstHeader.source,
                destination: buf.firstHeader.destination,
                dscpECN: buf.firstHeader.dscpECN,
                options: buf.firstHeader.options,
                payload: assembled
            )
        }

        pending[key] = buf
        return nil
    }

    public mutating func purgeExpired(now: Date = Date()) {
        pending = pending.filter { now.timeIntervalSince($0.value.createdAt) < timeout }
    }
}

// MARK: - ICMP Packet

/// A parsed ICMP echo message (RFC 792).
public struct ICMPPacket: Sendable, Equatable {
    public static let typeEchoReply: UInt8 = 0
    public static let typeEchoRequest: UInt8 = 8

    public var type: UInt8
    public var code: UInt8
    public var identifier: UInt16
    public var sequence: UInt16
    public var payload: Data

    public init(type: UInt8, code: UInt8 = 0, identifier: UInt16, sequence: UInt16, payload: Data = Data()) {
        self.type = type
        self.code = code
        self.identifier = identifier
        self.sequence = sequence
        self.payload = payload
    }

    public static func parse(_ data: Data, validateChecksum: Bool = true) -> ICMPPacket? {
        guard data.count >= 8 else { return nil }
        if validateChecksum {
            guard IPChecksum.verify(data) else { return nil }
        }
        let base = data.startIndex
        let type = data[base]
        let code = data[base + 1]
        let id = (UInt16(data[base + 4]) << 8) | UInt16(data[base + 5])
        let seq = (UInt16(data[base + 6]) << 8) | UInt16(data[base + 7])
        let payload = Data(data[(base + 8)...])
        return ICMPPacket(type: type, code: code, identifier: id, sequence: seq, payload: payload)
    }

    public func serialize() -> Data {
        var out = Data(capacity: 8 + payload.count)
        out.append(type)
        out.append(code)
        out.append(0)
        out.append(0)
        out.append(UInt8((identifier >> 8) & 0xFF))
        out.append(UInt8(identifier & 0xFF))
        out.append(UInt8((sequence >> 8) & 0xFF))
        out.append(UInt8(sequence & 0xFF))
        out.append(payload)

        let csum = IPChecksum.compute(out)
        out[2] = UInt8((csum >> 8) & 0xFF)
        out[3] = UInt8(csum & 0xFF)
        return out
    }
}

// MARK: - UDP Packet

/// A parsed UDP datagram (RFC 768).
public struct UDPPacket: Sendable, Equatable {
    public var sourcePort: UInt16
    public var destinationPort: UInt16
    public var payload: Data

    public init(sourcePort: UInt16, destinationPort: UInt16, payload: Data) {
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.payload = payload
    }

    public static func parse(
        _ data: Data,
        sourceIP: IPv4Address? = nil,
        destinationIP: IPv4Address? = nil,
        validateChecksum: Bool = true
    ) -> UDPPacket? {
        guard data.count >= 8 else { return nil }
        let base = data.startIndex
        let srcPort = (UInt16(data[base]) << 8) | UInt16(data[base + 1])
        let dstPort = (UInt16(data[base + 2]) << 8) | UInt16(data[base + 3])
        let length = (Int(data[base + 4]) << 8) | Int(data[base + 5])
        let checksum = (UInt16(data[base + 6]) << 8) | UInt16(data[base + 7])
        guard length >= 8, length <= data.count else { return nil }

        let udpSlice = Data(data[base..<(base + length)])
        if validateChecksum, checksum != 0, let srcIP = sourceIP, let dstIP = destinationIP {
            let verify = IPChecksum.transportChecksum(
                source: srcIP,
                destination: dstIP,
                protocolNumber: IPProtocol.udp.rawValue,
                segment: udpSlice
            )
            guard verify == 0 else { return nil }
        }

        let payload = Data(data[(base + 8)..<(base + length)])
        return UDPPacket(sourcePort: srcPort, destinationPort: dstPort, payload: payload)
    }

    public func serialize(sourceIP: IPv4Address, destinationIP: IPv4Address) -> Data {
        let totalLen = 8 + payload.count
        var out = Data(capacity: totalLen)
        out.append(UInt8((sourcePort >> 8) & 0xFF))
        out.append(UInt8(sourcePort & 0xFF))
        out.append(UInt8((destinationPort >> 8) & 0xFF))
        out.append(UInt8(destinationPort & 0xFF))
        out.append(UInt8((totalLen >> 8) & 0xFF))
        out.append(UInt8(totalLen & 0xFF))
        out.append(0)
        out.append(0)
        out.append(payload)

        var csum = IPChecksum.transportChecksum(
            source: sourceIP,
            destination: destinationIP,
            protocolNumber: IPProtocol.udp.rawValue,
            segment: out
        )
        // RFC 768: if computed UDP checksum is 0x0000, transmit 0xFFFF.
        if csum == 0 { csum = 0xFFFF }
        out[6] = UInt8((csum >> 8) & 0xFF)
        out[7] = UInt8(csum & 0xFF)
        return out
    }
}

// MARK: - TCP Packet & MSS Clamping

/// Control bits of the TCP header (RFC 9293, Section 3.1).
public struct TCPFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let fin = TCPFlags(rawValue: 0x01)
    public static let syn = TCPFlags(rawValue: 0x02)
    public static let rst = TCPFlags(rawValue: 0x04)
    public static let psh = TCPFlags(rawValue: 0x08)
    public static let ack = TCPFlags(rawValue: 0x10)
    public static let urg = TCPFlags(rawValue: 0x20)
}

/// A parsed TCP segment (RFC 9293, Section 3.1).
public struct TCPPacket: Sendable, Equatable {
    public var sourcePort: UInt16
    public var destinationPort: UInt16
    public var sequenceNumber: UInt32
    public var acknowledgmentNumber: UInt32
    public var flags: TCPFlags
    public var windowSize: UInt16
    public var urgentPointer: UInt16
    public var options: Data
    public var payload: Data

    public init(
        sourcePort: UInt16,
        destinationPort: UInt16,
        sequenceNumber: UInt32,
        acknowledgmentNumber: UInt32,
        flags: TCPFlags,
        windowSize: UInt16,
        urgentPointer: UInt16 = 0,
        options: Data = Data(),
        payload: Data = Data()
    ) {
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.sequenceNumber = sequenceNumber
        self.acknowledgmentNumber = acknowledgmentNumber
        self.flags = flags
        self.windowSize = windowSize
        self.urgentPointer = urgentPointer
        self.options = options
        self.payload = payload
    }

    public static func parse(
        _ data: Data,
        sourceIP: IPv4Address? = nil,
        destinationIP: IPv4Address? = nil,
        validateChecksum: Bool = true
    ) -> TCPPacket? {
        guard data.count >= 20 else { return nil }
        let base = data.startIndex
        let dataOffsetWords = Int(data[base + 12] >> 4)
        let headerLen = dataOffsetWords * 4
        guard dataOffsetWords >= 5, headerLen <= data.count else { return nil }

        if validateChecksum, let srcIP = sourceIP, let dstIP = destinationIP {
            let verify = IPChecksum.transportChecksum(
                source: srcIP,
                destination: dstIP,
                protocolNumber: IPProtocol.tcp.rawValue,
                segment: data
            )
            guard verify == 0 else { return nil }
        }

        let srcPort = (UInt16(data[base]) << 8) | UInt16(data[base + 1])
        let dstPort = (UInt16(data[base + 2]) << 8) | UInt16(data[base + 3])
        let seq = (UInt32(data[base + 4]) << 24)
            | (UInt32(data[base + 5]) << 16)
            | (UInt32(data[base + 6]) << 8)
            | UInt32(data[base + 7])
        let ack = (UInt32(data[base + 8]) << 24)
            | (UInt32(data[base + 9]) << 16)
            | (UInt32(data[base + 10]) << 8)
            | UInt32(data[base + 11])
        let flags = TCPFlags(rawValue: data[base + 13] & 0x3F)
        let window = (UInt16(data[base + 14]) << 8) | UInt16(data[base + 15])
        let urgent = (UInt16(data[base + 18]) << 8) | UInt16(data[base + 19])
        let options = headerLen > 20 ? Data(data[(base + 20)..<(base + headerLen)]) : Data()
        let payload = Data(data[(base + headerLen)...])

        return TCPPacket(
            sourcePort: srcPort,
            destinationPort: dstPort,
            sequenceNumber: seq,
            acknowledgmentNumber: ack,
            flags: flags,
            windowSize: window,
            urgentPointer: urgent,
            options: options,
            payload: payload
        )
    }

    /// Extract the TCP MSS option value (kind = 2, length = 4), if present.
    public var mssOption: UInt16? {
        var i = options.startIndex
        let end = options.endIndex
        while i < end {
            let kind = options[i]
            if kind == 0 { break } // End of options list
            if kind == 1 {         // NOP
                i += 1
                continue
            }
            guard i + 1 < end else { break }
            let len = Int(options[i + 1])
            guard len >= 2, i + len <= end else { break }
            if kind == 2 && len == 4 {
                return (UInt16(options[i + 2]) << 8) | UInt16(options[i + 3])
            }
            i += len
        }
        return nil
    }

    /// Build a 4-byte TCP MSS option (`02 04 <hi> <lo>`).
    public static func mssOptionData(_ mss: UInt16) -> Data {
        Data([0x02, 0x04, UInt8((mss >> 8) & 0xFF), UInt8(mss & 0xFF)])
    }

    /// Clamp TCP MSS option to `<= maxMSS` on SYN / SYN-ACK packets.
    /// If the packet has SYN set and lacks an MSS option, inserts one with `maxMSS`.
    @discardableResult
    public mutating func clampMSS(maxMSS: UInt16 = MacIPMTU.clampedTCPMSS) -> Bool {
        guard flags.contains(.syn) else { return false }
        var bytes = Array(options)
        var i = 0
        var foundMSS = false
        var modified = false

        while i < bytes.count {
            let kind = bytes[i]
            if kind == 0 { break }
            if kind == 1 {
                i += 1
                continue
            }
            guard i + 1 < bytes.count else { break }
            let len = Int(bytes[i + 1])
            guard len >= 2, i + len <= bytes.count else { break }
            if kind == 2 && len == 4 {
                foundMSS = true
                let current = (UInt16(bytes[i + 2]) << 8) | UInt16(bytes[i + 3])
                if current > maxMSS {
                    bytes[i + 2] = UInt8((maxMSS >> 8) & 0xFF)
                    bytes[i + 3] = UInt8(maxMSS & 0xFF)
                    modified = true
                }
                break
            }
            i += len
        }

        if !foundMSS {
            // Append 4-byte MSS option (header options max 40 bytes).
            if bytes.count + 4 <= 40 {
                // Trim trailing EOL padding before appending if present.
                while bytes.last == 0 && bytes.count > 0 {
                    bytes.removeLast()
                }
                bytes.append(contentsOf: [0x02, 0x04, UInt8((maxMSS >> 8) & 0xFF), UInt8(maxMSS & 0xFF)])
                while bytes.count % 4 != 0 {
                    bytes.append(0x00)
                }
                modified = true
            }
        }

        if modified {
            options = Data(bytes)
        }
        return modified
    }

    /// Serialize this TCP segment with 4-byte-padded options and a freshly computed checksum.
    public func serialize(sourceIP: IPv4Address, destinationIP: IPv4Address) -> Data {
        var paddedOptions = options
        let rem = paddedOptions.count % 4
        if rem != 0 {
            paddedOptions.append(Data(count: 4 - rem))
        }
        let headerLen = 20 + paddedOptions.count
        let dataOffsetByte = UInt8(((headerLen / 4) & 0x0F) << 4)

        var out = Data(capacity: headerLen + payload.count)
        out.append(UInt8((sourcePort >> 8) & 0xFF))
        out.append(UInt8(sourcePort & 0xFF))
        out.append(UInt8((destinationPort >> 8) & 0xFF))
        out.append(UInt8(destinationPort & 0xFF))
        out.append(UInt8((sequenceNumber >> 24) & 0xFF))
        out.append(UInt8((sequenceNumber >> 16) & 0xFF))
        out.append(UInt8((sequenceNumber >> 8) & 0xFF))
        out.append(UInt8(sequenceNumber & 0xFF))
        out.append(UInt8((acknowledgmentNumber >> 24) & 0xFF))
        out.append(UInt8((acknowledgmentNumber >> 16) & 0xFF))
        out.append(UInt8((acknowledgmentNumber >> 8) & 0xFF))
        out.append(UInt8(acknowledgmentNumber & 0xFF))
        out.append(dataOffsetByte)
        out.append(flags.rawValue)
        out.append(UInt8((windowSize >> 8) & 0xFF))
        out.append(UInt8(windowSize & 0xFF))
        out.append(0) // checksum placeholder
        out.append(0)
        out.append(UInt8((urgentPointer >> 8) & 0xFF))
        out.append(UInt8(urgentPointer & 0xFF))
        if !paddedOptions.isEmpty {
            out.append(paddedOptions)
        }
        out.append(payload)

        let csum = IPChecksum.transportChecksum(
            source: sourceIP,
            destination: destinationIP,
            protocolNumber: IPProtocol.tcp.rawValue,
            segment: out
        )
        out[16] = UInt8((csum >> 8) & 0xFF)
        out[17] = UInt8(csum & 0xFF)
        return out
    }
}

/// Convenience helper: if `ipPacket` carries a TCP SYN/SYN-ACK, clamp its MSS to `<= maxMSS`
/// and return the updated IPv4 packet (with recalculated TCP and IPv4 checksums).
public func clampTCPMSSIfNeeded(_ ipPacket: IPv4Packet, maxMSS: UInt16 = MacIPMTU.clampedTCPMSS) -> IPv4Packet {
    guard ipPacket.protocolNumber == IPProtocol.tcp.rawValue,
          !ipPacket.isFragmented,
          var tcp = TCPPacket.parse(
              ipPacket.payload,
              sourceIP: ipPacket.source,
              destinationIP: ipPacket.destination,
              validateChecksum: false
          ),
          tcp.clampMSS(maxMSS: maxMSS) else {
        return ipPacket
    }
    var updated = ipPacket
    updated.payload = tcp.serialize(sourceIP: ipPacket.source, destinationIP: ipPacket.destination)
    return updated
}
