// PeerServicesTests.swift
// AfterTalkDaemonTests
//
// What a daemon offers to peers: the folders and printers that its owner opened to them, and nothing else
// (docs/P2P_PROTOCOL.md §7.2).

#if !os(WASI)

import AFPProtocol
import AFPServer
import AFPSession
import AppleTalkCore
import Foundation
import PAPProtocol
import TestSupport
import Testing
@testable import AfterTalkDaemon
@testable import AppleTalkP2P

@Suite("What a daemon offers to peers", .serialized, .timeLimit(.minutes(1)))
struct PeerServicesTests {
    /// A daemon and a peer that it trusts, without a network.
    private struct Pair {
        let peer: P2PManager
        let peerID: String
        let daemonPeers: P2PManager
        let supervisor: DaemonSupervisor
        let folder: URL
        let hub: LoopbackUDPL2Hub

        init() async throws {
            let signaling = InMemorySignalingHub()
            let net = InMemoryPeerNetwork()
            func manager(_ id: NodeIdentity, _ name: String) async -> P2PManager {
                P2PManager(
                    identity: id, trustStore: TrustStore(storageURL: nil),
                    config: P2PNodeConfig(displayName: name, zoneName: name, visibility: .unlisted, powDifficulty: 1),
                    signaling: await signaling.makeClient(), inMemoryPeerNetwork: net, enableSTUN: false
                )
            }
            let (peerIdentity, daemonIdentity) = (try NodeIdentity(), try NodeIdentity())
            peerID = peerIdentity.peerID
            peer = await manager(peerIdentity, "Peer")
            daemonPeers = await manager(daemonIdentity, "Daemon")
            supervisor = DaemonSupervisor(config: DaemonConfig(hostName: "Pi"), p2pManager: daemonPeers)
            folder = try makeTempDir("peer-services")
            hub = try LoopbackUDPL2Hub()
            try Data("hello".utf8).write(to: folder.appendingPathComponent("File"))
        }

        func start(_ kind: String, printTransport: DaemonValue? = nil, zone: String = "*") async throws {
            let config: [String: DaemonValue] = switch kind {
            case "afp_server": [
                "server_name": .string("Files"), "enable_appletalk": .bool(false), "enable_tcp": .bool(true),
                "tcp_host": .string("127.0.0.1"), "tcp_port": .int(0), "enable_bonjour": .bool(false),
                "enable_slp": .bool(false), "allow_guest": .bool(true),
                "volumes": .array([
                    .object([
                        "local_path": .string(folder.path), "name": .string("Friends"), "p2p_audience": .string("trusted_ro"),
                    ]),
                    .object(["local_path": .string(folder.path), "name": .string("Mine")]),
                ]),
            ]
            case "print_server": [
                "printer_name": .string("Paper"), "zone": .string(zone), "output_dir": .string(folder.path), "enable_lpr": .bool(false),
                "printer_types": .array([.string("imageWriterII"), .string("styleWriter")]),
                "transport": printTransport
                    ?? .object(["type": .string("ethertalk"), "interface": .string("udp://127.0.0.1:\(hub.port)")]),
            ]
            default: [:]
            }
            _ = try await supervisor.startService(kind: kind, config: config, serviceID: kind)
        }

        /// The peer connects, and the daemon's owner lets it do what `permissions` say.
        func connect(_ permissions: PeerPermissions) async throws {
            await peer.start()
            try await peer.startAppleTalkNode()
            _ = try await peer.sendTrustRequest(peerReference: daemonPeers.identity.peerCode, note: "")
            try await PeerServicesTests.poll("the request arrives") { await daemonPeers.snapshot().pendingRequestCount == 1 }
            _ = try await daemonPeers.approveRequest(peerID: peerID, permissions: permissions, shareOverrides: [:])
            try await PeerServicesTests.poll("both links are up") {
                let states = (await peer.snapshot().connectionStates, await daemonPeers.snapshot().connectionStates)
                return states.0[daemonPeers.identity.peerID]?.isConnected == true && states.1[peerID]?.isConnected == true
            }
        }

        /// What the peer finds with a lookup for all types, by type.
        func lookUp() async throws -> [String: AppleTalkAddress] {
            let socket = try await peer.startAppleTalkNode().openSocket()
            let found = Task { () -> [String: AppleTalkAddress] in
                var found: [String: AppleTalkAddress] = [:]
                while let datagram = try? await socket.readDDP() {
                    for tuple in NBPParser.parseLookupReply(datagram.payload) {
                        found[tuple.type] = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                    }
                }
                return found
            }
            try await socket.sendDDP(
                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                sourceSocket: socket.number, protocolType: DDPConstants.protocolNBP,
                payload: NBPBuilder.lookupPacket(object: "=", type: "=", zone: "*", id: 7, address: socket.boundAddress)
            )
            try await Task.sleep(for: .milliseconds(300))
            socket.closeNow()
            return await found.value
        }

        /// The volumes that the peer sees as a guest.
        func volumes(at server: AppleTalkAddress) async throws -> [String] {
            let socket = try await peer.startAppleTalkNode().openSocket()
            let client = AFPClient(transport: AppleTalkTransport(
                interface: PeerAppleTalkNode.interface, serverSLS: server, sourceSocket: 0, localNode: 0,
                ioFactory: { socket }
            ))
            try await client.connect()
            try await client.loginGuest()
            let names = try await client.getVolumes().map(\.name)
            await client.disconnect()
            return names
        }

        func jobCount() async throws -> Int {
            let answer = try await supervisor.serviceAction(serviceID: "print_server", action: "list_jobs", params: [:])
            return answer.objectValue?["jobs"]?.arrayValue?.count ?? -1
        }

        func stop() async {
            await supervisor.shutdown()
            await peer.stop()
            hub.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    fileprivate static func poll(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Timed out: \(what)")
    }

    @Test("A peer opens the folders meant for peers and prints, in whatever order the services start", arguments: [
        ["afp_server", "print_server", "p2p"], ["p2p", "print_server", "afp_server"],
    ])
    func peerUsesServices(order: [String]) async throws {
        let pair = try await Pair()
        for kind in order { try await pair.start(kind) }
        try await pair.connect(PeerPermissions(allowAppleShare: true, allowPrinting: true))

        var found: [String: AppleTalkAddress] = [:]
        try await Self.poll("the peer finds the server and the printers") {
            found = try await pair.lookUp()
            return found["AFPServer"] != nil && found["ImageWriter"] != nil && found["ColorStyleWriter2400"] != nil
        }
        let server = try #require(found["AFPServer"])
        #expect(try await pair.volumes(at: server) == ["Friends"], "Mine has no p2p_audience")

        let printer = try #require(found["ImageWriter"])
        let socket = try await pair.peer.startAppleTalkNode().openSocket()
        let client = PAPClient(io: socket, localSocket: socket.number)
        try await client.sendJob(Data("Hello from a peer\r\n".utf8), to: printer)
        try await Self.poll("the job arrives") { try await pair.jobCount() == 1 }

        // Both end with their services, not with the peers' one.
        _ = try await pair.supervisor.stopService(serviceID: "print_server")
        #expect(try await pair.lookUp().keys.sorted() == ["AFPServer"])
        _ = try await pair.supervisor.stopService(serviceID: "afp_server")
        #expect(try await pair.lookUp().isEmpty)
        await pair.stop()
    }

    @Test("A peer without the Printing permission neither finds nor reaches a printer, and without AppleShare no server")
    func permissions() async throws {
        let pair = try await Pair()
        for kind in ["p2p", "afp_server", "print_server"] { try await pair.start(kind) }
        try await pair.connect(PeerPermissions(allowAppleShare: true, allowPrinting: true))
        var found: [String: AppleTalkAddress] = [:]
        try await Self.poll("the peer finds everything") {
            found = try await pair.lookUp()
            return found["AFPServer"] != nil && found["ColorStyleWriter2400"] != nil
        }

        // The peer opens a connection to the printer (PAP OpenConn, Inside AppleTalk, 2nd Ed., Ch. 10
        // Fig. 10-4), which gets a socket of its own.
        let node = try await pair.daemonPeers.startAppleTalkNode()
        let socketsBefore = node.boundSockets
        let client = try await pair.peer.startAppleTalkNode().openSocket()
        try await client.sendDDP(
            destination: try #require(found["ImageWriter"]), sourceSocket: client.number,
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x60, 1, 0, 1, 77, 1, 0, 0, client.number, 8, 0, 0])
        )
        try await Self.poll("the printer opens a socket") { node.boundSockets.count > socketsBefore.count }
        let jobSocket = try #require(node.boundSockets.first { !socketsBefore.contains($0) })
        #expect(await !pair.daemonPeers.datagramService.isClosedToPeer(pair.peerID, socket: jobSocket))

        await pair.daemonPeers.updatePeerPermissions(peerID: pair.peerID) { $0.allowPrinting = false }
        #expect(await pair.daemonPeers.datagramService.isClosedToPeer(pair.peerID, socket: jobSocket), "the open job ends too")
        #expect(try await pair.lookUp().keys.sorted() == ["AFPServer"])
        // The peer still knows the addresses. PAP and ADSP (StyleWriter) alike get no answer.
        for type in ["ImageWriter", "ColorStyleWriter2400"] {
            let address = try #require(found[type])
            #expect(await pair.daemonPeers.datagramService.isClosedToPeer(pair.peerID, socket: address.socket))
        }
        let server = try #require(found["AFPServer"])
        #expect(await !pair.daemonPeers.datagramService.isClosedToPeer(pair.peerID, socket: server.socket))

        await pair.daemonPeers.updatePeerPermissions(peerID: pair.peerID) { $0.allowAppleShare = false }
        #expect(try await pair.lookUp().isEmpty)
        await pair.stop()
    }

    @Test("Printers for peers only need no local AppleTalk network")
    func printersForPeersOnly() async throws {
        let pair = try await Pair()
        let peersOnly = DaemonValue.object(["type": .string("p2p")])
        await #expect(throws: DaemonError.self, "32 characters are the longest name") {
            try await pair.start("print_server", printTransport: peersOnly, zone: String(repeating: "z", count: 33))
        }
        try await pair.start("print_server", printTransport: peersOnly)
        try await pair.start("p2p")
        try await pair.connect(PeerPermissions(allowAppleShare: false, allowPrinting: true))
        try await Self.poll("the peer finds the printer") { try await pair.lookUp()["ImageWriter"] != nil }
        let status = try await pair.supervisor.serviceStatus(serviceID: "print_server").objectValue?["config"]?.objectValue
        #expect(status?["pap_enabled"] == .bool(true))
        #expect(status?["peers_only"] == .bool(true))
        #expect(status?["bound_printers"] == .array([]))
        await pair.stop()
    }

    @Test("A file server that stops with a warning is no longer offered to peers")
    func gracefulStop() async throws {
        let pair = try await Pair()
        for kind in ["p2p", "afp_server"] { try await pair.start(kind) }
        try await pair.connect(PeerPermissions(allowAppleShare: true, allowPrinting: false))
        try await Self.poll("the peer finds the server") { try await pair.lookUp()["AFPServer"] != nil }
        _ = try await pair.supervisor.stopService(serviceID: "afp_server", graceSeconds: 1, message: "Bye")
        #expect(await pair.daemonPeers.attachedAFPServer == nil)
        #expect(try await pair.lookUp().isEmpty)
        await pair.stop()
    }

    @Test("What is set for a single peer on a folder moves with the folder's new name and ends with the folder")
    func renamedFolder() async throws {
        let pair = try await Pair()
        for kind in ["p2p", "afp_server"] { try await pair.start(kind) }
        try await pair.connect(PeerPermissions(allowAppleShare: true, allowPrinting: false))
        var found: [String: AppleTalkAddress] = [:]
        try await Self.poll("the peer finds the server") {
            found = try await pair.lookUp()
            return found["AFPServer"] != nil
        }
        let server = try #require(found["AFPServer"])
        func levels() -> [String: AFPShareAccessLevel]? {
            pair.daemonPeers.trustStore.trustedPeers.first { $0.peerID == pair.peerID }?.shareOverrides
        }
        func act(_ action: String, _ params: [String: DaemonValue]) async throws {
            _ = try await pair.supervisor.serviceAction(serviceID: "afp_server", action: action, params: params)
        }

        await pair.daemonPeers.setShareOverride(peerID: pair.peerID, shareName: "Friends", level: .hidden)
        #expect(try await pair.volumes(at: server).isEmpty)
        // Taking another folder's name would mix up what is set for both.
        await #expect(throws: DaemonError.self) {
            try await act("update_volume", ["name": .string("Friends"), "new_name": .string("mine")])
        }
        #expect(levels() == ["Friends": .hidden])

        try await act("update_volume", ["name": .string("Friends"), "new_name": .string("Family")])
        #expect(try await pair.volumes(at: server).isEmpty)
        // The service starts again with the folder's old name, so that name keeps its level too.
        #expect(levels() == ["Friends": .hidden, "Family": .hidden])
        await #expect(throws: DaemonError.self) {
            try await act("update_volume", ["name": .string("Mine"), "new_name": .string("Friends")])
        }
        try await act("update_volume", ["name": .string("Family"), "read_only": .bool(true)])
        #expect(levels() == ["Friends": .hidden, "Family": .hidden])

        try await act("remove_volume", ["name": .string("Family")])
        #expect(levels() == ["Friends": .hidden])
        // Another folder must not get what is set for that name. The same folder may come back.
        let folder = pair.folder.path
        await #expect(throws: DaemonError.self) {
            try await act("add_volume", ["local_path": .string(folder + "/.."), "name": .string("friends")])
        }
        try await act("add_volume", ["local_path": .string(folder), "name": .string("Friends")])
        try await act("remove_volume", ["name": .string("Friends")])
        #expect(levels() == ["Friends": .hidden])
        // That is also so for a folder that was added to a running server.
        try await act("add_volume", ["local_path": .string(folder), "name": .string("Later")])
        #expect(await !pair.supervisor.peers.takesName(AFPSharedVolumeConfig(name: "Later", path: folder)))
        #expect(await pair.supervisor.peers.takesName(AFPSharedVolumeConfig(name: "later", path: "/other")))
        _ = try await pair.supervisor.restartService(serviceID: "afp_server")
        #expect(await pair.daemonPeers.attachedAFPServer?.activeVolumes().contains { $0.name == "Friends" } == true)
        #expect(levels() == ["Friends": .hidden])

        // This service is not in the settings, so its names are free when it is stopped.
        #expect(await pair.supervisor.peers.takesName(AFPSharedVolumeConfig(name: "Friends", path: "/other")))
        _ = try await pair.supervisor.stopService(serviceID: "afp_server")
        #expect(await !pair.supervisor.peers.takesName(AFPSharedVolumeConfig(name: "Friends", path: "/other")))
        // Its level stays for the same folder, but ends when another one takes the name.
        await pair.supervisor.peers.claimName(for: AFPSharedVolumeConfig(name: "Friends", path: folder), volumeID: 9, of: "gone")
        #expect(levels() == ["Friends": .hidden])
        // Also one that had the name only in the settings of a disabled service.
        let other = AFPSharedVolumeConfig(name: "Friends", path: "/other")
        for volumes in [[AFPSharedVolumeConfig(name: "Friends", path: folder)], [other], []] {
            await pair.supervisor.peers.forget("afp_server", keeping: volumes)
        }
        await pair.supervisor.peers.claimName(for: other, volumeID: 9, of: "gone")
        #expect(levels() == [:])
        await pair.stop()
    }

    @Test("A slow refresh of the peers' access does not undo a later one")
    func accessRefreshOrder() async {
        let registry = LiveVolumeMetaRegistry()
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let (began, begin) = AsyncStream.makeStream(of: Void.self)
        let slow = Task {
            await registry.refresh {
                begin.finish()
                for await _ in gate {}
                return [1: (name: "Folder", defaultAudience: .trustedReadWrite, isReadOnly: false)]
            }
        }
        for await _ in began {}
        await registry.refresh { [1: (name: "Folder", defaultAudience: .localLANOnly, isReadOnly: false)] }
        open.finish()
        await slow.value
        #expect(registry.lookup(volumeID: 1)?.defaultAudience == .localLANOnly)
    }
}

#endif
