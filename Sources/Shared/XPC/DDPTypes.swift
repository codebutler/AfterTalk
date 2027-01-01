// DDPTypes.swift
// Shared
//
// NSSecureCoding types for DDP protocol data passed over XPC.
// These wrap AppleTalk address and packet information for XPC serialization.

#if os(macOS)
public import Foundation

// MARK: - DDP Address

/// AppleTalk address for XPC serialization (network, node, socket)
@objc public final class XPCDDPAddress: NSObject, NSSecureCoding, Sendable {
    public static var supportsSecureCoding: Bool { true }

    @objc public let network: UInt16
    @objc public let node: UInt8
    @objc public let socket: UInt8

    public init(network: UInt16, node: UInt8, socket: UInt8) {
        self.network = network
        self.node = node
        self.socket = socket
        super.init()
    }

    public required init?(coder: NSCoder) {
        // Out of range is refused, not trapped: a trap would end the helper.
        guard let network = UInt16(exactly: coder.decodeInt32(forKey: "network")),
              let node = UInt8(exactly: coder.decodeInt32(forKey: "node")),
              let socket = UInt8(exactly: coder.decodeInt32(forKey: "socket")) else { return nil }
        self.network = network
        self.node = node
        self.socket = socket
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(Int32(network), forKey: "network")
        coder.encode(Int32(node), forKey: "node")
        coder.encode(Int32(socket), forKey: "socket")
    }

    public override var description: String {
        "\(network).\(node).\(socket)"
    }
}

// MARK: - DDP Bind Result

/// Result from binding to a DDP socket, containing the assigned local address
@objc public final class XPCDDPBindResult: NSObject, NSSecureCoding, Sendable {
    public static var supportsSecureCoding: Bool { true }

    /// Local AppleTalk network number (acquired via AARP)
    @objc public let network: UInt16

    /// Local AppleTalk node number (acquired via AARP)
    @objc public let node: UInt8

    /// Bound DDP socket number
    @objc public let socket: UInt8

    /// The zone that a router named for this node, if there is one. Lookups that a router sends out
    /// carry it, so without it the names here would not match (*Inside AppleTalk, 2nd Ed.*, Ch. 8
    /// pp. 8-18 to 8-20).
    @objc public let zoneName: String?

    public init(network: UInt16, node: UInt8, socket: UInt8, zoneName: String? = nil) {
        self.network = network
        self.node = node
        self.socket = socket
        self.zoneName = zoneName
        super.init()
    }

    public required init?(coder: NSCoder) {
        // Out of range is refused, not trapped: a trap would end the helper.
        guard let network = UInt16(exactly: coder.decodeInt32(forKey: "network")),
              let node = UInt8(exactly: coder.decodeInt32(forKey: "node")),
              let socket = UInt8(exactly: coder.decodeInt32(forKey: "socket")) else { return nil }
        self.network = network
        self.node = node
        self.socket = socket
        self.zoneName = coder.decodeObject(of: NSString.self, forKey: "zoneName") as String?
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(Int32(network), forKey: "network")
        coder.encode(Int32(node), forKey: "node")
        coder.encode(Int32(socket), forKey: "socket")
        coder.encode(zoneName as NSString?, forKey: "zoneName")
    }

    public override var description: String {
        "\(network).\(node).\(socket)"
    }
}

// MARK: - DDP Packet

/// A received DDP packet for XPC serialization
@objc public final class XPCDDPPacket: NSObject, NSSecureCoding, Sendable {
    public static var supportsSecureCoding: Bool { true }

    /// Source AppleTalk network number
    @objc public let sourceNetwork: UInt16

    /// Source AppleTalk node number
    @objc public let sourceNode: UInt8

    /// Source DDP socket number
    @objc public let sourceSocket: UInt8

    /// DDP protocol type (e.g., 3 = ATP, 2 = NBP)
    @objc public let ddpType: UInt8

    /// Packet payload data
    @objc public let data: Data

    /// Optional 6-byte Ethernet source MAC address from the receiving BPF frame, preserved so
    /// server session checks (`ASPServerSessionImpl.isOnSession`) can verify peer MAC identity
    /// even over XPC. `nil` when absent (e.g., older helper builds).
    @objc public let linkSource: Data?

    public init(
        sourceNetwork: UInt16,
        sourceNode: UInt8,
        sourceSocket: UInt8,
        ddpType: UInt8,
        data: Data,
        linkSource: Data? = nil
    ) {
        self.sourceNetwork = sourceNetwork
        self.sourceNode = sourceNode
        self.sourceSocket = sourceSocket
        self.ddpType = ddpType
        self.data = data
        self.linkSource = (linkSource?.count == 6) ? linkSource : nil
        super.init()
    }

    public required init?(coder: NSCoder) {
        guard let sourceNetwork = UInt16(exactly: coder.decodeInt32(forKey: "sourceNetwork")),
              let sourceNode = UInt8(exactly: coder.decodeInt32(forKey: "sourceNode")),
              let sourceSocket = UInt8(exactly: coder.decodeInt32(forKey: "sourceSocket")),
              let ddpType = UInt8(exactly: coder.decodeInt32(forKey: "ddpType")),
              let data = coder.decodeObject(of: NSData.self, forKey: "data") as? Data else {
            return nil
        }
        // Optional key for backward compatibility with older AfterTalkHelper builds.
        let decodedLink = coder.decodeObject(of: NSData.self, forKey: "linkSource") as? Data
        self.sourceNetwork = sourceNetwork
        self.sourceNode = sourceNode
        self.sourceSocket = sourceSocket
        self.ddpType = ddpType
        self.data = data
        self.linkSource = (decodedLink?.count == 6) ? decodedLink : nil
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(Int32(sourceNetwork), forKey: "sourceNetwork")
        coder.encode(Int32(sourceNode), forKey: "sourceNode")
        coder.encode(Int32(sourceSocket), forKey: "sourceSocket")
        coder.encode(Int32(ddpType), forKey: "ddpType")
        coder.encode(data as NSData, forKey: "data")
        if let linkSource {
            coder.encode(linkSource as NSData, forKey: "linkSource")
        }
    }
}
#endif
