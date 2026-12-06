#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

#if canImport(ObjectiveC)
@objc(AppleTalkDatagram)
public final class AppleTalkDatagram: NSObject, NSSecureCoding, @unchecked Sendable {
    public static let supportsSecureCoding: Bool = true

    public let sourceNet: UInt16
    public let sourceNode: UInt8
    public let sourceSocket: UInt8
    public let destinationNet: UInt16
    public let destinationNode: UInt8
    public let destinationSocket: UInt8
    public let protocolType: UInt8
    public let payload: Data
    /// The hardware address the frame carrying this datagram came from,
    /// when it came off a link. Only for the reply to this datagram itself
    /// (`AppleTalkNode` answers an NBP lookup or an echo request at the MAC
    /// that asked); never an address mapping.
    public let linkSource: [UInt8]?

    public init(
        sourceNet: UInt16,
        sourceNode: UInt8,
        sourceSocket: UInt8,
        destinationNet: UInt16,
        destinationNode: UInt8,
        destinationSocket: UInt8,
        protocolType: UInt8,
        payload: Data,
        linkSource: [UInt8]? = nil
    ) {
        self.sourceNet = sourceNet
        self.sourceNode = sourceNode
        self.sourceSocket = sourceSocket
        self.destinationNet = destinationNet
        self.destinationNode = destinationNode
        self.destinationSocket = destinationSocket
        self.protocolType = protocolType
        self.payload = payload
        self.linkSource = linkSource
    }

    public required convenience init?(coder: NSCoder) {
        let keys = [
            "sourceNet", "sourceNode", "sourceSocket",
            "destinationNet", "destinationNode", "destinationSocket",
            "protocolType"
        ]
        for key in keys {
            guard coder.containsValue(forKey: key) else { return nil }
        }
        guard let sourceNet = UInt16(exactly: coder.decodeInt32(forKey: "sourceNet")),
              let sourceNode = UInt8(exactly: coder.decodeInt32(forKey: "sourceNode")),
              let sourceSocket = UInt8(exactly: coder.decodeInt32(forKey: "sourceSocket")),
              let destinationNet = UInt16(exactly: coder.decodeInt32(forKey: "destinationNet")),
              let destinationNode = UInt8(exactly: coder.decodeInt32(forKey: "destinationNode")),
              let destinationSocket = UInt8(exactly: coder.decodeInt32(forKey: "destinationSocket")),
              let protocolType = UInt8(exactly: coder.decodeInt32(forKey: "protocolType")),
              let payload = coder.decodeObject(of: NSData.self, forKey: "payload") as Data? else {
            return nil
        }
        self.init(
            sourceNet: sourceNet,
            sourceNode: sourceNode,
            sourceSocket: sourceSocket,
            destinationNet: destinationNet,
            destinationNode: destinationNode,
            destinationSocket: destinationSocket,
            protocolType: protocolType,
            payload: payload
        )
    }

    public func encode(with coder: NSCoder) {
        coder.encode(Int32(sourceNet), forKey: "sourceNet")
        coder.encode(Int32(sourceNode), forKey: "sourceNode")
        coder.encode(Int32(sourceSocket), forKey: "sourceSocket")
        coder.encode(Int32(destinationNet), forKey: "destinationNet")
        coder.encode(Int32(destinationNode), forKey: "destinationNode")
        coder.encode(Int32(destinationSocket), forKey: "destinationSocket")
        coder.encode(Int32(protocolType), forKey: "protocolType")
        coder.encode(payload as NSData, forKey: "payload")
    }
}
#else
/// AppleTalk datagram for Linux (without NSSecureCoding)
public final class AppleTalkDatagram: @unchecked Sendable {
    public let sourceNet: UInt16
    public let sourceNode: UInt8
    public let sourceSocket: UInt8
    public let destinationNet: UInt16
    public let destinationNode: UInt8
    public let destinationSocket: UInt8
    public let protocolType: UInt8
    public let payload: Data
    /// The hardware address the frame carrying this datagram came from,
    /// when it came off a link. Only for the reply to this datagram itself
    /// (`AppleTalkNode` answers an NBP lookup or an echo request at the MAC
    /// that asked); never an address mapping.
    public let linkSource: [UInt8]?

    public init(
        sourceNet: UInt16,
        sourceNode: UInt8,
        sourceSocket: UInt8,
        destinationNet: UInt16,
        destinationNode: UInt8,
        destinationSocket: UInt8,
        protocolType: UInt8,
        payload: Data,
        linkSource: [UInt8]? = nil
    ) {
        self.sourceNet = sourceNet
        self.sourceNode = sourceNode
        self.sourceSocket = sourceSocket
        self.destinationNet = destinationNet
        self.destinationNode = destinationNode
        self.destinationSocket = destinationSocket
        self.protocolType = protocolType
        self.payload = payload
        self.linkSource = linkSource
    }
}
#endif
