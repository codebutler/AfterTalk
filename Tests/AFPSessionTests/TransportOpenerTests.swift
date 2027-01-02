// TransportOpenerTests.swift
// AFPSessionTests
//
// Which network the options of a command, a saved backup or a tool call select.

import AFPProtocol
import AFPSession
import AppleTalkCore
import Shared
import Testing

@Suite("Choosing a network")
struct TransportOpenerTests {
    static let mac = AppleTalkAddress(network: 65280, node: 226, socket: 250)
    static let macAddress = "65280.226.250"

    @Test("An address or host name alone is enough")
    func hostDecides() throws {
        let tcp = try AFPServerEndpoint.resolve(host: "attic.local", port: 5548)
        #expect(tcp.transport == .tcp(host: "attic.local", port: 5548))
        #expect(tcp.address == nil)
        #expect(try AFPServerEndpoint.resolve(host: "10.0.0.5").transport == .tcp(host: "10.0.0.5", port: 548))

        let etherTalk = try AFPServerEndpoint.resolve(host: Self.macAddress, interface: "en7")
        #expect(etherTalk.transport == .appleTalk(EtherTalkLink(interface: "en7")))
        #expect(etherTalk.address == Self.mac)
        // Options left empty say nothing.
        #expect(try AFPServerEndpoint.resolve(
            host: "attic.local", ltoudpGroup: "", aurp: " ", serialDevice: "", transport: ""
        ).address == nil)
        // The Ethernet interface says nothing about TCP.
        #expect(try AFPServerEndpoint.resolve(host: "attic.local", interface: "en7").address == nil)
    }

    @Test("Each AppleTalk option selects its network", arguments: [
        (["ltoudp": "yes"], NetworkTransport.appleTalk(LToUDPLink())),
        (["group": "239.1.2.3"], .appleTalk(LToUDPLink(group: "239.1.2.3"))),
        (["group": "239.1.2.3:2000"], .appleTalk(LToUDPLink(group: "239.1.2.3", port: 2000))),
        (["interface": "ltoudp"], .appleTalk(LToUDPLink())),
        (["interface": "ltoudp://239.1.2.3:2000"], .appleTalk(LToUDPLink(group: "239.1.2.3", port: 2000))),
        (["transport": "LToUDP"], .appleTalk(LToUDPLink())),
        // An Ethernet interface names no LToUDP group.
        (["transport": "ltoudp", "interface": "en0"], .appleTalk(LToUDPLink())),
        (["aurp": "router.example"], .appleTalk(AURPLink(peerHost: "router.example"))),
        (["aurp": "router.example:400", "aurpPort": "401"], .appleTalk(AURPLink(peerHost: "router.example", peerPort: 400, localPort: 401))),
        (["aurp": "aurp://router.example?localPort=402"], .appleTalk(AURPLink(peerHost: "router.example", localPort: 402))),
        (["interface": "aurp://router.example:400"], .appleTalk(AURPLink(peerHost: "router.example", peerPort: 400))),
        (["interface": "aurp://router.example", "aurpPort": "401"], .appleTalk(AURPLink(peerHost: "router.example", localPort: 401))),
        (["interface": "aurp://router.example?localPort=402", "aurpPort": "387"], .appleTalk(AURPLink(peerHost: "router.example"))),
        (["groupPort": "2000", "interface": "en0"], .appleTalk(LToUDPLink(port: 2000))),
        (["group": "239.1.2.3", "groupPort": "2000"], .appleTalk(LToUDPLink(group: "239.1.2.3", port: 2000))),
        (["ltoudp": "yes", "interface": "239.1.2.3", "groupPort": "2000"], .appleTalk(LToUDPLink(group: "239.1.2.3", port: 2000))),
        (["interface": "ltoudp://239.1.2.3", "groupPort": "2000"], .appleTalk(LToUDPLink(group: "239.1.2.3", port: 2000))),
        (["ltoudp": "yes", "interface": "239.1.2.3:2000"], .appleTalk(LToUDPLink(group: "239.1.2.3", port: 2000))),
        (["serial": "/dev/ttyUSB0"], .appleTalk(TashTalkLink(device: "/dev/ttyUSB0"))),
        (["serial": "auto"], .appleTalk(TashTalkLink(device: TashTalkConstants.autoDeviceToken))),
        // Without a device, the adapter is looked for. The first serial port may be something else.
        (["transport": "tashtalk"], .appleTalk(TashTalkLink(device: TashTalkConstants.autoDeviceToken))),
        (["transport": "ethertalk", "interface": "en7"], .appleTalk(EtherTalkLink(interface: "en7"))),
        (["interface": "udp://127.0.0.1:15620"], .appleTalk(EtherTalkLink(interface: "udp://127.0.0.1:15620"))),
        // Options left empty, as from an unset shell variable.
        (["interface": " en7 ", "serial": "", "group": " ", "aurp": ""], .appleTalk(EtherTalkLink(interface: "en7"))),
    ] as [([String: String], NetworkTransport)])
    func optionsDecide(options: [String: String], expected: NetworkTransport) throws {
        let network = try AppleTalkDatagramOpener.resolveTransport(
            interface: options["interface"],
            ltoudp: options["ltoudp"] != nil,
            ltoudpGroup: options["group"],
            ltoudpPort: options["groupPort"].flatMap { UInt16($0) },
            aurp: options["aurp"],
            aurpLocalPort: options["aurpPort"].flatMap { UInt16($0) },
            serialDevice: options["serial"],
            transport: options["transport"]
        )
        #expect(network == expected)

        // The same options reach the same network for a file server.
        let server = try AFPServerEndpoint.resolve(
            host: Self.macAddress,
            interface: options["interface"],
            ltoudp: options["ltoudp"] != nil,
            ltoudpGroup: options["group"],
            ltoudpPort: options["groupPort"].flatMap { UInt16($0) },
            aurp: options["aurp"],
            aurpLocalPort: options["aurpPort"].flatMap { UInt16($0) },
            serialDevice: options["serial"],
            transport: options["transport"]
        )
        #expect(server.transport == expected)
        #expect(server.address == Self.mac)
    }

    @Test("A network survives being saved as its name and interface", arguments: [
        NetworkTransport.appleTalk(EtherTalkLink(interface: "en7")),
        .appleTalk(LToUDPLink(group: "239.1.2.3", port: 2000)),
        .appleTalk(AURPLink(peerHost: "router.example", peerPort: 400, localPort: 401)),
        .appleTalk(TashTalkLink(device: "/dev/ttyUSB0")),
        .appleTalk(TashTalkLink(device: TashTalkConstants.autoDeviceToken)),
    ])
    func savedSettings(network: NetworkTransport) throws {
        #expect(try AppleTalkDatagramOpener.resolveTransport(
            interface: network.appleTalkInterface, transport: network.typeName
        ) == network)
    }

    @Test("A mistake is an error, not another network")
    func mistakes() {
        #expect(throws: ServiceFactoryError.self) { try AppleTalkDatagramOpener.resolveTransport(aurp: "router:none") }
        #expect(throws: ServiceFactoryError.self) { try AppleTalkDatagramOpener.resolveTransport(ltoudpGroup: "attic") }
        #expect(throws: ServiceFactoryError.self) { try AppleTalkDatagramOpener.resolveTransport(transport: "aurp") }
        for text in ["ltoudp://:", "aurp://:", "aurp://:387", "aurp://?localPort=1"] {
            #expect(throws: ServiceFactoryError.self) { try AppleTalkDatagramOpener.resolveTransport(interface: text) }
        }
        #expect(throws: ServiceFactoryError.self) {
            try AppleTalkDatagramOpener.resolveTransport(interface: "239.1.2.3:port", ltoudp: true)
        }
        #expect(throws: ServiceFactoryError.self) {
            try AppleTalkDatagramOpener.resolveTransport(ltoudpGroup: "239.1.2.3:2000", ltoudpPort: 2001)
        }
        #expect(throws: ServiceFactoryError.self) { try AppleTalkDatagramOpener.resolveTransport(ltoudpPort: 0) }
        // The interface belongs to another network than the one asked for.
        #expect(throws: ServiceFactoryError.self) {
            try AppleTalkDatagramOpener.resolveTransport(interface: "aurp://router.example", ltoudp: true)
        }
        #expect(throws: ServiceFactoryError.self) {
            try AppleTalkDatagramOpener.resolveTransport(interface: "ltoudp", transport: "ethertalk")
        }
        // An AppleTalk network needs an AppleTalk address.
        #expect(throws: (any Error).self) { try AFPServerEndpoint.resolve(host: "attic.local", ltoudp: true) }
        #expect(throws: ServiceFactoryError.self) {
            _ = try makeServiceFactory(mode: .standalone)
                .createTransport(transport: .appleTalk(LToUDPLink()), serverAddress: nil, localNode: nil)
        }
    }

    @Test("Login methods have short names and AFP names", arguments: [
        ("guest", AFPLoginMethod.guest), ("No User Authent", .guest), ("ClearTxt Passwrd", .cleartext),
        ("randnum", .randnum), ("2way", .twoWayRandnum), ("2-Way Randnum exchange", .twoWayRandnum),
        ("2-way-randnum", .twoWayRandnum), ("dhx", .dhcast128), ("DHX2", .dhx2),
    ])
    func loginMethods(name: String, method: AFPLoginMethod) {
        #expect(AFPLoginMethod(name: name) == method)
        #expect(AFPLoginMethod(name: method.uamName) == method)
        #expect(AFPLoginMethod(name: "rot13") == nil)
    }
}
