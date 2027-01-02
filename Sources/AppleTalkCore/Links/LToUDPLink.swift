// LToUDPLink.swift
// AppleTalkCore
//
// LocalTalk frames in UDP multicast packets, as Mini vMac, Snow and TashRouter send them.

import Utilities

/// A LocalTalk cable made of a UDP multicast group.
public struct LToUDPLink: AppleTalkLink {
    public static let typeName = "ltoudp"
    public static let name = "LToUDP"
    public static let longName = "LocalTalk over UDP"
    public static let cableName = "LocalTalk (LToUDP)"

    public let group: String
    public let port: UInt16

    public init(group: String = LToUDPConstants.defaultMulticastGroup, port: UInt16 = LToUDPConstants.defaultPort) {
        self.group = group
        self.port = port
    }

    public init?(interface: String) {
        guard let parsed = LToUDPConstants.parseSpec(interface) else { return nil }
        self.init(group: parsed.group, port: parsed.port)
    }

    public init(options: AppleTalkLinkSettings) throws {
        let usesPrefix = options.interface.map(Self.isNamed(by:)) ?? false
        // The interface may be a bare group too. An Ethernet interface such as "en0" names no group.
        let interfaceGroup = options.interface.flatMap { name in
            usesPrefix || LToUDPConstants.parseSpec(String(name.prefix { $0 != ":" })) != nil ? name : nil
        }
        guard options.ltoudpPort != 0 else {
            throw AppleTalkLinkError("The LToUDP port must be between 1 and 65535.")
        }
        guard let text = options.ltoudpGroup ?? interfaceGroup else {
            self.init(port: options.ltoudpPort ?? LToUDPConstants.defaultPort)
            return
        }
        guard let parsed = LToUDPConstants.parseSpec(text) else {
            throw AppleTalkLinkError(
                "Invalid LToUDP group '\(text)'. Expected group[:port], for example \(LToUDPLink().detail ?? "")."
            )
        }
        if let port = options.ltoudpPort {
            let hasPrefix = text.lowercased().hasPrefix(LToUDPConstants.interfacePrefix)
            guard !text.dropFirst(hasPrefix ? LToUDPConstants.interfacePrefix.count : 0).contains(":") else {
                throw AppleTalkLinkError("The LToUDP port was given twice, in '\(text)' and as \(port).")
            }
        }
        self.init(group: parsed.group, port: options.ltoudpPort ?? parsed.port)
    }

    public static func isNamed(by interface: String) -> Bool {
        let name = interface.lowercased()
        return name == typeName || name.hasPrefix(LToUDPConstants.interfacePrefix)
    }

    public static func isChosen(by options: AppleTalkLinkSettings) -> Bool {
        options.ltoudp || options.ltoudpGroup != nil || options.ltoudpPort != nil
    }

    public var interface: String { LToUDPConstants.interfaceString(group: group, port: port) }
    public var detail: String? { "\(group):\(port)" }
    public var title: String { Self.longName }
    public var shortTitle: String { Self.name }

    #if !os(WASI)
    public func makeIO(socket: UInt8, isServerNode: Bool, preferredNode: UInt8?) -> any AppleTalkDatagramIO {
        LToUDPService(group: group, port: port, isServerNode: isServerNode, preferredNode: preferredNode)
    }
    #endif
}
