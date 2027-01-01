// LobbyMeshTests.swift
// AfterTalkChatTests

import Foundation
import HybridCrypto
import Testing
@testable import AfterTalkChat

private typealias Mesh = LobbyMesh<Int>

/// Two linked nodes, and what they told each other.
private struct TwoNodes {
    var meshes: [Mesh]
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var sent: [[LobbyMessage]] = [[], []]
    var shown: [[String]] = [[], []]

    init(limits: Mesh.Limits = .init(), keys: [any LobbyKeys] = [SimulatedKeys(1), SimulatedKeys(2)]) {
        meshes = keys.enumerated().map {
            Mesh(keys: $1, run: UInt64($0) + 1, limits: limits, now: Date(timeIntervalSince1970: 1_800_000_000))
        }
    }

    mutating func link() {
        for node in 0...1 { meshes[node].open(0, now: now) }
        exchange()
    }

    /// Delivers everything until both are silent.
    mutating func exchange() {
        while true {
            let messages = [0, 1].map { meshes[$0].messages(for: 0, now: now) }
            if messages.allSatisfy(\.isEmpty) { return }
            for node in 0...1 {
                sent[node] += messages[node]
                for message in messages[node] { deliver(message, to: 1 - node) }
            }
        }
    }

    mutating func deliver(_ message: LobbyMessage, to node: Int) {
        note(meshes[node].receive(message, from: 0, now: now), at: node)
    }

    mutating func note(_ news: Mesh.News, at node: Int) {
        shown[node] += news.lines.map { String(decoding: $0.body, as: UTF8.self) }
    }

    mutating func post(_ text: String, at node: Int) throws { try meshes[node].post(Data(text.utf8), now: now) }

    mutating func wait(_ seconds: Double) {
        now += seconds
        for node in 0...1 { note(meshes[node].tick(now: now), at: node) }
        exchange()
    }

    func texts(_ node: Int) -> [String] { meshes[node].records.map { String(decoding: $0.body, as: UTF8.self) } }
}

@Suite("Lobby between nodes")
struct LobbyMeshTests {
    @Test("Linked nodes get each other's lines, old and new, and who is there")
    func linked() throws {
        var nodes = TwoNodes()
        try nodes.post("before", at: 0)
        nodes.link()
        try nodes.post("after", at: 1)
        try nodes.meshes[0].setPresence(Data("Ada".utf8), now: nodes.now)
        nodes.exchange()
        #expect(nodes.texts(0) == ["before", "after"])
        #expect(nodes.texts(1) == ["before", "after"])
        #expect(nodes.meshes[1].presences.map(\.body) == [Data("Ada".utf8)])

        // Someone who leaves says so, and someone who vanishes is forgotten.
        try nodes.meshes[0].setPresence(nil, now: nodes.now)
        nodes.exchange()
        #expect(nodes.meshes[1].presences.map(\.body) == [Data()])
        nodes.meshes[0].close(0)
        nodes.wait(1_000)
        #expect(nodes.meshes[1].presences.isEmpty)
    }

    @Test("Someone who stays is repeated before the others forget it")
    func presenceIsRepeated() throws {
        var nodes = TwoNodes()
        nodes.link()
        try nodes.meshes[0].setPresence(Data("Ada".utf8), now: nodes.now)
        for _ in 0..<100 { nodes.wait(60) }
        #expect(nodes.meshes[1].presences.count == 1)
        // The node's own list has to be read again too: another run with the same keys may have been newer.
        #expect(nodes.meshes[0].tick(now: nodes.now + 301).presence)
    }

    @Test("After turning the Lobby off and on, the exchange starts again")
    func leaveAndReturn() throws {
        var nodes = TwoNodes()
        nodes.link()
        nodes.deliver(.leave, to: 1)
        nodes.meshes[0].close(0)
        try nodes.post("alone", at: 1)
        nodes.exchange()
        #expect(nodes.meshes[1].openLinks.isEmpty)
        nodes.meshes[0].open(0, now: nodes.now)
        nodes.exchange()
        #expect(nodes.texts(0) == ["alone"])
        #expect(nodes.meshes[1].openLinks == [0])
    }

    @Test("A node that doesn't acknowledge gets only so much ahead")
    func window() throws {
        var nodes = TwoNodes()
        nodes.link()
        nodes.meshes[0].close(0)
        for number in 0..<1_500 { try nodes.post("\(number) " + String(repeating: "x", count: 600), at: 0) }
        nodes.meshes[0].open(0, now: nodes.now)
        nodes.meshes[1].open(0, now: nodes.now)
        for _ in 0..<8 {
            let messages = [0, 1].map { nodes.meshes[$0].messages(for: 0, now: nodes.now) }
            for node in 0...1 {
                for message in messages[node] where node == 0 || { if case .received = message { false } else { true } }() {
                    nodes.deliver(message, to: 1 - node)
                }
            }
        }
        let limits = nodes.meshes[0].limits
        #expect(nodes.meshes[1].records.count < limits.window / 600 + 2)
        #expect(nodes.meshes[1].records.count > 100)
    }

    @Test("A peer that sends too fast has to wait, and nothing is lost")
    func slowedDown() throws {
        var limits = Mesh.Limits()
        (limits.burst, limits.rate, limits.window) = (50, 10, 2_000)
        limits.comparisonCost = 1
        var nodes = TwoNodes(limits: limits)
        nodes.link()
        for number in 0..<300 { try nodes.post("\(number)", at: 0) }
        nodes.exchange()
        #expect(nodes.texts(1).count < 80)
        for _ in 0..<40 { nodes.wait(1) }
        #expect(nodes.texts(1) == (0..<300).map(String.init))
    }

    @Test("A peer that starts again and again has to wait for the answer, and then gets it")
    func repeatedSessions() throws {
        var nodes = TwoNodes()
        try nodes.post("line", at: 0)
        nodes.link()
        var answers = 0
        for session in 1...30 {
            let time = LobbyMesh<Int>.milliseconds(nodes.now)
            _ = nodes.meshes[0].receive(.hello(version: 1, session: 1_000 + UInt64(session), answering: nil, time: time), from: 0, now: nodes.now)
            answers += nodes.meshes[0].messages(for: 0, now: nodes.now).count
        }
        #expect((1...20).contains(answers))
        // The real peer comes back.
        nodes.meshes[1].close(0)
        nodes.meshes[1].open(0, now: nodes.now)
        nodes.exchange()
        for _ in 0..<300 { nodes.wait(1) }
        try nodes.post("later", at: 0)
        nodes.exchange()
        #expect(nodes.texts(1) == ["line", "later"])
    }

    @Test("Comparing again and again gets no more lines after a while")
    func repeatedComparisons() throws {
        var nodes = TwoNodes()
        try nodes.post("line", at: 0)
        nodes.link()
        var lines = 0
        for _ in 0..<30 {
            _ = nodes.meshes[0].receive(.have(LobbyHoldings(floor: .zero, stamps: [])), from: 0, now: nodes.now)
            for case .records(_, let records) in nodes.meshes[0].messages(for: 0, now: nodes.now) { lines += records.count }
            _ = nodes.meshes[0].receive(.received(UInt64(lines + 1)), from: 0, now: nodes.now)
        }
        #expect((1...20).contains(lines))
    }

    @Test("A peer that replaces the conversation has to slow down, and nothing is lost")
    func replacing() throws {
        var limits = Mesh.Limits()
        (limits.lines, limits.burst, limits.window) = (50, 300, 2_000)
        limits.comparisonCost = 1
        var nodes = TwoNodes(limits: limits)
        for number in 0..<50 { try nodes.post("old \(number)", at: 1) }
        nodes.now += 10
        for number in 0..<50 { try nodes.post("new \(number)", at: 0) }
        nodes.link()
        for _ in 0..<60 { nodes.wait(1) }
        // Each has the same share.
        #expect(nodes.texts(1) == (25..<50).map { "old \($0)" } + (25..<50).map { "new \($0)" })
        for round in 0..<10 { for number in 0..<20 { try nodes.post("\(round) \(number)", at: 0) }; nodes.exchange() }
        #expect(nodes.texts(1).last != "9 19")
        for _ in 0..<120 { nodes.wait(1) }
        #expect(nodes.texts(1) == nodes.texts(0))
        #expect(nodes.texts(1).last == "9 19")
    }

    /// A stranger with any number of identities, who doesn't wait for anything.
    private struct Flood {
        var mesh: Mesh
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var texts: [String] { mesh.records.map { String(decoding: $0.body, as: UTF8.self) } }

        init(_ mesh: Mesh) { self.mesh = mesh }

        mutating func open(_ link: Int, session: UInt64, of peer: String?) {
            mesh.open(link, of: peer, now: now)
            for case .hello(_, let own, _, _) in mesh.messages(for: link, now: now) {
                _ = mesh.receive(.hello(version: 1, session: session, answering: own, time: Mesh.milliseconds(now)), from: link, now: now)
            }
        }

        mutating func send(_ kind: LobbyRecord.Kind, from author: Int, _ number: UInt32, on link: Int) throws {
            let keys = SimulatedKeys(author)
            let stamp = LobbyStamp(time: Mesh.milliseconds(now), run: LobbyRun(author: keys.author, number: 1), number: number)
            let content = LobbyRecord.content(kind, stamp, body: Data("flood".utf8))
            let record = try #require(LobbyRecord(content: content, signature: keys.sign(content)))
            _ = mesh.receive(.records(keys: [keys.publicKeys], records: [record]), from: link, now: now)
        }
    }

    @Test("Who writes most makes room, and what they lost stays away")
    func sharedRoom() throws {
        var limits = Mesh.Limits()
        limits.lines = 10
        var flood = Flood(Mesh(keys: SimulatedKeys(1), run: 1, limits: limits, now: Date(timeIntervalSince1970: 1_800_000_000)))
        for number in 0..<4 { try flood.mesh.post(Data("own \(number)".utf8), now: flood.now) }
        flood.open(0, session: 7, of: nil)
        for number in 1...50 {
            flood.now += 1
            _ = flood.mesh.tick(now: flood.now)
            try flood.send(.line, from: 2, UInt32(number), on: 0)
        }
        #expect(flood.texts == (0..<4).map { "own \($0)" } + Array(repeating: "flood", count: 6))
        #expect(flood.mesh.records.suffix(6).map(\.stamp.number) == Array(45...50))
        // Also after a restart, when there is room again.
        limits.lines = 20
        flood.mesh = Mesh(keys: SimulatedKeys(1), run: 2, saved: flood.mesh.saved, limits: limits, now: flood.now)
        flood.open(0, session: 8, of: nil)
        let old = flood.now
        flood.now -= 10
        try flood.send(.line, from: 2, 40, on: 0)
        flood.now = old
        #expect(flood.mesh.records.count == 10)
        // The others don't offer it again.
        let messages = flood.mesh.messages(for: 0, now: flood.now)
        let ranges = messages.compactMap { if case .have(let holdings) = $0 { holdings.ranges() } else { nil } }.first
        #expect(ranges?[LobbyHoldings.key(LobbyRun(author: SimulatedKeys(2).author, number: 1))] == [1...50])
    }

    @Test("A peer can't bring any number of new people, also not by connecting again", arguments: [LobbyRecord.Kind.line, .presence])
    func manyIdentities(kind: LobbyRecord.Kind) throws {
        var limits = Mesh.Limits()
        (limits.newAuthors, limits.newAuthorsAhead) = (20, 10)
        var flood = Flood(Mesh(keys: SimulatedKeys(1), run: 1, limits: limits, now: Date(timeIntervalSince1970: 1_800_000_000)))
        func count() -> Int { kind == .line ? flood.mesh.records.count : flood.mesh.presences.count }
        for link in 0..<3 {
            flood.open(link, session: UInt64(link) + 7, of: "peer")
            for author in 0..<50 { try flood.send(kind, from: 100 + link * 50 + author, 1, on: link) }
            flood.mesh.close(link)
        }
        #expect(count() == 30)
        // One more every ten seconds, once it has waited for those it was ahead.
        for _ in 0..<50 { flood.now += 1; _ = flood.mesh.tick(now: flood.now) }
        flood.open(3, session: 20, of: "peer")
        for author in 0..<50 { try flood.send(kind, from: 300 + author, 1, on: 3) }
        #expect(count() == 35)
        // Those who are here already go on, and so do other peers.
        if kind == .line {
            try flood.send(.line, from: 300, 2, on: 3)
            #expect(count() == 36)
        }
        flood.open(4, session: 21, of: "other peer")
        try flood.send(kind, from: 400, 1, on: 4)
        #expect(count() == (kind == .line ? 37 : 36))
    }

    @Test("Many people who wrote before all arrive, some later")
    func manyPeople() throws {
        var limits = Mesh.Limits()
        (limits.newAuthors, limits.window) = (20, 1_000)
        var nodes = TwoNodes(limits: limits)
        for author in 100..<160 {
            let keys = SimulatedKeys(author)
            let stamp = LobbyStamp(time: Mesh.milliseconds(nodes.now) - 1_000, run: LobbyRun(author: keys.author, number: 1), number: 1)
            let content = LobbyRecord.content(.line, stamp, body: Data("old".utf8))
            let record = try #require(LobbyRecord(content: content, signature: keys.sign(content)))
            nodes.meshes[0] = Mesh(keys: SimulatedKeys(1), run: 1, saved: {
                var saved = nodes.meshes[0].saved
                saved.lines.append(record)
                saved.keys.append(keys.publicKeys)
                return saved
            }(), limits: limits, now: nodes.now)
        }
        nodes.link()
        #expect((20..<60).contains(nodes.texts(1).count))
        for _ in 0..<600 { nodes.wait(1) }
        #expect(nodes.texts(1).count == 60)
    }

    @Test("One peer alone corrects the clock by less than a day, and not what several agreed on")
    func onePeersClock() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func hello(_ mesh: inout Mesh, _ peer: Int, hours: Double) {
            mesh.open(peer, now: now)
            let time = Mesh.milliseconds(now + hours * 3_600)
            _ = mesh.receive(.hello(version: 1, session: 9, answering: nil, time: time), from: peer, now: now)
        }
        var mesh = Mesh(keys: SimulatedKeys(1), run: 1, now: now)
        hello(&mesh, 1, hours: 30)
        #expect(mesh.clockProblem == nil)
        mesh.close(1)
        hello(&mesh, 2, hours: 3)
        #expect(mesh.clockProblem == .seconds(3 * 3_600))
        mesh.close(2)
        #expect(mesh.clockProblem == .seconds(3 * 3_600))

        // Two that agree may say more than a day, or that this clock is ahead. One of them alone changes nothing.
        mesh = Mesh(keys: SimulatedKeys(1), run: 2, now: now)
        hello(&mesh, 1, hours: -30)
        hello(&mesh, 2, hours: -30.1)
        #expect(mesh.clockProblem == .seconds(-30 * 3_600))
        mesh.close(1)
        _ = mesh.receive(.received(0), from: 2, now: now)
        hello(&mesh, 2, hours: 3)
        #expect(mesh.clockProblem == .seconds(-30 * 3_600))
        // After a restart, one that agrees is enough to keep it.
        var restarted = Mesh(keys: SimulatedKeys(1), run: 3, saved: mesh.saved, now: now)
        hello(&restarted, 1, hours: -30.05)
        #expect(restarted.clockProblem == .seconds(-30 * 3_600))
        // After this clock was set, it counts again.
        _ = mesh.tick(now: now - 3_600)
        hello(&mesh, 2, hours: 3)
        #expect(mesh.clockProblem == .seconds(3 * 3_600))

        // Who leaves no longer counts, also before the next message.
        mesh = Mesh(keys: SimulatedKeys(1), run: 4, now: now)
        for (peer, hours) in [0.0, 30, 30].enumerated() { hello(&mesh, peer, hours: hours) }
        #expect(mesh.clockProblem == .seconds(30 * 3_600))
        mesh.close(2)
        #expect(mesh.clockProblem == nil)
    }

    @Test("A line from a clock that is ahead waits, and an answer to it too")
    func waits() throws {
        var limits = Mesh.Limits()
        limits.clockTolerance = .seconds(30)
        var nodes = TwoNodes(limits: limits)
        nodes.link()
        try nodes.meshes[0].post(Data("question".utf8), now: nodes.now + 50)
        try nodes.post("answer", at: 0)
        nodes.exchange()
        #expect(nodes.shown[1].isEmpty)
        // Also if the program ends in between.
        nodes.meshes[1] = Mesh(
            keys: SimulatedKeys(2), run: 78, saved: nodes.meshes[1].saved, limits: limits, now: nodes.now
        )
        for _ in 0..<30 { nodes.wait(1) }
        #expect(nodes.shown[1] == ["question", "answer"])
    }

    @Test("A clock that is hours off is corrected by the peers")
    func wrongClock() throws {
        for hours in [-3.0, 3.0] {
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            var wrong = Mesh(keys: SimulatedKeys(0), run: 9, now: now + hours * 3_600)
            // Two peers with the right time. What they say besides is not needed here.
            for link in 1...2 {
                wrong.open(link, now: now + hours * 3_600)
                _ = wrong.receive(
                    .hello(version: 1, session: 5, answering: nil, time: 1_800_000_000_000), from: link,
                    now: now + hours * 3_600
                )
            }
            #expect(wrong.clockProblem == .seconds(-hours * 3_600))
            let record = try wrong.post(Data("Hi".utf8), now: now + hours * 3_600)
            #expect(record.stamp.time == 1_800_000_000_000)
        }
    }

    @Test("A clock that is set right while the Lobby runs is right at once, and who is there stays known")
    func clockIsSet() throws {
        // Two nodes, of which the second is three hours slow. Each has its own clock here.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var clocks = [now, now - 10_800]
        var meshes = [0, 1].map { Mesh(keys: SimulatedKeys($0 + 1), run: UInt64($0) + 1, now: clocks[$0]) }
        func exchange() {
            for _ in 0..<10 {
                for node in 0...1 {
                    for message in meshes[node].messages(for: 0, now: clocks[node]) {
                        _ = meshes[1 - node].receive(message, from: 0, now: clocks[1 - node])
                    }
                }
            }
        }
        func wait(_ seconds: Double) {
            for node in 0...1 {
                clocks[node] += seconds
                _ = meshes[node].tick(now: clocks[node])
            }
            exchange()
        }
        for node in 0...1 { meshes[node].open(0, now: clocks[node]) }
        exchange()
        #expect(meshes[1].clockProblem == .seconds(10_800))
        try meshes[1].setPresence(Data("Ada".utf8), now: clocks[1])
        exchange()
        clocks[1] += 10_800
        wait(1)
        #expect(meshes[1].clockProblem == nil)
        #expect(try meshes[1].post(Data("Hi".utf8), now: clocks[1]).stamp.time == 1_800_000_001_000)
        for _ in 0..<20 { wait(60) }
        #expect(meshes[0].presences.count == 1)
        #expect(meshes[0].records.count == 1)
    }

    @Test("Setting a slow clock right loses no line that is young enough")
    func clockIsSetWithOldLines() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var mesh = Mesh(keys: SimulatedKeys(1), run: 1, now: now)
        try mesh.post(Data("old".utf8), now: now)
        // Six days and 23 hours later. The clock is three hours slow until then.
        let later = now + 7 * 86_400 - 3_600
        func greet(session: UInt64, at clock: Date) {
            let time = Int64(later.timeIntervalSince1970 * 1_000)
            _ = mesh.receive(.hello(version: 1, session: session, answering: nil, time: time), from: 0, now: clock)
        }
        _ = mesh.tick(now: later - 10_800)
        mesh.open(0, now: later - 10_800)
        greet(session: 5, at: later - 10_800)
        #expect(mesh.clockProblem == .seconds(10_800))
        _ = mesh.tick(now: later)
        #expect(mesh.records.count == 1)
        greet(session: 6, at: later)
        #expect(mesh.clockProblem == nil)
        _ = mesh.tick(now: later + 1)
        #expect(mesh.records.count == 1)
        _ = mesh.tick(now: later + 3_601)
        for minutes in 1...11 { _ = mesh.tick(now: later + 3_601 + Double(minutes) * 60) }
        #expect(mesh.records.isEmpty)
    }

    @Test("A new line stays, also among lines that are all from a clock that was ahead")
    func postAmongLinesAhead() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var limits = Mesh.Limits()
        limits.lines = 3
        for hours in [2.0, 48.0] {
            var mesh = Mesh(keys: SimulatedKeys(1), run: 1, limits: limits, now: now)
            for number in 0..<3 { try mesh.post(Data("\(number)".utf8), now: now + hours * 3_600) }
            let record = try mesh.post(Data("Hi".utf8), now: now)
            #expect(record.stamp.time == 1_800_000_000_000)
            #expect(mesh.records.contains(record))
            // And so does a line of someone else.
            var nodes = TwoNodes(limits: limits)
            nodes.meshes[0] = mesh
            nodes.now = now + 300
            try nodes.post("Hello", at: 1)
            nodes.link()
            #expect(nodes.texts(0).contains("Hello"))
            #expect(nodes.texts(1).contains("Hi"))
        }
    }

    @Test("One peer with a wrong clock makes no line expire")
    func peerClockIsWrong() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var mesh = Mesh(keys: SimulatedKeys(1), run: 1, now: now)
        try mesh.post(Data("Hi".utf8), now: now)
        mesh.open(0, now: now)
        _ = mesh.receive(.hello(version: 1, session: 5, answering: nil, time: 1_800_700_000_000), from: 0, now: now)
        _ = mesh.tick(now: now + 1)
        #expect(mesh.records.count == 1)
    }

    @Test("Someone who leaves after setting the clock back is gone for the others")
    func signOffAfterCorrection() throws {
        var nodes = TwoNodes()
        // Ahead by a little more than the author's own limit for a clock, and less than the other's.
        try nodes.meshes[0].setPresence(Data("Ada".utf8), now: nodes.now + 590)
        nodes.link()
        #expect(nodes.meshes[1].presences.map(\.body) == [Data("Ada".utf8)])
        try nodes.meshes[0].setPresence(nil, now: nodes.now)
        nodes.exchange()
        #expect(nodes.meshes[1].presences.map(\.body) == [Data()])
    }

    @Test("Someone whose clock was ahead is seen after it was corrected")
    func presenceAfterCorrection() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var mesh = Mesh(keys: SimulatedKeys(1), run: 1, now: now + 10_800)
        try mesh.setPresence(Data("Ada".utf8), now: now + 10_800)
        for link in 1...2 {
            mesh.open(link, now: now + 10_800)
            _ = mesh.receive(
                .hello(version: 1, session: 5, answering: nil, time: 1_800_000_000_000), from: link, now: now + 10_800
            )
        }
        _ = mesh.tick(now: now + 10_801)
        #expect(mesh.presences.map(\.stamp.time) == [1_800_000_001_000])
    }

    @Test("An old line doesn't come again when the clock goes back")
    func expiredStaysAway() throws {
        var nodes = TwoNodes()
        nodes.link()
        try nodes.post("old", at: 0)
        nodes.exchange()
        // Only the second node's clock runs ahead for a moment.
        _ = nodes.meshes[1].tick(now: nodes.now + 8 * 86_400)
        #expect(nodes.texts(1).isEmpty)
        for _ in 0..<30 { nodes.wait(60) }
        #expect(nodes.texts(0) == ["old"])
        #expect(nodes.texts(1).isEmpty)
        try nodes.post("new", at: 0)
        nodes.exchange()
        #expect(nodes.texts(1) == ["new"])
    }

    @Test("Lines stay after a restart and no number is used twice")
    func saved() throws {
        var nodes = TwoNodes()
        nodes.link()
        try nodes.post("one", at: 0)
        nodes.exchange()
        try nodes.post("two", at: 1)
        nodes.exchange()
        let file = try JSONEncoder().encode(nodes.meshes[0].saved)
        nodes.meshes[0] = Mesh(
            keys: SimulatedKeys(1), run: 77, saved: try JSONDecoder().decode(Mesh.Saved.self, from: file), now: nodes.now
        )
        #expect(nodes.texts(0) == ["one", "two"])
        try nodes.post("three", at: 0)
        nodes.meshes[1].close(0)
        nodes.link()
        #expect(nodes.texts(1) == ["one", "two", "three"])
    }

    // MARK: With real keys

    private static func identity(_ byte: UInt8) throws -> LobbyIdentity {
        try LobbyIdentity(peerSeed: Data(repeating: byte, count: 32))
    }

    @Test("The Lobby ID differs from the peer ID")
    func separateIdentity() throws {
        let seed = Data(repeating: 7, count: 32)
        let peer = try NodeKeys(seed: seed).publicKeys
        let lobby = try LobbyIdentity(peerSeed: seed)
        #expect(lobby.author != peer.id)
        #expect(lobby.author == NodePublicKeys(bundle: lobby.publicKeys)?.id)
        for key in [peer.signingKey, peer.encryptionKey] { #expect(lobby.publicKeys.range(of: key) == nil) }
    }

    @Test("Altered lines and lines in someone else's name are refused")
    func forged() throws {
        let (ada, eve) = (try Self.identity(1), try Self.identity(2))
        var nodes = TwoNodes(keys: [ada, eve])
        nodes.link()
        try nodes.post("Hello", at: 0)
        nodes.exchange()
        #expect(nodes.texts(1) == ["Hello"])

        let time = Int64(1_800_000_001_000)
        func content(_ author: Data, _ text: String) -> Data {
            LobbyRecord.content(
                .line, LobbyStamp(time: time, run: LobbyRun(author: author, number: 5), number: 1), body: Data(text.utf8)
            )
        }
        let (genuine, altered) = (content(ada.author, "I agree"), content(ada.author, "I refuse"))
        let records = [
            LobbyRecord(content: altered, signature: try ada.sign(genuine)),
            LobbyRecord(content: genuine, signature: try eve.sign(genuine)),
            LobbyRecord(content: genuine, signature: try ada.keys.sign(genuine, context: "aftertalk.signal.v2")),
            LobbyRecord(content: genuine, signature: Data()),
        ]
        // The right keys, and hers as if they were Ada's.
        nodes.deliver(.records(keys: [ada.publicKeys, eve.publicKeys], records: records.compactMap { $0 }), to: 1)
        #expect(nodes.texts(1) == ["Hello"])
        let good = try #require(LobbyRecord(content: genuine, signature: ada.sign(genuine)))
        nodes.deliver(.records(keys: [], records: [good]), to: 1)
        #expect(nodes.texts(1) == ["Hello", "I agree"])
    }

    @Test("A full history fits the limits of the link")
    func sizes() throws {
        let keys = [try Self.identity(1), try Self.identity(2)]
        var nodes = TwoNodes(keys: keys)
        for _ in 0..<40 { try nodes.post(String(repeating: "x", count: LobbyRecord.maxBodyLength), at: 0) }
        nodes.link()
        #expect(nodes.texts(1).count == 40)
        // 256 KiB is the largest message of the channel, less its encryption (section 4.4).
        for message in nodes.sent.joined() { #expect(try JSONEncoder().encode(message).count < 262_144 - 24) }
        // The worst case: every line from a run of its own.
        let stamps = (0..<4_000).map { LobbyStamp(time: 1, run: LobbyRun(author: keys[0].author, number: $0), number: 1) }
        let have = LobbyMessage.have(LobbyHoldings(floor: stamps[0], stamps: stamps))
        #expect(try JSONEncoder().encode(have).count < 262_144 - 24)
    }

    // MARK: Encoding

    @Test("Records and holdings survive the way, and damaged ones are refused")
    func encoding() throws {
        let run = LobbyRun(author: Data(repeating: 9, count: 32), number: .max)
        let stamp = LobbyStamp(time: 1_800_000_000_123, run: run, number: 7)
        let content = LobbyRecord.content(.line, stamp, body: Data("Hi".utf8))
        #expect(content.count == LobbyRecord.headerLength + 2)
        let record = try #require(LobbyRecord(content: content, signature: Data([1])))
        #expect(record.stamp == stamp)
        #expect(record.body == Data("Hi".utf8))
        #expect(try JSONDecoder().decode(LobbyRecord.self, from: JSONEncoder().encode(record)) == record)
        #expect(LobbyRecord(content: content.prefix(52), signature: Data()) == nil)
        #expect(LobbyRecord(content: Data([3]) + content.dropFirst(), signature: Data()) == nil)
        // The time has 63 bits.
        var late = content
        late[45] = 0xFF
        #expect(LobbyRecord(content: late, signature: Data()) == nil)

        let numbers: [UInt32] = [1, 2, 2, 3, 5, 5, .max - 1, .max, .max]
        let last: ClosedRange<UInt32> = (.max - 1)...(.max)
        let holdings = LobbyHoldings(floor: stamp, stamps: numbers.map { LobbyStamp(time: 1, run: run, number: $0) })
        #expect(holdings.ranges() == [LobbyHoldings.key(run): [1...3, 5...5, last]])
        #expect(LobbyHoldings(floor: stamp, stamps: []).ranges() == [:])
    }
}
