// AppleTalkLink.swift
// AppleTalkCore
//
// What AfterTalk knows about each kind of AppleTalk network. A new kind is a new type in this folder and a
// line in `AppleTalkLinks.kinds`.

import Utilities

/// A way to reach an AppleTalk network, with its settings: an Ethernet interface, an AURP tunnel and so on.
///
/// Each kind of network is one type, which holds all that is special about it. Other code asks these members
/// and doesn't check for the kind.
public protocol AppleTalkLink: Sendable, Hashable {
    /// The name in options and settings, such as `"ltoudp"`. Kinds that are chosen in the same way share it.
    static var typeName: String { get }
    /// The name for people, such as "LToUDP".
    static var name: String { get }
    /// The name for people where there is room, such as "LocalTalk over UDP".
    static var longName: String { get }
    /// The kind of cable for people, such as "LocalTalk (LToUDP)".
    static var cableName: String { get }

    /// What people call a server on it, such as "AppleTalk" for one on Ethernet.
    static var serverKind: String { get }

    /// Whether `interface` can only mean a network of this kind.
    static func isNamed(by interface: String) -> Bool
    /// Reads what ``interface`` writes. `nil` when it makes no sense.
    init?(interface: String)

    /// Whether an option that only this kind has was given.
    static func isChosen(by options: AppleTalkLinkSettings) -> Bool
    /// - Throws: ``AppleTalkLinkError`` when an option can't be read or is missing.
    init(options: AppleTalkLinkSettings) throws

    /// The name that services, settings and logs use for this network, such as `"en0"` or
    /// `"ltoudp://239.192.76.84:1954"`.
    var interface: String { get }
    /// Which network of this kind, for people. `nil` when there is only one.
    var detail: String? { get }

    /// Name and detail in a list of networks, such as "TashTalk (ttyUSB0)".
    var title: String { get }
    /// ``title`` where there is little room.
    var shortTitle: String { get }
    /// What tells this network from others, also when this computer's side of it changes.
    var networkID: String { get }
    /// The server at `address` on it, such as "AURP 5.1.250 via router.example".
    func serverLabel(address: String) -> String
    /// The network for a server whose name stands before it. An Ethernet interface is given the system's name for it.
    func shortServerLabel(address: String, interfaceName: String) -> String

    /// Whether the macOS helper can open it. The Finder's mounts run outside of this program and need that too.
    /// All others are open to every program.
    var canUseHelper: Bool { get }
    /// Whether it leads to one remote router. Then it has network numbers of its own, and only one
    /// connection at a time can use it (RFC 1504, section 3.3).
    var isTunnel: Bool { get }

    #if !os(WASI)
    /// Creates the connection, without opening it.
    /// - Parameters:
    ///   - socket: The socket to use, where the connection has only one.
    ///   - isServerNode: Whether to take a node number for servers, on LocalTalk.
    func makeIO(socket: UInt8, isServerNode: Bool, preferredNode: UInt8?) throws -> any AppleTalkDatagramIO
    #endif
}

extension AppleTalkLink {
    public static var longName: String { name }
    public static var cableName: String { name }
    public static var serverKind: String { name }
    public static func isChosen(by options: AppleTalkLinkSettings) -> Bool { false }
    public var canUseHelper: Bool { false }
    public var isTunnel: Bool { false }
    public var typeName: String { Self.typeName }
    /// Name and detail for people, such as "AURP router.example:387".
    public var label: String { detail.map { "\(Self.name) \($0)" } ?? Self.name }
    public var title: String { detail.map { "\(Self.name) (\($0))" } ?? Self.name }
    public var shortTitle: String { title }
    public var networkID: String { interface }
    public func serverLabel(address: String) -> String { "\(Self.serverKind) \(address)" }
    public func shortServerLabel(address: String, interfaceName: String) -> String { serverLabel(address: address) }
}

/// What a person or a settings file says about a network, as in the options of `aft`.
public struct AppleTalkLinkSettings: Sendable {
    public var interface: String?
    /// The name of the kind (``AppleTalkLink/typeName``), or "appletalk" for EtherTalk.
    public var transport: String?
    public var ltoudp: Bool
    public var ltoudpGroup: String?
    /// The port for a group given without one. Selects LToUDP, as a group does.
    public var ltoudpPort: UInt16?
    public var aurp: String?
    /// Replaces a local port in the AURP peer's own text.
    public var aurpLocalPort: UInt16?
    public var serialDevice: String?

    /// Text that is empty counts as not given, as from an unset shell variable.
    public init(
        interface: String? = nil, transport: String? = nil, ltoudp: Bool = false, ltoudpGroup: String? = nil,
        ltoudpPort: UInt16? = nil, aurp: String? = nil, aurpLocalPort: UInt16? = nil, serialDevice: String? = nil
    ) {
        func given(_ text: String?) -> String? { Self.given(text) }
        self.interface = given(interface)
        self.transport = given(transport)?.lowercased()
        self.ltoudp = ltoudp
        self.ltoudpGroup = given(ltoudpGroup)
        self.ltoudpPort = ltoudpPort
        self.aurp = given(aurp)
        self.aurpLocalPort = aurpLocalPort
        self.serialDevice = given(serialDevice)
    }

    /// `setting` without surrounding white space. `nil` when nothing is left.
    public static func given(_ setting: String?) -> String? {
        let value = setting?.trimmingWhitespace()
        return value?.isEmpty == false ? value : nil
    }
}

/// Why options name no network, in words for the user.
public struct AppleTalkLinkError: Error, Equatable {
    public let message: String

    public init(_ message: String) { self.message = message }
}

/// All kinds of AppleTalk network.
public enum AppleTalkLinks {
    /// In the order for people. Where several could fit, a later one wins: ``EtherTalkLink`` takes any name.
    public static let kinds: [any AppleTalkLink.Type] = [
        EtherTalkLink.self, PeersLink.self, LToUDPLink.self, TashTalkLink.self, AURPLink.self,
    ]

    /// What a person can choose as the transport, besides TCP.
    public static let typeNames: [String] = kinds.map { $0.typeName }.reduce(into: []) { names, name in
        if !names.contains(name) { names.append(name) }
    }

    /// The kind that a transport's name means, in any case. `nil` for TCP and unknown names.
    public static func kind(typeName: String) -> (any AppleTalkLink.Type)? {
        let name = typeName.lowercased()
        return kinds.first { $0.typeName == (name == "appletalk" ? EtherTalkLink.typeName : name) }
    }

    /// The kind that an interface name such as `ltoudp://…` can only mean. `nil` for a plain name such as `en0`.
    public static func kind(ofInterface interface: String) -> (any AppleTalkLink.Type)? {
        kinds.last { $0.isNamed(by: interface) }
    }

    /// The network that an interface name stands for, such as `en0`, `aurp://…` or `p2p`. `nil` when the
    /// name belongs to a kind, but can't be read.
    public static func link(interface: String) -> (any AppleTalkLink)? {
        guard let kind = kind(ofInterface: interface) else { return EtherTalkLink(interface: interface) }
        return kind.init(interface: interface)
    }

    /// The network that `options` name, or the usual Ethernet interface.
    ///
    /// - Throws: ``AppleTalkLinkError`` when an option can't be read, or the interface belongs to another
    ///   kind of network than the one asked for.
    public static func link(options: AppleTalkLinkSettings) throws -> any AppleTalkLink {
        let named = options.interface.flatMap(kind(ofInterface:))
        let transport = options.transport.flatMap(kind(typeName:))
        if let interface = options.interface, let named,
           let asked = transport ?? kinds.last(where: { $0.isChosen(by: options) }), asked.typeName != named.typeName {
            throw AppleTalkLinkError(
                "The interface '\(interface)' belongs to \(named.typeName), but \(asked.typeName) was asked for."
            )
        }
        let kind = kinds.last { $0.isChosen(by: options) || $0 == transport || $0 == named }
        return try (kind ?? EtherTalkLink.self).init(options: options)
    }
}
