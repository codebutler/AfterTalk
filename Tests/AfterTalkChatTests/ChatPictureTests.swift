// ChatPictureTests.swift
// AfterTalkChatTests

import AppleTalkCore
import Foundation
import Testing
import TestSupport
@testable import AfterTalkChat
import ClassicMacFormats
import Utilities

@Suite("Pictures in a room", .timeLimit(.minutes(1)))
struct ChatPictureTests {
    private static func plain(_ width: Int, _ height: Int, _ dot: [UInt8] = [0xFF, 0, 0, 0xFF]) -> ChatPicture? {
        ChatPicture(rgba: Array(repeating: dot, count: max(0, width * height)).flatMap { $0 }, width: width, height: height)
    }

    @Test("A picture keeps its shape when it is made smaller", arguments: [
        (640, 480, 640, 480, 200, 150), (1280, 480, 640, 240, 200, 75), (100, 2000, 24, 480, 7, 150), (3, 2, 3, 2, 3, 2),
        (2000, 1, 640, 1, 200, 1),
    ])
    func sizes(width: Int, height: Int, keptWidth: Int, keptHeight: Int, macWidth: Int, macHeight: Int) throws {
        let picture = try #require(Self.plain(width, height))
        #expect(picture.size == .init(width: keptWidth, height: keptHeight))
        #expect(picture.rgb == Array(repeating: [0xFF, 0, 0] as [UInt8], count: keptWidth * keptHeight).flatMap { $0 })
        #expect(ChatPicture.macSize(of: picture.size) == .init(width: macWidth, height: macHeight))
    }

    @Test func numbersThatDoNotFitAreRefused() {
        #expect(ChatPicture(rgba: [0, 0, 0], width: 1, height: 1) == nil)
        #expect(ChatPicture(rgba: [], width: 0, height: 5) == nil)
        #expect(ChatPicture(rgba: [1, 2, 3, 4], width: -1, height: -1) == nil)
        #expect(ChatPicture(file: Data("Hello".utf8)) == nil)
        #expect(ChatPicture(file: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) == nil)
    }

    @Test func aScreenshotOfA5KDisplayIsTaken() throws {
        let file = try #require(MacIconParser.encodePNG(rgba: Data(repeating: 0xFF, count: 5_120 * 16 * 4), width: 5_120, height: 16))
        #expect(ChatPicture(file: file)?.size == .init(width: 640, height: 2))
        // One that says that it is 8K is refused before anything is unpacked.
        var large = [UInt8](file)
        large.replaceSubrange(16..<24, with: [0, 0, 0x1E, 0, 0, 0, 0x10, 0xE0])
        #expect(ChatPicture(file: Data(large)) == nil)
    }

    @Test func whatIsTransparentIsWhite() throws {
        let picture = try #require(ChatPicture(rgba: [0, 0, 0, 0, 0, 0, 0, 0xFF], width: 2, height: 1))
        #expect(picture.rgb == [0xFF, 0xFF, 0xFF, 0, 0, 0])
        // A set bit is black, and a row is a whole number of words.
        #expect(picture.macDots(.blackAndWhite).bytes == Data([0x40, 0]))
        // In the system's color table white is the first color and black the last.
        #expect(picture.macDots(.colors).bytes == Data([0, 0xFF]))
    }

    @Test func grayIsHalfBlack() throws {
        let dots = try #require(Self.plain(100, 100, [0x80, 0x80, 0x80, 0xFF])).macDots(.blackAndWhite)
        let black = dots.bytes.reduce(0) { $0 + $1.nonzeroBitCount }
        #expect((4_800...5_200).contains(black))
    }

    @Test("What a Mac draws comes back the same", arguments: [ChatPicture.Depth.blackAndWhite, .colors])
    func macDots(depth: ChatPicture.Depth) throws {
        let size = ChatPicture.Size(width: 21, height: 2), rowBytes = ChatPicture.MacDots.rowBytes(21, depth)
        #expect(rowBytes == (depth == .colors ? 22 : 4))
        var bytes = Data((0..<2 * rowBytes).map { _ in UInt8.random(in: 0...255) })
        // What is after the last dot of a row is not part of the picture.
        for row in 0..<2 {
            if depth == .colors { bytes[row * 22 + 21] = 0 } else { bytes[row * 4 + 2] &= 0xF8; bytes[row * 4 + 3] = 0 }
        }
        let dots = ChatPicture.MacDots(size: size, depth: depth, bytes: bytes)
        let picture = try #require(ChatPicture(dots)), again = try #require(ChatPicture(picture.macDots(depth)))
        // Some colors are found again only nearly.
        let furthest = zip(picture.rgb, again.rgb).map { abs(Int($0) - Int($1)) }.max() ?? 0
        #expect(picture.size == again.size && furthest <= (depth == .colors ? 0x33 : 0))
        #expect(ChatPicture(.init(size: size, depth: depth, bytes: bytes.dropLast())) == nil)
    }

    @Test func theOldestPicturesGoFirst() throws {
        let small = try #require(Self.plain(1, 1)), large = try #require(Self.plain(640, 480))
        var album = ChatAlbum()
        for number in 1...60 as ClosedRange<UInt32> { album.add(small, as: number) }
        #expect(album.pictures.keys.sorted() == Array(11...60))
        for number in 61...100 as ClosedRange<UInt32> { album.add(large, as: number) }
        #expect(album.pictures.keys.sorted() == Array(61...100).suffix(ChatAlbum.maxBytes / large.rgb.count))
    }

    // MARK: - Over the network

    @Test("A Mac sends a picture in pieces, and others get it", arguments: [false, true])
    func overTheNetwork(isDirect: Bool) async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10), ben = ChatMac(room: room, node: 11), eve = ChatMac(room: room, node: 12)
        let a = try await ada.join("Ada"), b = try await ben.join("Ben"), e = try await eve.join("Eve")
        for (mac, session) in [(ada, a.session), (ben, b.session), (eve, e.session)] {
            _ = try await room.roomAnswer(mac.poll(session, after: 0))
        }
        // 40 by 300 dots, black and white, which is shown 20 dots wide.
        let dots = Data(repeating: 0xFF, count: 6 * 200), to = isDirect ? b.me : 0
        func put(_ offset: Int, _ data: Data) async throws -> (result: UInt8, count: UInt32?) {
            let (result, data) = try await room.roomAnswer(ada.ask(
                9, long(a.session), long(5), Data([0, 40, 0, 200, 1]), long(UInt32(offset)), data
            ))
            return (result, data.count == 4 ? data.readUInt32(at: 0) : nil)
        }
        func send(_ number: UInt32, picture: UInt32 = 5) async throws -> (result: UInt8, data: Data) {
            try await room.roomAnswer(ada.ask(
                4, long(a.session), long(number), long(to), long(0), Data([3]), RoomAnswer.styled("", .plain), long(picture)
            ))
        }
        #expect(try await put(0, dots.prefix(512)) == (0, 512))
        // Not before all of it is there.
        #expect(try await send(1).result == RoomProtocol.Result.picture.rawValue)
        // A piece that comes twice, and one that leaves a hole.
        #expect(try await put(0, dots.prefix(512)) == (0, 512))
        #expect(try await put(1_024, dots.suffix(176)) == (0, 512))
        #expect(try await put(512, dots[512..<1_024]) == (0, 1_024))
        // More than there is room for.
        #expect(try await put(1_024, Data(repeating: 1, count: 512)) == (0, 1_200))
        let sent = try await send(1), event = sent.data.readUInt32(at: 0)
        #expect(sent.result == 0)
        // Sent again, as its answer was lost: still one picture.
        #expect(try await send(1).data.readUInt32(at: 0) == event)

        let news = try await room.roomAnswer(ben.poll(b.session, after: event - 1)).data
        #expect(news[9] == 1)
        #expect(news[18] == RoomEvent.Kind.picture.rawValue)
        // Its size on the screen, before who is writing.
        #expect(news.suffix(9) == Data([0, 30, 0, 150, 0, 0, 0, 0, 0]))
        func get(_ mac: ChatMac, _ session: UInt32, depth: UInt8 = 1, offset: Int = 0) async throws -> (result: UInt8, data: Data) {
            try await room.roomAnswer(mac.ask(8, long(session), long(event), Data([depth]), long(UInt32(offset))))
        }
        let first = try await get(ben, b.session)
        #expect(first.result == 0 && first.data.readUInt32(at: 0) == 4 * 150)
        #expect(try await get(ben, b.session, offset: 10).data.dropFirst(4) == first.data.dropFirst(14))
        // 30 bytes in a row, in several answers.
        var colors = Data()
        while true {
            let part = try await get(ben, b.session, depth: 8, offset: colors.count).data
            #expect(part.readUInt32(at: 0) == 30 * 150)
            if part.count == 4 { break }
            colors += part.dropFirst(4)
        }
        #expect(colors.count == 30 * 150)
        // Nobody else gets the picture of a direct message.
        #expect(try await get(eve, e.session).result == (isDirect ? RoomProtocol.Result.line.rawValue : 0))
        #expect(try await get(eve, e.session, depth: 2).result == RoomProtocol.Result.request.rawValue)
        // It was used up with the message.
        #expect(try await send(2).result == RoomProtocol.Result.picture.rawValue)
        #expect(await room.server.snapshot().pictures.count == (isDirect ? 0 : 1))
    }

    @Test func aPictureCannotBeTooLarge() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10), a = try await ada.join("Ada")
        for size: [UInt8] in [[1, 65, 0, 1], [0, 1, 0, 241], [0, 0, 0, 1], [0xFF, 0xFF, 0xFF, 0xFF]] {
            let request = ada.ask(9, long(a.session), long(1), Data(size + [8]), long(0), Data([1]))
            #expect(try await room.roomAnswer(request).result == RoomProtocol.Result.request.rawValue)
        }
    }

    @Test func thePersonAtTheComputerSendsOne() async throws {
        let room = try await ChatServerFixture()
        let ada = ChatMac(room: room, node: 10), a = try await ada.join("Ada")
        try await room.server.visit(showing: #require(Self.plain(400, 300)))
        let snapshot = await room.server.snapshot(), line = try #require(snapshot.lines.last { !$0.isPresence })
        let name = await room.server.computerNickname
        #expect(line.summary == "\(name): [Picture, 400 x 300]" && snapshot.pictures[line.id]?.size.width == 400)
        let answer = try await room.roomAnswer(ada.ask(8, long(a.session), long(line.id), Data([8]), long(0)))
        #expect(answer.data.readUInt32(at: 0) == 200 * 150)
    }

    @Test func smallInARoomThatPeersShare() throws {
        var room = ChatRoom(shared: (name: "Lobby", note: ""))
        let session = try room.logIn(ChatLogin(nickname: "Ada"), from: nil, date: .now).session.id
        try room.post(#require(Self.plain(640, 480)), in: session, date: .now)
        #expect(room.lines.last?.text == "[Picture, 320 x 240]" && room.album.pictures.values.first?.size.width == 320)
    }
}
