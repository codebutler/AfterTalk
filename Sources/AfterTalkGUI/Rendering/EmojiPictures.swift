// EmojiPictures.swift
// AfterTalkGUI
//
// The emoji in the app's text: small pictures from `Resources/Fonts/Emoji.pictures`, which all of `AppFonts` have
// besides their letters. So an emoji shows wherever the app shows text, and in text fields.

import AfterTalkChat
import CImGui
import Foundation

/// The pictures in `Emoji.pictures`, which `classic/chat/glyphs/make_glyphs.py` makes and describes: the same few dots
/// and colors that AfterTalk Chat shows on a Mac.
struct EmojiPictureFile: Sendable {
    /// The dots of one picture.
    private static let size = Int(CImGui_PictureSize * CImGui_PictureSize)
    private static let colorCount = 256

    private let bytes: [UInt8]
    /// Where the dots of each code point begin.
    private let places: [UInt32: Int]

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        func number(at offset: Int) -> UInt32 { bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | UInt32($1) } }
        let codes = 4 + 4 * Self.colorCount
        guard bytes.count > codes else { return nil }
        // From the length, as the number in the file can be too large to calculate with, in a browser with 32 bits.
        let count = (bytes.count - codes) / (4 + Self.size), dots = codes + 4 * count
        guard count > 0, bytes.count == dots + Self.size * count, number(at: 0) == count else { return nil }
        self.bytes = bytes
        places = Dictionary((0..<count).map { (number(at: codes + 4 * $0), dots + Self.size * $0) }) { first, _ in first }
    }

    func has(_ scalar: UInt32) -> Bool { places[scalar] != nil }

    /// Rows of pixels, each red, green, blue and alpha.
    func pixels(of scalar: UInt32) -> [UInt8]? {
        places[scalar].map { place in
            bytes[place..<(place + Self.size)].flatMap { bytes[(4 + 4 * Int($0))..<(8 + 4 * Int($0))] }
        }
    }
}

/// Adds the emoji pictures to the app's fonts.
enum EmojiPictures {
    private static let file = PlatformBridge.loadBundledData(named: "Emoji.pictures", in: "Fonts")
        .flatMap(EmojiPictureFile.init)

    static func has(_ emoji: Unicode.Scalar) -> Bool { file?.has(emoji.value) == true }

    /// The text with a name such as `:orca:` for each emoji that has no picture, as the newest ones.
    static func readable(_ text: String) -> String {
        func lacksPicture(_ scalar: Unicode.Scalar) -> Bool {
            scalar.value > 0x2000 && file?.has(scalar.value) != true && EmojiNames.name(of: scalar) != nil
        }
        guard text.unicodeScalars.contains(where: lacksPicture) else { return text }
        return text.unicodeScalars.reduce(into: "") { result, scalar in
            if lacksPicture(scalar), let name = EmojiNames.name(of: scalar) { result += ":\(name):" }
            else { result.unicodeScalars.append(scalar) }
        }
    }

    /// The text of a message, also with the emoji for each name such as `:tada:`, because rooms of GlobalTalk Chat only
    /// carry names. Not for nicknames: two that are different must not look the same.
    static func message(_ text: String) -> String { EmojiNames.replaceNames(in: readable(text), where: has) }

    /// Gives the fonts the pictures. What only changes the emoji before it, such as the color of a hand, then takes no
    /// room: there is one picture for all colors, and a family is shown as its people side by side.
    @MainActor
    static func add(to fonts: [UnsafeMutablePointer<ImFont>?]) {
        guard file != nil else { return }
        CImGui_SetPictureFont(
            { scalar in
                if EmojiPictures.file?.has(scalar) == true { return Int32(CImGui_PictureKind_Picture) }
                return switch scalar {
                case 0x200D, 0xFE0E, 0xFE0F, 0x20E3, 0x1F3FB...0x1F3FF, 0xE0020...0xE007F:
                    Int32(CImGui_PictureKind_Hidden)
                default: Int32(CImGui_PictureKind_None)
                }
            },
            { scalar, target in
                guard let target, let pixels = EmojiPictures.file?.pixels(of: scalar) else { return false }
                target.update(from: pixels, count: pixels.count)
                return true
            }
        )
        for font in fonts { CImGui_MergePictureFont(font) }
    }
}
