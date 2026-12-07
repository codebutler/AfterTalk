#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

public struct AppleTalkAddress: Hashable, Sendable {
    public let network: UInt16
    public let node: UInt8
    public let socket: UInt8

    public init(network: UInt16, node: UInt8, socket: UInt8) {
        self.network = network
        self.node = node
        self.socket = socket
    }
}

public enum AppleTalkAddressError: Error, LocalizedError, Sendable {
    case invalidAddress(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAddress(let message):
            return message
        }
    }
}

public enum AppleTalkAddressParser {
    public static func parse(_ text: String) throws -> AppleTalkAddress {
        let parts = text.split(whereSeparator: { $0 == "." || $0 == ":" }).map(String.init)
        guard parts.count == 3,
              let net = UInt16(parts[0]),
              let nodeValue = UInt16(parts[1]),
              let socketValue = UInt16(parts[2]),
              nodeValue <= UInt8.max,
              socketValue <= UInt8.max else {
            throw AppleTalkAddressError.invalidAddress(
                "Invalid AppleTalk address. Use net.node.socket (e.g. 65280.1.4)"
            )
        }
        return AppleTalkAddress(network: net, node: UInt8(nodeValue), socket: UInt8(socketValue))
    }
}
