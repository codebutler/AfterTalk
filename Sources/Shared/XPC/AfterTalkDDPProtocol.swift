// AfterTalkDDPProtocol.swift
// Shared
//
// XPC protocol for DDP (Datagram Delivery Protocol) I/O over EtherTalk.
// The helper handles BPF/raw socket access, AARP address acquisition,
// and raw DDP packet I/O. All higher-level protocols (ATP, ASP, NBP)
// are handled by the client.
//
// 1 XPC connection = 1 DDP socket binding

#if os(macOS)
public import Foundation

/// XPC protocol for low-level DDP packet I/O operations
/// The helper manages the EtherTalk interface and delivers raw DDP packets.
/// The client handles ATP, ASP, NBP, and all higher-level protocols.
@objc public protocol AfterTalkDDPProtocol {
    /// Bind to an EtherTalk interface and acquire an AppleTalk address via AARP
    /// - Parameters:
    ///   - interface: Network interface name (e.g., "vmenet0")
    ///   - socket: DDP socket number to bind to
    ///   - reply: Callback with bind result containing local address, or error
    func bind(interface: String, socket: UInt8, reply: @escaping @Sendable (XPCDDPBindResult?, (any Error)?) -> Void)

    /// Send a DDP packet to a destination address
    /// - Parameters:
    ///   - dest: Destination AppleTalk address
    ///   - ddpType: DDP protocol type (e.g., 3 for ATP, 2 for NBP)
    ///   - data: Packet payload data
    ///   - reply: Callback with optional error
    func sendPacket(dest: XPCDDPAddress, ddpType: UInt8, data: Data, reply: @escaping @Sendable ((any Error)?) -> Void)

    /// Send a batch of DDP packets to the same destination in a single XPC round-trip
    /// (e.g. an 8-packet ATP write burst)
    func sendPackets(dest: XPCDDPAddress, ddpType: UInt8, payloads: [Data], reply: @escaping @Sendable ((any Error)?) -> Void)

    /// Receive the next DDP packet addressed to our bound socket
    /// Blocks until a packet is available or an error occurs.
    /// - Parameter reply: Callback with received packet or error
    func recvPacket(reply: @escaping @Sendable (XPCDDPPacket?, (any Error)?) -> Void)

    /// Unbind from the interface and release resources
    /// - Parameter reply: Callback with optional error
    func unbind(reply: @escaping @Sendable ((any Error)?) -> Void)
}

/// Helper for creating NSXPCInterface for the DDP protocol
public enum AfterTalkDDPXPC {
    /// Create a properly configured NSXPCInterface for AfterTalkDDPProtocol
    public static func interface() -> NSXPCInterface {
        let iface = NSXPCInterface(with: (any AfterTalkDDPProtocol).self)

        // Register XPCDDPBindResult for bind reply
        iface.setClasses(
            NSSet(array: [XPCDDPBindResult.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkDDPProtocol).bind(interface:socket:reply:)),
            argumentIndex: 0,
            ofReply: true
        )

        // Register XPCDDPAddress for sendPacket dest parameter
        iface.setClasses(
            NSSet(array: [XPCDDPAddress.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkDDPProtocol).sendPacket(dest:ddpType:data:reply:)),
            argumentIndex: 0,
            ofReply: false
        )

        // Register XPCDDPAddress and [Data] for sendPackets parameters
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

        // Register XPCDDPPacket for recvPacket reply
        iface.setClasses(
            NSSet(array: [XPCDDPPacket.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkDDPProtocol).recvPacket(reply:)),
            argumentIndex: 0,
            ofReply: true
        )

        return iface
    }
}
#endif
