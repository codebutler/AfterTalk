import Foundation

struct MacAddress: Equatable {
    let bytes: [UInt8]

    var data: Data {
        Data(bytes)
    }
}

final class AARPCache {
    private var entries: [AppleTalkAddress: MacAddress] = [:]

    func mac(for address: AppleTalkAddress) -> MacAddress? {
        entries[address]
    }

    func update(_ address: AppleTalkAddress, mac: MacAddress) {
        entries[address] = mac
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
    static let broadcastMac = MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
}

enum DDPConstants {
    static let shortHeaderSize = 5
    static let longHeaderSize = 13
    static let lengthMask: UInt16 = 0x03FF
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
        if let parsed = parseEthernetFrame(frame) {
            return parsed
        }
        if let snapped = findSNAPPayload(in: frame) {
            return snapped
        }
        return nil
    }

    private static func parseEthernetFrame(_ frame: Data) -> (isAppleTalk: Bool, payload: Data)? {
        guard frame.count >= 14 else { return nil }
        let typeOrLength = UInt16(frame[12]) << 8 | UInt16(frame[13])
        if typeOrLength == EtherTalkConstants.appleTalkPID || typeOrLength == EtherTalkConstants.aarpPID {
            let payload = frame.subdata(in: 14..<frame.count)
            if typeOrLength == EtherTalkConstants.appleTalkPID {
                return (true, payload)
            }
            return (false, payload)
        }

        guard frame.count >= 22 else { return nil }
        let dsap = frame[14]
        let ssap = frame[15]
        let control = frame[16]
        guard dsap == EtherTalkConstants.dsap,
              ssap == EtherTalkConstants.ssap,
              control == EtherTalkConstants.control else {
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

    private static func findSNAPPayload(in frame: Data) -> (isAppleTalk: Bool, payload: Data)? {
        guard frame.count >= 22 else { return nil }
        let snapHeaderLength = 8
        for index in 0..<(frame.count - snapHeaderLength) {
            if frame[index] == EtherTalkConstants.dsap,
               frame[index + 1] == EtherTalkConstants.ssap,
               frame[index + 2] == EtherTalkConstants.control {
                let oui = [frame[index + 3], frame[index + 4], frame[index + 5]]
                let pid = UInt16(frame[index + 6]) << 8 | UInt16(frame[index + 7])
                let payloadStart = index + snapHeaderLength
                guard payloadStart <= frame.count else { continue }
                let payload = frame.subdata(in: payloadStart..<frame.count)
                if oui == EtherTalkConstants.appleTalkOUI && pid == EtherTalkConstants.appleTalkPID {
                    return (true, payload)
                }
                if oui == EtherTalkConstants.aarpOUI && pid == EtherTalkConstants.aarpPID {
                    return (false, payload)
                }
            }
        }
        if let index = findSequence(in: frame, sequence: EtherTalkConstants.appleTalkOUI + [UInt8(EtherTalkConstants.appleTalkPID >> 8), UInt8(EtherTalkConstants.appleTalkPID & 0xFF)]) {
            let payloadStart = index + 5
            if payloadStart <= frame.count {
                return (true, frame.subdata(in: payloadStart..<frame.count))
            }
        }
        if let index = findSequence(in: frame, sequence: EtherTalkConstants.aarpOUI + [UInt8(EtherTalkConstants.aarpPID >> 8), UInt8(EtherTalkConstants.aarpPID & 0xFF)]) {
            let payloadStart = index + 5
            if payloadStart <= frame.count {
                return (false, frame.subdata(in: payloadStart..<frame.count))
            }
        }
        return nil
    }

    private static func findSequence(in data: Data, sequence: [UInt8]) -> Int? {
        guard !sequence.isEmpty, data.count >= sequence.count else { return nil }
        let bytes = [UInt8](data)
        for index in 0...(bytes.count - sequence.count) {
            if bytes[index..<(index + sequence.count)].elementsEqual(sequence) {
                return index
            }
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
        let lengthWord = 0x4000 | (length & DDPConstants.lengthMask)  // short header type bit
        var data = Data()
        data.append(UInt8((lengthWord >> 8) & 0xFF))
        data.append(UInt8(lengthWord & 0xFF))
        data.append(destination.socket)
        data.append(source.socket)
        data.append(protocolType)
        data.append(payload)
        return data
    }

    static func buildLongHeader(
        destination: AppleTalkAddress,
        source: AppleTalkAddress,
        protocolType: UInt8,
        payload: Data,
        hopCount: UInt8 = 0
    ) -> Data {
        let length = UInt16(DDPConstants.longHeaderSize + payload.count)
        let hopBits = UInt16(hopCount & 0x3F) << 10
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
        data.append(payload)
        return data
    }

    static func parse(_ data: Data) -> DDPDatagram? {
        // Auto-detect based on length (original behavior)
        parse(data, lapType: nil)
    }

    static func parse(_ data: Data, lapType: UInt8?) -> DDPDatagram? {
        guard data.count >= DDPConstants.shortHeaderSize else { return nil }
        let lengthWord = UInt16(data[0]) << 8 | UInt16(data[1])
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
            guard data.count >= DDPConstants.longHeaderSize else { return nil }
            let destNet = UInt16(data[4]) << 8 | UInt16(data[5])
            let srcNet = UInt16(data[6]) << 8 | UInt16(data[7])
            let destNode = data[8]
            let srcNode = data[9]
            let destSocket = data[10]
            let srcSocket = data[11]
            let type = data[12]
            let payload = data.subdata(in: 13..<length)
            let source = AppleTalkAddress(network: srcNet, node: srcNode, socket: srcSocket)
            let destination = AppleTalkAddress(network: destNet, node: destNode, socket: destSocket)
            return DDPDatagram(source: source, destination: destination, protocolType: type, payload: payload)
        } else {
            let destSocket = data[2]
            let srcSocket = data[3]
            let type = data[4]
            let payload = data.subdata(in: 5..<length)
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
        let function = UInt16(data[6]) << 8 | UInt16(data[7])
        let sourceMac = MacAddress(bytes: Array(data[8..<14]))
        let sourceProto = Array(data[14..<18])
        let targetMac = MacAddress(bytes: Array(data[18..<24]))
        let targetProto = Array(data[24..<28])
        return (function, sourceMac, sourceProto, targetMac, targetProto)
    }
}
