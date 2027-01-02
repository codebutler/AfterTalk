// PeersLink.swift
// AppleTalkCore
//
// The links to peers as an AppleTalk network (docs/P2P_PROTOCOL.md §7.2).

/// The links to all peers, or to one, through the node that Peer Sharing runs (``PeerAppleTalkNode``).
public struct PeersLink: AppleTalkLink {
    /// In options and settings, the links are an interface named `p2p`, like an Ethernet interface.
    public static let typeName = EtherTalkLink.typeName
    public static let name = "Peer Sharing"

    /// ``PeerAppleTalkNode/interface`` for all peers, or ``PeerAppleTalkNode/interface(ofPeer:)``.
    public let interface: String

    public init?(interface: String = PeerAppleTalkNode.interface) {
        guard Self.isNamed(by: interface) else { return nil }
        self.interface = interface
    }

    public init(options: AppleTalkLinkSettings) throws {
        guard let link = Self(interface: options.interface ?? "") else {
            throw AppleTalkLinkError("'\(options.interface ?? "")' names no peer.")
        }
        self = link
    }

    public static func isNamed(by interface: String) -> Bool { PeerAppleTalkNode.isPeerInterface(interface) }

    public var detail: String? { nil }
    public var title: String { "Peers" }

    public func serverLabel(address: String) -> String { "\(EtherTalkLink.serverKind) \(address), \(Self.name)" }
    public func shortServerLabel(address: String, interfaceName: String) -> String {
        "\(EtherTalkLink.serverKind) (\(interfaceName))"
    }

    #if !os(WASI)
    /// Opens a socket at once: the node is already running.
    public func makeIO(socket: UInt8, isServerNode: Bool, preferredNode: UInt8?) throws -> any AppleTalkDatagramIO {
        try PeerAppleTalkNode.openSocket(preferring: socket, interface: interface)
    }
    #endif
}
