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
