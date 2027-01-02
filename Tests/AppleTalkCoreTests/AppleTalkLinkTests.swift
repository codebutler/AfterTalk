// AppleTalkLinkTests.swift
// AppleTalkCoreTests
//
// Every kind of AppleTalk network, read from and written as an interface name, and what it can do.

import AppleTalkCore
import Testing

@Suite("Kinds of AppleTalk network")
struct AppleTalkLinkTests {
    /// One network of each kind, as its interface name.
    static let examples: [(String, any AppleTalkLink.Type)] = [
        ("en0", EtherTalkLink.self), ("udp://127.0.0.1:15000", EtherTalkLink.self), ("p2p", PeersLink.self),
        ("p2p:abc", PeersLink.self), ("ltoudp://239.1.2.3:2000", LToUDPLink.self),
        ("tashtalk:///dev/ttyUSB0", TashTalkLink.self), ("aurp://router.example:400?localPort=401", AURPLink.self),
    ]

    @Test("An interface name leads to its network and back", arguments: examples)
    func roundTrip(interface: String, kind: any AppleTalkLink.Type) throws {
        let link = try #require(AppleTalkLinks.link(interface: interface))
        #expect(type(of: link) == kind)
        #expect(link.interface == interface)
        // As saved settings keep it: the name of the kind, and the interface.
        let saved = try AppleTalkLinks.link(options: .init(interface: link.interface, transport: link.typeName))
        #expect(AnyHashable(saved) == AnyHashable(link))
    }

    @Test("The list has all kinds, and EtherTalk takes the names that no other kind knows")
    func list() {
        for kind in AppleTalkLinks.kinds {
            #expect(Self.examples.contains { $0.1 == kind }, "\(kind) needs an example here")
            #expect(AppleTalkLinks.kind(typeName: kind.typeName.uppercased())?.typeName == kind.typeName)
        }
        #expect(AppleTalkLinks.kinds.first == EtherTalkLink.self)
        #expect(AppleTalkLinks.kind(typeName: "AppleTalk") == EtherTalkLink.self)
        #expect(AppleTalkLinks.kind(typeName: "tcp") == nil)
        #expect(AppleTalkLinks.kind(ofInterface: "en0") == nil)
    }

    @Test("A name that belongs to a kind but can't be read is no network", arguments: [
        "ltoudp://attic", "aurp://:387", "tashtalk://",
    ])
    func unreadable(interface: String) {
        #expect(AppleTalkLinks.link(interface: interface) == nil)
    }

    @Test("Only Ethernet goes through the macOS helper, and only AURP is a tunnel", arguments: examples)
    func abilities(interface: String, kind: any AppleTalkLink.Type) throws {
        let link = try #require(AppleTalkLinks.link(interface: interface))
        #expect(link.canUseHelper == (kind == EtherTalkLink.self))
        #expect(link.isTunnel == (kind == AURPLink.self))
    }

    @Test("An interface of another kind than the one asked for is an error", arguments: [
        AppleTalkLinkSettings(interface: "aurp://router", transport: "ltoudp"),
        AppleTalkLinkSettings(interface: "ltoudp", transport: "ethertalk"),
        AppleTalkLinkSettings(interface: "aurp://router", ltoudp: true),
        AppleTalkLinkSettings(interface: "ltoudp", aurp: "router"),
        AppleTalkLinkSettings(interface: "p2p", serialDevice: "/dev/ttyUSB0"),
    ])
    func conflict(settings: AppleTalkLinkSettings) {
        #expect(throws: AppleTalkLinkError.self) { try AppleTalkLinks.link(options: settings) }
    }

    @Test("Each network has a long and a short name for lists", arguments: [
        ("ltoudp", "LocalTalk over UDP", "LToUDP"), ("aurp://r.example?localPort=4387", "AURP (r.example:387)", "AURP (r.example:387)"),
        ("tashtalk:///dev/ttyUSB0", "TashTalk (ttyUSB0)", "TashTalk"), ("p2p", "Peers", "Peers"), ("p2p:B0B", "Peers", "Peers"),
        ("udp-eth://127.0.0.1:1", "UDP Ethernet (127.0.0.1:1)", "UDP Ethernet"), ("en0", "en0", "en0"),
    ])
    func titles(interface: String, title: String, short: String) throws {
        let link = try #require(AppleTalkLinks.link(interface: interface))
        #expect(link.title == title)
        #expect(link.shortTitle == short)
    }

    @Test("An AURP tunnel is the same network whatever its port on this computer")
    func tunnelID() {
        #expect(AURPLink(peerHost: "R", localPort: 1).networkID == AURPLink(peerHost: "r").networkID)
        #expect(AURPLink(peerHost: "r", peerPort: 1).networkID != AURPLink(peerHost: "r").networkID)
    }
}
