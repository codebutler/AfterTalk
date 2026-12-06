// XPCServerInfo.swift
// AfterTalk
//
// Model for discovered AppleTalk AFP servers, passed over XPC

import Foundation

#if os(macOS)
/// Information about a discovered AppleTalk server via NBP lookup
@objc(XPCServerInfo)
public final class XPCServerInfo: NSObject, NSSecureCoding, @unchecked Sendable {
    public static var supportsSecureCoding: Bool { true }

    /// NBP object name (server name, e.g., "Mac7")
    @objc public let name: String

    /// NBP type (typically "AFPServer")
    @objc public let type: String

    /// NBP zone (e.g., "*" for local zone)
    @objc public let nbpZone: String

    /// AppleTalk network number
    @objc public let network: UInt16

    /// AppleTalk node number
    @objc public let node: UInt8

    /// AppleTalk socket number (typically 254 for AFP)
    @objc public let socket: UInt8

    /// TCP/IP addresses from GetStatus (if server supports both protocols)
    @objc public let tcpAddresses: [String]

    public init(
        name: String,
        type: String,
        nbpZone: String,
        network: UInt16,
        node: UInt8,
        socket: UInt8,
        tcpAddresses: [String] = []
    ) {
        self.name = name
        self.type = type
        self.nbpZone = nbpZone
        self.network = network
        self.node = node
        self.socket = socket
        self.tcpAddresses = tcpAddresses
        super.init()
    }

    public required init?(coder: NSCoder) {
        guard let name = coder.decodeObject(of: NSString.self, forKey: "name") as? String,
              let type = coder.decodeObject(of: NSString.self, forKey: "type") as? String,
              let nbpZone = coder.decodeObject(of: NSString.self, forKey: "nbpZone") as? String,
              let tcpAddresses = coder.decodeObject(of: [NSArray.self, NSString.self], forKey: "tcpAddresses") as? [String],
              coder.containsValue(forKey: "network"),
              coder.containsValue(forKey: "node"),
              coder.containsValue(forKey: "socket"),
              let network = UInt16(exactly: coder.decodeInt32(forKey: "network")),
              let node = UInt8(exactly: coder.decodeInt32(forKey: "node")),
              let socket = UInt8(exactly: coder.decodeInt32(forKey: "socket"))
        else {
            return nil
        }
        self.name = name
        self.type = type
        self.nbpZone = nbpZone
        self.network = network
        self.node = node
        self.socket = socket
        self.tcpAddresses = tcpAddresses
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(name as NSString, forKey: "name")
        coder.encode(type as NSString, forKey: "type")
        coder.encode(nbpZone as NSString, forKey: "nbpZone")
        coder.encode(Int32(network), forKey: "network")
        coder.encode(Int32(node), forKey: "node")
        coder.encode(Int32(socket), forKey: "socket")
        coder.encode(tcpAddresses as NSArray, forKey: "tcpAddresses")
    }

    /// Format the AppleTalk address as a string (e.g., "65280.226.254")
    @objc public var appleTalkAddress: String {
        "\(network).\(node).\(socket)"
    }

    /// Display name including NBP name and addresses
    @objc public var displayName: String {
        var result = "\(name):\(type):\(nbpZone) (\(appleTalkAddress))"
        if !tcpAddresses.isEmpty {
            result += " TCP: " + tcpAddresses.joined(separator: ", ")
        }
        return result
    }
}
#endif
