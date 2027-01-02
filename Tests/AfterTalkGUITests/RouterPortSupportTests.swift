// RouterPortSupportTests.swift
// AfterTalkGUITests

import AfterTalkClient
import AppleTalkRouter
import Foundation
import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("Router ports a platform can open")
struct RouterPortSupportTests {
    private static let web = MountPlatformLabels(platform: .web)

    @Test("The browser offers no UDP or TashTalk ports", arguments: [MountPlatformKind.macOS, .linux, .web])
    func offeredKinds(platform: MountPlatformKind) {
        let labels = MountPlatformLabels(platform: platform)
        let udpAndSerial: [RouterPortKind] = [.udpEthernet, .ltoUDP, .tashTalk]
        #expect(labels.routerPortKinds.contains(.etherTalk))
        for kind in udpAndSerial {
            #expect(labels.routerPortKinds.contains(kind) == (platform != .web))
            #expect((labels.routerPortProblem(kind) == nil) == (platform != .web))
        }
        for kind in [RouterPortKind.etherTalk, .aurp, .p2p, .arap] {
            #expect(labels.routerPortProblem(kind) == nil)
        }
        #expect(AppleTalkToolTransportMode.available(on: labels).contains(.ltoUDP) == (platform != .web))
    }

    @Test("The tools reach the network that an interface name stands for", arguments: [
        "en0", "ltoudp://239.192.76.84:1954", "aurp://router.example:387", "tashtalk:///dev/ttyUSB0",
        "p2p", "p2p:abc",
    ])
    func toolNetwork(interface: String) {
        let spec = AppleTalkToolTransportSpec(interface: interface, useXPC: false)
        let kind: AppleTalkToolTransportMode = switch spec {
        case .etherTalk: .etherTalk
        case .ltoUDP: .ltoUDP
        case .aurp: .aurp
        case .tashTalk: .tashTalk
        case .peers: .peers
        }
        #expect(kind == ["en0": .etherTalk, "ltoudp": .ltoUDP, "aurp": .aurp, "tashtalk": .tashTalk, "p2p": .peers][
            String(interface.prefix { $0 != ":" })
        ])
        // The name leads back to the same network.
        #expect(AppleTalkToolTransportSpec(interface: spec.interfaceSpec, useXPC: false).networkTransport
            == spec.networkTransport)
    }

    @Test("A saved port the browser cannot open stops the router with an error")
    func savedPortIsReported() {
        let router = AppleTalkRouterService()
        router.platformLabels = Self.web
        router.ports = [
            RouterPortDraft(kind: .etherTalk, interface: "wasm0"),
            RouterPortDraft(kind: .ltoUDP, interface: "239.192.76.84:1954", rangeStart: "200", rangeEnd: "200"),
        ]
        router.start()
        #expect(!router.isStarting)
        #expect(!router.isRunning)
        #expect(router.errorMessage.contains("LocalTalk over UDP"))
        #expect(router.activityLog.first?.category == "Error")
    }

    @Test("The browser refuses to save a port it cannot open")
    func savingIsRefused() {
        let router = AppleTalkRouterService()
        router.platformLabels = Self.web
        router.ports = []
        router.portModalDraft = RouterPortDraft(kind: .udpEthernet, interface: "udp://127.0.0.1:15000")
        #expect(!router.savePortModal())
        #expect(router.portModalError.contains("UDP Ethernet"))
        #expect(router.ports.isEmpty)
    }

    @Test("The browser's default ports leave out LocalTalk over UDP", arguments: [MountPlatformKind.linux, .web])
    func defaultPorts(platform: MountPlatformKind) {
        // Creating the default ports saves them.
        let key = "AfterTalkGUI.RouterPorts.v1"
        let saved = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }

        let router = AppleTalkRouterService()
        router.platformLabels = MountPlatformLabels(platform: platform)
        router.ports = []
        router.ensureDefaultPorts(defaultInterface: "eth0")
        #expect(router.ports.map(\.kind) == (platform == .web ? [.etherTalk] : [.etherTalk, .ltoUDP]))
    }

    @Test("A port without a zone is in the zone named after this computer")
    func defaultZone() throws {
        let router = AppleTalkRouterService()
        router.computerName = { "Attic, upstairs" }
        let blank = RouterPortDraft(kind: .etherTalk, interface: "eth0")
        #expect(try blank.toRouterPortConfig(index: 0, defaultZone: router.defaultZoneName).zones == ["Attic, upstairs"])
        let named = RouterPortDraft(kind: .etherTalk, interface: "eth0", zones: "Lab, Den")
        #expect(try named.toRouterPortConfig(index: 0, defaultZone: router.defaultZoneName).zones == ["Lab", "Den"])
    }

    @Test("An edited port is saved to itself when the list changed meanwhile")
    func editedPort() async throws {
        try await keepingSettings {
            let router = AppleTalkRouterService()
            router.ports = [
                RouterPortDraft(kind: .etherTalk, interface: "eth0"), RouterPortDraft(kind: .etherTalk, interface: "eth1"),
            ]
            router.openEditPortModal(at: 1)
            router.ports.removeFirst()
            router.portModalDraft.rangeStart = "700"
            router.portModalDraft.rangeEnd = "701"
            #expect(router.savePortModal())
            #expect(router.ports.map(\.interface) == ["eth1"])
            #expect(router.ports.first?.rangeStart == "700")
        }
    }

    @Test("A second tunnel to one remote router is refused, and editing a tunnel keeps it")
    func sameTunnelTwice() throws {
        let service = AppleTalkRouterService()
        service.ports = []
        service.addAURPTunnel(peer: "gw.example.org", localPort: "3870")
        #expect(service.errorMessage.isEmpty && service.ports.count == 1)
        service.addAURPTunnel(peer: "GW.example.org", localPort: "3871")
        #expect(service.errorMessage.contains("already a tunnel"))
        #expect(service.ports.map(\.localPort) == ["3870"])
    }

    @Test("A local AURP port that is not valid is refused, and none means the default", arguments: [
        ("", 387), (" 3870 ", 3870), ("0", nil), ("70000", nil), ("abc", nil),
    ] as [(String, UInt16?)])
    func aurpLocalPort(text: String, expected: UInt16?) {
        #expect(RouterPortDraft.aurpLocalPort(text) == expected)
    }
}
