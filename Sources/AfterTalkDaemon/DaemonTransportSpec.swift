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

    /// The network that these settings name, and the server's AppleTalk address if `host` is one.
    ///
    /// `type` decides. Without it the first setting that only one network has does, then the form of
    /// `host`, then `defaultTransportType`. The settings are read as the `aft` options with those
    /// names are (``AFPSession/AppleTalkDatagramOpener``).
    /// - Throws: ``DaemonError/invalidArgument(_:)`` when a setting can't be read or is missing.
    public func resolveNetworkTransport(
        defaultInterface: String? = nil,
        defaultTransportType: String? = nil
    ) throws -> (transport: Shared.NetworkTransport, serverAddress: AppleTalkAddress?) {
        func given(_ setting: String?) -> String? {
            let value = setting?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        let host = given(host), aurpPeer = given(aurpPeer), serialDevice = given(serialDevice)
        let ltoudpGroup = given(ltoudpGroup), interface = given(interface)
        let kind = if let type = given(type) {
            type.lowercased()
        } else if aurpPeer != nil {
            "aurp"
        } else if serialDevice != nil {
            "tashtalk"
        } else if ltoudpGroup != nil {
            "ltoudp"
        } else if let interface, UDPEthernetSpec.isUDPEthernetInterface(interface) {
            "ethertalk"
        } else if let host {
            NetworkInterfaces.detectTransport(from: host)
        } else {
            given(defaultTransportType)?.lowercased() ?? "ethertalk"
        }

        // A setting of another network than `kind` is left out, because the opener would follow it.
        let transport: Shared.NetworkTransport
        do {
            switch kind {
            case "tcp":
                guard let host else { throw DaemonError.invalidArgument("TCP transport requires 'host'.") }
                return (.tcp(host: host, port: port ?? 548), nil)
            case "ethertalk", "appletalk":
                transport = try AppleTalkDatagramOpener.resolveTransport(interface: interface ?? defaultInterface)
            case "ltoudp":
                transport = try AppleTalkDatagramOpener.resolveTransport(
                    interface: interface, ltoudp: true, ltoudpGroup: ltoudpGroup
                )
            case "aurp":
                let named = interface.flatMap {
                    $0.lowercased().hasPrefix(AURPConstants.interfacePrefix) ? $0 : nil
                }
                guard let peer = aurpPeer ?? named else {
                    throw DaemonError.invalidArgument("AURP transport requires 'aurp_peer' (host[:port]).")
                }
                transport = try AppleTalkDatagramOpener.resolveTransport(
                    aurp: peer, aurpLocalPort: aurpLocalPort ?? AURPConstants.defaultPort
                )
            case "tashtalk":
                let named = interface.flatMap { TashTalkConstants.isTashTalkInterface($0) ? $0 : nil }
                transport = try AppleTalkDatagramOpener.resolveTransport(
                    serialDevice: serialDevice ?? named, transport: "tashtalk"
                )
            default:
                throw DaemonError.invalidArgument(
                    "Unsupported transport type '\(kind)'. Expected tcp, ethertalk, ltoudp, aurp, or tashtalk."
                )
            }
        } catch let error as ServiceFactoryError {
            throw DaemonError.invalidArgument(error.localizedDescription)
        }
        return (transport, host.flatMap { try? AddressParser.parseAddress($0) })
    }
    #endif
}
