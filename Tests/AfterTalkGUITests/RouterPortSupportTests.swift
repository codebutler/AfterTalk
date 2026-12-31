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
}
