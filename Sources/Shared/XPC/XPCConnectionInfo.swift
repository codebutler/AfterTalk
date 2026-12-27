// XPCConnectionInfo.swift
// AfterTalk
//
// Model for active AFP connection details, passed over XPC

#if os(macOS)
public import Foundation

/// Connection details passed over XPC from helper to UI clients
@objc(XPCConnectionInfo)
public final class XPCConnectionInfo: NSObject, NSSecureCoding, @unchecked Sendable {
    public static var supportsSecureCoding: Bool { true }

    @objc public let connectionID: String
    @objc public let transportType: String     // "tcp" or "ethertalk"
    @objc public let serverAddress: String     // host:port or network.node
    @objc public let username: String          // empty if not authenticated
    @objc public let connectedAt: Date
    @objc public let isSessionOpen: Bool

    public init(
        connectionID: String,
        transportType: String,
        serverAddress: String,
        username: String,
        connectedAt: Date,
        isSessionOpen: Bool
    ) {
        self.connectionID = connectionID
        self.transportType = transportType
        self.serverAddress = serverAddress
        self.username = username
        self.connectedAt = connectedAt
        self.isSessionOpen = isSessionOpen
        super.init()
    }

    public required init?(coder: NSCoder) {
        guard let connectionID = coder.decodeObject(of: NSString.self, forKey: "connectionID") as? String,
              let transportType = coder.decodeObject(of: NSString.self, forKey: "transportType") as? String,
              let serverAddress = coder.decodeObject(of: NSString.self, forKey: "serverAddress") as? String,
              let username = coder.decodeObject(of: NSString.self, forKey: "username") as? String,
              let connectedAt = coder.decodeObject(of: NSDate.self, forKey: "connectedAt") as? Date
        else {
            return nil
        }
        self.connectionID = connectionID
        self.transportType = transportType
        self.serverAddress = serverAddress
        self.username = username
        self.connectedAt = connectedAt
        self.isSessionOpen = coder.decodeBool(forKey: "isSessionOpen")
        super.init()
    }

    public func encode(with coder: NSCoder) {
        coder.encode(connectionID as NSString, forKey: "connectionID")
        coder.encode(transportType as NSString, forKey: "transportType")
        coder.encode(serverAddress as NSString, forKey: "serverAddress")
        coder.encode(username as NSString, forKey: "username")
        coder.encode(connectedAt as NSDate, forKey: "connectedAt")
        coder.encode(isSessionOpen, forKey: "isSessionOpen")
    }
}
#endif
