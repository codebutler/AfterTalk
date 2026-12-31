// DaemonTransportSpec.swift
// AfterTalkDaemon
//
// Unified transport specification for `AfterTalkDaemon` services (EtherTalk,
// LToUDP, AURP, TashTalk, P2P, TCP), shared across `daemon.json`, CLI, GUI,
// and MCP without depending on the MCP SDK.

import Foundation
#if !os(WASI)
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
    /// Decodes like ``decode(from:)`` but fails on a field of the wrong type and on a port or node
    /// number that does not fit, where `decode(from:)` ignores it and the service would run on the
    /// default instead.
    public static func decodeChecked(from value: DaemonValue?) throws -> DaemonTransportSpec? {
        guard let obj = value?.objectValue else { return nil }
        for key in ["type", "host", "interface", "ltoudp_group", "aurp_peer", "peer_id", "serial_device"] {
            guard let field = obj[key], !field.isNull, field.stringValue == nil else { continue }
            throw DaemonError.invalidArgument("Invalid transport \(key); expected text.")
        }
        _ = try DaemonServiceConfigParser.optionalInteger(obj["port"], "transport port") as UInt16?
        _ = try DaemonServiceConfigParser.optionalInteger(obj["aurp_local_port"], "transport aurp_local_port") as UInt16?
        _ = try DaemonServiceConfigParser.optionalInteger(obj["local_node"], "transport local_node") as UInt8?
        return decode(from: value)
    }

    /// Resolves this transport specification to an AfterTalk ``Shared/NetworkTransport``.
    public func resolveNetworkTransport(
        defaultInterface: String? = nil,
        defaultTransportType: String? = nil
    ) throws -> (transport: Shared.NetworkTransport, serverAddress: AppleTalkAddress?) {
        let inferredType: String
        if let explicit = type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !explicit.isEmpty {
            inferredType = explicit
        } else if let aurp = aurpPeer, !aurp.isEmpty {
            inferredType = "aurp"
        } else if let serial = serialDevice, !serial.isEmpty {
            inferredType = "tashtalk"
        } else if let group = ltoudpGroup, !group.isEmpty {
            inferredType = "ltoudp"
        } else if let iface = interface, UDPEthernetSpec.isUDPEthernetInterface(iface) {
            inferredType = "ethertalk"
        } else if let h = host, !h.isEmpty {
            inferredType = NetworkInterfaces.detectTransport(from: h)
        } else if let def = defaultTransportType?.lowercased(), !def.isEmpty {
            inferredType = def
        } else {
            inferredType = "ethertalk"
        }

        let parsedAddress: AppleTalkAddress? = host.flatMap { try? AddressParser.parseAddress($0) }

        switch inferredType {
        case "tcp":
            guard let host, !host.isEmpty else {
                throw DaemonError.invalidArgument("TCP transport requires 'host'.")
            }
            return (.tcp(host: host, port: port ?? 548), nil)

        case "ethertalk", "appletalk":
            let iface = interface ?? defaultInterface ?? NetworkInterfaces.defaultEthernetInterface()
            return (.etherTalk(interface: iface), parsedAddress)

        case "ltoudp":
            if let spec = ltoudpGroup, let parsed = LToUDPConstants.parseSpec(spec) {
                return (.ltoUDP(group: parsed.group, port: parsed.port), parsedAddress)
            }
            return (.ltoUDP(), parsedAddress)

        case "aurp":
            guard let aurpSpec = aurpPeer, let parsed = AURPConstants.parseSpec(aurpSpec) else {
                throw DaemonError.invalidArgument("AURP transport requires 'aurp_peer' (host[:port]).")
            }
            return (
                .aurp(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: aurpLocalPort ?? AURPConstants.defaultPort
                ),
                parsedAddress
            )

        case "tashtalk":
            let dev = serialDevice?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let device = dev.isEmpty || TashTalkConstants.isAutoSpec(dev)
                ? TashTalkConstants.autoDeviceToken
                : (TashTalkConstants.parseSpec(dev) ?? dev)
            return (.tashTalk(device: device), parsedAddress)

        default:
            throw DaemonError.invalidArgument("Unsupported transport type '\(inferredType)'. Expected tcp, ethertalk, ltoudp, aurp, or tashtalk.")
        }
    }
    #endif
}
