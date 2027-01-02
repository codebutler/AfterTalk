import AfterTalkChat
import Foundation
import Testing
import ClassicMacFormats
import Utilities
@testable import AfterTalkGUI

@Suite("Files in a conversation")
@MainActor
struct ChatFileTests {
    private func file(_ transfer: LobbyTransfer, isOwn: Bool = false, size: Int64 = 2_048) throws -> ChatFile {
        try #require(ChatFile(LobbyMessageToOne(
            id: LobbyStamp(time: 1, run: LobbyRun(author: Data([1]), number: 1), number: 1),
            correspondent: LobbyAddress(node: Data([2])), name: "Ada", node: "Attic", guest: nil, isOwn: isOwn, text: "a.txt",
            file: LobbyFile(name: "a.txt", size: size, resourceSize: 0, digest: Data(count: 32)), transfer: transfer
        )))
    }

    @Test("What can be done with a file follows from how far it is")
    func actions() throws {
        let offer = try file(LobbyTransfer(.offered))
        #expect(offer.canSave && offer.canStop && offer.savedFile == nil)
        #expect(try !file(LobbyTransfer(.offered), isOwn: true).canSave)
        #expect(try file(LobbyTransfer(.ended, because: .notSaved)).canSave)
        #expect(try !file(LobbyTransfer(.ended, because: .gone)).canSave)
        let saved = try file(LobbyTransfer(.arrived, path: "/tmp/Downloads/a.txt"))
        #expect(!saved.canSave && !saved.canStop && saved.savedFile?.path == "/tmp/Downloads/a.txt")
        #expect(saved.state == "2.0 KB, saved in Downloads")
        // The sender's own file is no download.
        #expect(try file(LobbyTransfer(.arrived, path: "/tmp/a.txt"), isOwn: true).savedFile == nil)
    }

    @Test("The time that is left is told once it is known")
    func progress() throws {
        var moving = try file(LobbyTransfer(.accepted))
        #expect(moving.progressLine == "It goes on when both computers are connected.")
        moving.progress = 1_024
        #expect(moving.progressLine == "1.0 KB of 2.0 KB")
        moving.secondsLeft = 30
        #expect(moving.progressLine == "1.0 KB of 2.0 KB, less than a minute left")
        moving.secondsLeft = 61
        #expect(moving.progressLine == "1.0 KB of 2.0 KB, about 2 minutes left")
        moving.progress = 2_048
        #expect(moving.progressLine == "Checking the file...")
    }

    private func message(_ number: UInt32, _ transfer: LobbyTransfer, isOwn: Bool = false) -> LobbyMessageToOne {
        LobbyMessageToOne(
            id: LobbyStamp(time: Int64(number), run: LobbyRun(author: Data([1]), number: 1), number: number),
            correspondent: LobbyAddress(node: Data([2])), name: "Ada", node: "Attic", guest: nil, isOwn: isOwn, text: "a.txt",
            file: LobbyFile(name: "a.txt", size: 2_048, resourceSize: 0, digest: Data(count: 32)), transfer: transfer
        )
    }

    @Test("An accepted file says whether it waits for a connection or for other files")
    func waiting() throws {
        let service = ChatRoomService(), messages = [1, 2].map { message($0, LobbyTransfer(.accepted)) }
        service.messages = messages
        #expect(try #require(service.file(of: messages[1])).progressLine == "It goes on when both computers are connected.")
        service.fileProgress = [messages[0].id: 0]
        #expect(try #require(service.file(of: messages[1])).progressLine == "Waiting for other files to arrive.")
    }

    /// Shows the messages as they come from the Lobby.
    private func show(_ messages: [LobbyMessageToOne], in service: ChatRoomService) {
        service.messages = messages
        service.updateTransfers()
        service.showTransfers(of: messages)
    }

    @Test("Each file has its window until it is there, and closing the window asks first")
    func window() async throws {
        let service = ChatRoomService()
        var stopped: [LobbyStamp] = []
        service.stopFile = { stopped.append($0) }
        show([message(1, LobbyTransfer(.offered)), message(2, LobbyTransfer(.accepted), isOwn: true)], in: service)
        #expect(service.openTransfers.map(\.windowTitle) == ["File from Attic", "File to Attic"])
        let offer = try #require(service.transfers.first)
        offer.close()
        #expect(offer.isOpen && offer.asksToStop && offer.stopTitle == "Decline" && stopped.isEmpty)

        // The answer takes a moment to get through, and the window must not come back meanwhile.
        service.stop(offer.file)
        show(service.messages, in: service)
        #expect(service.openTransfers.map(\.windowTitle) == ["File to Attic"])
        for _ in 0..<1_000 where stopped.isEmpty { await Task.yield() }
        #expect(stopped == [offer.file.id])

        // The other file arrives, and the first one is saved after all.
        show([message(1, LobbyTransfer(.ended, because: .declined)), message(2, LobbyTransfer(.arrived), isOwn: true)], in: service)
        #expect(service.transfers.isEmpty)
        show([message(1, LobbyTransfer(.accepted))], in: service)
        #expect(service.openTransfers.count == 1)
    }

    @Test("A window stays to say that the other side ended the file")
    func endedThere() throws {
        let service = ChatRoomService()
        show([message(1, LobbyTransfer(.offered), isOwn: true)], in: service)
        show([message(1, LobbyTransfer(.ended, because: .declined), isOwn: true)], in: service)
        let transfer = try #require(service.openTransfers.first)
        #expect(transfer.file.state == "2.0 KB, declined")
        transfer.close()
        service.removeClosedTransfers()
        #expect(service.transfers.isEmpty)
    }

    @Test("Many offers at once open only some windows")
    func manyOffers() {
        let service = ChatRoomService()
        show((1...30).map { message($0, LobbyTransfer(.offered)) }, in: service)
        #expect(service.openTransfers.count == ChatRoomService.maxOfferWindows)
    }

    @Test("The conversation shows the name as it is, and how far the file is")
    func transcript() {
        let line = ChatLine(id: 3, date: .now, event: .message, user: 2, nickname: "Ada", text: ":tada:.sit")
        let text = ChatTranscript([line], fileState: { $0 == 3 ? "2.0 KB, declined" : nil }).text.plainText
        #expect(text.hasSuffix("Ada: File \":tada:.sit\"  (2.0 KB, declined)"))
    }
}
