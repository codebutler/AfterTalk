// EmojiPictures.swift
// AfterTalkGUI
//
// The emoji in the app's text: small pictures from `Resources/Fonts/Emoji.pictures`, which all of `AppFonts` have
// besides their letters. So an emoji shows wherever the app shows text, and in text fields.

import AfterTalkChat
import CImGui
import Foundation
import Utilities

/// The pictures in `Emoji.pictures`, which `classic/chat/glyphs/make_glyphs.py` makes and describes. Each is a PNG of
/// its own and is only read when a text first has it.
struct EmojiPictureFile: Sendable {
    private let data: Data
    private let places: [UInt32: Range<Int>]

    init?(_ data: Data) {
        func number(at offset: Int) -> Int {
            data.dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | Int($1) }
        }
        let count = number(at: 0)
        let start = 4 + 8 * count
        guard count > 0, data.count >= start else { return nil }
        var places: [UInt32: Range<Int>] = [:]
        var begin = start
        for i in 0..<count {
            let end = start + number(at: 8 + 8 * i)
            guard end >= begin, end <= data.count else { return nil }
            places[UInt32(number(at: 4 + 8 * i))] = begin..<end
            begin = end
        }
        self.data = data
        self.places = places
    }

    func has(_ scalar: UInt32) -> Bool { places[scalar] != nil }

    /// Rows of pixels, each red, green, blue and alpha.
    func pixels(of scalar: UInt32) -> [UInt8]? {
        guard let place = places[scalar],
              let image = try? MacPNGDecoder.decode(Data(data.dropFirst(place.lowerBound).prefix(place.count))),
              image.width == Int(CImGui_PictureSize), image.height == image.width
        else { return nil }
        return image.rgba
    }
}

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
