// LobbyPictureTests.swift
// AfterTalkChatTests

import Foundation
import Testing
@testable import AfterTalkChat

/// Nodes whose pictures go through a list of messages, one after the other.
private struct Net {
    typealias Node = LobbyPictures<Int>
    var nodes: [Node]
    let peers: [[Int]]
    var now = ContinuousClock.now
    /// Nodes that answer nothing.
    var silent: Set<Int> = []
    /// Changes what a node sends.
    var tamper: (_ from: Int, _ message: LobbyPictureMessage) -> LobbyPictureMessage = { $1 }
    var sent = 0

    init(_ peers: [[Int]], limits: Node.Limits = .init()) {
        self.peers = peers
        nodes = peers.map { _ in Node(limits: limits) { SimulatedKeys(0).hash($0) } }
        for i in nodes.indices { nodes[i].setLinks(Set(peers[i]), now: now) }
    }

    /// Delivers everything that is underway.
    mutating func run() {
        while true {
            var all: [(from: Int, to: Int, message: LobbyPictureMessage)] = []
            for i in nodes.indices { all += nodes[i].takeMessages().map { (i, $0.link, $0.message) } }
            if all.isEmpty { return }
            for (from, to, message) in all where !silent.contains(from) {
                sent += 1
                nodes[to].receive(tamper(from, message), from: from, blocked: [], now: now)
            }
        }
    }

    mutating func wait(_ seconds: Int) {
        for _ in 0..<seconds {
            now += .seconds(1)
            for i in nodes.indices { nodes[i].tick(now: now) }
            run()
        }
    }

    mutating func note(_ name: LobbyPictureName, _ number: UInt32 = 1, by author: UInt8 = 1) {
        for i in nodes.indices { nodes[i].note(name, in: stamp(number, by: author)) }
    }

    func stamp(_ number: UInt32, by author: UInt8 = 1) -> LobbyStamp {
        LobbyStamp(time: Int64(number), run: LobbyRun(author: Data(repeating: author, count: 32), number: 1), number: number)
    }
}

private func picture(_ shade: UInt8 = 0, width: Int = 320, height: Int = 240) -> (name: LobbyPictureName, bytes: Data) {
    let bytes = Data((0..<width * height).map { UInt8(truncatingIfNeeded: $0 / 7) &+ shade })
    return (LobbyPictureName(hash: SimulatedKeys(0).hash(bytes), width: width, height: height), bytes)
}

/// A picture with a pattern.
func samplePicture(width: Int, height: Int) -> ChatPicture? {
    var rgba: [UInt8] = []
    for i in 0..<width * height { rgba += [UInt8(i % 251), UInt8(i / width % 256), 90, 255] }
    return ChatPicture(rgba: rgba, width: width, height: height)
}

@Suite("Pictures in the Lobby")
struct LobbyPictureTests {
    /// 0 to 1 to 2 to 3, and a circle of 1, 2 and 4.
    private static let peers = [[1], [0, 2, 4], [1, 3, 4], [2], [1, 2]]

    @Test("A picture comes through the nodes in between, and only when somebody wants it")
    func relayed() {
        var net = Net(Self.peers)
        let (name, bytes) = picture()
        net.note(name)
        net.nodes[0].keep(bytes, as: name)
        net.run()
        #expect(net.sent == 0)
        net.nodes[3].want(name, now: net.now)
        net.run()
        #expect(net.nodes[3].takeResults().map(\.bytes) == [bytes])
        #expect(net.nodes[2].bytes(of: name) == bytes && net.nodes[4].bytes(of: name) == nil)
        // From here on also without the first one.
        net.silent = [0]
        net.nodes[4].want(name, now: net.now)
        net.run()
        #expect(net.nodes[4].takeResults().map(\.bytes) == [bytes])
    }

    @Test("A picture that nobody has any more ends the search")
    func gone() {
        var net = Net(Self.peers)
        let (name, _) = picture()
        net.note(name)
        net.nodes[3].want(name, now: net.now)
        net.run()
        net.wait(29)
        #expect(net.nodes[3].takeResults().isEmpty)
        net.wait(2)
        #expect(net.nodes[3].takeResults().map(\.bytes) == [nil])
        #expect(net.sent < 20)
    }

    @Test("Another peer helps when one is silent in the middle, or sends something else")
    func unreliable() {
        for isLiar in [true, false] {
            // 0 wants it, 1 and 2 have it.
            var net = Net([[1, 2], [0], [0]])
            let (name, bytes) = picture()
            net.note(name)
            for i in 1...2 { net.nodes[i].keep(bytes, as: name) }
            net.tamper = { from, message in
                guard case .piece(let name, let offset, let bytes) = message, from == 1, offset > 0 else { return message }
                return .piece(name, offset: isLiar ? offset : 0, bytes: Data(repeating: 9, count: bytes.count))
            }
            net.nodes[0].want(name, now: net.now)
            net.run()
            net.wait(20)
            #expect(net.nodes[0].takeResults().map(\.bytes) == [bytes], "\(isLiar)")
        }
    }

    @Test("Nobody gets or passes on what no line names, more than it says, or the older pictures of one author")
    func limits() {
        var net = Net([[1], [0, 2], [1]])
        let (name, bytes) = picture()
        net.nodes[0].keep(bytes, as: name)
        net.nodes[1].receive(.find(name), from: 2, blocked: [], now: net.now)
        net.nodes[0].receive(.get(name, offset: 0), from: 1, blocked: [], now: net.now)
        #expect(net.nodes[1].takeMessages().isEmpty && net.nodes[0].takeMessages().isEmpty)

        net.note(name)
        net.nodes[0].receive(.get(name, offset: 0), from: 1, blocked: [Data(repeating: 1, count: 32)], now: net.now)
        net.nodes[0].receive(.get(name, offset: -1), from: 1, blocked: [], now: net.now)
        net.nodes[0].receive(.get(name, offset: .max), from: 1, blocked: [], now: net.now)
        #expect(net.nodes[0].takeMessages().isEmpty)

        // Not asked for, too much, or from somebody else.
        net.nodes[1].receive(.piece(name, offset: 0, bytes: bytes), from: 0, blocked: [], now: net.now)
        #expect(net.nodes[1].bytes(of: name) == nil)
        net.nodes[1].want(name, now: net.now)
        net.nodes[1].receive(.found(name), from: 0, blocked: [], now: net.now)
        net.nodes[1].receive(.piece(name, offset: 0, bytes: bytes), from: 2, blocked: [], now: net.now)
        net.nodes[1].receive(.piece(name, offset: 0, bytes: bytes + [0]), from: 0, blocked: [], now: net.now)
        #expect(net.nodes[1].bytes(of: name) == nil)

        for number in UInt32(2)...11 { net.note(picture(UInt8(number)).name, number) }
        #expect(!net.nodes[0].isKnown(name, in: net.stamp(1)))
        #expect(net.nodes[0].isKnown(picture(2).name, in: net.stamp(2)))
        #expect(!net.nodes[0].isKnown(picture(3).name, in: net.stamp(2)))
    }

    @Test("A peer that asks without end is not answered for a while")
    func flood() {
        var net = Net([[1], [0]])
        let (name, bytes) = picture()
        net.note(name)
        net.nodes[0].keep(bytes, as: name)
        for _ in 0..<1_000 { net.nodes[0].receive(.get(name, offset: 0), from: 1, blocked: [], now: net.now) }
        #expect(net.nodes[0].takeMessages().count == 200)
        net.nodes[0].tick(now: net.now)
        net.nodes[0].tick(now: net.now + .seconds(5))
        for _ in 0..<1_000 { net.nodes[0].receive(.get(name, offset: 0), from: 1, blocked: [], now: net.now) }
        #expect(net.nodes[0].takeMessages().count == 20)
    }

    @Test("A picture that a line names with a wrong size does not keep others from getting it")
    func wrongSize() {
        var net = Net([[1], [0]])
        let (name, bytes) = picture()
        net.note(LobbyPictureName(hash: name.hash, width: 10, height: 10), 1, by: 2)
        net.note(name)
        net.nodes[0].keep(bytes, as: name)
        net.nodes[1].want(name, now: net.now)
        net.run()
        #expect(net.nodes[1].takeResults().map(\.bytes) == [bytes])
        for bad in [(0, 1), (1, 0), (321, 1), (1, 241), (-5, 5)] {
            #expect(!LobbyPictureName(hash: name.hash, width: bad.0, height: bad.1).isValid)
        }
    }
}
