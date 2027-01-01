// EmojiPalette.swift
// AfterTalkGUI
//
// The button beside a text field that shows all emoji, and how the picked one gets into the text.

import AfterTalkChat
import CImGui
import SwiftImGui

/// Edits a text field's text where its cursor is: puts in the emoji that was picked, and replaces a typed `:tada:`.
/// Hand `edit` to the field's `onAlways`.
@MainActor
final class EmojiInput {
    /// What the palette shows.
    @State fileprivate var group = 0
    @State fileprivate var search = ""
    /// Set it to open the palette without a click.
    @State var opensPalette = false

    /// Where the cursor or the selection was last, in bytes. The field forgets it when it loses the focus.
    private var selection: Range<Int> = 0..<0
    private var text: [UInt8] = []
    private var picked: String?

    /// The emoji goes in as soon as the field has the focus again.
    func insert(_ emoji: Unicode.Scalar) { insert(String(emoji)) }
    /// Any other text goes in the same way.
    func insert(_ text: String) { picked = text }

    func edit(_ field: InputTextCallbackData) {
        let text = Array(field.buf.utf8)
        func replace(_ range: Range<Int>, with emoji: String) {
            field.deleteChars(pos: Int32(range.lowerBound), count: Int32(range.count))
            field.insertChars(pos: Int32(range.lowerBound), text: emoji)
            field.cursorPos = min(Int32(range.lowerBound + emoji.utf8.count), field.bufTextLen)
            field.clearSelection()
        }
        if let emoji = picked {
            picked = nil
            let range = selection.clamped(to: 0..<text.count)
            // A name right after a word calls nobody.
            let isJoined = emoji.first == "@" && String(decoding: text[..<range.lowerBound], as: UTF8.self).last.map(ChatMention.isPartOfWord) == true
            replace(range, with: isJoined ? " \(emoji)" : emoji)
        } else if !field.hasSelection,
                  Self.isTyped(before: Int(field.cursorPos), in: text, previous: self.text, selection: selection),
                  let (range, emoji) = Self.name(before: Int(field.cursorPos), in: text) {
            replace(range, with: String(emoji))
        }
        self.text = Array(field.buf.utf8)
        let ends = (Int(field.selectionStart), Int(field.selectionEnd))
        let cursor = Int(field.cursorPos)
        selection = field.hasSelection ? min(ends.0, ends.1)..<max(ends.0, ends.1) : cursor..<cursor
    }

    /// Whether the text before the cursor was just typed or pasted in place of what was selected. It wasn't after Undo,
    /// which brings back a name that became an emoji, or when only the cursor moved.
    nonisolated static func isTyped(
        before cursor: Int, in text: [UInt8], previous: [UInt8], selection: Range<Int>
    ) -> Bool {
        cursor > selection.lowerBound && cursor <= text.count && selection.upperBound <= previous.count
            && text[..<selection.lowerBound] == previous[..<selection.lowerBound]
            && text[cursor...].elementsEqual(previous[selection.upperBound...])
    }

    /// A name between colons that ends at the cursor, and its emoji, if that has a picture.
    nonisolated static func name(before cursor: Int, in text: [UInt8]) -> (Range<Int>, Unicode.Scalar)? {
        let colon = UInt8(ascii: ":")
        guard cursor >= 3, cursor <= text.count, text[cursor - 1] == colon,
              let start = text[..<(cursor - 1)].lastIndex(of: colon),
              let emoji = EmojiNames.emoji(named: String(decoding: text[(start + 1)..<(cursor - 1)], as: UTF8.self)),
              EmojiPictures.has(emoji)
        else { return nil }
        return (start..<cursor, emoji)
    }
}

/// A bevel button with a face. Its menu has the emoji in groups, and a field to find one by its name.
@MainActor
struct EmojiButton: Screen {
    let id: String
    let input: EmojiInput
    /// Runs after an emoji was picked. Give the text field the focus there.
    let onPick: () -> Void

    private static let face = "\u{1F642}"
    static let size = ImVec2(44, 22)

    @UIBuilder var body: Void {
        PlatinumBevelButton(
            id, label: Self.face, size: Self.size, tooltip: "Emoji", menuAlignment: .trailing,
            menuPadding: DialogButtonBar.dialogWindowPadding, openTrigger: input.$opensPalette
        ) {
            EmojiPalette(input: input) { emoji in
                input.insert(emoji)
                input.search = ""
                CloseCurrentPopup.now()
                onPick()
            }
        }
    }
}

@MainActor
private struct EmojiPalette: Screen {
    let input: EmojiInput
    let pick: (Unicode.Scalar) -> Void

    private static let cell: Float = 24
    private static let columns = 12
    private static let gridSize = ImVec2(Float(columns) * cell + 16, 7 * cell + 2)

    @UIBuilder var body: Void {
        let groups = EmojiNames.groups
        let isSearch = !input.search.isEmpty
        let shown = isSearch ? EmojiNames.search(input.search) : groups[input.group].emoji
        SegmentedControl(
            "##emoji_groups",
            segmentSize: ImVec2((Self.gridSize.x / Float(groups.count)).rounded(.down), 24),
            segments: groups.indices.map { i in
                .init(.text(String(groups[i].emoji[0].scalar)), isSelected: !isSearch && input.group == i,
                      tooltip: groups[i].name) {
                    input.group = i
                    input.search = ""
                }
            }
        )
        SetNextItemWidth(Self.gridSize.x)
        if UI.isWindowAppearing { SetKeyboardFocusHere() }
        InputTextWithHint("##emoji_search", hint: "Search", text: input.$search)
            .onSubmit { if isSearch, let first = shown.first { pick(first.scalar) } }
        let pointed = Box<EmojiNames.Emoji>()
        ListWell("##emoji_grid\(isSearch ? -1 : input.group)", size: Self.gridSize, padding: ImVec2(1, 1)) {
            grid(shown, pointed: pointed)
        }
        Caption(
            pointed.value.map { ":\($0.names[0]):" }
                ?? (!isSearch ? groups[input.group].name : shown.isEmpty ? "No emoji has this name." : "Found: \(shown.count)")
        )
    }

    /// Set while the grid is drawn, and read below it.
    private final class Box<Value> { var value: Value? }

    @UIBuilder private func grid(_ shown: [EmojiNames.Emoji], pointed: Box<EmojiNames.Emoji>) -> Void {
        let origin = UI.cursorPos
        ForEachIndex(shown.indices) { i in
            let emoji = shown[i]
            SetCursorPos(ImVec2(
                origin.x + Float(i % Self.columns) * Self.cell, origin.y + Float(i / Self.columns) * Self.cell
            ))
            TapArea("##emoji\(i)", size: ImVec2(Self.cell, Self.cell)) {
                let isPointed = UI.isItemHovered() || ImGui.IsItemFocused()
                let _ = { if isPointed { pointed.value = emoji } }()
                Canvas(width: Self.cell, height: Self.cell) { dl, rect in
                    draw(emoji, isPointed: isPointed, dl: dl, rect: rect)
                }
            }
            .onTap { pick(emoji.scalar) }
        }
    }

    private func draw(
        _ emoji: EmojiNames.Emoji, isPointed: Bool, dl: UnsafeMutablePointer<ImDrawList>, rect: Canvas.Rect
    ) {
        // A picture is only read when it is drawn first.
        guard let font = AppFonts.charcoal, rect.maxY >= dl.pointee.GetClipRectMin().y,
              rect.minY <= dl.pointee.GetClipRectMax().y else { return }
        if isPointed {
            dl.pointee.AddRectFilled(
                rect.origin, ImVec2(rect.maxX, rect.maxY),
                UI.colorU32(ImGuiCol(ImGuiCol_TextSelectedBg.rawValue)), 0, 0
            )
        }
        let size: Float = 16
        let text = String(emoji.scalar)
        let width = UI.calcTextSize(text, font: font).x
        dl.pointee.AddText(
            font, size, ImVec2((rect.minX + (Self.cell - width) / 2).rounded(), rect.minY + (Self.cell - size) / 2),
            UI.colorU32(ImGuiCol(ImGuiCol_Text.rawValue)), text, nil, 0, nil
        )
    }
}
