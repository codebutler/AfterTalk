import BinaryParsing
import Foundation
import Utilities
import AppleTalkCore

struct MacAddress: Equatable {
    let bytes: [UInt8]

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var data: Data {
        Data(bytes)
    }

    var description: String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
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
    static let broadcastMac = MacAddress([0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
}

enum DDPConstants {
    static let shortHeaderSize = 5
    static let longHeaderSize = 13
    static let lengthMask: UInt16 = 0x03FF
    static let protocolNBP: UInt8 = 0x02
}

enum NBPConstants {
    static let lookup: UInt8 = 0x02
    static let lookupReply: UInt8 = 0x03
    static let nisSocket: UInt8 = 2
}

struct DDPHeader {
    let destinationSocket: UInt8
    let sourceSocket: UInt8
    let protocolType: UInt8
    let payload: Data
}

struct NBPTuple {
    let network: UInt16
    let node: UInt8
    let socket: UInt8
    let object: String
    let type: String
    let zone: String
}

enum EtherTalkFraming {
    static func buildAppleTalkFrame(
        destination: MacAddress,
        source: MacAddress,
        payload: Data
    ) -> Data {
        buildEthernetFrame(destination: destination, source: source, oui: EtherTalkConstants.appleTalkOUI, pid: EtherTalkConstants.appleTalkPID, payload: payload)
    }

    static func buildAARPFrame(
        destination: MacAddress,
        source: MacAddress,
        payload: Data
    ) -> Data {
        buildEthernetFrame(destination: destination, source: source, oui: EtherTalkConstants.aarpOUI, pid: EtherTalkConstants.aarpPID, payload: payload)
    }

    static func parseEtherTalkPayload(_ frame: Data) -> (isAppleTalk: Bool, payload: Data)? {
        guard frame.count >= 22 else { return nil }
        let dsap = frame[14]
        let ssap = frame[15]
        let control = frame[16]
        guard dsap == EtherTalkConstants.dsap, ssap == EtherTalkConstants.ssap, control == EtherTalkConstants.control else {
            return nil
        }
        let oui = [frame[17], frame[18], frame[19]]
        let pid = UInt16(frame[20]) << 8 | UInt16(frame[21])
        let payload = frame.subdata(in: 22..<frame.count)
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

enum DDPParser {
    static func parse(_ data: Data) -> DDPHeader? {
        guard data.count >= DDPConstants.shortHeaderSize else { return nil }
        let lengthWord = UInt16(data[0]) << 8 | UInt16(data[1])
        let length = Int(lengthWord & DDPConstants.lengthMask)

        if length >= DDPConstants.longHeaderSize,
           data.count >= DDPConstants.longHeaderSize,
           length <= data.count {
            let destSocket = data[10]
            let srcSocket = data[11]
            let type = data[12]
            let payload = data.subdata(in: 13..<length)
            return DDPHeader(destinationSocket: destSocket, sourceSocket: srcSocket, protocolType: type, payload: payload)
        }

        if length >= DDPConstants.shortHeaderSize,
           data.count >= DDPConstants.shortHeaderSize,
           length <= data.count {
            let destSocket = data[2]
            let srcSocket = data[3]
            let type = data[4]
            let payload = data.subdata(in: 5..<length)
            return DDPHeader(destinationSocket: destSocket, sourceSocket: srcSocket, protocolType: type, payload: payload)
        }

        return nil
    }
}

enum DDPBuilder {
    static func buildShortHeader(
        destinationSocket: UInt8,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) -> Data {
        let length = UInt16(DDPConstants.shortHeaderSize + payload.count)
        let lengthWord = length & DDPConstants.lengthMask
        var data = Data()
        data.append(UInt8((lengthWord >> 8) & 0xFF))
        data.append(UInt8(lengthWord & 0xFF))
        data.append(destinationSocket)
        data.append(sourceSocket)
        data.append(protocolType)
        data.append(payload)
        return data
    }
}

enum NBPBuilder {
    static func lookupPacket(
        object: String,
        type: String,
        zone: String,
        id: UInt8,
        address: AppleTalkAddress
    ) -> Data {
        var data = Data()
        let functionAndCount = UInt8((NBPConstants.lookup << 4) | 0x01)
        data.append(functionAndCount)
        data.append(id)
        data.append(UInt8((address.network >> 8) & 0xFF))
        data.append(UInt8(address.network & 0xFF))
        data.append(address.node)
        data.append(address.socket)
        data.append(0x00)
        data.append(pascalString(object))
        data.append(pascalString(type))
        data.append(pascalString(zone))
        return data
    }

    /// Build NBP lookup reply packet with one or more tuples
    /// Used by server to respond to client discovery requests
    static func lookupReplyPacket(
        id: UInt8,
        tuples: [NBPTuple]
    ) -> Data {
        var data = Data()
        let count = min(tuples.count, 15)  // Max 15 tuples per packet
        let functionAndCount = UInt8((NBPConstants.lookupReply << 4) | UInt8(count))
        data.append(functionAndCount)
        data.append(id)

        for tuple in tuples.prefix(count) {
            // Network (2 bytes big-endian)
            data.append(UInt8((tuple.network >> 8) & 0xFF))
            data.append(UInt8(tuple.network & 0xFF))
            // Node (1 byte)
            data.append(tuple.node)
            // Socket (1 byte)
            data.append(tuple.socket)
            // Enumerator (1 byte) - unique ID for this name on this socket
            data.append(0x01)
            // Object name (Pascal string)
            data.append(pascalString(tuple.object))
            // Type name (Pascal string)
            data.append(pascalString(tuple.type))
            // Zone name (Pascal string)
            data.append(pascalString(tuple.zone))
        }

        return data
    }

    private static func pascalString(_ string: String) -> Data {
        let bytes = [UInt8](string.utf8)
        let length = min(bytes.count, 255)
        var data = Data()
        data.append(UInt8(length))
        data.append(contentsOf: bytes.prefix(length))
        return data
    }
}

enum NBPParser {
    /// Parsed NBP lookup request
    struct LookupRequest {
        let id: UInt8
        let object: String   // Name to look up (or "=" for wildcard)
        let type: String     // Type to look up (or "=" for wildcard)
        let zone: String     // Zone to look up (or "*" for local zone)
        let requestorAddress: AppleTalkAddress
    }

    static func parseLookupReply(_ data: Data) -> [NBPTuple] {
        do {
            return try data.withParserSpan { input in
                let control = try UInt8(parsing: &input)
                let function = control >> 4
                let count = control & 0x0F
                guard function == NBPConstants.lookupReply else {
                    return []
                }
                _ = try UInt8(parsing: &input)  // ID

                var tuples: [NBPTuple] = []
                for _ in 0..<count {
                    let network = try UInt16(parsingBigEndian: &input)
                    let node = try UInt8(parsing: &input)
                    let socket = try UInt8(parsing: &input)
                    _ = try UInt8(parsing: &input)  // Enumerator
                    let object = try String(parsingMacRomanPascal: &input)
                    let type = try String(parsingMacRomanPascal: &input)
                    let zone = try String(parsingMacRomanPascal: &input)
                    tuples.append(NBPTuple(network: network, node: node, socket: socket, object: object, type: type, zone: zone))
                }
                return tuples
            }
        } catch {
            return []
        }
    }

    /// Parse NBP lookup request (LkUp or BrRq)
    /// Used by server to understand what clients are searching for
    static func parseLookupRequest(_ data: Data) -> LookupRequest? {
        do {
            return try data.withParserSpan { input in
                let control = try UInt8(parsing: &input)
                let function = control >> 4

                // Accept LkUp (2) or BrRq (1) - both are lookup requests
                guard function == NBPConstants.lookup || function == 0x01 else {
                    return nil
                }

                let id = try UInt8(parsing: &input)
                let network = try UInt16(parsingBigEndian: &input)
                let node = try UInt8(parsing: &input)
                let socket = try UInt8(parsing: &input)
                _ = try UInt8(parsing: &input)  // Enumerator (ignored in requests)
                let object = try String(parsingMacRomanPascal: &input)
                let type = try String(parsingMacRomanPascal: &input)
                let zone = try String(parsingMacRomanPascal: &input)

                return LookupRequest(
                    id: id,
                    object: object,
                    type: type,
                    zone: zone,
                    requestorAddress: AppleTalkAddress(network: network, node: node, socket: socket)
                )
            }
        } catch {
            return nil
        }
    }
}

enum AARPBuilder {
    static func probe(
        sourceMac: MacAddress,
        protocolAddress: [UInt8]
    ) -> Data {
        buildPacket(function: 3, sourceMac: sourceMac, sourceProto: protocolAddress, targetMac: MacAddress([0, 0, 0, 0, 0, 0]), targetProto: protocolAddress)
    }

    static func buildPacket(
        function: UInt16,
        sourceMac: MacAddress,
        sourceProto: [UInt8],
        targetMac: MacAddress,
        targetProto: [UInt8]
    ) -> Data {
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
}

enum AARPParser {
    struct AARPMessage {
        let function: UInt16
        let sourceMac: MacAddress
        let sourceProto: [UInt8]
        let targetMac: MacAddress
        let targetProto: [UInt8]
    }

    static func parse(_ data: Data) -> AARPMessage? {
        guard data.count >= 28 else { return nil }
        let function = UInt16(data[6]) << 8 | UInt16(data[7])
        let sourceMac = MacAddress(Array(data[8..<14]))
        let sourceProto = Array(data[14..<18])
        let targetMac = MacAddress(Array(data[18..<24]))
        let targetProto = Array(data[24..<28])
        return AARPMessage(function: function, sourceMac: sourceMac, sourceProto: sourceProto, targetMac: targetMac, targetProto: targetProto)
    }
}
