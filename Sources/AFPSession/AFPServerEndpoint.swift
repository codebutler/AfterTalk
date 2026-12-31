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
    /// The options are those of ``AppleTalkDatagramOpener/resolveTransport(interface:ltoudp:ltoudpGroup:ltoudpPort:aurp:aurpLocalPort:serialDevice:transport:)``.
    /// - Parameter transport: `"tcp"` or an AppleTalk transport.
    /// - Throws: When an option can't be read, or `host` is no AppleTalk address and has to be one.
    public static func resolve(
        host: String,
        port: UInt16 = 548,
        interface: String? = nil,
        ltoudp: Bool = false,
        ltoudpGroup: String? = nil,
        ltoudpPort: UInt16? = nil,
        aurp: String? = nil,
        aurpLocalPort: UInt16? = nil,
        serialDevice: String? = nil,
        transport: String? = nil
    ) throws -> AFPServerEndpoint {
        let transport = AppleTalkDatagramOpener.given(transport)
        // TCP doesn't use the Ethernet interface, so a name such as `en0` says nothing.
        let hasAppleTalkOption = ltoudp || ltoudpPort != nil
            || [ltoudpGroup, aurp, serialDevice].contains { AppleTalkDatagramOpener.given($0) != nil }
            || (transport == nil && AppleTalkDatagramOpener.given(interface)
                .flatMap(AppleTalkDatagramOpener.network(ofInterface:)) != nil)
        let kind = transport?.lowercased() ?? NetworkInterfaces.detectTransport(from: host)
        if !hasAppleTalkOption, kind == "tcp" {
            return AFPServerEndpoint(transport: .tcp(host: host, port: port), address: nil)
        }
        return AFPServerEndpoint(
            transport: try AppleTalkDatagramOpener.resolveTransport(
                interface: interface,
                ltoudp: ltoudp,
                ltoudpGroup: ltoudpGroup,
                ltoudpPort: ltoudpPort,
                aurp: aurp,
                aurpLocalPort: aurpLocalPort,
                serialDevice: serialDevice,
                transport: transport
            ),
            address: try AddressParser.parseAddress(host)
        )
    }
}
#endif
