// PeerDiscoveryTests.swift
// AfterTalkGUITests
//
// The file servers and printers in the Chooser, also those of connected peers (docs/P2P_PROTOCOL.md §7.2).

import AFPSession
import AfterTalkChat
import AppleTalkCore
import Foundation
import PAPProtocol
import Testing
@testable import AfterTalkGUI
@testable import AppleTalkP2P

@MainActor
@Suite("Peers in the Chooser", .serialized, .timeLimit(.minutes(1)))
struct PeerDiscoveryTests {
    private func manager(_ id: NodeIdentity, _ hub: InMemorySignalingHub, _ net: InMemoryPeerNetwork) async -> P2PManager {
        P2PManager(
            identity: id, trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(displayName: "Peer", zoneName: "Peer", visibility: .unlisted, powDifficulty: 1),
            signaling: await hub.makeClient(), inMemoryPeerNetwork: net, enableSTUN: false
        )
    }

    private func poll(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out: \(what)")
    }

    @Test("The Chooser lists only printers that it can print to, on every interface")
    func printableOnly() {
        let browser = NBPBrowseService()
        for (socket, type) in zip(UInt8(130)..., ["LaserWriter", "ImageWriter", "LQ", "DeskWriter", "ColorStyleWriter2400", "ColorShare"]) {
            let printer = AfterTalkGUI.DiscoveredServer(
                object: type, type: type, zone: "*", network: 1, node: 2, socket: socket, interface: "en0"
            )
            browser.entriesByInterface["en0", default: [:]][printer.id] = printer
        }
        browser.recomputePublished()
        #expect(browser.laserWriters.map(\.object) == ["ColorStyleWriter2400", "DeskWriter", "ImageWriter", "LaserWriter", "LQ"])
        PrinterDrivers.$registered.withValue(PrinterDrivers.registered + [OtherDriver()]) {
            browser.recomputePublished()
        }
        #expect(browser.laserWriters.count == 6)
        #expect(browser.laserWriters.contains { $0.type == "ColorShare" }, "A new driver adds its printers")
        #expect(browser.allEntries.count == 6, "The Network Map shows them all")
    }

    @Test("A connected peer's server, printer and chat room are listed, whatever zone is selected, and go away with the peer")
    func listsServerOfPeer() async throws {
        let hub = InMemorySignalingHub()
        let net = InMemoryPeerNetwork()
        let (aliceID, bobID) = (try NodeIdentity(), try NodeIdentity())
        let alice = await manager(aliceID, hub, net)
        let bob = await manager(bobID, hub, net)
        await alice.start()
        await bob.start()
        PeerAppleTalkNode.owner = { alice.peerID(at: $0) }
        PeerAppleTalkNode.host = try await alice.startAppleTalkNode()
        defer {
            PeerAppleTalkNode.host = nil
            PeerAppleTalkNode.owner = nil
        }
        let server = try await bob.startAppleTalkNode().openSocket(P2PManager.afpSocket)
        try server.registerNBPName(object: "Bob's Mac", type: "AFPServer", zone: "*")
        let printer = try await bob.startAppleTalkNode().openSocket()
        try printer.registerNBPName(object: "Bob's Printer", type: "LaserWriter", zone: "*")
        try printer.registerNBPName(object: "Bob's Room", type: GlobalTalkChat.nbpType, zone: "*")
        try printer.registerNBPName(object: "Bob's Mac", type: "Workstation", zone: "*")
        try printer.registerNBPName(object: "Bob's StyleWriter", type: "ColorStyleWriter2400", zone: "*")

        let browser = NBPBrowseService()
        browser.selectedZone = "Far Away"
        browser.start(interfaces: [PeerAppleTalkNode.interface], accessMode: .direct, helperWorking: false)
        #expect(browser.isBrowsing(PeerAppleTalkNode.interface))

        // The peer connects while the Chooser is already open.
        _ = try await alice.sendTrustRequest(peerReference: bobID.peerCode, note: "")
        try await poll("Bob gets the request") { await bob.snapshot().pendingRequestCount == 1 }
        _ = try await bob.approveRequest(
            peerID: aliceID.peerID, permissions: PeerPermissions(allowAppleShare: true, allowPrinting: true), shareOverrides: [:]
        )
        try await poll("the link is up") { await alice.snapshot().connectionStates[bobID.peerID]?.isConnected == true }
        browser.lookUpPeersAgain()
        try await poll("the server, the printers and the room are listed") {
            !browser.afpServers.isEmpty && browser.laserWriters.count == 2 && !browser.chatRooms.isEmpty
        }
        #expect(browser.afpServers.map(\.object) == ["Bob's Mac"])
        #expect(browser.afpServers.map(\.zone) == ["*"])
        #expect(browser.laserWriters.map(\.object) == ["Bob's Printer", "Bob's StyleWriter"])
        #expect(browser.chatRooms.map(\.object) == ["Bob's Room"])
        // Neither the Chooser nor the Network Map uses a Workstation.
        #expect(browser.allEntries.map(\.type).sorted() == ["AFPServer", "ColorStyleWriter2400", GlobalTalkChat.nbpType, "LaserWriter"])
        #expect(browser.afpServers.first?.interface == PeerAppleTalkNode.interface(ofPeer: bobID.peerID))
        #expect(browser.afpServers.first?.network == bobID.defaultVirtualNetwork)

        // Bob may do nothing here, so its answers only reach a dynamic socket. Printing prefers a static one.
        let printing = try PeerAppleTalkNode.openSocket(preferring: 0x25)
        #expect(AppleTalkNode.dynamicSockets.contains(printing.number))
        printing.closeNow()

        // A connection opened for Bob sends to nobody else.
        let bobsAddress = AppleTalkAddress(network: bobID.defaultVirtualNetwork, node: bobID.defaultVirtualNode, socket: 250)
        for (peer, reaches) in [(bobID.peerID, true), ("e4e", false)] {
            let opened = try AppleTalkDatagramOpener.make(
                transport: AppleTalkDatagramOpener.resolveTransport(interface: PeerAppleTalkNode.interface(ofPeer: peer)),
                replySocket: 0x90
            ).io
            do {
                try await opened.sendDDP(
                    destination: bobsAddress, sourceSocket: 0x90, protocolType: DDPConstants.protocolAEP, payload: Data([1])
                )
                #expect(reaches)
            } catch PeerAppleTalkError.notConnected {
                #expect(!reaches)
            }
            await opened.close()
        }

        await bob.stop()
        browser.lookUpPeersAgain()
        try await Task.sleep(for: .milliseconds(400))
        #expect(browser.afpServers.isEmpty)
        #expect(browser.laserWriters.isEmpty)
        #expect(browser.chatRooms.isEmpty)
        browser.stop()
        await alice.stop()
    }

    @Test("The links to peers never go through the helper and have a readable name")
    func interfaceName() {
        #expect(!AppState(isInteractiveMockMode: true).shouldUseHelper(forInterface: PeerAppleTalkNode.interface))
        #expect(NetworkInterfaceDisplay.label(for: PeerAppleTalkNode.interface) == "Peers")
        #expect(NetworkInterfaceDisplay.shortLabel(for: PeerAppleTalkNode.interface) == "Peers")
    }

    @Test("A saved peer server belongs to one peer, whoever has its address, and is not used over a network interface")
    func savedServer() throws {
        let app = AppState(isInteractiveMockMode: true)
        let address = AppleTalkAddress(network: 19606, node: 235, socket: 250)
        func matches(_ interface: String, _ saved: SavedServer) -> Bool {
            app.matchesSavedServer(saved, selection: ServerSelection(
                name: "Bob's Mac", transport: .etherTalk(interface: interface, address: address)
            ))
        }
        func saved(on interface: String?) -> SavedServer {
            SavedServer(
                name: "Bob's Mac", transportType: "ethertalk", host: "19606.235.250", port: 0,
                interface: interface, isGuest: false, username: "bob", lastVolume: ""
            )
        }
        let (bob, eve) = (PeerAppleTalkNode.interface(ofPeer: "B0B"), PeerAppleTalkNode.interface(ofPeer: "e4e"))
        #expect(NetworkInterfaceDisplay.shortLabel(for: bob) == "Peers")
        #expect(matches(bob, saved(on: bob)))
        #expect(!matches(eve, saved(on: bob)))
        #expect(!matches(eve, saved(on: nil)))

        // While Bob's server is listed, its own row replaces the saved one, and can be used to forget it.
        func listed(on interface: String) -> AfterTalkGUI.DiscoveredServer {
            .init(
                object: "Bob's Mac", type: "AFPServer", zone: "*", network: 19606, node: 235, socket: 250,
                interface: interface
            )
        }
        let sameName = SavedServer(
            name: "Bob's Mac", transportType: "ethertalk", host: "19606.236.250", port: 0,
            interface: bob, isGuest: true, username: "", lastVolume: ""
        )
        app.savedServerStore.seedDemo([sameName, saved(on: bob)])
        #expect(app.chooserServers.savedServer(for: listed(on: bob))?.username == "bob")
        #expect(app.chooserServers.savedServer(for: listed(on: eve)) == nil)

        app.connectSavedServer(saved(on: bob))
        guard case .etherTalk(let interface, let found)? = app.login.server?.transport else {
            Issue.record("No login window for the server")
            return
        }
        #expect(interface == bob)
        #expect(found == address)
    }

    #if os(macOS)
    @Test("Only volumes that the mount program can reach are offered to the Finder")
    func finderMounts() {
        let service = FSKitMountService()
        service.extensionStatus = .enabled
        let address = AppleTalkAddress(network: 19606, node: 235, socket: 250)
        #expect(service.canMount(.etherTalk(interface: "en0", address: address)))
        #expect(!service.canMount(.etherTalk(interface: PeerAppleTalkNode.interface, address: address)))
    }
    #endif
}

/// A driver for one more kind of printer.
private struct OtherDriver: PrinterDriver {
    let printers: [ClassicPrinterType] = []
    func supports(nbpType: String) -> Bool { nbpType == "ColorShare" }
    func makeJob(from file: URL, for printer: ClassicPrinterType, color: Bool) async throws -> Data { Data() }
    func status(of printer: AppleTalkAddress, over link: PrinterLink) async throws -> PrinterStatus { .init(text: "") }
    func send(
        _ job: Data, to printer: AppleTalkAddress, over link: PrinterLink,
        status: (@Sendable (String) -> Void)?, progress: (@Sendable (Int, Int) -> Void)?
    ) async throws {}
}
