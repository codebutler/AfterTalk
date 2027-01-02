// ChatTranscript.swift
// AfterTalkGUI

import AfterTalkChat
import Foundation
import SwiftImGui
import ClassicMacFormats
import Utilities

/// The lines of a chat room as text with styles: the time in gray, the names bold, and what people do or
/// who comes and goes in italics. A note from the program can follow the last line. Names such as `:tada:` in messages, which
/// rooms of GlobalTalk Chat send, are shown as the emoji, and emoji without a picture as their name. Where a message calls
/// the user by name, that is bold.
struct ChatTranscript: Equatable {
    let text: DecodedMacStyledText
    /// The number of the line in each paragraph. `nil` where nothing was said.
    private(set) var lineOfParagraph: [UInt32?] = []
    /// A number for each paragraph that stays the same while lines come, go and change.
    private(set) var paragraphIDs: [Int64] = []
    /// By the number of the paragraph that says who sent it.
    private(set) var pictures: [Int: SelectableTextPicture] = [:]

    /// - Parameters:
    ///   - nickname: The one of the user.
    ///   - computer: The name of this computer in the Lobby.
    ///   - hasPicture: Whether the picture of a line is still there.
    ///   - fileState: How far the file of a line is, if it has one. The text is its name then.
    init(_ lines: [ChatLine], hasPicture: (UInt32) -> Bool = { _ in false }, fileState: (UInt32) -> String? = { _ in nil }, note: String = "", nickname: String = "", computer: String? = nil, timeZone: TimeZone = .current) {
        var runs: [MacStyledTextRun] = []
        let calendar = { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone; return calendar }()
        let reactions = ChatReaction.all(in: lines)
        for line in lines {
            if case .reaction = line.event { continue }
            let time = calendar.dateComponents([.hour, .minute], from: line.date)
            let start = runs.isEmpty ? "" : "\n"
            runs.append(Self.run("\(start)\(Self.twoDigits(time.hour)):\(Self.twoDigits(time.minute))  ", color: Self.gray))
            switch line.event {
            case .message:
                runs.append(Self.run("\(line.nickname): ", face: .bold))
                quote(line)
                if let state = fileState(line.id) {
                    // Not a message, where `:tada:` would turn into a picture.
                    runs.append(Self.run("File \"\(line.text)\""))
                    runs.append(Self.run("  (\(state))", color: Self.gray))
                } else {
                    runs += words(of: line, face: [])
                }
            case .action:
                runs.append(Self.run("\(line.nickname) ", face: .italic))
                quote(line)
                runs += words(of: line, face: .italic)
            case .picture(let size):
                runs.append(Self.run("\(line.nickname): ", face: .bold))
                quote(line)
                if hasPicture(line.id) {
                    pictures[lineOfParagraph.count] = SelectableTextPicture(id: line.id, size: Self.shownSize(size))
                } else {
                    runs.append(Self.run(line.text, color: Self.gray))
                    // Strangers can send anything.
                    if line.isClosed { runs.append(Self.run("  (right-click to show it)", color: Self.gray)) }
                }
            case .presence:
                runs.append(Self.run(line.summary, color: Self.gray))
            case .reaction: break
            }
            let isSaid = if case .presence = line.event { false } else { true }
            lineOfParagraph.append(isSaid ? line.id : nil)
            paragraphIDs.append(Int64(line.id) * 2)
            guard let shown = reactions[line.id], !shown.isEmpty else { continue }
            runs.append(Self.run("\n            " + shown.map(Self.summary).joined(separator: "   "), color: Self.gray))
            lineOfParagraph.append(line.id)
            paragraphIDs.append(Int64(line.id) * 2 + 1)
        }
        /// What a reply answers, short, as the whole line is usually near.
        func quote(_ line: ChatLine) {
            guard let about = line.about else { return }
            let text = about.text.count > 40 ? "\(about.text.prefix(39))…" : about.text
            runs.append(Self.run("(to \(about.nickname): “\(EmojiPictures.message(text))”) ", color: Self.gray))
        }
        func words(of line: ChatLine, face: MacTextFace) -> [MacStyledTextRun] {
            let text = line.text
            let names = line.nickname == nickname ? [] : ChatMention.ranges(of: nickname, at: computer, in: text)
            var runs: [MacStyledTextRun] = [], end = text.startIndex
            for stretch in line.styles.runs(of: text) {
                var start = end
                end = text.index(start, offsetBy: stretch.text.count)
                let face = face.union(MacTextFace(rawValue: stretch.style.rawValue & 0x07))
                let color = stretch.style.color?.shade ?? .black
                for name in names where name.overlaps(start..<end) {
                    let name = name.clamped(to: start..<end)
                    if start < name.lowerBound {
                        runs.append(Self.run(EmojiPictures.message(String(text[start..<name.lowerBound])), face: face, color: color))
                    }
                    runs.append(Self.run(String(text[name]), face: face.union(.bold), color: color))
                    start = name.upperBound
                }
                if start < end { runs.append(Self.run(EmojiPictures.message(String(text[start..<end])), face: face, color: color)) }
            }
            return runs
        }
        if !note.isEmpty {
            runs.append(Self.run((lines.isEmpty ? "" : "\n") + note, color: Self.gray))
            paragraphIDs.append(-1)
        }
        text = DecodedMacStyledText(runs: runs, styleRecords: runs.map(\.style), plainText: runs.map(\.text).joined())
    }

    /// Large pictures take half of their size, where a screen with twice as many dots shows all of them.
    private static func shownSize(_ size: ChatPicture.Size) -> ImVec2 {
        let scale = min(1, 320 / Float(size.width), 240 / Float(size.height))
        return ImVec2(max(1, (Float(size.width) * scale).rounded()), max(1, (Float(size.height) * scale).rounded()))
    }

    /// Who chose an emoji, or how many if they are too many to name.
    private static func summary(_ reaction: ChatReaction) -> String {
        let names = reaction.nicknames
        return "\(reaction.emoji) " + (names.count > 3 ? String(names.count) : names.joined(separator: ", "))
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
