// EmojiTests.swift
// AfterTalkGUITests

@testable import AfterTalkGUI
import AfterTalkChat
import Foundation
import Testing
import ClassicMacFormats
import Utilities

@Suite("Emoji in the app's text")
struct EmojiTests {
    @Test func everyEmojiOfThePaletteHasAPicture() throws {
        let data = try #require(PlatformBridge.loadBundledData(named: "Emoji.pictures", in: "Fonts"))
        let file = try #require(EmojiPictureFile(data))
        for emoji in EmojiNames.groups.flatMap(\.emoji) {
            let pixels = try #require(file.pixels(of: emoji.scalar.value), "\(emoji.names[0])")
            #expect(pixels.count == 12 * 12 * 4)
            // Nothing is half clear, which would look blurred.
            #expect(stride(from: 3, to: pixels.count, by: 4).allSatisfy { [0, 255].contains(pixels[$0]) })
        }
        // The letters of flags, and a letter of a font.
        #expect(file.has(0x1F1E6) && file.has(0x1F1FF))
        #expect(!file.has(0x41))
    }

    @Test(arguments: [
        Data(), Data([0, 0, 0, 1]), Data([0xFF, 0xFF, 0xFF, 0xFF]), Data([0, 0, 0, 2]) + Data(count: 4 * 256 + 4 + 144),
        Data([2, 0, 0, 0]) + Data(count: 4 * 256 + 4 + 144),
    ])
    func aDamagedFileIsRefused(_ data: Data) {
        #expect(EmojiPictureFile(data) == nil)
    }

    @Test func anImpossibleCodePointIsHarmless() {
        let file = EmojiPictureFile(Data([0, 0, 0, 1]) + Data(count: 4 * 256) + [0x80, 0, 0, 0] + Data(count: 144))
        #expect(file?.has(0x1F600) == false)
    }

    @Test func onlyEmojiWithoutAPictureShowTheirName() {
        #expect(EmojiPictures.readable("Hi 🎉 👍🏽 🇨🇦 é") == "Hi 🎉 👍🏽 🇨🇦 é")
        #expect(EmojiPictures.readable("A \u{1FACD}!") == "A :orca:!")
    }

    /// As rooms of GlobalTalk Chat send them, whose text has no emoji.
    @Test func receivedNamesBecomePictures() {
        let date = Date(timeIntervalSince1970: 0)
        let line = ChatLine(
            id: 1, date: date, event: .message, user: 1, nickname: ":wave: Ada",
            text: "Hi :tada::+1: :flag_ca: :orca: at 10:100:20 :nothing:"
        )
        #expect(ChatTranscript([line]).text.plainText.hasSuffix(":wave: Ada: Hi 🎉👍 🇨🇦 :orca: at 10:100:20 :nothing:"))
    }

    @Test(arguments: [
        (":tada", "", ":tada:", 6, true), ("Hi ", " you", "Hi :tada: you", 9, true),  // Typed, pasted
        ("🎉", "", ":tada:", 6, false), ("🐱", "", ":cat:", 5, false),                   // Undone
        (":cat", ":", ":cat:", 5, false),                                               // The cursor moved
    ])
    func onlyTypedNamesAreReplaced(before: String, after: String, now: String, cursor: Int, isTyped: Bool) {
        let old = before.utf8.count
        #expect(EmojiInput.isTyped(
            before: cursor, in: Array(now.utf8), previous: Array((before + after).utf8), selection: old..<old
        ) == isTyped)
    }

    @Test(arguments: [
        ("Hi :tada:", 9, 3..<9), (":+1:", 4, 0..<4), ("é :heart:", 10, 3..<10), ("a:b:tada: c", 9, 3..<9),
    ])
    func aTypedNameIsFound(text: String, cursor: Int, range: Range<Int>) throws {
        let (found, _) = try #require(EmojiInput.name(before: cursor, in: Array(text.utf8)))
        #expect(found == range)
    }

    @Test(arguments: [("10:30:", 6), (":tada", 5), ("::", 2), (":tada:", 5), (":", 1), ("", 0), (":tada:", 9), (":orca:", 6)])
    func otherTextStays(text: String, cursor: Int) {
        #expect(EmojiInput.name(before: cursor, in: Array(text.utf8)) == nil)
    }
}
