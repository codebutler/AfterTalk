// ChatTranscript.swift
// AfterTalkGUI

import AfterTalkChat
import Foundation
import Utilities

/// The lines of a chat room as text with styles: the time in gray, the names bold, and what people do or
/// who comes and goes in italics. A note from the program can follow the last line. Names such as `:tada:` in messages, which
/// rooms of GlobalTalk Chat send, are shown as the emoji, and emoji without a picture as their name.
struct ChatTranscript: Equatable {
    let text: DecodedMacStyledText

    init(_ lines: [ChatLine], note: String = "", timeZone: TimeZone = .current) {
        var runs: [MacStyledTextRun] = []
        let calendar = { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone; return calendar }()
        for (index, line) in lines.enumerated() {
            let time = calendar.dateComponents([.hour, .minute], from: line.date)
            let start = index == 0 ? "" : "\n"
            runs.append(Self.run("\(start)\(Self.twoDigits(time.hour)):\(Self.twoDigits(time.minute))  ", color: Self.gray))
            switch line.event {
            case .message:
                runs.append(Self.run("\(line.nickname): ", face: .bold))
                runs.append(Self.run(EmojiPictures.message(line.text)))
            case .action:
                runs.append(Self.run("\(line.nickname) \(EmojiPictures.message(line.text))", face: .italic))
            case .presence:
                runs.append(Self.run(line.summary, color: Self.gray))
            }
        }
        if !note.isEmpty { runs.append(Self.run((lines.isEmpty ? "" : "\n") + note, color: Self.gray)) }
        text = DecodedMacStyledText(runs: runs, styleRecords: runs.map(\.style), plainText: runs.map(\.text).joined())
    }

    private static let gray = MacRGBColor(red16: 0x7777, green16: 0x7777, blue16: 0x7777)

    private static func run(_ text: String, face: MacTextFace = [], color: MacRGBColor = .black) -> MacStyledTextRun {
        let plain = MacStyleRecord.defaultPlain
        return MacStyledTextRun(text: EmojiPictures.readable(text), style: MacStyleRecord(
            startChar: 0, lineHeight: plain.lineHeight, ascent: plain.ascent, fontID: plain.fontID, fontName: plain.fontName,
            fontCategory: plain.fontCategory, face: face, fontSize: plain.fontSize, color: color
        ))
    }

    private static func twoDigits(_ number: Int?) -> String {
        let text = String(number ?? 0)
        return text.count < 2 ? "0" + text : text
    }
}
