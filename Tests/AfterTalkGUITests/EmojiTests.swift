// EmojiTests.swift
// AfterTalkGUITests

@testable import AfterTalkGUI
import AfterTalkChat
import Foundation
import Testing

@Suite("Emoji in the app's text")
struct EmojiTests {
    @Test func everyEmojiOfThePaletteHasAPicture() throws {
        let data = try #require(PlatformBridge.loadBundledData(named: "Emoji.pictures", in: "Fonts"))
        let file = try #require(EmojiPictureFile(data))
        for emoji in EmojiNames.groups.flatMap(\.emoji) {
            let pixels = try #require(file.pixels(of: emoji.scalar.value), "\(emoji.names[0])")
            #expect(pixels.count == 32 * 32 * 4)
        }
        // The letters of flags, and a letter of a font.
        #expect(file.has(0x1F1E6) && file.has(0x1F1FF))
        #expect(!file.has(0x41))
    }

    @Test(arguments: [Data(), Data([0, 0, 0, 1]), Data([0xFF, 0xFF, 0xFF, 0xFF]), Data([0, 0, 0, 1, 0, 0, 0, 65, 0, 0, 0, 9])])
    func aDamagedFileIsRefused(_ data: Data) {
        #expect(EmojiPictureFile(data) == nil)
    }

    @Test func onlyEmojiWithoutAPictureShowTheirName() {
        #expect(EmojiPictures.readable("Hi 🎉 👍🏽 🇨🇦 é") == "Hi 🎉 👍🏽 🇨🇦 é")
        #expect(EmojiPictures.readable("A \u{1FACD}!") == "A :orca:!")
    }

    @Test(arguments: [
        ("Hi :tada:", 9, 3..<9), (":+1:", 4, 0..<4), ("é :heart:", 10, 3..<10), ("a:b:tada: c", 9, 3..<9),
    ])
    func aTypedNameIsFound(text: String, cursor: Int, range: Range<Int>) throws {
        let (found, _) = try #require(EmojiInput.name(before: cursor, in: Array(text.utf8)))
        #expect(found == range)
    }

    @Test(arguments: [("10:30:", 6), (":tada", 5), ("::", 2), (":tada:", 5), (":", 1), ("", 0), (":tada:", 9)])
    func otherTextStays(text: String, cursor: Int) {
        #expect(EmojiInput.name(before: cursor, in: Array(text.utf8)) == nil)
    }
}
