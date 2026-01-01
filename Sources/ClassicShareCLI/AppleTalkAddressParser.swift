import Foundation
import AppleTalkCore

enum AppleTalkAddressParser {
    static func parse(_ text: String) throws -> AppleTalkAddress {
        let separators = CharacterSet(charactersIn: ".:")
        let parts = text.components(separatedBy: separators).filter { !$0.isEmpty }
        guard parts.count == 3,
              let net = UInt16(parts[0]),
              let nodeValue = UInt16(parts[1]),
              let socketValue = UInt16(parts[2]),
              nodeValue <= UInt8.max,
              socketValue <= UInt8.max else {
            throw AppleTalkDiscoveryError.notAvailable("Invalid AppleTalk address. Use net.node.socket (e.g. 65280.1.4)")
        }
        return AppleTalkAddress(network: net, node: UInt8(nodeValue), socket: UInt8(socketValue))
    }
}
