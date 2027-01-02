import AfterTalkChat
import Foundation
import Testing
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

    @Test("The conversation shows the name as it is, and how far the file is")
    func transcript() {
        let line = ChatLine(id: 3, date: .now, event: .message, user: 2, nickname: "Ada", text: ":tada:.sit")
        let text = ChatTranscript([line], fileState: { $0 == 3 ? "2.0 KB, declined" : nil }).text.plainText
        #expect(text.hasSuffix("Ada: File \":tada:.sit\"  (2.0 KB, declined)"))
    }
}
