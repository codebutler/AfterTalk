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
        #expect(etherTalk.transport == .etherTalk(interface: "en7"))
        #expect(etherTalk.address == Self.mac)
        // Options left empty say nothing.
        #expect(try AFPServerEndpoint.resolve(
            host: "attic.local", ltoudpGroup: "", aurp: " ", serialDevice: "", transport: ""
        ).address == nil)
        // The Ethernet interface says nothing about TCP.
        #expect(try AFPServerEndpoint.resolve(host: "attic.local", interface: "en7").address == nil)
    }

    @Test("Each AppleTalk option selects its network", arguments: [
        (["ltoudp": "yes"], NetworkTransport.ltoUDP()),
        (["group": "239.1.2.3"], .ltoUDP(group: "239.1.2.3")),
        (["group": "239.1.2.3:2000"], .ltoUDP(group: "239.1.2.3", port: 2000)),
        (["interface": "ltoudp"], .ltoUDP()),
        (["interface": "ltoudp://239.1.2.3:2000"], .ltoUDP(group: "239.1.2.3", port: 2000)),
        (["transport": "LToUDP"], .ltoUDP()),
        // An Ethernet interface names no LToUDP group.
        (["transport": "ltoudp", "interface": "en0"], .ltoUDP()),
        (["aurp": "router.example"], .aurp(peerHost: "router.example")),
        (["aurp": "router.example:400", "aurpPort": "401"], .aurp(peerHost: "router.example", peerPort: 400, localPort: 401)),
        (["aurp": "aurp://router.example?localPort=402"], .aurp(peerHost: "router.example", localPort: 402)),
        (["interface": "aurp://router.example:400"], .aurp(peerHost: "router.example", peerPort: 400)),
        (["interface": "aurp://router.example", "aurpPort": "401"], .aurp(peerHost: "router.example", localPort: 401)),
        (["interface": "aurp://router.example?localPort=402", "aurpPort": "387"], .aurp(peerHost: "router.example")),
        (["groupPort": "2000", "interface": "en0"], .ltoUDP(port: 2000)),
        (["group": "239.1.2.3", "groupPort": "2000"], .ltoUDP(group: "239.1.2.3", port: 2000)),
        (["ltoudp": "yes", "interface": "239.1.2.3", "groupPort": "2000"], .ltoUDP(group: "239.1.2.3", port: 2000)),
        (["interface": "ltoudp://239.1.2.3", "groupPort": "2000"], .ltoUDP(group: "239.1.2.3", port: 2000)),
        (["ltoudp": "yes", "interface": "239.1.2.3:2000"], .ltoUDP(group: "239.1.2.3", port: 2000)),
        (["serial": "/dev/ttyUSB0"], .tashTalk(device: "/dev/ttyUSB0")),
        (["serial": "auto"], .tashTalk(device: TashTalkConstants.autoDeviceToken)),
        // Without a device, the adapter is looked for. The first serial port may be something else.
        (["transport": "tashtalk"], .tashTalk(device: TashTalkConstants.autoDeviceToken)),
        (["transport": "ethertalk", "interface": "en7"], .etherTalk(interface: "en7")),
        (["interface": "udp://127.0.0.1:15620"], .etherTalk(interface: "udp://127.0.0.1:15620")),
        // Options left empty, as from an unset shell variable.
        (["interface": " en7 ", "serial": "", "group": " ", "aurp": ""], .etherTalk(interface: "en7")),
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
        NetworkTransport.etherTalk(interface: "en7"),
        .ltoUDP(group: "239.1.2.3", port: 2000),
        .aurp(peerHost: "router.example", peerPort: 400, localPort: 401),
        .tashTalk(device: "/dev/ttyUSB0"),
        .tashTalk(device: TashTalkConstants.autoDeviceToken),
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
                .createTransport(transport: .ltoUDP(), serverAddress: nil, localNode: nil)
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

    @Test("makeServerIOFactory selects XPC helper on macOS EtherTalk and preserves standalone defaults")
    func serverIOFactorySelection() throws {
        // Standalone EtherTalk returns nil so ASPServer keeps using its NIO AppleTalkIOAdapter.
        let standaloneEtherTalkIsNil = (try AppleTalkDatagramOpener.makeServerIOFactory(
            transport: .etherTalk(interface: "en0"),
            mode: .standalone
        ) == nil)
        #expect(standaloneEtherTalkIsNil)

        // TCP-only needs no AppleTalk ioFactory in either mode.
        let tcpStandaloneIsNil = (try AppleTalkDatagramOpener.makeServerIOFactory(
            transport: .tcp(host: "127.0.0.1", port: 548),
            mode: .standalone
        ) == nil)
        let tcpXPCIsNil = (try AppleTalkDatagramOpener.makeServerIOFactory(
            transport: .tcp(host: "127.0.0.1", port: 548),
            mode: .xpc
        ) == nil)
        #expect(tcpStandaloneIsNil)
        #expect(tcpXPCIsNil)

        // Non-EtherTalk AppleTalk transports construct their respective services regardless of mode.
        guard let ltoudpFactory = try AppleTalkDatagramOpener.makeServerIOFactory(
            transport: .ltoUDP(group: "239.192.76.84", port: 1954),
            mode: .xpc,
            preferredNode: 0
        ) else {
            Issue.record("Expected LToUDP server IO factory")
            return
        }
        let isLToUDP = (try ltoudpFactory() is LToUDPService)
        #expect(isLToUDP)

        guard let tashFactory = try AppleTalkDatagramOpener.makeServerIOFactory(
            transport: .tashTalk(device: "/dev/cu.usbserial-test"),
            mode: .standalone,
            preferredNode: 130
        ) else {
            Issue.record("Expected TashTalk server IO factory")
            return
        }
        let isTashTalk = (try tashFactory() is TashTalkService)
        #expect(isTashTalk)

        guard let aurpFactory = try AppleTalkDatagramOpener.makeServerIOFactory(
            transport: .aurp(peerHost: "router.example", peerPort: 387, localPort: 387),
            mode: .xpc
        ) else {
            Issue.record("Expected AURP server IO factory")
            return
        }
        let isAURP = (try aurpFactory() is AURPTunnelService)
        #expect(isAURP)

        #if os(macOS)
        guard let xpcFactory = try AppleTalkDatagramOpener.makeServerIOFactory(
            transport: .etherTalk(interface: "en0"),
            mode: .xpc
        ) else {
            Issue.record("Expected XPC server IO factory on macOS")
            return
        }
        let xpcIO = try xpcFactory()
        let xpcIsHelper = (xpcIO is XPCDDPDatagramIO)
        let xpcIsSingleSocket = xpcIO.isSingleSocketBound
        #expect(xpcIsHelper)
        #expect(xpcIsSingleSocket)
        #else
        #expect(throws: ServiceFactoryError.self) {
            _ = try AppleTalkDatagramOpener.makeServerIOFactory(
                transport: .etherTalk(interface: "en0"),
                mode: .xpc
            )
        }
        #endif
    }

    @Test("makePerSocketServerIOFactory activates only for EtherTalk in XPC mode")
    func perSocketServerIOFactory() throws {
        let standaloneEtherTalkIsNil = (try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
            transport: .etherTalk(interface: "en0"),
            mode: .standalone
        ) == nil)
        let ltoudpXPCIsNil = (try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
            transport: .ltoUDP(),
            mode: .xpc
        ) == nil)
        let tashXPCIsNil = (try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
            transport: .tashTalk(device: "auto"),
            mode: .xpc
        ) == nil)
        #expect(standaloneEtherTalkIsNil)
        #expect(ltoudpXPCIsNil)
        #expect(tashXPCIsNil)

        #if os(macOS)
        guard let makeIO = try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
            transport: .etherTalk(interface: "en0"),
            mode: .xpc
        ) else {
            Issue.record("Expected per-socket XPC IO factory on macOS")
            return
        }
        let io = makeIO(210)
        let ioIsXPC = (io is XPCDDPDatagramIO)
        let ioIsSingleSocket = io.isSingleSocketBound
        #expect(ioIsXPC)
        #expect(ioIsSingleSocket)
        #else
        #expect(throws: ServiceFactoryError.self) {
            _ = try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
                transport: .etherTalk(interface: "en0"),
                mode: .xpc
            )
        }
        #endif
    }

    @Test("makeInterfaceIOFactory honors XPC mode and omits receiveInterface for helper")
    func interfaceIOFactory() throws {
        let standaloneFactory = AppleTalkDatagramOpener.makeInterfaceIOFactory(
            mode: .standalone,
            replySocket: 3,
            receiveInterface: "pktap"
        )
        let standalone = try standaloneFactory("en0")
        let standaloneIsLocal = (standalone.io is LocalAppleTalkService)
        #expect(standaloneIsLocal)
        #expect(standalone.interfaceSpec == "en0,pktap")

        let ltoudp = try standaloneFactory("ltoudp://239.192.76.84:1954")
        let ltoudpIsService = (ltoudp.io is LToUDPService)
        #expect(ltoudpIsService)

        let xpcFactory = AppleTalkDatagramOpener.makeInterfaceIOFactory(
            mode: .xpc,
            replySocket: 3,
            receiveInterface: "pktap"
        )
        #if os(macOS)
        let xpc = try xpcFactory("en0")
        let xpcIsHelper = (xpc.io is XPCDDPDatagramIO)
        #expect(xpcIsHelper)
        #expect(xpc.interfaceSpec == "en0")
        #else
        #expect(throws: ServiceFactoryError.self) {
            _ = try xpcFactory("en0")
        }
        #endif
    }
}
