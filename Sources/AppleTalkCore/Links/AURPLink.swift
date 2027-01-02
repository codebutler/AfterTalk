// AURPLink.swift
// AppleTalkCore
//
// A tunnel to a remote AppleTalk router (RFC 1504).

import Utilities

/// An AURP tunnel to one remote router.
public struct AURPLink: AppleTalkLink {
    public static let typeName = "aurp"
    public static let name = "AURP"
    public static let longName = "AURP tunnel"
    public static let cableName = "Router / AURP"

    public let peerHost: String
    public let peerPort: UInt16
    /// The UDP port of this computer.
    public let localPort: UInt16

    public init(
        peerHost: String, peerPort: UInt16 = AURPConstants.defaultPort, localPort: UInt16 = AURPConstants.defaultPort
    ) {
        self.peerHost = peerHost
        self.peerPort = peerPort
        self.localPort = localPort
    }

    public init?(interface: String) {
        guard let parsed = AURPConstants.parseSpec(interface) else { return nil }
        self.init(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: parsed.localPort)
    }

    public init(options: AppleTalkLinkSettings) throws {
        let peer = options.aurp ?? options.interface ?? ""
        guard let link = Self(interface: peer) else {
            throw AppleTalkLinkError("Invalid AURP peer specification '\(peer)'. Expected host[:port].")
        }
        self.init(
            peerHost: link.peerHost, peerPort: link.peerPort, localPort: options.aurpLocalPort ?? link.localPort
        )
    }

    public static func isNamed(by interface: String) -> Bool {
        interface.lowercased().hasPrefix(AURPConstants.interfacePrefix)
    }

    public static func isChosen(by options: AppleTalkLinkSettings) -> Bool { options.aurp != nil }

    public var interface: String {
        AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
    }
    public var detail: String? { "\(peerHost):\(peerPort)" }
    public var networkID: String {
        AURPConstants.interfaceString(peerHost: peerHost.lowercased(), peerPort: peerPort)
    }
    public var isTunnel: Bool { true }

    public func serverLabel(address: String) -> String { "\(Self.name) \(address) via \(peerHost)" }
    public func shortServerLabel(address: String, interfaceName: String) -> String { "\(Self.name) (\(peerHost))" }

    #if !os(WASI)
    public func makeIO(socket: UInt8, isServerNode: Bool, preferredNode: UInt8?) -> any AppleTalkDatagramIO {
        AURPTunnelService(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
    }
    #endif
}
