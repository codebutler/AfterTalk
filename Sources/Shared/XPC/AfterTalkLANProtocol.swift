// AfterTalkLANProtocol.swift
// Shared

#if os(macOS)
public import Foundation

/// The helper's part of MacIP connected directly to the network: raw Ethernet frames for the IPv4 addresses
/// that AfterTalk holds for old Macs. ARP, DHCP and everything else is the client's business.
///
/// One XPC connection has one open interface.
@objc public protocol AfterTalkLANProtocol {
    /// Open `interface`, such as `en0`. Opening again closes the one before.
    func openLAN(interface: String, reply: @escaping @Sendable ((any Error)?) -> Void)

    /// Receive IPv4 packets for these addresses (`UInt32`, host byte order), ARP and DHCP answers, and nothing else.
    func setLANAddresses(_ addresses: [NSNumber], reply: @escaping @Sendable ((any Error)?) -> Void)

    /// Send one ARP or IPv4 frame. The helper refuses others, and ones that don't come from the interface's own
    /// hardware address.
    func sendLANFrame(_ frame: Data, reply: @escaping @Sendable ((any Error)?) -> Void)

    /// The frames that have arrived. Answers when there is at least one, however long that takes.
    func receiveLANFrames(reply: @escaping @Sendable ([Data]?, (any Error)?) -> Void)

    func closeLAN(reply: @escaping @Sendable ((any Error)?) -> Void)
}

/// Describes ``AfterTalkLANProtocol`` to XPC.
public enum AfterTalkLANXPC {
    public static func interface() -> NSXPCInterface {
        let interface = NSXPCInterface(with: (any AfterTalkLANProtocol).self)
        registerClasses(in: interface)
        return interface
    }

    static func registerClasses(in interface: NSXPCInterface) {
        interface.setClasses(
            NSSet(array: [NSArray.self, NSNumber.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkLANProtocol).setLANAddresses(_:reply:)),
            argumentIndex: 0,
            ofReply: false
        )
        interface.setClasses(
            NSSet(array: [NSArray.self, NSData.self]) as! Set<AnyHashable>,
            for: #selector((any AfterTalkLANProtocol).receiveLANFrames(reply:)),
            argumentIndex: 0,
            ofReply: true
        )
    }
}
#endif
