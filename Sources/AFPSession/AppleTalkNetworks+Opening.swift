// AppleTalkNetworks+Opening.swift
// AFPSession
//
// Which networks this computer is on, and how to open them, for `aft`, the daemon and the desktop app.

#if !os(WASI)
import Foundation
public import AppleTalkCore
import AFPProtocol
public import Shared

extension AppleTalkNetwork {
    /// The network that `transport` leads to, for servers.
    ///
    /// - Parameters:
    ///   - mode: `.xpc` opens Ethernet through the macOS helper, which has one socket for each connection.
    ///   - receiveInterface: Where to listen instead, for Ethernet without the helper.
    public convenience init(
        transport: NetworkTransport, mode: RuntimeMode = .standalone, receiveInterface: String? = nil
    ) throws {
        let make: @Sendable (UInt8) throws -> ConstructedAppleTalkIO = { socket in
            try AppleTalkDatagramOpener.make(
                transport: transport, mode: mode, replySocket: socket, receiveInterface: receiveInterface,
                isServerNode: true
            )
        }
        // The node of the peers gives each server a socket, as the helper does.
        if let link = transport.link, link is PeersLink || mode == .xpc && link.canUseHelper {
            self.init(interface: link.interface) { try make($0).io }
        } else {
            let built = try make(AppleTalkNode.dynamicSockets.lowerBound)
            self.init(interface: built.interface, openSpec: built.openSpec, io: built.io)
        }
    }
}

extension AppleTalkNetworks {
    /// The Ethernet interfaces that are up, that of the system's default route first.
    public static func ethernetInterfaces() -> [String] {
        var found = PlatformFactory.activeEthernetInterfaces()
        if let first = PlatformFactory.defaultRouteInterface(), let index = found.firstIndex(of: first) {
            found.insert(found.remove(at: index), at: 0)
        }
        return found
    }

    /// Every network of this computer that needs no settings: Ethernet and LocalTalk over UDP.
    ///
    /// AURP tunnels are left out. They lead to other people's networks, where a server should run only if
    /// somebody asked for it.
    public static func automaticInterfaces() -> [String] {
        ethernetInterfaces() + [LToUDPConstants.interfaceString()]
    }

    /// All networks of this computer (``automaticInterfaces()``).
    public static func all(mode: RuntimeMode = .standalone) -> AppleTalkNetworks {
        AppleTalkNetworks(find: { automaticInterfaces() }, make: { interface in
            try AppleTalkNetwork(
                transport: try AppleTalkDatagramOpener.resolveTransport(interface: interface), mode: mode
            )
        })
    }

    /// The one network that `transport` leads to.
    public static func only(
        _ transport: NetworkTransport, mode: RuntimeMode = .standalone, receiveInterface: String? = nil
    ) throws -> AppleTalkNetworks {
        guard let interface = transport.appleTalkInterface else { throw ServiceFactoryError.discoveryNotSupported }
        return AppleTalkNetworks(only: interface) { _ in
            try AppleTalkNetwork(transport: transport, mode: mode, receiveInterface: receiveInterface)
        }
    }
}
#endif
