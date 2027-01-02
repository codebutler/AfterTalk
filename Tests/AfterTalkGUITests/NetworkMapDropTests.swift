// NetworkMapDropTests.swift
// AfterTalkGUITests

import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import Testing
@testable import AfterTalkGUI

/// To which server files go that are dropped on a computer in the Network Map.
@MainActor
@Suite("Files dropped on the Network Map")
struct NetworkMapDropTests {
    private let app = AppState(isInteractiveMockMode: true)
    private let address = AppleTalkAddress(network: 100, node: 7, socket: 250)

    private func node(
        _ title: String, network: UInt16? = 100, node: UInt8? = 7, interface: String? = "eth0", tcpHost: String? = nil
    ) -> NetworkMapNode {
        NetworkMapNode(
            id: title, kind: .localDevice, fabric: .etherTalk, icon: .macCompact, title: title, subtitle: "",
            appleTalkNetwork: network, appleTalkNode: node, interfaceName: interface, tcpHost: tcpHost
        )
    }

    private func openSession(on selection: ServerSelection) -> BrowserSession {
        let client = AFPClient(host: "127.0.0.1", port: 1)
        let session = BrowserSession(
            client: client, volumeID: 1, volumeName: "V", serverName: selection.name, ownsVolume: false
        )
        app.clientContexts[ObjectIdentifier(client)] = ClientConnectionContext(
            selection: selection, username: "", password: "", isGuest: true, savePassword: false
        )
        app.browserSessions.append(session)
        return session
    }

    @Test("Of two computers with the same name, only the one with the address of the volume gets them")
    func sameName() {
        let session = openSession(
            on: ServerSelection(name: "Mac", transport: .appleTalk(EtherTalkLink(interface: "eth0"), address))
        )
        #expect(app.matchingOpenAFPSessions(for: node("Mac")).map(\.id) == [session.id])
        #expect(app.matchingOpenAFPSessions(for: node("Renamed")).map(\.id) == [session.id])
        #expect(app.matchingOpenAFPSessions(for: node("Mac", node: 8)).isEmpty)
        #expect(app.matchingOpenAFPSessions(for: node("Mac", interface: "eth1")).isEmpty)
        // Its address on AppleTalk is not known, so the name has to do.
        #expect(app.matchingOpenAFPSessions(for: node("mac", network: nil, node: nil)).map(\.id) == [session.id])
    }

    @Test("A TCP address is compared with a TCP address only")
    func tcp() {
        _ = openSession(on: ServerSelection(name: "Mac", transport: .tcp(host: "10.0.0.7", port: 548)))
        #expect(app.matchingOpenAFPSessions(for: node("Other", tcpHost: "10.0.0.7")).count == 1)
        #expect(app.matchingOpenAFPSessions(for: node("Mac", tcpHost: "10.0.0.8")).isEmpty)
        #expect(app.matchingOpenAFPSessions(for: node("Mac")).count == 1)
    }

    @Test("Files wait for the server they were dropped on, and are dropped by a login to another")
    func pending() throws {
        let mac = ServerSelection(name: "Mac", transport: .tcp(host: "10.0.0.7", port: 548))
        let twin = ServerSelection(name: "Mac", transport: .tcp(host: "10.0.0.8", port: 548))
        let found = ServerSelection(name: "Mac", transport: mac.transport, bonjourName: "Mac")

        let drop = NetworkMapPendingAFPDrop(externalURLs: [], inAppPayload: nil)
        let waiting = try #require(drop.following(loginTo: mac))
        #expect(waiting.selection?.transport == mac.transport)
        #expect(waiting.following(loginTo: mac) != nil)
        #expect(waiting.following(loginTo: twin) == nil)

        // While the address of a server is looked up, the user can log in somewhere else.
        let resolving = NetworkMapPendingAFPDrop(externalURLs: [], inAppPayload: nil, awaitedBonjourName: "Mac")
        #expect(resolving.following(loginTo: twin) == nil)
        #expect(resolving.following(loginTo: found) != nil)
    }

    @Test("The search leaves a tunnel to AppleTalk Tools while their window is open")
    func toolsTunnel() {
        app.resolverService.selectNetwork(of: "aurp://Router.example:387?localPort=3870")
        app.followToolsTunnel()
        #expect(app.toolsTunnel == nil)
        app.showAppleTalkTools = true
        app.followToolsTunnel()
        #expect(app.toolsTunnel == AURPTunnelID(host: "router.example", localPort: 3870))
        app.resolverService.aurpPeerHost = "router.example:388"
        app.followToolsTunnel()
        #expect(app.toolsTunnel == AURPTunnelID(host: "router.example", localPort: 3870))
        app.resolverService.selectNetwork(of: "eth0")
        app.followToolsTunnel()
        #expect(app.toolsTunnel == nil)
    }
}
