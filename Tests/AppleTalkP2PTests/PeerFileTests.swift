// PeerFileTests.swift
// AppleTalkP2PTests
//
// Files between two linked computers (docs/P2P_PROTOCOL.md section 11.9).

#if !os(WASI)

@testable import AfterTalkChat
import Foundation
import HybridCrypto
import Synchronization
import Testing
import ClassicMacFormats
@testable import AppleTalkP2P

private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
    let end = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < end {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return try await condition()
}

@Suite("P2P: Files", .timeLimit(.minutes(2)))
struct PeerFileTests {
    private let person = LobbyPerson(name: "Ada")

    /// A new folder, which the test removes.
    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A file with both forks, in a folder of its own.
    private func makeFile(_ name: String, size: Int, resourceSize: Int = 0, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 8) }).write(to: url)
        var info = FinderInfo()
        info.fileType = FourCharCode("APPL")
        info.creator = FourCharCode("ttxt")
        info.finderFlags = FinderFlags(rawValue: 0x6000) // invisible and with a bundle
        if resourceSize > 0 {
            try MetadataPreserver.writeResourceFork(Data((0..<resourceSize).map { UInt8(truncatingIfNeeded: $0 / 7) }), at: url.path, finderInfo: info)
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 800_000_000)], ofItemAtPath: url.path)
        return url
    }

    /// What one computer sent to the test, which plays the other one.
    private final class Sent: Sendable { let messages = Mutex<[PeerFileMessage]>([]) }

    /// Two linked computers.
    private func pair() async throws -> (nodes: [P2PManager], ids: [NodeIdentity]) {
        let (peers, ids) = (LobbyTestPeers(), try (0..<2).map { _ in try NodeIdentity() })
        let nodes = [peers.node("Anna", trusting: [ids[1]], as: ids[0]), peers.node("Ben", trusting: [ids[0]], as: ids[1])]
        for node in nodes {
            await node.start()
            await node.lobby.setPeople([person])
        }
        for (node, other) in [(nodes[0], ids[1]), (nodes[1], ids[0])] {
            #expect(await eventually { await node.isLobbyPeer(other.lobbyKeys.author) ? await node.lobby.nodes.count == 2 : false })
        }
        return (nodes, ids)
    }

    private func transfer(_ node: P2PManager, _ id: LobbyStamp) async -> LobbyTransfer? { await node.lobbyMail.message(id)?.transfer }

    @Test("A file arrives with both forks, type, creator and date, and only after it was accepted", arguments: [
        (0, 0), (0, 5), (1, 0), (PeerFiles.pieceSize, 0), (PeerFiles.pieceSize, PeerFiles.pieceSize + 1), (1_000_000, 70_000),
    ])
    func arrives(size: Int, resourceSize: Int) async throws {
        let (nodes, _) = try await pair(), folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try makeFile("Read Me", size: size, resourceSize: resourceSize, in: folder)
        let id = try await nodes[0].sendLobbyFile(file, toNodeNamed: "Ben").id
        #expect(await eventually { await transfer(nodes[1], id)?.step == .offered })
        let offer = try #require(await nodes[1].lobbyMail.message(id))
        #expect(offer.text == "Read Me" && offer.file?.size == Int64(size) && offer.file?.resourceSize == Int64(resourceSize))

        let target = folder.appendingPathComponent("In")
        try await nodes[1].files.accept(id, into: target)
        #expect(await eventually { await transfer(nodes[1], id)?.step == .arrived })
        #expect(await eventually { await transfer(nodes[0], id)?.step == .arrived })
        let saved = target.appendingPathComponent("Read Me")
        #expect(await transfer(nodes[1], id)?.path == saved.path)
        #expect(try Data(contentsOf: saved) == Data(contentsOf: file))
        #expect(MetadataPreserver.readResourceFork(at: saved.path) == MetadataPreserver.readResourceFork(at: file.path))
        if resourceSize > 0 {
            let info = try #require(MetadataPreserver.getFinderInfo(at: saved.path))
            #expect(info.fileType == FourCharCode("APPL") && info.creator == FourCharCode("ttxt"))
            #expect(info.finderFlags.rawValue == 0x2000)
        }
        let date = try FileManager.default.attributesOfItem(atPath: saved.path)[.modificationDate] as? Date
        #expect(date == Date(timeIntervalSince1970: 800_000_000))
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).filter { $0.hasSuffix(".part") }.isEmpty)

        // The same name again replaces nothing.
        let second = try await nodes[0].sendLobbyFile(file, toNodeNamed: "Ben").id
        #expect(await eventually { await transfer(nodes[1], second)?.step == .offered })
        try await nodes[1].files.accept(second, into: target)
        #expect(await eventually { await transfer(nodes[1], second)?.step == .arrived })
        #expect(await transfer(nodes[1], second)?.path == target.appendingPathComponent("Read Me 2").path)
        for node in nodes { await node.stop() }
    }

    @Test("Each side hears that the other declined, took back or changed a file")
    func ended() async throws {
        let (nodes, _) = try await pair(), folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try makeFile("a.txt", size: 10, in: folder), target = folder.appendingPathComponent("In")
        func offer() async throws -> LobbyStamp {
            let id = try await nodes[0].sendLobbyFile(file, toNodeNamed: "Ben").id
            #expect(await eventually { await transfer(nodes[1], id)?.step == .offered })
            return id
        }
        let declined = try await offer()
        await nodes[1].files.stop(declined)
        #expect(await eventually { await transfer(nodes[0], declined)?.reason == .declined })

        let takenBack = try await offer()
        await nodes[0].files.stop(takenBack)
        #expect(await eventually { await transfer(nodes[1], takenBack)?.reason == .withdrawn })
        try await nodes[1].files.accept(takenBack, into: target)
        #expect(await eventually { await transfer(nodes[1], takenBack)?.step == .ended })

        let changed = try await offer()
        // As long as before, with the old date.
        try Data("0123456789".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 800_000_000)], ofItemAtPath: file.path)
        try await nodes[1].files.accept(changed, into: target)
        #expect(await eventually { await transfer(nodes[1], changed)?.reason == .gone })
        #expect(await eventually { await transfer(nodes[0], changed)?.reason == .gone })

        let deleted = try await offer()
        try FileManager.default.removeItem(at: file)
        try await nodes[1].files.accept(deleted, into: target)
        #expect(await eventually { await transfer(nodes[1], deleted)?.reason == .gone })
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)

        await #expect(throws: PeerFileError.self) { try await nodes[0].sendLobbyFile(target, toNodeNamed: "Ben") }
        for node in nodes { await node.stop() }
    }

    @Test("Files go only to trusted peers, and only they can offer some")
    func strangers() async throws {
        let (peers, ids) = (LobbyTestPeers(), try (0..<3).map { _ in try NodeIdentity() }), folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let nodes = [
            peers.node("Anna", trusting: [ids[1]], as: ids[0]), peers.node("Ben", trusting: [ids[0], ids[2]], as: ids[1]),
            peers.node("Cleo", trusting: [ids[1]], as: ids[2]),
        ]
        for node in nodes {
            await node.start()
            await node.lobby.setPeople([person])
        }
        for node in nodes { #expect(await eventually { await node.lobby.nodes.count == 3 }) }
        let file = try makeFile("a.txt", size: 10, in: folder)
        await #expect(throws: LobbyService.Problem.notTrusted) { try await nodes[0].sendLobbyFile(file, toNodeNamed: "Cleo") }
        // One that says Cleo is a peer.
        let cleo = ids[2].lobbyKeys.author
        await nodes[0].lobbyMail.setPeers([cleo])
        _ = try await nodes[0].files.offer(file, to: person, at: cleo, named: "Cleo", as: person)
        try await nodes[0].sendLobbyMessage("Did you get it?", toNodeNamed: "Cleo")
        #expect(await eventually { await !nodes[2].lobbyMail.messages.isEmpty })
        #expect(await nodes[2].lobbyMail.messages.map(\.text) == ["Did you get it?"])
        for node in nodes { await node.stop() }
    }

    @Test("A transfer goes on from where it was after a lost connection")
    func resumes() async throws {
        let (nodes, ids) = try await pair(), folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try makeFile("a.bin", size: 300_000, in: folder), content = try Data(contentsOf: file)
        let id = try await nodes[0].sendLobbyFile(file, toNodeNamed: "Ben").id
        #expect(await eventually { await transfer(nodes[1], id)?.step == .offered })
        for node in nodes { await node.stop() }

        // From here on the test plays Anna.
        let (files, mail, anna) = (nodes[1].files, nodes[1].lobbyMail, ids[0].lobbyKeys.author)
        let target = folder.appendingPathComponent("In")
        try await files.accept(id, into: target)
        #expect(await transfer(nodes[1], id)?.step == .accepted)
        let sent = Sent(), first = UUID(), piece = PeerFiles.pieceSize
        await files.connect(first, to: anna) { message in sent.messages.withLock { $0.append(message) } }
        // Anna drops what comes before she knows who asks.
        #expect(sent.messages.withLock { $0.isEmpty })
        await files.resume(first)
        #expect(sent.messages.withLock { $0.first } == .get(id, at: 0, count: piece))
        #expect(sent.messages.withLock { $0.count } == 7)
        await files.receive(.piece(id, at: 0, content.prefix(piece)), from: first)
        #expect(await mail.progress[id] == Int64(piece))
        // Not the next one, from someone else, and more than was asked for.
        await files.receive(.piece(id, at: 0, content.prefix(piece)), from: first)
        await files.receive(.piece(id, at: Int64(piece), content.prefix(piece)), from: UUID())
        await files.receive(.piece(id, at: Int64(piece), content + content), from: first)
        #expect(await mail.progress[id] == Int64(piece))
        await files.disconnect(first)
        #expect(await mail.progress[id] == nil)

        sent.messages.withLock { $0 = [] }
        let second = UUID()
        await files.connect(second, to: anna) { message in sent.messages.withLock { $0.append(message) } }
        await files.resume(second)
        #expect(sent.messages.withLock { $0.first } == .get(id, at: Int64(piece), count: piece))
        for offset in stride(from: piece, to: content.count, by: piece) {
            await files.receive(.piece(id, at: Int64(offset), content.dropFirst(offset).prefix(piece)), from: second)
        }
        #expect(await transfer(nodes[1], id)?.step == .arrived)
        #expect(sent.messages.withLock { $0.last } == .arrived(id))
        #expect(try Data(contentsOf: target.appendingPathComponent("a.bin")) == content)
    }

    @Test("Pieces are asked for in their order when one arrives during a request")
    func requestsInOrder() async throws {
        let (nodes, ids) = try await pair(), folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try makeFile("a.bin", size: 600_000, in: folder), content = try Data(contentsOf: file)
        let id = try await nodes[0].sendLobbyFile(file, toNodeNamed: "Ben").id
        #expect(await eventually { await transfer(nodes[1], id)?.step == .offered })
        for node in nodes { await node.stop() }

        let files = nodes[1].files, sent = Sent(), link = UUID(), piece = PeerFiles.pieceSize
        try await files.accept(id, into: folder.appendingPathComponent("In"))
        await files.connect(link, to: ids[0].lobbyKeys.author) { message in
            // The first piece is here before the second request has left.
            if message == .get(id, at: Int64(piece), count: piece) {
                await files.receive(.piece(id, at: 0, content.prefix(piece)), from: link)
            }
            sent.messages.withLock { $0.append(message) }
        }
        await files.resume(link)
        let expected = (0...PeerFiles.window).map { PeerFileMessage.get(id, at: Int64($0 * piece), count: piece) }
        #expect(sent.messages.withLock { $0 } == expected)
    }

    @Test("Of many accepted files only some come at a time, and each that ends makes room for another")
    func manyFiles() async throws {
        let (nodes, ids) = try await pair(), folder = try makeFolder(), most = PeerFiles.maxFiles
        defer { try? FileManager.default.removeItem(at: folder) }
        var offers: [LobbyStamp] = []
        for number in 0..<most + 3 {
            offers.append(try await nodes[0].sendLobbyFile(makeFile("\(number)", size: 10, in: folder), toNodeNamed: "Ben").id)
        }
        let all = offers
        #expect(await eventually {
            for id in all where await transfer(nodes[1], id)?.step != .offered { return false }
            return true
        })
        for node in nodes { await node.stop() }

        let files = nodes[1].files, sent = Sent(), link = UUID(), target = folder.appendingPathComponent("In")
        func asked() -> [LobbyStamp] {
            sent.messages.withLock { $0.compactMap { if case .get(let id, _, _) = $0 { id } else { nil } } }
        }
        // Accepted while the peer is away, and while it is there.
        for id in all.dropLast() { try await files.accept(id, into: target) }
        await files.connect(link, to: ids[0].lobbyKeys.author) { message in sent.messages.withLock { $0.append(message) } }
        await files.resume(link)
        try await files.accept(all[most + 2], into: target)
        #expect(asked() == Array(all.prefix(most)))
        #expect(await nodes[1].lobbyMail.progress[all[most]] == nil)

        // One arrives, one is stopped, and one is taken back.
        await files.receive(.piece(all[0], at: 0, try Data(contentsOf: folder.appendingPathComponent("0"))), from: link)
        #expect(await transfer(nodes[1], all[0])?.step == .arrived)
        #expect(asked() == Array(all.prefix(most + 1)))
        await files.stop(all[1])
        #expect(asked() == Array(all.prefix(most + 2)))
        await files.receive(.ended(all[2], .withdrawn), from: link)
        #expect(asked() == all)
    }

    @Test("All files go on when the next connection comes while the last one is ending")
    func linksOverlap() async throws {
        let (nodes, ids) = try await pair(), folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var offers: [LobbyStamp] = []
        for number in 0..<PeerFiles.maxFiles {
            offers.append(try await nodes[0].sendLobbyFile(makeFile("\(number)", size: 10, in: folder), toNodeNamed: "Ben").id)
        }
        let all = offers
        #expect(await eventually {
            for id in all where await transfer(nodes[1], id)?.step != .offered { return false }
            return true
        })
        for node in nodes { await node.stop() }

        let files = nodes[1].files, anna = ids[0].lobbyKeys.author, target = folder.appendingPathComponent("In")
        for id in all { try await files.accept(id, into: target) }
        var link = UUID()
        await files.connect(link, to: anna) { _ in }
        await files.resume(link)
        // The two meet at another place each time.
        for _ in 0..<50 {
            let sent = Sent(), next = UUID(), old = link
            async let end: Void = files.disconnect(old)
            await files.connect(next, to: anna) { message in sent.messages.withLock { $0.append(message) } }
            await files.resume(next)
            await end
            let asked = sent.messages.withLock { $0.compactMap { if case .get(let id, _, _) = $0 { id } else { nil } } }
            #expect(Set(asked) == Set(all))
            link = next
        }
        await files.disconnect(link)
    }

    @Test("A peer gets nothing but the file that it was offered")
    func onlyWhatWasOffered() async throws {
        let (nodes, ids) = try await pair(), folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try makeFile("a.bin", size: 100, in: folder)
        let id = try await nodes[0].sendLobbyFile(file, toNodeNamed: "Ben").id
        #expect(await eventually { await transfer(nodes[1], id)?.step == .offered })
        for node in nodes { await node.stop() }

        let sent = Sent(), (ben, other) = (UUID(), UUID()), files = nodes[0].files
        await files.connect(ben, to: ids[1].lobbyKeys.author) { message in sent.messages.withLock { $0.append(message) } }
        await files.connect(other, to: Data(count: 32)) { message in sent.messages.withLock { $0.append(message) } }
        await files.receive(.get(id, at: 0, count: 100), from: other)
        await files.receive(.arrived(id), from: other)
        #expect(sent.messages.withLock { $0 } == [.ended(id, .gone)])
        #expect(await transfer(nodes[0], id)?.step == .offered)
        sent.messages.withLock { $0 = [] }
        for (offset, count) in [(-1, 10), (0, 0), (0, -5), (0, 101), (100, 1), (Int64.max, 1), (Int64.min, 1), (0, .max)] as [(Int64, Int)] {
            await files.receive(.get(id, at: offset, count: count), from: ben)
        }
        #expect(sent.messages.withLock { $0 }.isEmpty)
        await files.receive(.get(id, at: 90, count: 10), from: ben)
        await files.receive(.get(id, at: 0, count: 10), from: ben)
        let content = try Data(contentsOf: file)
        #expect(await eventually { sent.messages.withLock { $0.count } == 2 })
        #expect(sent.messages.withLock { $0 } == [.piece(id, at: 90, content.suffix(10)), .piece(id, at: 0, content.prefix(10))])
        // A piece for a file that goes out.
        await files.receive(.piece(id, at: 0, Data([1])), from: ben)
        #expect(try Data(contentsOf: file).count == 100)

        // Another file in its place, as long and as old, stays here.
        await files.disconnect(ben)
        try Data(count: 100).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 800_000_000)], ofItemAtPath: file.path)
        sent.messages.withLock { $0 = [] }
        await files.connect(ben, to: ids[1].lobbyKeys.author) { message in sent.messages.withLock { $0.append(message) } }
        await files.receive(.get(id, at: 0, count: 100), from: ben)
        #expect(await eventually { await transfer(nodes[0], id)?.step == .ended })
        #expect(await eventually { sent.messages.withLock { $0 } == [.ended(id, .gone)] })
    }

    @Test("A peer that was away hears how a file ended, and a stopped one can be saved after all")
    func endedWhileAway() async throws {
        let (nodes, ids) = try await pair(), folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try makeFile("a.bin", size: 100, in: folder)
        let id = try await nodes[0].sendLobbyFile(file, toNodeNamed: "Ben").id
        let other = try await nodes[0].sendLobbyFile(file, toNodeNamed: "Ben").id
        #expect(await eventually { await transfer(nodes[1], other)?.step == .offered })
        for node in nodes { await node.stop() }

        await nodes[1].files.stop(id)
        await nodes[0].files.stop(other)
        let (anna, ben) = (nodes[0].files, nodes[1].files), (toBen, toAnna) = (UUID(), UUID())
        await anna.connect(toBen, to: ids[1].lobbyKeys.author) { await ben.receive($0, from: toAnna) }
        await ben.connect(toAnna, to: ids[0].lobbyKeys.author) { await anna.receive($0, from: toBen) }
        await anna.resume(toBen)
        await ben.resume(toAnna)
        #expect(await transfer(nodes[0], id)?.reason == .declined)
        #expect(await transfer(nodes[1], other)?.reason == .withdrawn)

        try await ben.accept(id, into: folder.appendingPathComponent("In"))
        #expect(await eventually { await transfer(nodes[0], id)?.step == .arrived })
        #expect(await transfer(nodes[1], id)?.step == .arrived)
    }

    @Test("Without a name, a file that waits for an answer is declined before one's own offer is taken back")
    func stopPrefersOffersFromThere() async throws {
        let (nodes, _) = try await pair(), folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let own = try await nodes[1].sendLobbyFile(makeFile("own", size: 1, in: folder), toNodeNamed: "Anna").id
        let offer = try await nodes[0].sendLobbyFile(makeFile("theirs", size: 1, in: folder), toNodeNamed: "Ben").id
        #expect(await eventually { await transfer(nodes[1], offer)?.step == .offered })
        #expect(try await nodes[1].stopLobbyFile(ofNodeNamed: "Anna").id == offer)
        #expect(try await nodes[1].stopLobbyFile(ofNodeNamed: "Anna").id == own)
        for node in nodes { await node.stop() }
    }

    @Test("Names from another computer stay in the folder", arguments: [
        ("../../etc/passwd", "_.:..:etc:passwd"), (".bashrc", "_bashrc"), ("a\u{202E}txt.exe", "atxt.exe"), ("..", "_."), ("a\\b\nc", "a-b c"),
    ])
    func names(name: String, safe: String) throws {
        #expect(LobbyFile.safeName(name) == safe)
        let long = try #require(LobbyFile.safeName(String(repeating: "é", count: 300) + ".sit"))
        #expect(long.utf8.count <= 200 && long.hasSuffix("é.sit"))
    }
}

#endif
