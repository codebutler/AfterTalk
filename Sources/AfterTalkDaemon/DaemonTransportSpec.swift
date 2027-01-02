// DaemonTransportSpec.swift
// AfterTalkDaemon
//
// Unified transport specification for `AfterTalkDaemon` services (EtherTalk,
// LToUDP, AURP, TashTalk, P2P, TCP), shared across `daemon.json`, CLI, GUI,
// and MCP without depending on the MCP SDK.

import Foundation
#if !os(WASI)
import AFPSession
public import AppleTalkCore
public import Shared
#endif

/// Unified transport specification for headless daemon services.
public struct DaemonTransportSpec: Codable, Equatable, Hashable, Sendable {
    public var type: String?
    public var host: String?
    public var port: UInt16?
    public var interface: String?
    public var ltoudpGroup: String?
    public var aurpPeer: String?
    public var aurpLocalPort: UInt16?
    public var localNode: UInt8?
    public var peerID: String?
    public var serialDevice: String?

    enum CodingKeys: String, CodingKey {
        case type
        case host
        case port
        case interface
        case ltoudpGroup = "ltoudp_group"
        case aurpPeer = "aurp_peer"
        case aurpLocalPort = "aurp_local_port"
        case localNode = "local_node"
        case peerID = "peer_id"
        case serialDevice = "serial_device"
    }

    public init(
        type: String? = nil,
        host: String? = nil,
        port: UInt16? = nil,
        interface: String? = nil,
        ltoudpGroup: String? = nil,
        aurpPeer: String? = nil,
        aurpLocalPort: UInt16? = nil,
        localNode: UInt8? = nil,
        peerID: String? = nil,
        serialDevice: String? = nil
    ) {
        self.type = type
        self.host = host
        self.port = port
        self.interface = interface
        self.ltoudpGroup = ltoudpGroup
        self.aurpPeer = aurpPeer
        self.aurpLocalPort = aurpLocalPort
        self.localNode = localNode
        self.peerID = peerID
        self.serialDevice = serialDevice
    }

    /// Decodes a ``DaemonTransportSpec`` from a dynamic ``DaemonValue`` object.
    public static func decode(from value: DaemonValue?) -> DaemonTransportSpec? {
        guard let obj = value?.objectValue else { return nil }
        return DaemonTransportSpec(
            type: obj["type"]?.stringValue,
            host: obj["host"]?.stringValue,
            port: obj["port"]?.intValue.flatMap { UInt16(exactly: $0) },
            interface: obj["interface"]?.stringValue,
            ltoudpGroup: obj["ltoudp_group"]?.stringValue,
            aurpPeer: obj["aurp_peer"]?.stringValue,
            aurpLocalPort: obj["aurp_local_port"]?.intValue.flatMap { UInt16(exactly: $0) },
            localNode: obj["local_node"]?.intValue.flatMap { UInt8(exactly: $0) },
            peerID: obj["peer_id"]?.stringValue,
            serialDevice: obj["serial_device"]?.stringValue
        )
    }

    #if !os(WASI)
    /// Whether this names the links to trusted peers (``PeerAppleTalkNode``) instead of a network of this
    /// computer. Only the print server can run on those alone.
    var isPeersOnly: Bool { type?.lowercased() == PeerAppleTalkNode.interface }

    /// Decodes like ``decode(from:)`` but fails on a field of the wrong type and on a port or node
    /// number that does not fit, where `decode(from:)` ignores it and the service would run on the
    /// default instead.
    public static func decodeChecked(from value: DaemonValue?) throws -> DaemonTransportSpec? {
        guard let value, !value.isNull else { return nil }
        // Text is the type alone, as in the settings of a backup job.
        if let type = value.stringValue { return DaemonTransportSpec(type: type) }
        guard let obj = value.objectValue else {
            throw DaemonError.invalidArgument("Invalid transport; expected an object or the name of a transport.")
        }
        for key in ["type", "host", "interface", "ltoudp_group", "aurp_peer", "peer_id", "serial_device"] {
            guard let field = obj[key], !field.isNull, field.stringValue == nil else { continue }
            throw DaemonError.invalidArgument("Invalid transport \(key); expected text.")
        }
        _ = try DaemonServiceConfigParser.optionalInteger(obj["port"], "transport port") as UInt16?
        _ = try DaemonServiceConfigParser.optionalInteger(obj["aurp_local_port"], "transport aurp_local_port") as UInt16?
        _ = try DaemonServiceConfigParser.optionalInteger(obj["local_node"], "transport local_node") as UInt8?
        return decode(from: value)
    }

    /// Whether `interface` has the form of a LAN interface's name, such as `en0`, `vmenet0` or the VLAN `eth0.100`,
    /// and not that of an LToUDP group, a tunnel's address or a serial device.
    private static func isLANInterfaceName(_ interface: String) -> Bool {
        let parts = interface.split(separator: ".", omittingEmptySubsequences: false)
        return parts[0].first?.isLetter == true && !interface.contains(where: { $0 == "/" || $0 == ":" })
            && parts.dropFirst().allSatisfy { UInt16($0) != nil }
    }

    /// The network that these settings name, and the server's AppleTalk address if `host` is one.
    ///
    /// `type` decides. Without it the first setting that only one network has does, then the form of
    /// `host`, then the defaults. The settings are read as the `aft` options with those names are
    /// (``AFPSession/AppleTalkDatagramOpener``). `defaultInterface` is left out when it belongs to another network.
    /// - Throws: ``DaemonError/invalidArgument(_:)`` when a setting can't be read or is missing.
    public func resolveNetworkTransport(
        defaultInterface: String? = nil,
        defaultTransportType: String? = nil
    ) throws -> (transport: Shared.NetworkTransport, serverAddress: AppleTalkAddress?) {
        typealias Opener = AppleTalkDatagramOpener
        // Text that is empty counts as not given.
        let given = AppleTalkLinkSettings(
            interface: interface, transport: type, ltoudpGroup: ltoudpGroup, aurp: aurpPeer,
            aurpLocalPort: aurpLocalPort, serialDevice: serialDevice
        )
        let usual = AppleTalkLinkSettings(interface: defaultInterface, transport: defaultTransportType)
        let host = AppleTalkLinkSettings.given(host)
        let named = given.interface.flatMap(AppleTalkLinks.kind(ofInterface:))?.typeName
        let defaultNamed = usual.interface.flatMap(AppleTalkLinks.kind(ofInterface:))?.typeName

        // The default is for a request that says nothing about its network, and naming a LAN interface does.
        let defaultType = given.interface.map(Self.isLANInterfaceName) == true ? nil : usual.transport

        var kind = if let type = given.transport {
            type
        } else if let chosen = AppleTalkLinks.kinds.last(where: { $0.isChosen(by: given) }) {
            chosen.typeName
        } else if let named {
            named
        } else if let host {
            // An AppleTalk address doesn't say which AppleTalk network it is on.
            NetworkInterfaces.detectTransport(from: host) == "tcp"
                ? "tcp" : (defaultType == "tcp" ? nil : defaultType) ?? (given.interface == nil ? defaultNamed : nil) ?? "ethertalk"
        } else {
            defaultType ?? (given.interface == nil ? defaultNamed : nil) ?? "ethertalk"
        }
        if kind == "appletalk" { kind = "ethertalk" }
        // An interface that names no network is an Ethernet interface, or a bare LToUDP group.
        let chosen = given.interface ?? ((defaultNamed ?? "ethertalk") == kind ? usual.interface : nil)
        // For a kind that an interface such as `en0` says nothing about.
        let ownInterface = chosen.flatMap { AppleTalkLinks.kind(ofInterface: $0) == nil ? nil : $0 }

        let transport: Shared.NetworkTransport
        do {
            switch kind {
            case "tcp":
                guard let host else { throw DaemonError.invalidArgument("TCP transport requires 'host'.") }
                return (.tcp(host: host, port: port ?? 548), nil)
            case LToUDPLink.typeName:
                let network = try Opener.resolveTransport(interface: chosen, ltoudpGroup: given.ltoudpGroup, transport: kind)
                // `port` belongs to a group only if that is not given with a port of its own.
                if given.ltoudpGroup == nil, let port, let link = network.link as? LToUDPLink {
                    transport = .appleTalk(LToUDPLink(group: link.group, port: port))
                } else {
                    transport = network
                }
            case AURPLink.typeName:
                guard given.aurp != nil || ownInterface != nil else {
                    throw DaemonError.invalidArgument("AURP transport requires 'aurp_peer' (host[:port]).")
                }
                transport = try Opener.resolveTransport(
                    interface: ownInterface, aurp: given.aurp, aurpLocalPort: aurpLocalPort, transport: kind
                )
            case TashTalkLink.typeName:
                transport = try Opener.resolveTransport(
                    interface: ownInterface, serialDevice: given.serialDevice, transport: kind
                )
            default:
                guard AppleTalkLinks.kind(typeName: kind) != nil else {
                    throw DaemonError.invalidArgument(
                        "Unsupported transport type '\(kind)'. Expected \(Shared.NetworkTransport.typeNames.joined(separator: ", "))."
                    )
                }
                transport = try Opener.resolveTransport(interface: chosen, transport: kind)
            }
        } catch let error as ServiceFactoryError {
            throw DaemonError.invalidArgument(error.localizedDescription)
        }
        return (transport, host.flatMap { try? AddressParser.parseAddress($0) })
    }
    #endif
}
