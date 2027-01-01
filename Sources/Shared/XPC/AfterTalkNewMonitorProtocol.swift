// AfterTalkNewMonitorProtocol.swift
// Shared
//
// XPC protocol for monitoring helper operations.
// Used by the GUI app to display logs and track active connections.
// This is the updated monitor protocol that replaces the discovery
// methods (discovery is now done via DDP protocol).

#if os(macOS)
public import Foundation

/// XPC protocol for monitoring helper operations
@objc public protocol AfterTalkNewMonitorProtocol {
    /// Subscribe to receive log messages from the helper
    /// - Parameter reply: Callback with existing log entries array
    func subscribeToLogs(reply: @escaping @Sendable ([XPCLogMessage]) -> Void)

    /// Unsubscribe from log messages
    func unsubscribeFromLogs(reply: @escaping @Sendable () -> Void)

    /// Get current connection count
    /// - Parameter reply: Callback with number of active connections
    func getConnectionCount(reply: @escaping @Sendable (Int) -> Void)

    /// Get details of all active connections
    /// - Parameter reply: Callback with array of connection info objects
    func getActiveConnections(reply: @escaping @Sendable ([XPCConnectionInfo]) -> Void)
}

/// Combined protocol for the helper service.
/// A single XPC connection can use any of these sub-protocols.
/// DSI, DDP and LAN are mutually exclusive per connection.
@objc public protocol AfterTalkCombinedProtocol: AfterTalkDSIProtocol, AfterTalkDDPProtocol, AfterTalkLANProtocol, AfterTalkNewMonitorProtocol {
}

/// Helper for creating NSXPCInterface for the combined protocol
public enum AfterTalkCombinedXPC {
    /// Create a properly configured NSXPCInterface for AfterTalkCombinedProtocol
    public static func interface() -> NSXPCInterface {
        let iface = NSXPCInterface(with: (any AfterTalkCombinedProtocol).self)

        // Register DDP types for bind reply
        iface.setClasses(
            NSSet(array: [XPCDDPBindResult.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkDDPProtocol).bind(interface:socket:reply:)),
            argumentIndex: 0,
            ofReply: true
        )

        // Register DDP types for sendPacket dest parameter
        iface.setClasses(
            NSSet(array: [XPCDDPAddress.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkDDPProtocol).sendPacket(dest:ddpType:data:reply:)),
            argumentIndex: 0,
            ofReply: false
        )

        // Register DDP types for sendPackets parameters
        iface.setClasses(
            NSSet(array: [XPCDDPAddress.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkDDPProtocol).sendPackets(dest:ddpType:payloads:reply:)),
            argumentIndex: 0,
            ofReply: false
        )
        iface.setClasses(
            NSSet(array: [NSArray.self, NSData.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkDDPProtocol).sendPackets(dest:ddpType:payloads:reply:)),
            argumentIndex: 2,
            ofReply: false
        )

        // Register DDP types for recvPacket reply
        iface.setClasses(
            NSSet(array: [XPCDDPPacket.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkDDPProtocol).recvPacket(reply:)),
            argumentIndex: 0,
            ofReply: true
        )

        AfterTalkLANXPC.registerClasses(in: iface)

        // Register monitor types for subscribeToLogs
        iface.setClasses(
            NSSet(array: [NSArray.self, XPCLogMessage.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkNewMonitorProtocol).subscribeToLogs(reply:)),
            argumentIndex: 0,
            ofReply: true
        )

        // Register monitor types for getActiveConnections
        iface.setClasses(
            NSSet(array: [NSArray.self, XPCConnectionInfo.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkNewMonitorProtocol).getActiveConnections(reply:)),
            argumentIndex: 0,
            ofReply: true
        )

        return iface
    }
}
#endif
