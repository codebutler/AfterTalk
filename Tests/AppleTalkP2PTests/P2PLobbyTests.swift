// P2PLobbyTests.swift
// AppleTalkP2PTests
//
// The chat Lobby on the links between peers.

#if !os(WASI)

@testable import AfterTalkChat
import Foundation
import HybridCrypto
import Synchronization
import TestSupport
import Testing
@testable import AppleTalkP2P

private func eventually(_ condition: () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// Nodes that reach each other in memory.
private struct Peers {
    let hub = InMemorySignalingHub()
    let network = InMemoryPeerNetwork()

    func node(
        _ name: String, trusting others: [NodeIdentity], as identity: NodeIdentity, visibility: PeerVisibility = .unlisted
    ) -> P2PManager {
        let store = TrustStore(storageURL: nil)
        for other in others {
            store.rememberKeys(other.keys.publicKeys)
            _ = store.recordIncomingRequest(
                peerID: other.peerID, displayName: "Peer", zoneName: "", note: "", inviteToken: nil,
                privacyPolicy: .directoryAndCodes
            )
            _ = store.approveIncoming(peerID: other.peerID, permissions: .defaultTrusted)
        }
        return P2PManager(
            identity: identity, trustStore: store,
            config: P2PNodeConfig(
                displayName: name, zoneName: name, visibility: visibility, powDifficulty: 4,
                autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)
            ),
            signaling: InMemorySignalingClient(hub: hub), inMemoryPeerNetwork: network, enableSTUN: false
        )
    }
}

@Suite("P2P: Lobby", .timeLimit(.minutes(2)))
struct P2PLobbyTests {
    private let person = LobbyPerson(name: "Ada")

    @Test("The list of the lines here fits into one message, whoever wrote them")
    func longestList() throws {
        let limits = LobbyMesh<UUID>.Limits()
        let stamps = (0..<(limits.lines + limits.waitingLines)).map {
            LobbyStamp(time: 1, run: LobbyRun(author: Data(repeating: 0xFF, count: 32), number: .max - UInt64($0)), number: .max)
        }
        let message = P2PControlMessage.lobby(.have(LobbyHoldings(floor: .zero, stamps: stamps)))
        let data = try message.encoded()
        #expect(data.count + SecureRecord.overhead <= WebRTCDataChannelTransport.maxMessageBytes)
        #expect(try JSONDecoder().decode(P2PControlMessage.self, from: data) == message)
    }

    @Test("Friends of friends are in one Lobby, and turning it off leaves it")
    func friendsOfFriends() async throws {
        let (peers, ids) = (Peers(), try (0..<3).map { _ in try NodeIdentity() })
        let nodes = [
            peers.node("Anna", trusting: [ids[1]], as: ids[0]),
            peers.node("Ben", trusting: [ids[0], ids[2]], as: ids[1]),
            peers.node("Cleo", trusting: [ids[1]], as: ids[2]),
        ]
        for node in nodes { await node.start() }
        await nodes[0].lobby.setPeople([person])
        try await nodes[0].lobby.post("Hello", as: person)
        #expect(await eventually { await nodes[2].lobby.lines.map(\.text) == ["Hello"] })
        #expect(await eventually { await nodes[2].lobby.nodes.map(\.name) == ["Anna"] })
        // Cleo sees Anna's Lobby ID, not the peer ID.
        let seen = await nodes[2].lobby.nodes.first?.id
        #expect(seen != nil && seen != ids[0].keys.publicKeys.id)

        await nodes[0].updateConfig { $0.displayName = "Anna's Mac" }
        #expect(await eventually { await nodes[2].lobby.nodes.map(\.name) == ["Anna's Mac"] })
        await nodes[0].updateConfig { $0.lobbyEnabled = false }
        #expect(await eventually { await nodes[2].lobby.nodes.isEmpty })
        #expect(await nodes[0].lobby.isOn == false)
        // Ben's node is what links the others.
        await nodes[1].updateConfig { $0.lobbyEnabled = false }
        try await nodes[2].lobby.post("Anyone?", as: person)
        await nodes[0].updateConfig { $0.lobbyEnabled = true }
        await nodes[1].updateConfig { $0.lobbyEnabled = true }
        #expect(await eventually { await nodes[0].lobby.lines.map(\.text) == ["Hello", "Anyone?"] })
        for node in nodes { await node.stop() }
    }

    @Test("A Public Guest takes no part")
    func guest() async throws {
        let (peers, host, guest) = (Peers(), try NodeIdentity(), try NodeIdentity())
        let hosting = peers.node("Host", trusting: [], as: host, visibility: .publicOpen)
        let visiting = peers.node("Guest", trusting: [], as: guest)
        // The Directory card is announced at the start, and the visitor has to be there to see it.
        await visiting.start()
        await hosting.start()
        #expect(await eventually { await !visiting.snapshot().directoryPeers.isEmpty })
        try await visiting.connectPublicGuest(peerID: host.peerID)
        #expect(await eventually { await visiting.snapshot().connectionStates[host.peerID]?.isConnected == true })
        #expect(await eventually { await hosting.snapshot().connectionStates[guest.peerID]?.isConnected == true })
        try await hosting.lobby.post("Only for friends", as: person)
        try await Task.sleep(for: .seconds(2))
        #expect(await visiting.lobby.lines.isEmpty)
        #expect(await hosting.lobby.peerCount == 0)
        #expect(await visiting.lobby.peerCount == 0)
        await visiting.stop()
        await hosting.stop()
    }

    /// Anna and Cleo, whom only Ben links. All are in the Lobby.
    private func strangers() async throws -> (nodes: [P2PManager], ids: [NodeIdentity]) {
        let (peers, ids) = (Peers(), try (0..<3).map { _ in try NodeIdentity() })
        let nodes = [
            peers.node("Anna", trusting: [ids[1]], as: ids[0]),
            peers.node("Ben", trusting: [ids[0], ids[2]], as: ids[1]),
            peers.node("Cleo", trusting: [ids[1]], as: ids[2]),
        ]
        for node in nodes {
            await node.start()
            await node.lobby.setPeople([person])
        }
        for node in nodes { #expect(await eventually { await node.lobby.nodes.count == 3 }) }
        return (nodes, ids)
    }

    @Test("Someone in the Lobby can be asked to link, and only the one who is asked learns who asks")
    func linkRequest() async throws {
        let (nodes, ids) = try await strangers()
        #expect(try await nodes[0].requestLink(toLobbyNodeNamed: "cleo", from: "Ada") == "Cleo")
        #expect(await eventually { await nodes[2].snapshot().incomingRequests.count == 1 })
        let request = try #require(await nodes[2].snapshot().incomingRequests.first)
        #expect(request.peerID == ids[0].peerID)
        #expect(request.displayName == "Anna")
        #expect(request.note == "Ada asked in the Lobby.")
        #expect(await nodes[1].snapshot().incomingRequests.isEmpty)
        #expect(await nodes[2].lobby.lines.isEmpty)
        #expect(await nodes[0].snapshot().trustedPeers.count == 1)

        try await nodes[2].approveRequest(peerID: ids[0].peerID, permissions: .defaultTrusted)
        #expect(await eventually { await nodes[0].snapshot().trustedPeers.contains { $0.peerID == ids[2].peerID } })
        #expect(await eventually { await nodes[0].snapshot().connectionStates[ids[2].peerID]?.isConnected == true })
        #expect(nodes[0].trustStore.activeInviteTokens.isEmpty)
        for node in nodes { await node.stop() }
    }

    @Test("A request is not shown twice, and not from someone who is blocked")
    func repeatedRequest() async throws {
        let (nodes, ids) = try await strangers()
        _ = try await nodes[0].requestLink(toLobbyNodeNamed: "Cleo")
        #expect(await eventually { await nodes[2].snapshot().incomingRequests.count == 1 })
        await nodes[2].blockPeer(peerID: ids[0].peerID)
        _ = try await nodes[0].requestLink(toLobbyNodeNamed: "Cleo")
        try await nodes[0].lobby.post("After that", as: person)
        #expect(await eventually { await !nodes[2].lobby.lines.isEmpty })
        #expect(await nodes[2].snapshot().incomingRequests.isEmpty)
        // Both requests carry the same token.
        #expect(nodes[0].trustStore.activeInviteTokens.count == 1)
        await #expect(throws: LobbyAddressError.notFound("Dora")) { try await nodes[0].requestLink(toLobbyNodeNamed: "Dora") }
        for node in nodes { await node.stop() }
    }

    @Test("A message to one person reaches only that computer, and an answer comes back")
    func messages() async throws {
        let (nodes, ids) = try await strangers()
        for node in nodes { await node.lobby.setPeople([.init(name: "Ben", computer: "Quadra 650"), person]) }
        #expect(await eventually { await nodes[0].lobby.nodes.allSatisfy { $0.people.count == 2 } })
        try await nodes[0].sendLobbyMessage("Psst", toNodeNamed: "cleo", as: "Anna")
        #expect(await eventually { await nodes[2].lobbyMail.messages.count == 1 })
        let message = try #require(await nodes[2].lobbyMail.messages.first)
        #expect((message.name, message.node, message.text, message.isOwn) == ("Anna", "Anna", "Psst", false))
        #expect(message.correspondent == LobbyAddress(node: ids[0].lobbyKeys.author))
        try await nodes[2].sendLobbyMessage("/me nods", toNodeNamed: message.correspondent.node.p2pHexString, as: "Cleo")
        #expect(await eventually { await nodes[0].lobbyMail.messages.map(\.text) == ["Psst", "nods"] })
        #expect(await nodes[0].lobbyMail.messages.map(\.isAction) == [false, true])
        #expect(await nodes[1].lobbyMail.messages.isEmpty)
        for node in nodes { #expect(await node.lobby.lines.isEmpty) }
        for node in nodes { await node.stop() }
    }

    @Test("A linked peer sees who is writing to it, and nobody else does")
    func typing() async throws {
        let (nodes, ids) = try await strangers()
        let (anna, ben) = (ids[0].lobbyKeys.author, ids[1].lobbyKeys.author)
        #expect(await eventually { nodes[1].trustStore.trustedPeers.contains { $0.lobbyID == anna } })
        #expect(await eventually { nodes[0].trustStore.trustedPeers.contains { $0.lobbyID == ben } })
        await nodes[0].sendLobbyTyping(true, toNode: ben)
        #expect(await eventually { await nodes[1].lobbyMail.typing == [anna] })
        try await nodes[0].sendLobbyMessage("Done", toNodeNamed: "Ben", as: "Anna")
        #expect(await eventually { await nodes[1].lobbyMail.typing.isEmpty })
        await nodes[0].sendLobbyTyping(true, toNode: ids[2].lobbyKeys.author)
        await nodes[0].sendLobbyTyping(true, toNode: ben)
        #expect(await eventually { await nodes[1].lobbyMail.typing == [anna] })
        await nodes[1].lobbyMail.setBlocked(true, anna, name: "Anna")
        await nodes[1].lobbyMail.setTyping(true, from: anna)
        #expect(await nodes[1].lobbyMail.typing.isEmpty)
        #expect(await nodes[2].lobbyMail.typing.isEmpty)
        for node in nodes { await node.stop() }
    }

    @Test("Who blocks a computer hears nothing from it, and the others still do")
    func blocking() async throws {
        let (nodes, _) = try await strangers()
        #expect(try await nodes[2].setLobbyBlocked(true, nodeNamed: "Anna") == "Anna")
        try await nodes[0].sendLobbyMessage("Cleo only", toNodeNamed: "Cleo", as: "Anna")
        _ = try await nodes[0].requestLink(toLobbyNodeNamed: "Cleo")
        try await nodes[0].lobby.post("Everybody", as: person)
        // So that Cleo has all of that when Ben's line comes.
        #expect(await eventually { await nodes[1].lobby.lines.count == 1 })
        try await nodes[1].lobby.post("After that", as: person)
        #expect(await eventually { await nodes[2].lobby.lines.map(\.text) == ["After that"] })
        #expect(await nodes[2].lobbyMail.messages.isEmpty)
        #expect(await nodes[2].snapshot().incomingRequests.isEmpty)
        #expect(await nodes[2].lobby.nodes.filter(\.isBlocked).map(\.name) == ["Anna"])

        _ = try await nodes[2].setLobbyBlocked(false, nodeNamed: "Anna")
        #expect(await nodes[2].lobby.lines.count == 2)
        // What came meanwhile stays hidden when the settings change, which reads it again.
        await nodes[2].updateConfig { $0.lobbyMessagesFromAnyone = false }
        await nodes[2].updateConfig { $0.lobbyMessagesFromAnyone = true }
        #expect(await nodes[2].lobbyMail.messages.isEmpty)
        #expect(await nodes[2].snapshot().incomingRequests.isEmpty)
        try await nodes[0].sendLobbyMessage("Hello again", toNodeNamed: "Cleo", as: "Anna")
        #expect(await eventually { await nodes[2].lobbyMail.messages.map(\.text) == ["Hello again"] })
        for node in nodes { await node.stop() }
    }

    @Test("What a blocked computer sent stays hidden after a restart")
    func hiddenAfterRestart() async throws {
        let folder = try makeTempDir("lobby-mail")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("mail.json")
        let storage = LobbyStorage(
            load: { try? Data(contentsOf: file) }, replace: { try $0(try? Data(contentsOf: file)).write(to: file) }
        )
        let (annaKeys, cleoKeys) = (try NodeIdentity().lobbyKeys, try NodeIdentity().lobbyKeys)
        let (from, to) = (annaKeys.author, cleoKeys.author)
        let (anna, cleo) = (LobbyService(keys: annaKeys, nodeName: "Anna"), LobbyService(keys: cleoKeys, nodeName: "Cleo"))
        let id = UUID()
        for (a, b) in [(anna, cleo), (cleo, anna)] {
            await a.start()
            await a.setPeople([person])
            await a.connect(id) { await b.receive($0, from: id) }
        }
        #expect(await eventually { await anna.nodes.count == 2 })
        let (sender, first) = (LobbyMail(anna), LobbyMail(cleo, storage: storage))
        await first.load()
        await first.setBlocked(true, from, name: "Anna")
        try await sender.send("While blocked", to: person, at: to, named: "Cleo", as: person)
        #expect(await eventually { await cleo.sealed.count == 1 })
        for sealed in await cleo.sealed { await first.receive(sealed) }
        await first.flush()

        // Here the Lobby is not open when the block ends.
        let second = LobbyMail(LobbyService(keys: cleoKeys, nodeName: "Cleo"), storage: storage)
        await second.load()
        await second.setBlocked(false, from, name: "Anna")
        let third = LobbyMail(cleo, storage: storage)
        await third.load()
        for sealed in await cleo.sealed { await third.receive(sealed) }
        #expect(await third.messages.isEmpty)
        #expect(await third.blocks.isEmpty)
        try await sender.send("After that", to: person, at: to, named: "Cleo", as: person)
        #expect(await eventually { await cleo.sealed.count == 2 })
        for sealed in await cleo.sealed { await third.receive(sealed) }
        #expect(await third.messages.map(\.text) == ["After that"])
        await #expect(throws: LobbyService.Problem.tooLong) {
            try await sender.send(String(repeating: "a", count: 501), to: person, at: to, named: "Cleo", as: person)
        }
        await anna.stop()
        await cleo.stop()
    }

    @Test("Someone who has left can still be written to and asked to link after a restart")
    func awayAfterRestart() async throws {
        let folder = try makeTempDir("lobby-away")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (identity, cleoKeys) = (try NodeIdentity(), try NodeIdentity().lobbyKeys)
        func anna() -> P2PManager {
            P2PManager(identity: identity, trustStore: TrustStore(storageURL: folder.appendingPathComponent("peers.json")),
                       config: P2PNodeConfig(displayName: "Anna", visibility: .unlisted, powDifficulty: 0),
                       signaling: InMemorySignalingClient(hub: InMemorySignalingHub()), enableSTUN: false)
        }
        let (first, cleo) = (anna(), LobbyService(keys: cleoKeys, nodeName: "Cleo"))
        func link(_ node: LobbyService) async {
            let id = UUID()
            await node.connect(id) { await cleo.receive($0, from: id) }
            await cleo.connect(id) { await node.receive($0, from: id) }
        }
        await first.start()
        await cleo.start()
        // Cleo says nothing, so nothing in the history is Cleo's.
        await cleo.setPeople([person])
        await link(first.lobby)
        #expect(await eventually { await first.lobby.nodes.count == 1 })
        try await first.sendLobbyMessage("Hello", toNodeNamed: "Cleo", as: "Anna")
        await first.stop()

        let second = anna()
        await second.start()
        #expect(await second.lobby.nodes.isEmpty)
        #expect(await second.lobbyMail.messages.map(\.text) == ["Hello"])
        // As `aft` and MCP do it, by name.
        #expect(try await second.sendLobbyMessage("Still there?", toNodeNamed: "cleo", as: "Anna").name == person.name)
        #expect(try await second.requestLink(toLobbyNodeNamed: "Cleo") == "Cleo")
        await #expect(throws: LobbyService.Problem.hasLeft) { try await second.requestLink(toLobbyNode: Data([1])) }
        await link(second.lobby)
        let mail = LobbyMail(cleo)
        #expect(await eventually { await cleo.sealed.count == 3 })
        for sealed in await cleo.sealed { await mail.receive(sealed) }
        #expect(await mail.messages.map(\.text) == ["Hello", "Still there?"])
        await second.stop()
        await cleo.stop()
    }

    @Test("Someone who only wrote to us can be answered after a restart, also when the Lobby has forgotten the message")
    func answerAfterRestart() async throws {
        let folder = try makeTempDir("lobby-answer")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("mail.json")
        let storage = LobbyStorage(
            load: { try? Data(contentsOf: file) }, replace: { try $0(try? Data(contentsOf: file)).write(to: file) }
        )
        let (annaKeys, cleoKeys) = (try NodeIdentity().lobbyKeys, try NodeIdentity().lobbyKeys)
        let (anna, cleo) = (LobbyService(keys: annaKeys, nodeName: "Anna"), LobbyService(keys: cleoKeys, nodeName: "Cleo"))
        let id = UUID()
        for (a, b) in [(anna, cleo), (cleo, anna)] {
            await a.start()
            await a.setPeople([person])
            await a.connect(id) { await b.receive($0, from: id) }
        }
        #expect(await eventually { await cleo.nodes.count == 2 })
        try await LobbyMail(cleo).send("Hi Anna", to: person, at: annaKeys.author, named: "Anna", as: person)
        #expect(await eventually { await anna.sealed.count == 1 })
        let first = LobbyMail(anna, storage: storage)
        // The settings can have the same message read again while it arrives.
        let sealed = try #require(await anna.sealed.first)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<50 { group.addTask { await first.receive(sealed) } }
        }
        #expect(await first.messages.count == 1)
        await first.flush()
        await anna.stop()
        await cleo.stop()

        // Without a history of the Lobby.
        let later = LobbyService(keys: annaKeys, nodeName: "Anna")
        await later.start()
        #expect(await !later.canReach(cleoKeys.author))
        let second = LobbyMail(later, storage: storage)
        await second.load()
        #expect(await second.correspondents.map(\.name) == ["Cleo"])
        try await second.send("Hi Cleo", to: person, at: cleoKeys.author, named: "Cleo", as: person)
        #expect(await second.messages.map(\.text) == ["Hi Anna", "Hi Cleo"])
        await later.stop()
    }

    @Test("A conversation that is over for a week counts no more, also without a new message")
    func expiredCorrespondent() async throws {
        func message(daysAgo: Double, _ node: UInt8) -> LobbyMessageToOne {
            let time = Int64((Date().timeIntervalSince1970 - daysAgo * 86_400) * 1_000)
            return LobbyMessageToOne(
                id: LobbyStamp(time: time, run: LobbyRun(author: Data([node]), number: 1), number: 1),
                correspondent: LobbyAddress(node: Data([node])), name: "Ada", node: "Studio", guest: nil, isOwn: false,
                text: "Hi", isAction: false
            )
        }
        let file = try JSONEncoder().encode(LobbyMail.Saved(messages: [message(daysAgo: 7 - 1 / 86_400, 1), message(daysAgo: 1, 2)]))
        let mail = LobbyMail(
            LobbyService(keys: try NodeIdentity().lobbyKeys, nodeName: "Anna"),
            storage: LobbyStorage(load: { file }, replace: { _ = try $0(file) })
        )
        await mail.load()
        #expect(await eventually { await mail.correspondents.map(\.id) == [Data([2])] })
    }

    @Test("Who wrote and left can be blocked, and any computer by its whole Lobby ID")
    func blockingWriters() async throws {
        let (nodes, ids) = try await strangers()
        try await nodes[0].lobby.post("Buy this", as: person)
        #expect(await eventually { await nodes[2].lobby.lines.count == 1 })
        await nodes[0].lobby.setPeople([])
        #expect(await eventually { await nodes[2].lobby.nodes.count == 2 })
        #expect(await nodes[2].lobby.writers.map(\.name) == ["Anna"])
        try await nodes[2].sendLobbyMessage("No, thank you", toNodeNamed: "anna", as: "Cleo")
        #expect(await eventually { await nodes[0].lobbyMail.messages.count == 1 })
        #expect(try await nodes[2].lobbyID(ofMessagesFrom: "ANNA") == ids[0].lobbyKeys.author)
        #expect(try await nodes[2].setLobbyBlocked(true, nodeNamed: "anna") == "Anna")
        #expect(await nodes[2].lobby.lines.isEmpty)
        try await nodes[0].lobby.post("Buy that", as: person)
        #expect(await eventually { await nodes[1].lobby.lines.count == 2 })
        let last = try #require(await nodes[1].lobby.lines.last?.date)
        #expect(await eventually { await nodes[2].lobby.writers.first?.date == last })
        #expect(await nodes[2].lobby.lines.isEmpty)
        // The ID as copied from Get Info, in groups of four. Mail programs and such may break the line.
        let digits = Array(ids[0].lobbyKeys.author.p2pHexString.uppercased())
        let groups = stride(from: 0, to: 64, by: 4).map { String(digits[$0..<$0 + 4]) }
        let shown = groups[..<8].joined(separator: " ") + "\n" + groups[8...].joined(separator: " ")
        #expect(try await nodes[2].setLobbyBlocked(false, nodeNamed: shown) == "Anna")
        #expect(await nodes[2].lobby.lines.count == 2)

        let unknown = try NodeIdentity().lobbyKeys.author
        let name = try await nodes[2].setLobbyBlocked(true, nodeNamed: unknown.p2pHexString)
        #expect(name == "Computer \(unknown.p2pHexString.prefix(8))")
        #expect(await nodes[2].lobbyMail.isBlocked(unknown))
        for name in [String(unknown.p2pHexString.dropLast(2)), ids[2].lobbyKeys.author.p2pHexString, "Dora"] {
            await #expect(throws: LobbyAddressError.notFound(name)) { try await nodes[2].setLobbyBlocked(true, nodeNamed: name) }
        }
        for node in nodes { await node.stop() }
    }

    @Test("Who left under a new name is found by it, and can get a message although a Mac wrote last")
    func renamedWriter() async throws {
        let (nodes, ids) = try await strangers()
        try await nodes[2].sendLobbyMessage("Hello", toNodeNamed: "Anna", as: "Cleo")
        await nodes[0].lobby.setNodeName("Attic")
        try await nodes[0].lobby.post("I moved", as: person)
        try await nodes[0].lobby.post("Me too", as: LobbyPerson(name: "Grace", computer: "Quadra"))
        #expect(await eventually { await nodes[2].lobby.lines.count == 2 })
        await nodes[0].lobby.setPeople([])
        #expect(await eventually { await nodes[2].lobby.nodes.count == 2 })
        let writer = try #require(await nodes[2].lobby.writers.first)
        #expect(writer.person.name == "Grace" && writer.user == person)
        #expect(try await nodes[2].sendLobbyMessage("Where?", toNodeNamed: "attic", as: "Cleo").name == person.name)
        #expect(try await nodes[2].lobbyID(ofMessagesFrom: "Anna") == ids[0].lobbyKeys.author)
        #expect(try await nodes[2].lobbyID(ofMessagesFrom: "Nobody") == nil)
        #expect(try await nodes[2].setLobbyBlocked(true, nodeNamed: "Attic") == "Attic")
        #expect(await nodes[2].lobbyMail.isBlocked(ids[0].lobbyKeys.author))
        for node in nodes { await node.stop() }
    }

    @Test("A message for a trusted peer who is away doesn't go to a stranger with the same name")
    func nameOfPeer() async throws {
        // Anna and Cleo only know Ben.
        let (nodes, ids) = try await strangers()
        #expect(await eventually { await nodes[0].isLobbyPeer(ids[1].lobbyKeys.author) })
        await nodes[1].lobby.setPeople([])
        await nodes[2].lobby.setNodeName("Peer")
        #expect(await eventually { await nodes[0].lobby.nodes.map(\.name) == ["Anna", "Peer"] })
        let (ben, other) = (ids[1].lobbyKeys.author.p2pHexString, ids[2].lobbyKeys.author.p2pHexString)
        await #expect(throws: LobbyAddressError.ambiguous("Peer", [other, "\(ben) (your peer)"])) {
            try await nodes[0].sendLobbyMessage("The key is under the mat", toNodeNamed: "Peer", as: "Anna")
        }
        let sent = try await nodes[0].sendLobbyMessage("Hi", toNodeNamed: other, as: "Anna")
        #expect(await !nodes[0].isLobbyPeer(sent.correspondent.node))
        #expect(await eventually { await nodes[2].lobbyMail.messages.map(\.text) == ["Hi"] })
        for node in nodes { await node.stop() }
    }

    @Test("Strangers who write a lot push out neither conversations nor each other")
    func mailOfStrangers() {
        let now = Date()
        func message(_ node: UInt8, _ minute: Int, isOwn: Bool = false) -> LobbyMessageToOne {
            let run = LobbyRun(author: Data([node]), number: 1)
            let time = Int64(now.timeIntervalSince1970 * 1_000) - 100_000_000 + Int64(minute) * 1_000
            return LobbyMessageToOne(
                id: LobbyStamp(time: time, run: run, number: UInt32(minute + 1)), correspondent: LobbyAddress(node: Data([node])),
                name: "Ada", node: "Studio", guest: nil, isOwn: isOwn, text: "Hi", isAction: false
            )
        }
        var saved = LobbyMail.Saved()
        saved.messages = [message(1, 0, isOwn: true), message(1, 1), message(2, 2), message(3, 3)]
            + (4..<3_000).map { message(4, $0) }
        saved.keys = [Data([1]): Data(), Data([2]): Data(), Data([5]): Data(), Data([6]): Data()]
        saved.trim(now: now, peers: [Data([2]), Data([5])])
        let counts = Dictionary(grouping: saved.messages, by: \.correspondent.node).mapValues(\.count)
        #expect(counts == [Data([1]): 2, Data([2]): 1, Data([3]): 1, Data([4]): LobbyMail.maxFromStrangers - 1])
        #expect(saved.messages.last == message(4, 2_999))
        #expect(Set(saved.keys.keys) == [Data([1]), Data([2]), Data([5])])
    }

    @Test("What the user wrote last to someone stays, so that they don't become a stranger")
    func longConversation() {
        let now = Date()
        func message(_ number: Int) -> LobbyMessageToOne {
            let time = Int64(now.timeIntervalSince1970 * 1_000) - 100_000_000 + Int64(number)
            return LobbyMessageToOne(
                id: LobbyStamp(time: time, run: LobbyRun(author: Data([1]), number: 1), number: UInt32(number + 1)),
                correspondent: LobbyAddress(node: Data([2])), name: "Ada", node: "Studio", guest: nil, isOwn: number == 0,
                text: "Hi", isAction: false
            )
        }
        var saved = LobbyMail.Saved(messages: (0..<2_500).map(message))
        for _ in 0..<2 { saved.trim(now: now, peers: []) }
        #expect(saved.messages.count == 2_001)
        #expect(saved.messages.first?.isOwn == true)
    }

    @Test("A trusted peer can get a message although nobody there was ever in the Lobby")
    func silentPeer() async throws {
        let (peers, ids) = (Peers(), try (0..<2).map { _ in try NodeIdentity() })
        let nodes = [peers.node("Anna", trusting: [ids[1]], as: ids[0]), peers.node("Ben", trusting: [ids[0]], as: ids[1])]
        for node in nodes { await node.start() }
        #expect(await eventually { await nodes[0].lobby.canReach(ids[1].lobbyKeys.author) })
        try await nodes[0].sendLobbyMessage("Hello", toNodeNamed: "Peer", as: "Anna")
        #expect(await eventually { await nodes[1].lobbyMail.messages.map(\.text) == ["Hello"] })
        for node in nodes { await node.stop() }
    }

    @Test("Many messages are saved together, and keys that are not needed are forgotten")
    func savingTogether() async throws {
        let count = Mutex(0)
        let (ownKeys, otherKeys) = (try NodeIdentity().lobbyKeys, try NodeIdentity().lobbyKeys)
        let (lobby, sender) = (LobbyService(keys: ownKeys, nodeName: "Anna"), LobbyService(keys: otherKeys, nodeName: "Cleo"))
        let mail = LobbyMail(lobby, storage: LobbyStorage(load: { nil }, replace: { _ = try $0(nil); count.withLock { $0 += 1 } }))
        await sender.start()
        await sender.remember([ownKeys.author: ownKeys.publicKeys])
        await lobby.remember([otherKeys.author: otherKeys.publicKeys, ownKeys.author: otherKeys.publicKeys])
        #expect(await lobby.publicKeys(of: ownKeys.author) == nil, "These are someone else's keys.")
        for number in 0..<20 { try await LobbyMail(sender).send("\(number)", to: person, at: ownKeys.author, named: "Anna", as: person) }
        let id = UUID()
        await lobby.start()
        for (a, b) in [(lobby, sender), (sender, lobby)] { await a.connect(id) { await b.receive($0, from: id) } }
        #expect(await eventually { await lobby.sealed.count == 20 })
        for sealed in await lobby.sealed { await mail.receive(sealed) }
        #expect(await mail.messages.count == 20)
        #expect(count.withLock { $0 } <= 2)
        await mail.flush()
        let saves = count.withLock { $0 }
        #expect((1...3).contains(saves))
        await mail.flush()
        #expect(count.withLock { $0 } == saves)
        await lobby.remember([:])
        #expect(await lobby.canReach(otherKeys.author), "The Lobby still has lines of it.")
        for lobby in [lobby, sender] { await lobby.stop() }
    }

    @Test("The last block or unblock counts, also after the clock was set back")
    func blockingWithWrongClock() async throws {
        let block = LobbyMail.Block(node: Data([1]), name: "Noisy", isActive: true, date: Date() + 3_600)
        let file = try JSONEncoder().encode(LobbyMail.Saved(blocks: [block]))
        let mail = LobbyMail(
            LobbyService(keys: try NodeIdentity().lobbyKeys, nodeName: "Anna"),
            storage: LobbyStorage(load: { file }, replace: { _ = try $0(file) })
        )
        await mail.load()
        await mail.setBlocked(false, block.node, name: "Noisy")
        #expect(await !mail.isBlocked(block.node))
        await mail.setBlocked(true, block.node, name: "Noisy")
        #expect(await mail.isBlocked(block.node))
    }

    @Test("The Lobby stays off when it is turned off while it starts")
    func turnedOffWhileStarting() async throws {
        let (peers, id) = (Peers(), try NodeIdentity())
        for _ in 0..<50 {
            let node = peers.node("Anna", trusting: [], as: id)
            await node.start()
            await node.updateConfig { $0.lobbyEnabled = false }
            async let on: Void = node.updateConfig { $0.lobbyEnabled = true }
            async let off: Void = node.stop()
            _ = await (on, off)
            #expect(await !node.lobby.isOn)
        }
    }

    @Test("Two blocked computers with one name are told apart by their IDs")
    func ambiguousBlock() async throws {
        let (nodes, _) = try await strangers()
        for id in [Data([1]), Data([2])] { await nodes[2].lobbyMail.setBlocked(true, id, name: "Den") }
        await #expect(throws: LobbyAddressError.ambiguous("den", ["01", "02"])) {
            try await nodes[2].setLobbyBlocked(false, nodeNamed: "den")
        }
        #expect(try await nodes[2].setLobbyBlocked(false, nodeNamed: "02") == "Den")
        #expect(await nodes[2].lobbyMail.blocks.map(\.node) == [Data([1])])
        for node in nodes { await node.stop() }
    }

    @Test("A Lobby ID that a peer tells before the Lobby has the link is kept")
    func earlyLobbyID() async throws {
        let (here, there) = InMemoryPeerChannelLink.makePair(peerA: "a", peerB: "b")
        let fanout = PeerChannelLinkFanout(upstream: here)
        let message = P2PControlMessage.lobbyID(keys: Data([1]), signature: Data([2]))
        try await there.sendControl(message.encoded())
        try await Task.sleep(for: .milliseconds(300))
        guard case .lobbyID(let keys, _) = fanout.setLobbyHandler({ _ in }) else {
            Issue.record("It was dropped")
            return
        }
        #expect(keys == Data([1]))
        await fanout.close()
    }

    @Test("Messages from strangers can be refused, except answers. Peers know each other's Lobby ID")
    func strangersRefused() async throws {
        let (nodes, ids) = try await strangers()
        #expect(await eventually {
            await nodes[2].snapshot().trustedPeers.map(\.lobbyID) == [ids[1].lobbyKeys.author]
        })
        await nodes[2].updateConfig { $0.lobbyMessagesFromAnyone = false }
        try await nodes[0].sendLobbyMessage("From a stranger", toNodeNamed: "Cleo", as: "Anna")
        try await nodes[1].sendLobbyMessage("From a peer", toNodeNamed: "Cleo", as: "Ben")
        try await nodes[0].lobby.post("After that", as: person)
        #expect(await eventually { await nodes[2].lobbyMail.messages.count == 1 })
        #expect(await eventually { await !nodes[2].lobby.lines.isEmpty })
        #expect(await nodes[2].lobbyMail.messages.map(\.text) == ["From a peer"])
        try await nodes[2].sendLobbyMessage("Who are you?", toNodeNamed: "Anna", as: "Cleo")
        #expect(await eventually { await nodes[0].lobbyMail.messages.count == 2 })
        try await nodes[0].sendLobbyMessage("Anna", toNodeNamed: "Cleo", as: "Anna")
        #expect(await eventually { await nodes[2].lobbyMail.messages.last?.text == "Anna" })
        for node in nodes { await node.stop() }
    }

    @Test("Macs alone at a computer can't get messages")
    func onlyMacs() async throws {
        let (nodes, _) = try await strangers()
        await nodes[2].lobby.setPeople([.init(name: "Joan", computer: "Quadra 650")])
        #expect(await eventually { await nodes[0].lobby.nodes.last?.people.first?.name == "Joan" })
        await #expect(throws: LobbyAddressError.nobody("Cleo")) {
            try await nodes[0].sendLobbyMessage("Hi", toNodeNamed: "Cleo", as: "Anna")
        }
        for node in nodes { await node.stop() }
    }

    @Test("An answer uses up the invite, and no answer counts after trust has ended", arguments: [true, false])
    func lateApproval(wasAnswered: Bool) async throws {
        let (nodes, ids) = try await strangers()
        _ = try await nodes[0].requestLink(toLobbyNodeNamed: "Cleo")
        let token = try #require(nodes[0].trustStore.activeInviteTokens.first?.token)
        #expect(await eventually { await nodes[2].snapshot().incomingRequests.count == 1 })
        // Cleo became a trusted peer another way.
        _ = nodes[0].trustStore.recordOutgoingRequest(peerID: ids[2].peerID, displayName: "Cleo")
        _ = nodes[0].trustStore.markOutgoingAccepted(peerID: ids[2].peerID, displayName: "Cleo", zoneName: "")
        let answer = IncomingTrustMessage(
            kind: .trustAccepted, fromPeerID: ids[2].peerID, displayName: "Cleo", zoneName: "", note: "",
            inviteToken: token, viaDirectory: false
        )
        if wasAnswered {
            await nodes[0].handleTrustMessage(answer)
            #expect(nodes[0].trustStore.activeInviteTokens.isEmpty)
        }
        await nodes[0].revokePeer(peerID: ids[2].peerID)
        #expect(nodes[0].trustStore.activeInviteTokens.isEmpty)
        await nodes[0].handleTrustMessage(answer)
        #expect(nodes[0].trustStore.trustedPeer(for: ids[2].peerID) == nil)
        for node in nodes { await node.stop() }
    }

    @Test("An ordinary invite stays for someone new when a trusted peer opens it")
    func ordinaryInvite() {
        let store = TrustStore(storageURL: nil)
        let token = store.createOneTimeInvite(expiresIn: 60).token
        func open(_ peer: String) -> [String] {
            _ = store.recordIncomingRequest(peerID: peer, displayName: peer, zoneName: "", note: "", inviteToken: token, privacyPolicy: .directoryAndCodes)
            return store.activeInviteTokens.map(\.token)
        }
        _ = store.recordOutgoingRequest(peerID: "b0b", displayName: "Bob")
        _ = store.markOutgoingAccepted(peerID: "b0b", displayName: "Bob", zoneName: "")
        #expect(open("b0b") == [token])
        #expect(open("ca401").isEmpty)
        #expect(store.trustedPeer(for: "ca401") != nil)
    }

    @Test("An approval that answers nothing makes nobody trusted")
    func unaskedApproval() async throws {
        let (nodes, ids) = try await strangers()
        for token in [nil, "made-up"] {
            await nodes[0].handleTrustMessage(.init(
                kind: .trustAccepted, fromPeerID: ids[2].peerID, displayName: "Cleo", zoneName: "", note: "",
                inviteToken: token, viaDirectory: false
            ))
        }
        #expect(await nodes[0].snapshot().trustedPeers.map(\.peerID) == [ids[1].peerID])
        #expect(await nodes[0].snapshot().incomingRequests.isEmpty)
        for node in nodes { await node.stop() }
    }

    @Test("The history is kept next to the list of peers, readable only by the owner")
    func file() async throws {
        let folder = try makeTempDir("lobby")
        defer { try? FileManager.default.removeItem(at: folder) }
        let identity = try NodeIdentity()
        func makeNode() -> P2PManager {
            P2PManager(
                identity: identity, trustStore: TrustStore(storageURL: folder.appendingPathComponent("p2p_trust.json")),
                config: P2PNodeConfig(displayName: "Anna", autoLANBridge: P2PAutoLANBridgeConfig(enabled: false)),
                signaling: InMemorySignalingClient(hub: InMemorySignalingHub()),
                inMemoryPeerNetwork: InMemoryPeerNetwork(), enableSTUN: false
            )
        }
        let node = makeNode()
        await node.start()
        try await node.lobby.post("Note to self", as: person)
        await node.lobbyMail.setBlocked(true, Data(repeating: 7, count: 32), name: "Noisy")
        await node.stop()
        let path = folder.appendingPathComponent("lobby.json").path
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let again = makeNode()
        await again.start()
        #expect(await again.lobby.lines.map(\.text) == ["Note to self"])
        #expect(await again.lobbyMail.blocks.map(\.name) == ["Noisy"])
        await again.stop()
    }
}

#endif
