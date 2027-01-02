// LANHost.swift
// MacIPGateway

#if !os(WASI)
import AppleTalkCore

/// This computer's place in the local network, which Macs connected directly to it share.
public struct LANHost: Equatable, Sendable {
    public var interface: String
    /// Changes when the interface is taken away and comes back, after which an open port is useless.
    public var interfaceIndex: UInt32 = 0
    public var hardwareAddress: [UInt8]
    public var address: IPv4Address
    public var subnet: IPv4Subnet
    public var router: IPv4Address?
    public var dnsServer: IPv4Address

    public init(
        interface: String, hardwareAddress: [UInt8], address: IPv4Address, subnet: IPv4Subnet,
        router: IPv4Address?, dnsServer: IPv4Address
    ) {
        self.interface = interface
        self.hardwareAddress = hardwareAddress
        self.address = address
        self.subnet = subnet
        self.router = router
        self.dnsServer = dnsServer
    }

    /// Whether the Macs can keep their addresses, and a port that was opened for `other` still works. The router and
    /// the DNS server may differ.
    func isSamePlace(as other: LANHost) -> Bool {
        interface == other.interface && interfaceIndex == other.interfaceIndex
            && hardwareAddress == other.hardwareAddress && address == other.address && subnet == other.subnet
    }

    /// The network that this computer's traffic to the internet goes through. If that is not Ethernet or Wi-Fi,
    /// such as a VPN, the first one that is.
    ///
    /// - Parameter interface: Use this one only.
    public static func current(interface: String? = nil) -> LANHost? {
        let names = interface.map { [$0] }
            ?? [PlatformFactory.defaultRouteInterface()].compactMap(\.self) + PlatformFactory.activeEthernetInterfaces()
        return names.lazy.compactMap(read).first
    }

    private static func read(_ interface: String) -> LANHost? {
        guard let hardwareAddress = try? PlatformFactory.macAddress(for: interface), hardwareAddress.contains(where: { $0 != 0 }),
              let own = PlatformFactory.ipv4Address(of: interface),
              let subnet = IPv4Subnet(
                  network: IPv4Address(rawValue: own.address), prefixLength: UInt8(own.mask.nonzeroBitCount)
              ) else { return nil }
        let router = PlatformFactory.ipv4Router(on: interface).map(IPv4Address.init(rawValue:))
        // With systemd-resolved, /etc/resolv.conf names only this computer, and the other file the real servers.
        // A router at home answers DNS requests too.
        let dnsServer = SystemDNSResolver.firstServer(in: "/etc/resolv.conf")
            ?? SystemDNSResolver.firstServer(in: "/run/systemd/resolve/resolv.conf") ?? router
        var host = LANHost(
            interface: interface, hardwareAddress: hardwareAddress, address: IPv4Address(rawValue: own.address),
            subnet: subnet, router: router, dnsServer: dnsServer ?? .cloudflareDNS
        )
        host.interfaceIndex = PlatformFactory.interfaceIndex(interface)
        return host
    }
}
#endif
