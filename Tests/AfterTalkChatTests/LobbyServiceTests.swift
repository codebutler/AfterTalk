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

    @Test("Only the one node that it is for can open something sealed, and nobody can send it again")
    func sealed() throws {
        let keys = try (0..<3).map { _ in try LobbyIdentity(peerSeed: Data((0..<32).map { _ in UInt8.random(in: 0...255) })) }
        let body = try LobbySealed.body(.linkRequest, Data("Hello".utf8), from: keys[0], to: keys[1].publicKeys)
        func record(by author: LobbyIdentity) throws -> LobbyRecord {
            let content = LobbyRecord.content(
                .line, LobbyStamp(time: 1, run: LobbyRun(author: author.author, number: 1), number: 1), body: body
            )
            return try #require(try LobbyRecord(content: content, signature: author.sign(content)))
        }
        let opened = try #require(LobbySealed(record(by: keys[0]), keys: keys[1]))
        #expect(opened.payload == Data("Hello".utf8))
        #expect(opened.author == keys[0].author)
        #expect(try LobbySealed(record(by: keys[0]), keys: keys[2]) == nil)
        #expect(try LobbySealed(record(by: keys[0]), keys: keys[0]) == nil)
        #expect(try LobbySealed(record(by: keys[2]), keys: keys[1]) == nil)
        #expect(try LobbyLine(record(by: keys[0]), own: keys[1].author) == nil)
    }

    @Test("A picture comes through a node in between, small and in the colors of a Mac, until its author leaves")
    func pictures() async throws {
        let nodes = [service(1), service(2), service(3)]
        for node in nodes { await node.start() }
        let first = await link(nodes[0], nodes[1])
        _ = await link(nodes[1], nodes[2])
        let picture = try #require(samplePicture(width: 640, height: 480))
        try await nodes[0].post(picture, as: ada)
        #expect(await eventually { await nodes[2].lines.count == 1 })
        let line = try #require(await nodes[2].lines.first), name = try #require(line.picture)
        #expect(line.text == "[Picture, 320 x 240]" && line.kind == .say)
        #expect(await nodes[2].picture(name, of: line.id) == picture.inLobby)
        #expect(await nodes[2].picture(name, of: LobbyStamp(time: 1, run: line.id.run, number: 1)) == nil)
        // The node in between has it too now. Who blocked the author gets nothing.
        await nodes[0].disconnect(first)
        await nodes[1].disconnect(first)
        #expect(await nodes[1].picture(name, of: line.id) == picture.inLobby)
        await nodes[1].setBlocked([line.id.run.author])
        #expect(await nodes[1].picture(name, of: line.id) == nil)

        // Who waits hears about it when the Lobby is turned off.
        try await nodes[0].post(#require(samplePicture(width: 64, height: 48)), as: ada)
        let waiting = Task { await nodes[2].picture(name, of: line.id) }
        await nodes[2].stop()
        _ = await waiting.value
        #expect(await nodes[2].picture(name, of: line.id) == nil)
        for node in nodes { await node.stop() }
    }

    @Test("People on linked nodes see each other and what they say, also through a node in between")
    func conversation() async throws {
        let nodes = [service(1), service(2), service(3)]
        for node in nodes { await node.start() }
        _ = await link(nodes[0], nodes[1])
        _ = await link(nodes[1], nodes[2])
        await nodes[0].setPeople([ada, bob])
        try await nodes[0].post("Hello", as: ada)
        let full = String(repeating: "x", count: GlobalTalkChat.maxTextLength)
        for tooLong in [full + "x", full + " more"] {
            await #expect(throws: LobbyService.Problem.tooLong) { try await nodes[0].post(tooLong, as: ada) }
        }
        try await nodes[0].post("waves", as: bob, kind: .do)
        #expect(await eventually { await nodes[2].lines.count == 2 })
        let lines = await nodes[2].lines
        #expect(lines.map(\.text) == ["Hello", "waves"])
        #expect(lines.map(\.person) == [ada, bob])
        #expect(lines.map(\.isAction) == [false, true])
        #expect(lines.allSatisfy { $0.node == "Node 1" && !$0.isOwn })
        let quote = LobbyQuote(to: lines[0].id, name: "Ada", text: "Hello")
        try await nodes[2].post("Hi!", as: ada, about: quote)
        try await nodes[2].post("👍", as: ada, kind: .react, about: quote)
        #expect(await eventually { await nodes[0].lines.map(\.kind) == [.say, .do, .say, .react] })
        #expect(await nodes[0].lines.map(\.about) == [nil, nil, quote, quote])
        // Nobody brings back the words of someone who is blocked.
        await nodes[1].setBlocked([lines[0].id.run.author])
        #expect(await nodes[1].lines.map(\.text) == ["Hi!"])
        #expect(await nodes[1].lines.map(\.about) == [nil])
        await nodes[1].setBlocked([])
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

    @Test("Someone who is back is there, also if the clock was set back since they left")
    func clockSetBack() async throws {
        struct People: Encodable { let node: String, people: [LobbyPerson] }
        let node = service(1)
        await node.start()
        for (run, ahead, isHere) in [(UInt64(1), 60.0, false), (2, 0, true)] {
            var peer = LobbyMesh<UUID>(keys: SimulatedKeys(2), run: run, now: Date() + ahead)
            let id = UUID()
            let sent = Mutex<[LobbyMessage]>([])
            try peer.setPresence(JSONEncoder().encode(People(node: "Node 2", people: [ada])), now: Date() + ahead)
            if !isHere { try peer.setPresence(nil, now: Date() + ahead) }
            peer.open(id, now: Date())
            await node.connect(id) { message in sent.withLock { $0.append(message) } }
            #expect(await eventually {
                for message in sent.withLock({ messages in defer { messages = [] }; return messages }) {
                    _ = peer.receive(message, from: id, now: Date())
                }
                for message in peer.messages(for: id, now: Date()) { await node.receive(message, from: id) }
                let seen = await !node.nodes.isEmpty
                return peer.openLinks == [id] && seen == isHere
            })
            try? await Task.sleep(for: .milliseconds(100))
        }
        #expect(await node.nodes.map(\.people) == [[ada]])
        await node.stop()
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

    @Test("After a line that could not be sent, no later one arrives before it")
    func orderAfterFailedSending() async throws {
        let (one, two) = (service(1), service(2))
        await one.start()
        await two.start()
        let id = UUID()
        let hasFailed = Mutex(false)
        struct Failure: Error {}
        await one.connect(id) { message in
            if case .records(_, let records) = message,
               records.contains(where: { String(decoding: $0.body, as: UTF8.self).contains("lost at first") }),
               hasFailed.withLock({ failed in defer { failed = true }; return !failed }) { throw Failure() }
            await two.receive(message, from: id)
        }
        await two.connect(id) { await one.receive($0, from: id) }
        try await one.post("first", as: ada)
        #expect(await eventually { await two.lines.count == 1 })
        try await one.post("lost at first", as: ada)
        try await one.post("last", as: ada)
        #expect(await eventually { await two.lines.count == 3 })
        #expect(await two.lines.map(\.text) == ["first", "lost at first", "last"])
        #expect(hasFailed.withLock { $0 })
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

    @Test("Saving keeps lines of another program whose clock is far ahead, and not what this one dropped")
    func mergedClocks() throws {
        typealias Mesh = LobbyMesh<UUID>
        let now = Date()
        func saved(_ run: UInt64, _ texts: [String], at date: Date, lines: Int = 2_000) throws -> Mesh.Saved {
            var limits = Mesh.Limits()
            limits.lines = lines
            var mesh = Mesh(keys: SimulatedKeys(1), run: run, limits: limits, now: date)
            for text in texts { try mesh.post(Data(text.utf8), now: date) }
            return mesh.saved
        }
        func limits(_ lines: Int) -> Mesh.Limits {
            var limits = Mesh.Limits()
            limits.lines = lines
            return limits
        }
        func texts(_ saved: Mesh.Saved) -> [String] { saved.lines.map { String(decoding: $0.body, as: UTF8.self) } }
        let (here, ahead) = (try saved(1, ["a", "b"], at: now), try saved(2, ["far ahead"], at: now + 200_000))
        #expect(texts(here.merging(ahead, limits: limits(9), floor: .zero, author: { $0 })) == ["a", "b", "far ahead"])
        #expect(texts(here.merging(ahead, limits: limits(2), floor: .zero, author: { $0 })) == ["b", "far ahead"])
        #expect(here.merging(here, limits: limits(9), floor: .zero, author: { $0 }) == here)
        // A file from before dropped lines were kept.
        var older = here
        older.droppedLines = nil
        #expect(try JSONDecoder().decode(Mesh.Saved.self, from: JSONEncoder().encode(older)).lines == here.lines)
        #expect(Mesh(keys: SimulatedKeys(1), run: 3, saved: older, now: now).records == here.lines)
        // "a" and "b" of the same program, which the first one still has.
        let full = try saved(1, ["a", "b", "c", "d"], at: now, lines: 2)
        #expect(texts(full.merging(here, limits: limits(9), floor: .zero, author: { $0 })) == ["c", "d"])
    }

    @Test("Of the lines that wait in two programs, those that are due first are kept")
    func mergedWaitingLines() throws {
        typealias Mesh = LobbyMesh<UUID>
        let now = Date()
        func saved(_ run: UInt64, _ hours: [Double]) throws -> Mesh.Saved {
            var mesh = Mesh(keys: SimulatedKeys(1), run: run, now: now)
            for hour in hours { try mesh.post(Data("\(hour)".utf8), now: now + hour * 3_600) }
            var saved = mesh.saved
            (saved.waiting, saved.lines) = (saved.lines, [])
            return saved
        }
        var limits = Mesh.Limits()
        limits.waitingLines = 2
        let merged = try saved(1, [2, 3]).merging(saved(2, [1, 4]), limits: limits, floor: .zero, author: { $0 })
        #expect(merged.waiting.map { String(decoding: $0.body, as: UTF8.self) } == ["1.0", "2.0"])
        // What should have been shown before the history begins.
        let old = try saved(2, [1, 1.5])
        let fresh = try saved(1, [3]).merging(old, limits: limits, floor: old.waiting[1].stamp, author: { $0 })
        #expect(fresh.waiting.map { String(decoding: $0.body, as: UTF8.self) } == ["1.0", "3.0"])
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

    @Test("A node with very many people tells of as many as count")
    func manyPeople() throws {
        let people = (0..<200).map { LobbyPerson(name: "Person number \($0)", computer: "Macintosh") }
        let data = try LobbyPeopleContent(node: "Node", people: people).encoded()
        #expect(data.count <= LobbyRecord.maxBodyLength)
        #expect(try JSONDecoder().decode(LobbyPeopleContent.self, from: data).people.count == 32)
    }

    @Test("Of a node that tells of more people than count, only the first ones are there")
    func tooManyPeople() async throws {
        let service = LobbyService(keys: SimulatedKeys(1), nodeName: "Ours")
        await service.start()
        let stranger = try await Stranger(of: service)
        let names = (0..<200).map { "P\($0)" }
        await stranger.send([try stranger.presence(SimulatedKeys(2), run: 1, number: 1, node: "Theirs", people: names)])
        #expect(await service.nodes.map(\.people.count) == [32])
        // What was read stays until the node says something new.
        await stranger.send([try stranger.presence(SimulatedKeys(2), run: 1, number: 2, node: "Theirs", people: ["Ada"])])
        #expect(await service.nodes.map { $0.people.map(\.name) } == [["Ada"]])
        await stranger.send([try stranger.presence(SimulatedKeys(2), run: 1, number: 3, node: "Theirs", people: nil)])
        #expect(await service.nodes.isEmpty)
        await service.stop()
    }

    @Test("Many runs of one node don't push out the people of others")
    func manyRuns() async throws {
        var limits = LobbyMesh<UUID>.Limits()
        limits.presences = 3
        let service = LobbyService(keys: SimulatedKeys(1), nodeName: "Ours", limits: limits)
        await service.start()
        let stranger = try await Stranger(of: service)
        await stranger.send([try stranger.presence(SimulatedKeys(3), run: 1, number: 1, node: "Friend", people: ["Anna"])])
        for run in 1...20 {
            await stranger.send([try stranger.presence(SimulatedKeys(2), run: UInt64(run), number: 1, node: "Crowd", people: ["\(run)"], ahead: 500_000)])
        }
        #expect(await service.nodes.map(\.name) == ["Crowd", "Friend"])
        // Full of nodes with one or two runs each, the one with two makes room.
        await stranger.send([try stranger.presence(SimulatedKeys(4), run: 1, number: 1, node: "Newcomer", people: ["Ben"])])
        #expect(await service.nodes.map(\.name) == ["Crowd", "Friend", "Newcomer"])
        await service.stop()
    }
}

/// A node whose records can say anything.
private struct Stranger {
    private let service: LobbyService
    private let link = UUID()

    init(of service: LobbyService) async throws {
        self.service = service
        let (stream, continuation) = AsyncStream.makeStream(of: UInt64.self)
        await service.connect(link) { if case .hello(_, let session, _, _) = $0 { continuation.yield(session) } }
        let session = try #require(await stream.first { _ in true })
        await service.receive(.hello(version: 1, session: 99, answering: session, time: Self.now), from: link)
    }

    private static var now: Int64 { LobbyMesh<UUID>.milliseconds(Date()) }

    func presence(
        _ keys: SimulatedKeys, run: UInt64, number: UInt32, node: String, people: [String]?, ahead: Int64 = 0
    ) throws -> (SimulatedKeys, LobbyRecord) {
        let stamp = LobbyStamp(time: Self.now + ahead, run: LobbyRun(author: keys.author, number: run), number: number)
        // Not `encoded()`, which limits the number of people.
        let body = try people.map { try JSONEncoder().encode(LobbyPeopleContent(node: node, people: $0.map { LobbyPerson(name: $0) })) }
        let content = LobbyRecord.content(.presence, stamp, body: body ?? Data())
        return (keys, try #require(LobbyRecord(content: content, signature: keys.sign(content))))
    }

    func send(_ records: [(SimulatedKeys, LobbyRecord)]) async {
        await service.receive(.records(keys: records.map(\.0.publicKeys), records: records.map(\.1)), from: link)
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
