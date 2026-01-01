import Foundation
import AFPProtocol

enum AppleTalkAddressParser {
    static func parse(_ text: String) throws -> AppleTalkAddress {
        let parts = text.split(separator: ".")
        guard parts.count == 3,
              let net = UInt16(parts[0]),
              let node = UInt8(parts[1]),
              let socket = UInt8(parts[2]) else {
            throw AppleTalkDiscoveryError.notAvailable("Invalid AppleTalk address. Use net.node.socket")
        }
        return AppleTalkAddress(network: net, node: node, socket: socket)
    }
}
