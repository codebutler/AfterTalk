// StyleControls.swift
// AfterTalkGUI
//
// Bold, italic, underline and colors for a message that the user writes: what the field has, the buttons beside it and the
// Style menu.

import AfterTalkChat
import CImGui
import SwiftImGui
import ClassicMacFormats

extension ChatStyle {
    var look: TextLook { TextLook(rawValue: rawValue & 0x07) }
}

extension ChatColor {
    /// The shade for white paper, the same as in our Mac program. `SelectableText.ink` makes the one for dark windows.
    var shade: MacRGBColor {
        switch self {
        case .red: MacRGBColor(red16: 0xDDDD, green16: 0x0000, blue16: 0x0000)
        case .orange: MacRGBColor(red16: 0xCCCC, green16: 0x5555, blue16: 0x0000)
        case .green: MacRGBColor(red16: 0x0000, green16: 0x7777, blue16: 0x0000)
        case .blue: MacRGBColor(red16: 0x0000, green16: 0x3333, blue16: 0xDDDD)
        case .purple: MacRGBColor(red16: 0x8888, green16: 0x0000, blue16: 0xAAAA)
        case .gray: MacRGBColor(red16: 0x7777, green16: 0x7777, blue16: 0x7777)
        }
    }
}

/// The styles of a text while it is written. Hand `edit` to the field's `onAlways`, after that of an ``EmojiInput``.
@MainActor
final class StyleInput {
    private(set) var styles = ChatStyles.plain
    private var text: [Unicode.Scalar] = []
    /// Where the cursor or the selection was last, in Unicode scalars. The field forgets it when it loses the focus.
    private var selection: Range<Int> = 0..<0
    /// What was chosen for the next letter, until the cursor moves.
    private var next: ChatStyle?
    private var restoresSelection = false
    /// The styles that earlier texts of this draft had last. The field's own Undo knows only the text.
    private var earlier: [[Unicode.Scalar]: ChatStyles] = [:]

    /// What the selected text has in common, or the style of the next letter.
    var current: ChatStyle {
        if let next { return next }
        if selection.isEmpty { return text.isEmpty ? .plain : styles[max(0, selection.lowerBound - 1)] }
        let all = selection.map { styles[$0] }
        let face = all.reduce(all[0]) { $0.intersection($1) }
        return face.with(all.allSatisfy { $0.color == all[0].color } ? all[0].color : nil)
    }

    func toggle(_ style: ChatStyle) {
        let isOn = current.contains(style)
        change { isOn ? $0.subtracting(style) : $0.union(style) }
    }

    func setColor(_ color: ChatColor?) { change { $0.with(color) } }

    func makePlain() { change { _ in .plain } }

    private func change(_ change: (ChatStyle) -> ChatStyle) {
        if selection.isEmpty { next = change(current) } else { styles.change(selection, change) }
        restoresSelection = true
    }

    /// Starts again, with a text that the program puts into the field.
    func reset(_ text: String = "", _ styles: ChatStyles = .plain) {
        (self.text, self.styles) = (Array(text.unicodeScalars), styles)
        (next, restoresSelection) = (nil, !text.isEmpty)
        earlier = [:]
        selection = self.text.count..<self.text.count
    }

    func edit(_ field: InputTextCallbackData) {
        let new = Array(field.buf.unicodeScalars)
        var offsets = [0]
        for scalar in new { offsets.append(offsets[offsets.count - 1] + UTF8.width(scalar)) }
        if restoresSelection, new == text {
            // The focus came back from a button, and the field has selected everything.
            restoresSelection = false
            field.selectionStart = Int32(offsets[selection.lowerBound])
            field.selectionEnd = Int32(offsets[selection.upperBound])
            field.cursorPos = field.selectionEnd
            return
        }
        restoresSelection = false
        func place(_ offset: Int32) -> Int { offsets.lastIndex { $0 <= Int(offset) } ?? 0 }
        let cursor = place(field.cursorPos)
        let ends = field.hasSelection ? (place(field.selectionStart), place(field.selectionEnd)) : (cursor, cursor)
        take(new, cursor: cursor, selection: min(ends.0, ends.1)..<max(ends.0, ends.1), isUndo: Self.undoes)
    }

    /// Whether the keys for Undo or Redo are down. Dear ImGui's Ctrl is Command on a Mac.
    private static var undoes: Bool {
        ImGui.GetIO().pointee.KeyCtrl
            && (ImGui.IsKeyDown(ImGuiKey(ImGuiKey_Z.rawValue)) || ImGui.IsKeyDown(ImGuiKey(ImGuiKey_Y.rawValue)))
    }

    /// Compares the text with the one before, and gives what is new in it the style that was chosen.
    func take(_ new: [Unicode.Scalar], cursor: Int, selection: Range<Int>, isUndo: Bool = false) {
        let restored = isUndo ? earlier[new] : nil
        if new != text {
            if earlier.count >= 1_000 { earlier = [:] }
            earlier[text] = styles
            // What is typed ends at the cursor.
            let most = min(text.count, new.count)
            var after = zip(text.reversed(), new.reversed()).prefix(min(most, max(0, new.count - cursor))).prefix { $0 == $1 }.count
            var before = zip(text, new).prefix(most - after).prefix { $0 == $1 }.count
            // What was selected is gone as a whole, also if the new text begins or ends like it.
            let old = self.selection, rest = text.count - old.upperBound
            if !isUndo, !old.isEmpty, old.lowerBound + rest <= new.count, new.starts(with: text[..<old.lowerBound]), new.suffix(rest) == text.suffix(rest) {
                (before, after) = (old.lowerBound, rest)
            }
            styles.replace(before..<(text.count - after), with: current, count: new.count - after - before)
            // Only what came back, as the rest can have got another style since.
            if let restored {
                for i in before..<(new.count - after) { styles.change(i..<(i + 1)) { _ in restored[i] } }
            }
            text = new
            next = nil
        } else if selection != self.selection {
            next = nil
        }
        self.selection = selection
    }

    /// For the field's `styled`.
    func runs(of text: String) -> [InputText.Run] {
        if styles.isPlain { return [] }
        let dark = UI.isDarkMode
        return styles.runs(of: text).map { run in
            InputText.Run(run.text, look: run.style.look, color: run.style.color.map { SelectableText.ink($0.shade, dark: dark) })
        }
    }
}

/// The buttons B, I and U, and one with the colors.
@MainActor
struct StyleButtons: Screen {
    let id: String
    let input: StyleInput
    let isEnabled: Bool
    /// Runs after a change. Give the text field the focus there.
    let onPick: () -> Void

    private static let letter = ImVec2(24, 22)
    private static let colors = ImVec2(36, 22)
    private static let gap: Float = 4
    static let width = 3 * letter.x + gap + colors.x

    @UIBuilder var body: Void {
        let current = input.current
        SegmentedControl("\(id)_faces", segmentSize: Self.letter, segments: Self.faces.map { face in
            .init(
                .styled(face.letter, face.style.look), isSelected: current.contains(face.style), enabled: isEnabled,
                tooltip: isEnabled ? "\(face.title) (\(ShortcutText.shown("Cmd+\(face.letter)")))" : "This room takes plain text only."
            ) {
                input.toggle(face.style)
                onPick()
            }
        })
        SameLine(spacing: Self.gap)
        PlatinumBevelButton("\(id)_color", label: "A", enabled: isEnabled, size: Self.colors, tooltip: "Color", menuAlignment: .trailing) {
            MenuItem("Default", selected: .constant(current.color == nil)) { pick(nil) }
            Separator()
            ForEachIndex(ChatColor.allCases.indices) { i in
                let color = ChatColor.allCases[i]
                MenuItem(color.title, selected: .constant(current.color == color)) { pick(color) }
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImGui.ColorConvertU32ToFloat4(SelectableText.ink(color.shade, dark: UI.isDarkMode)))
            }
        }
    }

    private func pick(_ color: ChatColor?) {
        input.setColor(color)
        onPick()
    }

    /// In the order of the buttons and the menu. The letter is also the key.
    static let faces: [(letter: String, title: String, style: ChatStyle)] = [
        ("B", "Bold", .bold), ("I", "Italic", .italic), ("U", "Underline", .underline),
    ]
}
