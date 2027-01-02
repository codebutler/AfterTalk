// NetworkMapGroupingTests.swift
// AfterTalkClientTests

import Testing
@testable import AfterTalkClient

@Suite("Tunnels and routers on the Network Map")
struct NetworkMapGroupingTests {
    private let tunnelGroup = NetworkMapSnapshot.tunnelGroupNodeID
    private let port = NetworkMapPortInput(id: "port:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0")

    private func server(
        _ name: String, zone: String, network: UInt16, node: UInt8 = 5, interface: String
    ) -> NetworkMapNBPEntityInput {
        NetworkMapNBPEntityInput(
            id: name, object: name, type: "AFPServer", zone: zone, network: network, node: node, socket: 250,
            interfaceName: interface, isAFP: true
        )
    }

    /// Tunnel `n` leads to network `100 + n`.
    private func tunnel(_ n: Int, zones: [String]) -> NetworkMapRouterGatewayInput {
        .init(
            id: "aurp-\(n)", label: "AURP host\(n)", isAURP: true, portID: "aurp:host\(n).example.org:387",
            networkRanges: [(UInt16(100 + n), UInt16(100 + n))], zones: zones
        )
    }

    private func router(zones: [String], interface: String = "en0") -> NetworkMapRouterGatewayInput {
        .init(
            id: "rtmp-1.254", label: "Router 1.254", isAURP: false, portID: "ethertalk:\(interface)",
            interfaceName: interface, nextHopAddress: "1.254", networkRanges: [(300, 310)], zones: zones
        )
    }

    private func children(of id: String, in map: NetworkMapSnapshot) -> [String] {
        map.nodes.filter { $0.parentID == id }.map(\.title)
    }

    private func expectTidy(_ map: NetworkMapSnapshot, sourceLocation: SourceLocation = #_sourceLocation) {
        for orientation in NetworkMapOrientation.allCases {
            let layout = NetworkMapLayoutEngine.layout(snapshot: map, orientation: orientation)
            let shown = map.nodes.filter { !map.isHidden($0.id) }.map(\.id)
            #expect(Set(layout.nodes.map(\.id)) == Set(shown), sourceLocation: sourceLocation)
            #expect(layout.nodes.count == shown.count, sourceLocation: sourceLocation)
            for (i, a) in layout.nodes.enumerated() {
                for b in layout.nodes.dropFirst(i + 1) {
                    #expect(!a.rect.overlaps(b.rect), "\(a.id) and \(b.id)", sourceLocation: sourceLocation)
                }
                if a.id != map.hub.id {
                    #expect(layout.wirePath(fromHubTo: a.id) != nil, "\(a.id)", sourceLocation: sourceLocation)
                }
            }
            for path in layout.edges.map(\.points) + Array(layout.pulsePathsByNodeID.values) {
                for (p, q) in zip(path, path.dropFirst()) {
                    #expect(abs(p.x - q.x) < 0.001 || abs(p.y - q.y) < 0.001, sourceLocation: sourceLocation)
                }
            }
        }
    }

    @Test("Two tunnels stay two branches, three are one closed item")
    func threeTunnels() throws {
        let two = NetworkMapSnapshot.build(from: .init(routerGateways: [tunnel(1, zones: ["A"]), tunnel(2, zones: ["B"])]))
        #expect(two.nodes.filter { $0.kind == .routerGateway }.count == 2)
        #expect(two.node(withID: tunnelGroup) == nil)
        #expect(two.nodes.allSatisfy { $0.isOpen == nil })

        let three = NetworkMapSnapshot.build(from: .init(
            nbpEntities: [
                server("One", zone: "A", network: 101, interface: "aurp:host1.example.org:387"),
                server("Two", zone: "a", network: 102, interface: "aurp:host2.example.org:387"),
            ],
            routerGateways: [tunnel(1, zones: ["A", "B"]), tunnel(2, zones: ["a"]), tunnel(3, zones: ["C"])]
        ))
        let group = try #require(three.node(withID: tunnelGroup))
        #expect(group.title == "AURP Tunnels")
        #expect(group.subtitle == "3 zones, 2 devices")
        #expect(group.isOpen == false)
        #expect(group.tunnelNames == ["AURP host1", "AURP host2", "AURP host3"])
        #expect(three.nodes.allSatisfy { $0.kind != .routerGateway })
        #expect(three.nodes.filter { !three.isHidden($0.id) }.map(\.id) == [three.hub.id, tunnelGroup])
        // The same zone behind two tunnels is one zone, whatever the case of its name.
        #expect(children(of: tunnelGroup, in: three).map { $0.lowercased() } == ["a", "b", "c"])
        #expect(children(of: "zone:\(tunnelGroup):a", in: three) == ["One", "Two"])
        #expect(three.deviceCount == 2)
        #expect(three.zoneCount == 3)
        expectTidy(three)
    }

    @Test("Opening the item shows the zones, and opening a zone its devices")
    func openState() throws {
        let zone = "zone:\(tunnelGroup):a"
        func map(_ open: [String: Bool]) -> NetworkMapSnapshot {
            NetworkMapSnapshot.build(from: .init(
                nbpEntities: [server("One", zone: "A", network: 101, interface: "aurp:host1.example.org:387")],
                routerGateways: [tunnel(1, zones: ["A"]), tunnel(2, zones: ["B"]), tunnel(3, zones: ["C"])],
                openNodes: open, tunnelGroupName: "GlobalTalk"
            ))
        }
        let device = "dev:router:aurp-1:101.5"
        let closed = map([zone: true])
        #expect(closed.node(withID: tunnelGroup)?.title == "GlobalTalk")
        #expect(closed.shownNodeID(for: device) == tunnelGroup)
        #expect(closed.ancestors(of: device) == [zone, tunnelGroup])

        let open = map([tunnelGroup: true])
        #expect(open.shownNodeID(for: device) == zone)
        #expect(open.node(withID: zone)?.subtitle == "1 device")
        // A zone without devices has nothing to open.
        #expect(open.node(withID: "zone:\(tunnelGroup):b")?.isOpen == nil)
        expectTidy(open)

        let all = map([tunnelGroup: true, zone: true])
        #expect(!all.isHidden(device))
        expectTidy(all)
    }

    @Test("A router is on the network it was found on, and open at first")
    func routerOnItsNetwork() throws {
        let local = server("Local", zone: "Home", network: 1, interface: "en0")
        let remote = server("Remote", zone: "Lab", network: 305, interface: "en0")
        let map = NetworkMapSnapshot.build(from: .init(
            localPorts: [port], nbpEntities: [local, remote], routerGateways: [router(zones: ["Lab"])]
        ))
        let gateway = try #require(map.node(withID: "router:rtmp-1.254"))
        #expect(gateway.parentID == port.id)
        #expect(gateway.isOpen == true)
        #expect(gateway.interfaceName == "en0")
        #expect(children(of: gateway.id, in: map) == ["Remote"])
        #expect(map.devices(below: port.id).map(\.title) == ["Local", "Remote"])
        expectTidy(map)
        let layout = NetworkMapLayoutEngine.layout(snapshot: map)
        #expect(layout.nodes.map(\.node.title) == ["AfterTalk", "EtherTalk", "Local", "Router 1.254", "Remote"])

        // A network with only a router on it is shown too.
        let alone = NetworkMapSnapshot.build(from: .init(localPorts: [port], routerGateways: [router(zones: ["Lab"])]))
        #expect(alone.node(withID: port.id)?.subtitle == "en0, 1 router")
        expectTidy(alone)

        // Without its port, a router stays at the computer.
        let noPort = NetworkMapSnapshot.build(from: .init(routerGateways: [router(zones: ["Lab"])]))
        #expect(noPort.node(withID: gateway.id)?.parentID == noPort.hub.id)
        #expect(noPort.node(withID: gateway.id)?.isOpen == nil)
        expectTidy(noPort)
    }

    @Test("Many zones behind one router are grouped by zone")
    func zonesBehindRouter() {
        func map(_ open: [String: Bool]) -> NetworkMapSnapshot {
            NetworkMapSnapshot.build(from: .init(
                localPorts: [port],
                nbpEntities: [
                    server("Remote", zone: "Lab", network: 305, interface: "en0"),
                    server("No Zone", zone: "*", network: 306, interface: "en0"),
                ],
                routerGateways: [router(zones: ["Lab", "Art", "Music"])], openNodes: open
            ))
        }
        let gateway = "router:rtmp-1.254"
        let zone = "zone:\(gateway):lab"
        #expect(children(of: gateway, in: map([:])) == ["Art", "Lab", "Music", "No Zone"])
        #expect(map([:]).shownNodeID(for: "dev:\(gateway):305.5") == zone)
        expectTidy(map([:]))
        expectTidy(map([zone: true]))
        #expect(map([gateway: false]).shownNodeID(for: "dev:\(gateway):305.5") == gateway)
        expectTidy(map([gateway: false]))
    }
}
