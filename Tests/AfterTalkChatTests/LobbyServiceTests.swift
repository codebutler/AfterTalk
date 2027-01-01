// LobbyServiceTests.swift
// AfterTalkChatTests

import Foundation
import Synchronization
import Testing
@testable import AfterTalkChat

/// Waits until something is true.
private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<1_500 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

private func link(_ a: LobbyService, _ b: LobbyService) async -> UUID {
    let id = UUID()
    await a.connect(id) { await b.receive($0, from: id) }
    await b.connect(id) { await a.receive($0, from: id) }
    return id
}

@Suite("Lobby service")
struct LobbyServiceTests {
    private let ada = LobbyPerson(name: "Ada")
    private let bob = LobbyPerson(name: "Bob", computer: "Mac SE/30")

    private func service(_ number: Int, storage: LobbyService.Storage? = nil) -> LobbyService {
        LobbyService(keys: SimulatedKeys(number), nodeName: "Node \(number)", storage: storage)
    }

    @Test("People on linked nodes see each other and what they say, also through a node in between")
    func conversation() async throws {
        let nodes = [service(1), service(2), service(3)]
        for node in nodes { await node.start() }
        _ = await link(nodes[0], nodes[1])
        _ = await link(nodes[1], nodes[2])
        await nodes[0].setPeople([ada, bob])
        try await nodes[0].post("Hello", as: ada)
        try await nodes[0].post("waves", as: bob, isAction: true)
        #expect(await eventually { await nodes[2].lines.count == 2 })
        let lines = await nodes[2].lines
        #expect(lines.map(\.text) == ["Hello", "waves"])
        #expect(lines.map(\.person) == [ada, bob])
        #expect(lines.map(\.isAction) == [false, true])
        #expect(lines.allSatisfy { $0.node == "Node 1" && !$0.isOwn })
        #expect(await eventually { await nodes[2].nodes.map(\.people) == [[ada, bob]] })
        // Nobody is in the Lobby at the node in between.
        #expect(await nodes[1].nodes.map(\.name) == ["Node 1"])
        #expect(await nodes[0].nodes.map(\.isSelf) == [true])
        await nodes[0].setPeople([])
        #expect(await eventually { await nodes[2].nodes.isEmpty })
        for node in nodes { await node.stop() }
    }

    @Test("Turning the Lobby off says goodbye and keeps the history, and turning it on catches up")
    func offAndOn() async throws {
        let store = Store()
        let (one, two) = (service(1, storage: store.storage), service(2))
        await one.start()
        await two.start()
        _ = await link(one, two)
        await one.setPeople([ada])
        try await one.post("before", as: ada)
        #expect(await eventually {
            let (lines, nodes) = (await two.lines, await two.nodes)
            return lines.count == 1 && nodes.count == 1
        })
        await one.stop()
        #expect(await eventually { await two.nodes.isEmpty })
        #expect(await one.lines.isEmpty)
        await #expect(throws: LobbyService.Problem.isOff) { try await one.post("lost", as: ada) }
        try await two.post("meanwhile", as: bob)
        await one.start()
        #expect(await eventually { await one.lines.map(\.text) == ["before", "meanwhile"] })
        #expect(await eventually { await two.nodes.map(\.people) == [[ada]] })
        await one.stop()
        // A new start of the program.
        let again = service(1, storage: store.storage)
        await again.start()
        #expect(await again.lines.map(\.text) == ["before", "meanwhile"])
        #expect(await again.lines.map(\.isOwn) == [true, false])
        await again.stop()
        await two.stop()
    }

    @Test("When a message could not be sent, the exchange starts again and nothing is missing")
    func failedSending() async throws {
        let (one, two) = (service(1), service(2))
        await one.start()
        await two.start()
        let id = UUID()
        struct Failure: Error {}
        let counter = Counter()
        await one.connect(id) { message in
            // Every third is lost for the first 30.
            let number = await counter.next()
            if number < 30, number % 3 == 0 { throw Failure() }
            await two.receive(message, from: id)
        }
        await two.connect(id) { await one.receive($0, from: id) }
        for number in 0..<10 { try await one.post("\(number)", as: ada) }
        #expect(await eventually { await two.lines.map(\.text) == (0..<10).map(String.init) })
        await one.stop()
        await two.stop()
    }

    @Test("Two programs with the same file keep what both heard")
    func sharedFile() async throws {
        let store = Store()
        let nodes = [service(1, storage: store.storage), service(1, storage: store.storage)]
        for node in nodes { await node.start() }
        try await nodes[0].post("In the app", as: ada)
        try await nodes[1].post("In Terminal", as: ada)
        await nodes[0].stop()
        await nodes[1].stop()
        await nodes[0].start()
        #expect(await nodes[0].lines.map(\.text).sorted() == ["In Terminal", "In the app"])
        await nodes[0].stop()
    }

    @Test("What could not be saved is saved later")
    func failedSaving() async throws {
        let store = Store()
        let node = service(1, storage: store.storage)
        await node.start()
        try await node.post("Hello", as: ada)
        store.isFull.withLock { $0 = true }
        await node.save()
        store.isFull.withLock { $0 = false }
        await node.stop()
        await node.start()
        #expect(await node.lines.map(\.text) == ["Hello"])
        await node.stop()
    }

    @Test("A line that waits for its time is kept too")
    func savedWaitingLine() async throws {
        let (store, id) = (Store(), UUID())
        var ahead = LobbyMesh<UUID>(keys: SimulatedKeys(2), run: 1, now: Date() + 900)
        try ahead.post(Data("later".utf8), now: Date() + 900)
        let node = service(1, storage: store.storage)
        await node.start()
        let sent = Mutex<[LobbyMessage]>([])
        await node.connect(id) { message in sent.withLock { $0.append(message) } }
        // The clocks are compared first, and agree as far as the node can see.
        ahead.open(id, now: Date())
        for _ in 0..<20 {
            for message in ahead.messages(for: id, now: Date()) { await node.receive(message, from: id) }
            try await Task.sleep(for: .milliseconds(20))
            for message in sent.withLock({ let all = $0; $0 = []; return all }) {
                _ = ahead.receive(message, from: id, now: Date())
            }
        }
        #expect(await node.lines.isEmpty)
        await node.stop()
        let saved = try #require(store.storage.load())
        #expect(try JSONDecoder().decode(LobbyMesh<UUID>.Saved.self, from: saved).waiting.count == 1)
    }

    @Test("Text from others can't change what is around it")
    func cleaning() {
        #expect(LobbyText.clean("  Ada\n\u{1B}[31m ") == "Ada  [31m")
        #expect(LobbyText.clean("a\u{202E}b") == "ab")
        #expect(LobbyText.clean(" \n ") == nil)
        #expect(LobbyText.clean(String(repeating: "x", count: 40))?.count == 30)
        #expect(LobbyText.clean("e" + String(repeating: "\u{301}", count: 1_000)) == nil)
        #expect(LobbyText.clean("👩‍💻") == "👩‍💻")
    }

    @Test("A node with very many people tells of as many as fit")
    func manyPeople() throws {
        let people = (0..<200).map { LobbyPerson(name: "Person number \($0)", computer: "Macintosh") }
        let data = try LobbyPeopleContent(node: "Node", people: people).encoded()
        #expect(data.count <= LobbyRecord.maxBodyLength)
        #expect(try JSONDecoder().decode(LobbyPeopleContent.self, from: data).people.count > 50)
    }
}

private actor Counter {
    private var number = -1
    func next() -> Int { number += 1; return number }
}

/// A file in memory.
private final class Store: Sendable {
    private let data = Mutex<Data?>(nil)
    var storage: LobbyService.Storage {
        LobbyService.Storage(load: { self.data.withLock { $0 } }, replace: { contents in
            struct Full: Error {}
            try self.data.withLock { data in
                let new = try contents(data)
                if self.isFull.withLock({ $0 }) { throw Full() }
                data = new
            }
        })
    }
    let isFull = Mutex(false)
}
