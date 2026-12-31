// AFPServerEndpoint.swift
// AFPSession
//
// Where a file server is, worked out from what a person typed.

#if !os(WASI)
public import AppleTalkCore
public import Shared

/// A file server's address and the network to reach it over.
public struct AFPServerEndpoint: Sendable, Equatable {
    public let transport: NetworkTransport
    /// The server's AppleTalk address. `nil` for TCP.
    public let address: AppleTalkAddress?

    /// Works out the network for `host`.
    ///
    /// An option that only AppleTalk has selects AppleTalk. Without one, `transport` decides, and without that
    /// the form of `host`: `net.node.socket` is an AppleTalk address, anything else a TCP host.
    /// The options are those of ``AppleTalkDatagramOpener/resolveTransport(interface:ltoudp:ltoudpGroup:aurp:aurpLocalPort:serialDevice:transport:)``.
    /// - Parameter transport: `"tcp"` or an AppleTalk transport.
    /// - Throws: When an option can't be read, or `host` is no AppleTalk address and has to be one.
    public static func resolve(
        host: String,
        port: UInt16 = 548,
        interface: String? = nil,
        ltoudp: Bool = false,
        ltoudpGroup: String? = nil,
        aurp: String? = nil,
        aurpLocalPort: UInt16 = AURPConstants.defaultPort,
        serialDevice: String? = nil,
        transport: String? = nil
    ) throws -> AFPServerEndpoint {
        let hasAppleTalkOption = ltoudp || ltoudpGroup != nil || aurp != nil || serialDevice != nil
            || (transport == nil && interface.map(isAppleTalkOnly) ?? false)
        let kind = transport?.lowercased() ?? NetworkInterfaces.detectTransport(from: host)
        if !hasAppleTalkOption, kind == "tcp" || kind.isEmpty {
            return AFPServerEndpoint(transport: .tcp(host: host, port: port), address: nil)
        }
        return AFPServerEndpoint(
            transport: try AppleTalkDatagramOpener.resolveTransport(
                interface: interface,
                ltoudp: ltoudp,
                ltoudpGroup: ltoudpGroup,
                aurp: aurp,
                aurpLocalPort: aurpLocalPort,
                serialDevice: serialDevice,
                transport: transport
            ),
            address: try AddressParser.parseAddress(host)
        )
    }

    /// Whether `interface` names a network that carries only AppleTalk. TCP doesn't use the
    /// Ethernet interface, so a name such as `en0` says nothing.
    private static func isAppleTalkOnly(_ interface: String) -> Bool {
        let name = interface.lowercased()
        return name == "ltoudp" || name.hasPrefix(LToUDPConstants.interfacePrefix)
            || name.hasPrefix(AURPConstants.interfacePrefix)
            || TashTalkConstants.isTashTalkInterface(interface)
            || UDPEthernetSpec.isUDPEthernetInterface(interface)
    }
}
#endif
