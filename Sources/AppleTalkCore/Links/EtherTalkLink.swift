// EtherTalkLink.swift
// AppleTalkCore
//
// EtherTalk on an Ethernet interface (Inside AppleTalk, 2nd Ed., Chapter 3).

/// An Ethernet interface of this computer, or one made of UDP packets (``UDPEthernetSpec``).
public struct EtherTalkLink: AppleTalkLink {
    public static let typeName = "ethertalk"
    public static let name = "EtherTalk"
    public static let serverKind = "AppleTalk"

    public let interface: String

    public init(interface: String) { self.interface = interface }

    public init(options: AppleTalkLinkSettings) {
        #if os(WASI)
        interface = options.interface ?? "wasm0"
        #else
        interface = options.interface ?? NetworkInterfaces.defaultEthernetInterface()
        #endif
    }

    public static func isNamed(by interface: String) -> Bool { UDPEthernetSpec.isUDPEthernetInterface(interface) }

    /// Whether the Ethernet frames travel in UDP packets.
    public var isOverUDP: Bool { Self.isNamed(by: interface) }

    public var detail: String? { interface }
    public var title: String {
        guard let prefix = [UDPEthernetSpec.interfacePrefix, UDPEthernetSpec.aliasPrefix]
            .first(where: interface.lowercased().hasPrefix) else { return interface }
        return "UDP Ethernet (\(interface.dropFirst(prefix.count)))"
    }
    public var shortTitle: String { isOverUDP ? "UDP Ethernet" : interface }
    public var canUseHelper: Bool { true }

    public func serverLabel(address: String) -> String { "\(Self.serverKind) \(address) on \(interface)" }
    public func shortServerLabel(address: String, interfaceName: String) -> String {
        "\(Self.serverKind) (\(interfaceName))"
    }

    #if !os(WASI)
    public func makeIO(socket: UInt8, isServerNode: Bool, preferredNode: UInt8?) -> any AppleTalkDatagramIO {
        LocalAppleTalkService()
    }
    #endif
}
