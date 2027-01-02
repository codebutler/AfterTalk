// LobbySimulationTests.swift
// AfterTalkChatTests
//
// Runs the Lobby on fifty nodes at once, with links that come and go, slow links, computers that crash
// or lose their files, wrong clocks and copied keys. There is no network: time and chance are the
// test's own, so a failure can be repeated with its seed.

import Dispatch
import Foundation
import Testing
@testable import AfterTalkChat

/// SplitMix64 (Steele, Lea and Flood, 2014).
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Keys that only look like some. The real ones have their own tests.
struct SimulatedKeys: LobbyKeys {
    let publicKeys: Data
    init(_ number: Int) {
        publicKeys = Data(repeating: 0xA0, count: 28) + Data([0, 0, UInt8(number >> 8), UInt8(number & 0xFF)])
    }
    var author: Data { publicKeys }
    func sign(_ content: Data) -> Data { publicKeys + Data(content.suffix(8)) }
    func hash(_ data: Data) -> Data {
        // FNV-1a, four times.
        let hash = data.reduce(0xCBF2_9CE4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
        return Data((0..<32).map { UInt8(truncatingIfNeeded: hash >> UInt64($0 % 8 * 8)) })
    }
    func author(of publicKeys: Data) -> Data? { publicKeys.count == 32 ? publicKeys : nil }
    func isValid(_ signature: Data, for content: Data, publicKeys: Data) -> Bool {
        signature == publicKeys + Data(content.suffix(8))
    }
    func seal(_ plaintext: Data, to publicKeys: Data) -> Data { Data([1]) + publicKeys + plaintext }
    func open(_ sealed: Data) -> Data? {
        sealed.dropFirst().starts(with: publicKeys) ? Data(sealed.dropFirst(1 + publicKeys.count)) : nil
    }
}

/// What a simulated person writes: a new line, or an answer to the last one on the screen.
private struct Text: Codable { let answers: LobbyStamp?; let number: Int }

private final class Simulation {
    struct Pair: Hashable { let a: Int, b: Int }
    struct Node {
        var mesh: LobbyMesh<Int>
        var isRunning = true
        /// Seconds that the clock is ahead.
        var clock: Double
        /// What the last save wrote.
        var file: LobbyMesh<Int>.Saved?
        /// Since the start of the program.
        var shown: Set<LobbyStamp> = []
        var lastShown: LobbyStamp?
    }
    struct Delivery { let time: Double; let from: Int; let to: Int; let link: Int; let message: LobbyMessage }

    let seed: UInt64
    var random: SeededGenerator
    let limits: LobbyMesh<Int>.Limits
    var now: Double = 1_800_000_000
    var nodes: [Node] = []
    /// Pairs of friends, and the number of the link while it is up. A new link has a new number, and
    /// what was on its way on the old one is lost.
    var links: [Pair: Int?] = [:]
    var friends: [Pair] = []
    var nextLink = 0
    /// The latest first.
    var underway: [Delivery] = []
    var lastArrival: [String: Double] = [:]

    var posted: [(stamp: LobbyStamp, by: Int, answers: LobbyStamp?)] = []
    /// Questions with a time in the far future. Most nodes show them when it has come.
    var early: Set<LobbyStamp> = []
    var crashedAfterPosting: Set<LobbyStamp> = []
    var problems: [String] = []
    var crossings: [String: Int] = [:]
    var repeatedCrossings = 0
    var recordCount = 0

    init(seed: UInt64, count: Int, friendsEach: Int, limits: LobbyMesh<Int>.Limits) {
        self.seed = seed
        self.limits = limits
        random = SeededGenerator(state: seed)
        for index in 0..<count {
            // Two computers share the keys of a third: restored from the same backup.
            let keys = SimulatedKeys(index < 3 ? 0 : index)
            // Most clocks are right within seconds, some are minutes off, and a few by more than allowed.
            let clock: Double = switch index % 10 {
            case 7: .random(in: -300...300, using: &random)
            case 8: -.random(in: 1_000...7_200, using: &random)
            case 9: .random(in: 700...3_600, using: &random)
            default: .random(in: -2...2, using: &random)
            }
            let mesh = LobbyMesh<Int>(
                keys: keys, run: random.next(), limits: limits, now: Date(timeIntervalSince1970: now + clock)
            )
            nodes.append(Node(mesh: mesh, clock: clock))
            // Everyone knows someone who was there before, so all are connected in some way.
            var known: Set<Int> = []
            if index > 0 { known.insert(.random(in: 0..<index, using: &random)) }
            for _ in 0..<friendsEach / 2 where index > 0 { known.insert(.random(in: 0..<index, using: &random)) }
            for other in known.sorted() { friends.append(Pair(a: other, b: index)) }
        }
        for pair in friends { links[pair] = .some(nil) }
    }

    func date(_ node: Int) -> Date { Date(timeIntervalSince1970: now + nodes[node].clock) }
    func other(_ pair: Pair, _ node: Int) -> Int { pair.a == node ? pair.b : pair.a }

    // MARK: Events

    func connect(_ pair: Pair) {
        guard case .some(.none) = links[pair], nodes[pair.a].isRunning, nodes[pair.b].isRunning else { return }
        nextLink += 1
        links[pair] = nextLink
        for node in [pair.a, pair.b] {
            nodes[node].mesh.open(nextLink, now: date(node))
            flush(node)
        }
    }

    func disconnect(_ pair: Pair) {
        guard let link = links[pair] ?? nil else { return }
        links[pair] = .some(nil)
        underway.removeAll { $0.link == link }
        for node in [pair.a, pair.b] { nodes[node].mesh.close(link) }
    }

    func stop(_ node: Int) {
        guard nodes[node].isRunning else { return }
        for pair in friends where pair.a == node || pair.b == node { disconnect(pair) }
        nodes[node].isRunning = false
        // What it wrote and could not pass on may be gone.
        let saved = Set(nodes[node].file?.lines.map(\.stamp) ?? [])
        for post in posted where post.by == node && !saved.contains(post.stamp) { crashedAfterPosting.insert(post.stamp) }
    }

    func start(_ node: Int, losingFiles: Bool) {
        guard !nodes[node].isRunning else { return }
        if losingFiles {
            nodes[node].file = nil
            for post in posted where post.by == node { crashedAfterPosting.insert(post.stamp) }
        }
        nodes[node].isRunning = true
        nodes[node].mesh = LobbyMesh(
            keys: SimulatedKeys(node < 3 ? 0 : node), run: random.next(), saved: nodes[node].file, limits: limits,
            now: date(node)
        )
        nodes[node].shown = []
        nodes[node].lastShown = nil
        var news = LobbyMesh<Int>.News()
        news.lines = nodes[node].mesh.records
        show(news, at: node)
    }

    func post(_ node: Int) {
        guard nodes[node].isRunning else { return }
        let answers = Bool.random(using: &random) ? nodes[node].lastShown : nil
        let body = try! JSONEncoder().encode(Text(answers: answers, number: posted.count))
        let record = try! nodes[node].mesh.post(body, now: date(node))
        posted.append((record.stamp, node, answers))
        if let answers, answers >= record.stamp {
            // Only right for a question from a clock that was far ahead and has been corrected meanwhile.
            let time = date(node).timeIntervalSince1970 + Double((nodes[node].mesh.clockProblem ?? .zero).components.seconds)
            if Double(answers.time) / 1_000 < time + 1_199 { problems.append("An answer sorts before its question.") }
            early.insert(answers)
        }
        var news = LobbyMesh<Int>.News()
        news.lines = [record]
        show(news, at: node)
        flush(node)
    }

    func show(_ news: LobbyMesh<Int>.News, at index: Int) {
        for record in news.lines {
            if !nodes[index].shown.insert(record.stamp).inserted { problems.append("Node \(index) shows a line twice.") }
            nodes[index].lastShown = record.stamp
            if let answered = try? JSONDecoder().decode(Text.self, from: record.body).answers,
               !early.contains(answered) {
if !nodes[index].shown.contains(answered) {
                    let early = Early(node: index, run: nodes[index].mesh.run, question: answered)
                    if answeredFirst.insert(early).inserted { unanswered.append((index, answered)) }
                }
            }
        }
    }

    /// Notes answers that come without their question because a node on the way had dropped that to make room.
    /// Then the sender has no question, or got it later too.
    func noteDropped(_ message: LobbyMessage, from sender: Int, to index: Int) {
        guard case .records(_, let records) = message else { return }
        for record in records where record.kind == .line {
            guard let question = try? JSONDecoder().decode(Text.self, from: record.body).answers,
                  !nodes[index].shown.contains(question),
                  !nodes[sender].mesh.records.contains(where: { $0.stamp == question })
                    || answeredFirst.contains(Early(node: sender, run: nodes[sender].mesh.run, question: question))
            else { continue }
            answeredFirst.insert(Early(node: index, run: nodes[index].mesh.run, question: question))
        }
    }
    struct Early: Hashable { let node: Int, run: LobbyRun, question: LobbyStamp }
    /// Who showed an answer without its question.
    var answeredFirst: Set<Early> = []
    /// Answers that were shown without their question. It must not come later.
    var unanswered: [(node: Int, question: LobbyStamp)] = []

    func flush(_ node: Int) {
        for pair in friends where pair.a == node || pair.b == node {
            guard let link = links[pair] ?? nil else { continue }
            let to = other(pair, node)
            for message in nodes[node].mesh.messages(for: link, now: date(node)) {
                if case .records(_, let records) = message {
                    for record in records {
                        recordCount += 1
                        if record.kind == .line {
                            let key = "\(link) \(node) \(record.stamp.run.number) \(record.stamp.number)"
                            crossings[key, default: 0] += 1
                            if crossings[key]! > 1 { repeatedCrossings += 1 }
                        }
                    }
                }
                // Some links are slow, and all of them vary. Order is kept.
                let slow = (pair.a + pair.b) % 7 == 0
                let direction = "\(link) \(node)"
                let arrival = max(
                    now + .random(in: 0.02...(slow ? 8 : 0.5), using: &random), (lastArrival[direction] ?? 0) + 0.001
                )
                lastArrival[direction] = arrival
                // The next one is last.
                var (low, high) = (0, underway.count)
                while low < high {
                    let middle = (low + high) / 2
                    if underway[middle].time > arrival { low = middle + 1 } else { high = middle }
                }
                underway.insert(Delivery(time: arrival, from: node, to: to, link: link, message: message), at: low)
            }
        }
    }

    /// Lets time pass, with what arrives and the ticks meanwhile.
    func run(for seconds: Double, tick: Double = 1) {
        let end = now + seconds
        while now < end {
            let next = min(now + tick, end)
            while let delivery = underway.last, delivery.time <= next {
                underway.removeLast()
                now = delivery.time
                noteDropped(delivery.message, from: delivery.from, to: delivery.to)
                let news = nodes[delivery.to].mesh.receive(delivery.message, from: delivery.link, now: date(delivery.to))
                show(news, at: delivery.to)
                flush(delivery.to)
            }
            now = next
            for node in nodes.indices where nodes[node].isRunning {
                show(nodes[node].mesh.tick(now: date(node)), at: node)
                flush(node)
            }
        }
    }

    func chance(_ probability: Double) -> Bool { Double.random(in: 0..<1, using: &random) < probability }

    /// One round of what goes wrong in life.
    func disturb() {
        for pair in friends {
            if (links[pair] ?? nil) == nil { if chance(0.4) { connect(pair) } } else if chance(0.1) { disconnect(pair) }
        }
        for node in nodes.indices {
            if nodes[node].isRunning {
                if chance(0.1) { nodes[node].file = nodes[node].mesh.saved }
                if chance(0.01) { stop(node) }
            } else if chance(0.3) {
                start(node, losingFiles: chance(0.2))
            }
        }
    }

    /// Everything works again.
    func repair() {
        for node in nodes.indices { start(node, losingFiles: false) }
        for pair in friends { connect(pair) }
    }

    // MARK: Checks

    /// The lines of all nodes are the same. When there are too many, those who wrote most have lost their oldest.
    func check() {
        let all = nodes.map { Set($0.mesh.records.map(\.stamp)) }
        let union = all.reduce(into: Set()) { $0.formUnion($1) }
        for (index, lines) in all.enumerated() where lines != union {
            problems.append("Node \(index) has \(lines.count) of \(union.count) lines.")
        }
        let byAuthor = Dictionary(grouping: union, by: \.run.author)
        let most = byAuthor.values.map(\.count).max() ?? 0
        let limit = Int64((now - 7 * 86_400) * 1_000)
        for post in posted where !union.contains(post.stamp) && !crashedAfterPosting.contains(post.stamp) {
            let others = byAuthor[post.stamp.run.author] ?? []
            let isTooMany = union.count >= limits.lines && others.count >= most - 1 && others.allSatisfy { $0 > post.stamp }
            if !isTooMany, post.stamp.time > limit + 10_000_000 { problems.append("A line of node \(post.by) is lost.") }
        }
        for item in unanswered where nodes[item.node].shown.contains(item.question) {
            problems.append("Node \(item.node) shows an answer before its question.")
        }
    }
}

@Suite("Lobby on many nodes")
struct LobbySimulationTests {
    /// Set `LOBBY_SIMULATIONS` to run more than two.
    static let seeds = 1...max(2, ProcessInfo.processInfo.environment["LOBBY_SIMULATIONS"].flatMap(UInt64.init) ?? 2)

    @Test("Fifty nodes agree after dropped links, crashes and lost files", arguments: seeds)
    func fiftyNodes(seed: UInt64) async {
        // It computes for seconds, which would hold up other tests on Swift's own threads.
        let simulation = await withCheckedContinuation { done in
            DispatchQueue(label: "lobby-simulation").async { done.resume(returning: Result(Self.simulate(seed))) }
        }
        #expect(simulation.problems.isEmpty, "Seed \(seed): \(simulation.problems.prefix(20))")
        #expect(simulation.repeatedCrossings == 0)
        #expect(simulation.isEveryoneInformed)
    }

    private struct Result: Sendable {
        let problems: [String]
        let repeatedCrossings: Int
        let isEveryoneInformed: Bool

        init(_ simulation: Simulation) {
            problems = Set(simulation.problems).sorted()
            repeatedCrossings = simulation.repeatedCrossings
            isEveryoneInformed = simulation.nodes.allSatisfy { !$0.mesh.records.isEmpty }
        }
    }

    private static func simulate(_ seed: UInt64) -> Simulation {
        var limits = LobbyMesh<Int>.Limits()
        // Odd seeds also drop lines to make room.
        limits.lines = seed % 2 == 0 ? 2_000 : 120
        let simulation = Simulation(seed: seed, count: 50, friendsEach: 4, limits: limits)
        for round in 0..<25 {
            simulation.disturb()
            for _ in 0..<8 { simulation.post(.random(in: 0..<50, using: &simulation.random)) }
            // Mostly seconds, sometimes a quarter of an hour, in which clocks and comparisons matter.
            simulation.run(for: round % 10 == 9 ? 900 : 20, tick: round % 10 == 9 ? 30 : 2)
        }
        simulation.repair()
        // The clock that is an hour ahead catches up, and all have compared twice.
        simulation.run(for: 5_400, tick: 60)
        simulation.check()
        return simulation
    }
}
