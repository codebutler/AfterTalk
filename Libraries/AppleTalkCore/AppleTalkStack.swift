import Foundation
import Utilities

struct MacAddress: Equatable, Sendable {
    let bytes: [UInt8]

    var data: Data {
        Data(bytes)
    }
}

final class AARPCache {
    private struct Entry {
        let mac: MacAddress
        let timestamp: Date
    }

    private var entries: [AppleTalkAddress: Entry] = [:]
    private let ttl: TimeInterval
    private let maxEntries: Int

    init(ttl: TimeInterval = 240, maxEntries: Int = 1024) {
        self.ttl = ttl
        self.maxEntries = max(1, maxEntries)
    }

    private func normalizedKey(_ address: AppleTalkAddress) -> AppleTalkAddress {
        AppleTalkAddress(network: address.network, node: address.node, socket: 0)
    }

    func mac(for address: AppleTalkAddress, now: Date = Date()) -> MacAddress? {
        let key = normalizedKey(address)
        guard let entry = entries[key] else { return nil }
        if now.timeIntervalSince(entry.timestamp) > ttl {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry.mac
    }

    func update(_ address: AppleTalkAddress, mac: MacAddress, now: Date = Date()) {
        let key = normalizedKey(address)
        if entries[key] == nil && entries.count >= maxEntries {
            // Evict expired entries first
            entries = entries.filter { now.timeIntervalSince($0.value.timestamp) <= ttl }
            if entries.count >= maxEntries,
               let oldest = entries.min(by: { $0.value.timestamp < $1.value.timestamp })?.key {
                entries.removeValue(forKey: oldest)
            }
        }
        entries[key] = Entry(mac: mac, timestamp: now)
    }

    func remove(_ address: AppleTalkAddress) {
        entries.removeValue(forKey: normalizedKey(address))
    }

    func removeAll() {
        entries.removeAll()
    }
}

enum EtherTalkConstants {
    static let dsap: UInt8 = 0xAA
    static let ssap: UInt8 = 0xAA
    static let control: UInt8 = 0x03
    static let appleTalkOUI: [UInt8] = [0x08, 0x00, 0x07]
    static let aarpOUI: [UInt8] = [0x00, 0x00, 0x00]
    static let appleTalkPID: UInt16 = 0x809B
    static let aarpPID: UInt16 = 0x80F3
    static let vlanEtherType: UInt16 = 0x8100
    static let max8023Length: UInt16 = 1500
    static let broadcastMac = MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
}

public enum DDPConstants {
    public static let shortHeaderSize = 5
    public static let longHeaderSize = 13
    public static let maxPayloadSize = 586
    public static let lengthMask: UInt16 = 0x03FF
    public static let protocolNBP: UInt8 = 0x02
}

public enum NBPConstants {
    public static let lookup: UInt8 = 0x02
    public static let lookupReply: UInt8 = 0x03
    public static let nisSocket: UInt8 = 2
    public static let maxFieldLength = 32
}

public struct NBPTuple: Sendable, Equatable {
    public let network: UInt16
    public let node: UInt8
    public let socket: UInt8
    public let enumerator: UInt8
    public let object: String
    public let type: String
    public let zone: String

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

public enum NBPBuilder {
    public static func lookupPacket(
        object: String,
        type: String,
        zone: String,
        id: UInt8,
        address: AppleTalkAddress
    ) -> Data {
        var data = Data()
        // Function (high nibble) = 2 (LkUp), count (low nibble) = 1
        data.append((NBPConstants.lookup << 4) | 1)
        data.append(id)

        // Tuple
        data.append(UInt8((address.network >> 8) & 0xFF))
        data.append(UInt8(address.network & 0xFF))
        data.append(address.node)
        data.append(address.socket)
        data.append(0) // enumerator

        // Name strings (Pascal-style MacRoman, max 32 bytes per AppleTalk NBP spec)
        let objectBytes = Array(MacRomanCodec.encodeWithReplacement(object).prefix(NBPConstants.maxFieldLength))
        data.append(UInt8(objectBytes.count))
        data.append(contentsOf: objectBytes)

        let typeBytes = Array(MacRomanCodec.encodeWithReplacement(type).prefix(NBPConstants.maxFieldLength))
        data.append(UInt8(typeBytes.count))
        data.append(contentsOf: typeBytes)

        let zoneBytes = Array(MacRomanCodec.encodeWithReplacement(zone).prefix(NBPConstants.maxFieldLength))
        data.append(UInt8(zoneBytes.count))
        data.append(contentsOf: zoneBytes)

        return data
    }

    public static func lookupReplyPacket(
        id: UInt8,
        tuples: [NBPTuple]
    ) -> Data {
        var data = Data()
        let count = min(tuples.count, 15)
        data.append((NBPConstants.lookupReply << 4) | UInt8(count))
        data.append(id)

        for tuple in tuples.prefix(count) {
            data.append(UInt8((tuple.network >> 8) & 0xFF))
            data.append(UInt8(tuple.network & 0xFF))
            data.append(tuple.node)
            data.append(tuple.socket)
            data.append(tuple.enumerator)

            let objectBytes = Array(MacRomanCodec.encodeWithReplacement(tuple.object).prefix(NBPConstants.maxFieldLength))
            data.append(UInt8(objectBytes.count))
            data.append(contentsOf: objectBytes)

            let typeBytes = Array(MacRomanCodec.encodeWithReplacement(tuple.type).prefix(NBPConstants.maxFieldLength))
            data.append(UInt8(typeBytes.count))
            data.append(contentsOf: typeBytes)

            let zoneBytes = Array(MacRomanCodec.encodeWithReplacement(tuple.zone).prefix(NBPConstants.maxFieldLength))
            data.append(UInt8(zoneBytes.count))
            data.append(contentsOf: zoneBytes)
        }

        return data
    }
}

public enum NBPParser {
    public static func parseLookupReplyWithID(_ data: Data) -> (id: UInt8, tuples: [NBPTuple])? {
        guard data.count >= 2 else { return nil }
        let base = data.startIndex
        let function = data[base] >> 4
        let count = Int(data[base] & 0x0F)
        let nbpID = data[base + 1]

        // Only process lookup replies (function = 3)
        guard function == NBPConstants.lookupReply else { return nil }

        var tuples: [NBPTuple] = []
        var offset = 2

        for _ in 0..<count {
            guard offset + 5 <= data.count else { break }

            let network = UInt16(data[base + offset]) << 8 | UInt16(data[base + offset + 1])
            let node = data[base + offset + 2]
            let socket = data[base + offset + 3]
            let enumerator = data[base + offset + 4]
            offset += 5

            // Parse MacRoman Pascal strings
            guard offset < data.count else { break }
            let objectLen = Int(data[base + offset])
            offset += 1
            guard offset + objectLen <= data.count else { break }
            let object = MacRomanCodec.decode(Data(data[(base + offset)..<(base + offset + objectLen)])) ?? ""
            offset += objectLen

            guard offset < data.count else { break }
            let typeLen = Int(data[base + offset])
            offset += 1
            guard offset + typeLen <= data.count else { break }
            let type = MacRomanCodec.decode(Data(data[(base + offset)..<(base + offset + typeLen)])) ?? ""
            offset += typeLen

            guard offset < data.count else { break }
            let zoneLen = Int(data[base + offset])
            offset += 1
            guard offset + zoneLen <= data.count else { break }
            let zone = MacRomanCodec.decode(Data(data[(base + offset)..<(base + offset + zoneLen)])) ?? ""
            offset += zoneLen

            tuples.append(NBPTuple(
                network: network,
                node: node,
                socket: socket,
                enumerator: enumerator,
                object: object,
                type: type,
                zone: zone
            ))
        }

        return (nbpID, tuples)
    }

    public static func parseLookupReply(_ data: Data) -> [NBPTuple] {
        parseLookupReplyWithID(data)?.tuples ?? []
    }

    public struct LookupRequest: Sendable {
        public let id: UInt8
        public let address: AppleTalkAddress
        public let object: String
        public let type: String
        public let zone: String
    }

    public static func parseLookupRequest(_ data: Data) -> LookupRequest? {
        guard data.count >= 7 else { return nil }
        let base = data.startIndex
        let function = data[base] >> 4
        // Accept both LkUp (2) and BrRq (1)
        guard function == NBPConstants.lookup || function == 0x01 else { return nil }
        let nbpID = data[base + 1]

        let network = UInt16(data[base + 2]) << 8 | UInt16(data[base + 3])
        let node = data[base + 4]
        let socket = data[base + 5]
        var offset = 7  // skip enumerator at base + 6

        guard offset < data.count else { return nil }
        let objectLen = Int(data[base + offset])
        offset += 1
        guard offset + objectLen <= data.count else { return nil }
        let object = MacRomanCodec.decode(Data(data[(base + offset)..<(base + offset + objectLen)])) ?? ""
        offset += objectLen

        guard offset < data.count else { return nil }
        let typeLen = Int(data[base + offset])
        offset += 1
        guard offset + typeLen <= data.count else { return nil }
        let type = MacRomanCodec.decode(Data(data[(base + offset)..<(base + offset + typeLen)])) ?? ""
        offset += typeLen

        guard offset < data.count else { return nil }
        let zoneLen = Int(data[base + offset])
        offset += 1
        guard offset + zoneLen <= data.count else { return nil }
        let zone = MacRomanCodec.decode(Data(data[(base + offset)..<(base + offset + zoneLen)])) ?? ""

        return LookupRequest(
            id: nbpID,
            address: AppleTalkAddress(network: network, node: node, socket: socket),
            object: object,
            type: type,
            zone: zone
        )
    }
}

struct DDPDatagram {
    let source: AppleTalkAddress
    let destination: AppleTalkAddress
    let protocolType: UInt8
    let payload: Data
}

enum EtherTalkFramer {
    static func buildAppleTalkFrame(destination: MacAddress, source: MacAddress, payload: Data) -> Data {
        buildEthernetFrame(destination: destination, source: source, oui: EtherTalkConstants.appleTalkOUI, pid: EtherTalkConstants.appleTalkPID, payload: payload)
    }

    static func buildAARPFrame(destination: MacAddress, source: MacAddress, payload: Data) -> Data {
        buildEthernetFrame(destination: destination, source: source, oui: EtherTalkConstants.aarpOUI, pid: EtherTalkConstants.aarpPID, payload: payload)
    }

    static func parse(_ frame: Data) -> (isAppleTalk: Bool, payload: Data)? {
        parseEthernetFrame(frame)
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
        // Length field must cover at least the 8-byte LLC/SNAP header and not exceed 1500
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
        let maxPayload = Int(EtherTalkConstants.max8023Length) - 8
        let boundedPayload = payload.count > maxPayload ? payload.prefix(maxPayload) : payload[...]

        var frame = Data()
        frame.append(destination.data)
        frame.append(source.data)

        let llcLength = UInt16(8 + boundedPayload.count)
        frame.append(UInt8((llcLength >> 8) & 0xFF))
        frame.append(UInt8(llcLength & 0xFF))

        frame.append(EtherTalkConstants.dsap)
        frame.append(EtherTalkConstants.ssap)
        frame.append(EtherTalkConstants.control)
        frame.append(contentsOf: oui)
        frame.append(UInt8((pid >> 8) & 0xFF))
        frame.append(UInt8(pid & 0xFF))
        frame.append(contentsOf: boundedPayload)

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
        let boundedPayload = payload.count > DDPConstants.maxPayloadSize
            ? payload.prefix(DDPConstants.maxPayloadSize)
            : payload[...]
        let length = UInt16(DDPConstants.shortHeaderSize + boundedPayload.count)
        let lengthWord = length & DDPConstants.lengthMask
        var data = Data()
        data.append(UInt8((lengthWord >> 8) & 0xFF))
        data.append(UInt8(lengthWord & 0xFF))
        data.append(destination.socket)
        data.append(source.socket)
        data.append(protocolType)
        data.append(contentsOf: boundedPayload)
        return data
    }

    static func buildLongHeader(
        destination: AppleTalkAddress,
        source: AppleTalkAddress,
        protocolType: UInt8,
        payload: Data,
        hopCount: UInt8 = 0
    ) -> Data {
        let boundedPayload = payload.count > DDPConstants.maxPayloadSize
            ? payload.prefix(DDPConstants.maxPayloadSize)
            : payload[...]
        let length = UInt16(DDPConstants.longHeaderSize + boundedPayload.count)
        // Inside AppleTalk Ch. 4: top 2 bits of first word are always 0; hop count is 4 bits (bits 13..10)
        let hopBits = UInt16(hopCount & 0x0F) << 10
        let lengthWord = hopBits | (length & DDPConstants.lengthMask)
        var data = Data()
        data.append(UInt8((lengthWord >> 8) & 0xFF))
        data.append(UInt8(lengthWord & 0xFF))
        data.append(0x00)
        data.append(0x00)
        data.append(UInt8((destination.network >> 8) & 0xFF))
        data.append(UInt8(destination.network & 0xFF))
        data.append(UInt8((source.network >> 8) & 0xFF))
        data.append(UInt8(source.network & 0xFF))
        data.append(destination.node)
        data.append(source.node)
        data.append(destination.socket)
        data.append(source.socket)
        data.append(protocolType)
        data.append(contentsOf: boundedPayload)
        return data
    }

    /// Compute the AppleTalk DDP checksum over bytes [4..<length] of a long DDP packet.
    /// Inside AppleTalk Ch. 4: add each byte to 16-bit sum and rotate left by 1 bit; 0 becomes 0xFFFF.
    static func computeChecksum(_ data: Data, length: Int) -> UInt16 {
        let base = data.startIndex
        var sum: UInt16 = 0
        for offset in 4..<length {
            sum = sum &+ UInt16(data[base + offset])
            sum = (sum << 1) | (sum >> 15)
        }
        return sum == 0 ? 0xFFFF : sum
    }

    static func parse(_ data: Data) -> DDPDatagram? {
        parse(data, lapType: nil, requireLongHeader: false)
    }

    static func parse(_ data: Data, lapType: UInt8?) -> DDPDatagram? {
        parse(data, lapType: lapType, requireLongHeader: false)
    }

    static func parse(_ data: Data, lapType: UInt8?, requireLongHeader: Bool) -> DDPDatagram? {
        guard data.count >= DDPConstants.shortHeaderSize else { return nil }
        let base = data.startIndex
        let lengthWord = UInt16(data[base]) << 8 | UInt16(data[base + 1])
        let length = Int(lengthWord & DDPConstants.lengthMask)
        guard length >= DDPConstants.shortHeaderSize,
              length <= data.count else {
            return nil
        }

        // LAP type 1 = short DDP, LAP type 2 = long DDP
        let useLongHeader: Bool
        if let lapType = lapType {
            guard lapType == 1 || lapType == 2 else { return nil }
            useLongHeader = (lapType == 2)
        } else if requireLongHeader {
            useLongHeader = true
        } else {
            useLongHeader = (length >= DDPConstants.longHeaderSize && data.count >= DDPConstants.longHeaderSize)
        }

        if useLongHeader {
            guard length >= DDPConstants.longHeaderSize,
                  length <= DDPConstants.longHeaderSize + DDPConstants.maxPayloadSize,
                  data.count >= DDPConstants.longHeaderSize else {
                return nil
            }
            let checksum = UInt16(data[base + 2]) << 8 | UInt16(data[base + 3])
            if checksum != 0 {
                let computed = computeChecksum(data, length: length)
                guard computed == checksum else { return nil }
            }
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
            return DDPDatagram(source: source, destination: destination, protocolType: type, payload: payload)
        } else {
            guard length <= DDPConstants.shortHeaderSize + DDPConstants.maxPayloadSize else {
                return nil
            }
            let destSocket = data[base + 2]
            let srcSocket = data[base + 3]
            let type = data[base + 4]
            let payload = Data(data[(base + 5)..<(base + length)])
            let source = AppleTalkAddress(network: 0, node: 0, socket: srcSocket)
            let destination = AppleTalkAddress(network: 0, node: 0, socket: destSocket)
            return DDPDatagram(source: source, destination: destination, protocolType: type, payload: payload)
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
        default: return "?"
        }
    }

    /// Human-readable name for ATP control byte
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
        return name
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
        self.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

enum AARPHelper {
    static func buildProbe(sourceMac: MacAddress, sourceProto: [UInt8]) -> Data {
        buildPacket(function: 3, sourceMac: sourceMac, sourceProto: sourceProto, targetMac: MacAddress(bytes: [0, 0, 0, 0, 0, 0]), targetProto: sourceProto)
    }

    static func buildRequest(sourceMac: MacAddress, sourceProto: [UInt8], targetProto: [UInt8]) -> Data {
        buildPacket(function: 1, sourceMac: sourceMac, sourceProto: sourceProto, targetMac: MacAddress(bytes: [0, 0, 0, 0, 0, 0]), targetProto: targetProto)
    }

    static func buildResponse(sourceMac: MacAddress, sourceProto: [UInt8], targetMac: MacAddress, targetProto: [UInt8]) -> Data {
        buildPacket(function: 2, sourceMac: sourceMac, sourceProto: sourceProto, targetMac: targetMac, targetProto: targetProto)
    }

    static func buildPacket(function: UInt16, sourceMac: MacAddress, sourceProto: [UInt8], targetMac: MacAddress, targetProto: [UInt8]) -> Data {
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

    static func parse(_ data: Data) -> (function: UInt16, sourceMac: MacAddress, sourceProto: [UInt8], targetMac: MacAddress, targetProto: [UInt8])? {
        guard data.count >= 28 else { return nil }
        let base = data.startIndex
        let hwType = UInt16(data[base]) << 8 | UInt16(data[base + 1])
        let protoType = UInt16(data[base + 2]) << 8 | UInt16(data[base + 3])
        let hwLen = data[base + 4]
        let protoLen = data[base + 5]
        let function = UInt16(data[base + 6]) << 8 | UInt16(data[base + 7])

        guard hwType == 1,
              protoType == EtherTalkConstants.appleTalkPID,
              hwLen == 6,
              protoLen == 4,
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
