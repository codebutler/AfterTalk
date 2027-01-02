// SelectableText.swift
// AfterTalkGUI
//
// Read-only text that can be selected and copied. Shows plain text, and Classic Mac SimpleText /
// TeachText 'styl' documents with their font families (Chicago, Geneva, New York/Times,
// Monaco/Courier), sizes, 48-bit RGB colors, bold, italic, underline, outline and shadow.

import Foundation
import SwiftImGui
import CImGui
import ClassicMacFormats

/// What a `SelectableText` shows.
enum SelectableTextContent: Equatable {
    /// Fixed-width text.
    case plain(String)
    /// Text with its own fonts and colors.
    case styled(DecodedMacStyledText)
}

/// A picture below a paragraph of a `SelectableText`.
struct SelectableTextPicture: Equatable {
    let id: UInt32
    let size: ImVec2

    static func == (a: Self, b: Self) -> Bool { (a.id, a.size.x, a.size.y) == (b.id, b.size.x, b.size.y) }
}

/// The selection of one `SelectableText`, and its laid out lines. Keep it as long as the text shows.
@MainActor
final class SelectableTextState {
    /// Character offsets into the text: where the selection started, and its moving end.
    fileprivate(set) var anchor = 0
    fileprivate(set) var focus = 0
    fileprivate var layout: SelectableText.Layout?

    var selection: Range<Int> { min(anchor, focus)..<max(anchor, focus) }

    var selectedText: String {
        guard let layout, !selection.isEmpty else { return "" }
        return String(layout.characters[selection.clamped(to: 0..<layout.characters.count)])
    }

    /// Forgets the text, its lines and the selection.
    func clear() {
        (anchor, focus, layout) = (0, 0, nil)
    }

    func selectAll() {
        anchor = 0
        focus = layout?.characters.count ?? 0
    }

    func copySelection() {
        guard !selection.isEmpty else { return }
        PlatformBridge.copyToClipboard(selectedText)
    }

    /// Keeps the same words selected when paragraphs around them come, go or change.
    fileprivate func follow(from old: SelectableText.Layout, to new: SelectableText.Layout) {
        guard !old.paragraphIDs.isEmpty, !new.paragraphIDs.isEmpty else { return (anchor, focus) = (0, 0) }
        (anchor, focus) = Self.moved((anchor, focus), from: (old.characters, old.paragraphIDs), to: (new.characters, new.paragraphIDs))
    }

    /// Where two offsets into a text are after it changed. An offset whose paragraph is gone moves to the start of the
    /// next one that is still there. When that is so for both, nothing of the selection is left.
    static func moved(
        _ offsets: (Int, Int), from old: (text: [Character], ids: [Int64]), to new: (text: [Character], ids: [Int64])
    ) -> (Int, Int) {
        func starts(_ text: [Character]) -> [Int] { [0] + text.indices.filter { text[$0].isNewline }.map { $0 + 1 } }
        let (oldStarts, newStarts) = (starts(old.text), starts(new.text))
        let places = Dictionary(zip(new.ids, newStarts.indices), uniquingKeysWith: { first, _ in first })
        func move(_ offset: Int) -> (offset: Int, isKept: Bool) {
            let paragraph = (oldStarts.lastIndex { $0 <= offset }) ?? 0
            guard paragraph < old.ids.count else { return (new.text.count, false) }
            if let place = places[old.ids[paragraph]] {
                let end = place + 1 < newStarts.count ? newStarts[place + 1] - 1 : new.text.count
                return (min(newStarts[place] + offset - oldStarts[paragraph], end), true)
            }
            let next = old.ids[paragraph...].lazy.compactMap { places[$0] }.first
            return (next.map { newStarts[$0] } ?? new.text.count, false)
        }
        /// The end of a selection belongs to the character before it. So a line that comes below a selected one, such as
        /// its reactions, does not get into the selection.
        func moveEnd(_ offset: Int) -> (offset: Int, isKept: Bool) {
            guard let paragraph = oldStarts.firstIndex(of: offset), (1...old.ids.count).contains(paragraph) else { return move(offset) }
            guard let place = places[old.ids[paragraph - 1]] else { return (move(offset).offset, false) }
            return (place + 1 < newStarts.count ? newStarts[place + 1] : new.text.count, true)
        }
        let first = offsets.0 > offsets.1 ? moveEnd(offsets.0) : move(offsets.0)
        let second = offsets.1 > offsets.0 ? moveEnd(offsets.1) : move(offsets.1)
        return first.isKept || second.isKept ? (first.offset, second.offset) : (0, 0)
    }

    /// Selects the characters around `offset` that are of the same kind: a word, or the space
    /// between two words.
    fileprivate func selectWord(at offset: Int) {
        guard let characters = layout?.characters, !characters.isEmpty else { return }
        let i = min(offset, characters.count - 1)
        let isWord = characters[i].isWordCharacter
        var (start, end) = (i, i + 1)
        while start > 0, characters[start - 1].isWordCharacter == isWord, !characters[start - 1].isNewline { start -= 1 }
        while end < characters.count, characters[end].isWordCharacter == isWord, !characters[end].isNewline { end += 1 }
        (anchor, focus) = (start, end)
    }

    /// Selects the paragraph around `offset`, with the line break at its end.
    fileprivate func selectParagraph(at offset: Int) {
        guard let characters = layout?.characters else { return }
        var (start, end) = (min(offset, characters.count), min(offset, characters.count))
        while start > 0, !characters[start - 1].isNewline { start -= 1 }
        while end < characters.count, !characters[end].isNewline { end += 1 }
        (anchor, focus) = (start, min(end + 1, characters.count))
    }
}

private extension Character {
    var isWordCharacter: Bool { isLetter || isNumber || self == "_" || self == "'" || self == "’" }
}

/// Read-only text that can be selected with the pointer: drag, double click for a word, triple click
/// for a paragraph, Shift-click to extend. Cmd+C copies and Cmd+A selects all, and so do the first two
/// items of its right-click menu.
///
/// ```swift
/// SelectableText("##readme", .plain(text), width: width, state: textState)
///     .menu { MenuItem("Load All") { loadAll() } }
/// ```
@MainActor
struct SelectableText: Screen {
    private let id: String
    private let content: SelectableTextContent
    private let width: Float
    private let state: SelectableTextState
    private var extraMenuItems: (() -> Void)?
    private var pictures: [Int: SelectableTextPicture] = [:]
    private var texture: (UInt32) -> ImTextureID? = { _ in nil }
    private var hangs = false
    private var paragraphIDs: [Int64] = []
    private var onRightClick: ((Int) -> Void)?

    init(_ id: String, _ content: SelectableTextContent, width: Float, state: SelectableTextState) {
        self.id = id
        self.content = content
        self.width = width
        self.state = state
    }

    /// Items below Copy and Select All in the right-click menu.
    func menu(@UIBuilder _ items: @escaping () -> Void) -> SelectableText {
        var copy = self
        copy.extraMenuItems = items
        return copy
    }

    /// Pictures by the number of the paragraph that they are below, from 0. One that is too wide for the text is made smaller.
    func pictures(_ pictures: [Int: SelectableTextPicture], texture: @escaping (UInt32) -> ImTextureID?) -> SelectableText {
        var copy = self
        copy.pictures = pictures
        copy.texture = texture
        return copy
    }

    /// A number for each paragraph that stays with it when the text changes, so that the selection does too. Without
    /// them, a change clears the selection.
    func paragraphIDs(_ ids: [Int64]) -> SelectableText {
        var copy = self
        copy.paragraphIDs = ids
        return copy
    }

    /// Called with the number of the paragraph under the pointer, from 0, when the right-click menu opens. The text can
    /// change while the menu is open, so note then what the paragraph is about.
    func onRightClick(_ action: @escaping (Int) -> Void) -> SelectableText {
        var copy = self
        copy.onRightClick = action
        return copy
    }

    /// The further lines of a paragraph start below its second run instead of at the left edge, so that its first run,
    /// such as the time of a chat message, stands alone in the margin.
    func hangsBelowSecondRun() -> SelectableText {
        var copy = self
        copy.hangs = true
        return copy
    }

    fileprivate struct Piece {
        /// Offset of the first character in the whole text.
        let start: Int
        var source: [Character]
        /// `source` with its tabs replaced by spaces.
        var text: String
        let font: UnsafeMutablePointer<ImFont>
        let fontSize: Float
        let x: Float
        var width: Float
        /// `nil` for plain text, which has the color of the app's own text.
        let style: MacStyleRecord?
    }

    fileprivate struct Line {
        /// Offsets of the first character, and of the line break or next line's first character.
        var start: Int
        var end: Int
        var pieces: [Piece] = []
        var height: Float = 0
        var y: Float = 0
        /// What is below it, in the size in which it is drawn.
        var picture: SelectableTextPicture?
        var pictureX: Float = 0
    }

    fileprivate struct Layout {
        let content: SelectableTextContent
        let pictures: [Int: SelectableTextPicture]
        let paragraphIDs: [Int64]
        let width: Float
        let characters: [Character]
        let lines: [Line]
        let height: Float
    }

    private struct Run {
        let text: String
        let font: UnsafeMutablePointer<ImFont>
        let fontSize: Float
        let lineHeight: Float
        let style: MacStyleRecord?
    }

    @UIBuilder var body: Void {
        let layout = currentLayout()
        let size = ImVec2(layout.width, max(16, layout.height))
        let origin = UI.cursorPos
        KeyboardShortcut(ImGuiKey(ImGuiKey_C.rawValue), modifiers: .command) { state.copySelection() }
        KeyboardShortcut(ImGuiKey(ImGuiKey_A.rawValue), modifiers: .command) { state.selectAll() }
        #if os(WASI)
        // Text fields take Ctrl here too.
        KeyboardShortcut(ImGuiKey(ImGuiKey_C.rawValue), modifiers: .ctrl) { state.copySelection() }
        KeyboardShortcut(ImGuiKey(ImGuiKey_A.rawValue), modifiers: .ctrl) { state.selectAll() }
        #endif
        SelectionArea(id: id, size: size, layout: layout, state: state, onRightClick: onRightClick)
            .contextMenu {
                MenuItem("Copy", shortcut: "Cmd+C", enabled: !state.selection.isEmpty) { state.copySelection() }
                MenuItem("Select All", shortcut: "Cmd+A") { state.selectAll() }
                if let extraMenuItems {
                    Separator()
                    extraMenuItems()
                }
            }
        SetCursorPos(origin)
        Canvas(size: size) { dl, rect in
            draw(layout, dl: dl, origin: rect.origin)
        }
    }

    private func currentLayout() -> Layout {
        let width = max(80, self.width.rounded(.down))
        if let layout = state.layout, layout.width == width, layout.content == content, layout.pictures == pictures { return layout }
        let layout = computeLayout(width: width)
        if let old = state.layout, old.content != content { state.follow(from: old, to: layout) }
        state.layout = layout
        return layout
    }

    // MARK: - Drawing

    private func draw(_ layout: Layout, dl: UnsafeMutablePointer<ImDrawList>, origin: ImVec2) {
        let dark = UI.isDarkMode
        let outlineInteriorCol = UI.platinumDocumentBgU32
        let textColor = ImGui.GetColorU32(ImGuiCol(ImGuiCol_Text.rawValue), 1)
        let selectionColor = ImGui.GetColorU32(ImGuiCol(ImGuiCol_TextSelectedBg.rawValue), 1)
        let selection = state.selection
        let visible = (dl.pointee.GetClipRectMin().y - origin.y)...(dl.pointee.GetClipRectMax().y - origin.y)

        for line in layout.lines {
            guard let picture = line.picture, let texture = texture(picture.id) else { continue }
            let top = line.y + line.height + Self.pictureGap
            guard top + picture.size.y >= visible.lowerBound, top <= visible.upperBound else { continue }
            let corner = ImVec2(origin.x + line.pictureX, origin.y + top)
            let end = ImVec2(corner.x + picture.size.x, corner.y + picture.size.y)
            dl.pointee.AddImage(ImTextureRef(texture), corner, end, ImVec2(0, 0), ImVec2(1, 1), 0xFFFF_FFFF)
            // The selected line break has the picture with it.
            if selection.lowerBound <= line.end, selection.upperBound > line.end {
                dl.pointee.AddRectFilled(corner, end, selectionColor & 0x00FF_FFFF | 0x8000_0000, 0, 0)
            }
        }
        for line in layout.lines where line.y + line.height >= visible.lowerBound && line.y <= visible.upperBound {
            if selection.lowerBound <= line.end && selection.upperBound > line.start && !selection.isEmpty {
                let x0 = Self.x(of: max(selection.lowerBound, line.start), in: line)
                // A selected line break shows as a bit of highlight after the text.
                let x1 = Self.x(of: min(selection.upperBound, line.end), in: line)
                    + (selection.upperBound > line.end ? 4 : 0)
                dl.pointee.AddRectFilled(
                    ImVec2(origin.x + x0, origin.y + line.y),
                    ImVec2(origin.x + x1, origin.y + line.y + line.height), selectionColor, 0, 0
                )
            }
            // Pieces of different sizes stand on the same line.
            let bottom = origin.y + line.y + line.height
            for piece in line.pieces {
                let drawY = bottom - piece.fontSize
                let drawX = origin.x + piece.x
                guard let style = piece.style else {
                    dl.pointee.AddText(
                        piece.font, piece.fontSize, ImVec2(drawX, drawY), textColor, piece.text, nil, 0, nil
                    )
                    continue
                }
                let fg = Self.ink(style.color, dark: dark)
                let face = style.face

                if face.contains(.shadow) {
                    let shadowCol = dark
                        ? IM_COL32(0x00, 0x00, 0x00, 210)
                        : IM_COL32(0x88, 0x88, 0x88, 210)
                    dl.pointee.AddText(
                        piece.font, piece.fontSize,
                        ImVec2(drawX + 1.5, drawY + 1.5),
                        shadowCol, piece.text, nil, 0, nil
                    )
                }

                if face.contains(.outline) {
                    let offsets: [(Float, Float)] = [(-1, 0), (1, 0), (0, -1), (0, 1)]
                    for (ox, oy) in offsets {
                        dl.pointee.AddText(
                            piece.font, piece.fontSize,
                            ImVec2(drawX + ox, drawY + oy),
                            fg, piece.text, nil, 0, nil
                        )
                    }
                    dl.pointee.AddText(
                        piece.font, piece.fontSize,
                        ImVec2(drawX, drawY),
                        outlineInteriorCol, piece.text, nil, 0, nil
                    )
                } else {
                    var look = TextLook()
                    // Charcoal is heavy already.
                    if face.contains(.bold) && piece.font != AppFonts.charcoal { look.insert(.bold) }
                    if face.contains(.italic) && piece.font != AppFonts.serifItalic { look.insert(.italic) }
                    if face.contains(.underline) { look.insert(.underline) }
                    look.draw(
                        piece.text, font: piece.font, size: piece.fontSize, at: ImVec2(drawX, drawY), color: fg,
                        width: piece.width, on: dl
                    )
                }
            }
        }
    }

    /// A color that was chosen for white paper, as it is drawn.
    static func ink(_ color: MacRGBColor, dark: Bool) -> ImU32 {
        guard dark else { return IM_COL32(color.r, color.g, color.b, 255) }
        // Black becomes light on dark Platinum paper.
        if color.r < 40 && color.g < 40 && color.b < 40 { return IM_COL32(0xEC, 0xEC, 0xF2, 255) }
        // Others get lighter, so that they can be read on #1B1B1F.
        let luma = 0.299 * Float(color.r) + 0.587 * Float(color.g) + 0.114 * Float(color.b)
        guard luma < 125 else { return IM_COL32(color.r, color.g, color.b, 255) }
        let t = min(0.68, (125 - luma) / 155)
        func lifted(_ part: UInt8, to light: Float) -> UInt8 { UInt8(min(255, (Float(part) + (light - Float(part)) * t).rounded())) }
        return IM_COL32(lifted(color.r, to: 242), lifted(color.g, to: 242), lifted(color.b, to: 248), 255)
    }

    // MARK: - Layout

    /// Distance of the character at `offset` from the start of the line.
    fileprivate static func x(of offset: Int, in line: Line) -> Float {
        guard let piece = line.pieces.last(where: { $0.start <= offset }) else { return 0 }
        let count = min(offset - piece.start, piece.source.count)
        return count == piece.source.count ? piece.x + piece.width : piece.x + width(of: piece.source[..<count], in: piece)
    }

    /// Offset of the character boundary closest to a point in the text.
    fileprivate static func offset(at point: ImVec2, in layout: Layout) -> Int {
        guard let (line, piece, count) = hit(point, in: layout) else { return 0 }
        guard let piece else { return line.start }
        guard count < piece.source.count else { return piece.start + count }
        let left = piece.x + width(of: piece.source[..<count], in: piece)
        let right = piece.x + width(of: piece.source[...count], in: piece)
        return piece.start + (point.x < (left + right) / 2 ? count : count + 1)
    }

    /// Offset of the character under a point in the text, or of the last one of its line.
    fileprivate static func character(at point: ImVec2, in layout: Layout) -> Int {
        guard let (line, piece, count) = hit(point, in: layout) else { return 0 }
        guard let piece else { return line.start }
        return max(line.start, min(piece.start + count, line.end - 1))
    }

    /// The line and piece at a point, and how many characters of the piece end left of it.
    private static func hit(_ point: ImVec2, in layout: Layout) -> (Line, Piece?, Int)? {
        guard let line = layout.lines.last(where: { $0.y <= point.y }) ?? layout.lines.first else { return nil }
        guard let piece = line.pieces.last(where: { $0.x <= point.x }) else { return (line, nil, 0) }
        let count = longestPrefix(of: piece.source.count) { count in
            piece.x + width(of: piece.source[..<count], in: piece) <= point.x
        }
        return (line, piece, count)
    }

    /// The largest number from 0 to `count` that `fits`, when every smaller one fits too. Tries
    /// numbers close to the result only, so that the cost does not grow with the rest of the text.
    static func longestPrefix(of count: Int, fits: (Int) -> Bool) -> Int {
        var (low, high) = (0, 64)
        while high <= count, fits(high) { (low, high) = (high, high * 2) }
        high = min(high, count + 1)
        while high - low > 1 {
            let middle = (low + high) / 2
            if fits(middle) { low = middle } else { high = middle }
        }
        return low
    }

    private static func width(of characters: ArraySlice<Character>, in piece: Piece) -> Float {
        measure(expandTabs(String(characters)), font: piece.font, size: piece.fontSize)
    }

    /// At the size at which it is drawn, because emoji grow in steps and not evenly with the font.
    private static func measure(_ text: String, font: UnsafeMutablePointer<ImFont>, size: Float) -> Float {
        // Only a font that was pushed knows how dense the dots of this screen are.
        ImGui.PushFont(font)
        defer { ImGui.PopFont() }
        return font.pointee.CalcTextSizeA(size, .greatestFiniteMagnitude, 0, text, nil, nil).x
    }

    private static func expandTabs(_ text: String) -> String {
        text.replacingOccurrences(of: "\t", with: "    ")
    }

    private func runs() -> [Run] {
        switch content {
        case .plain(let text):
            guard let font = AppFonts.monospace ?? AppFonts.geneva else { return [] }
            return [Run(
                text: text, font: font, fontSize: 12,
                lineHeight: UI.calcTextSize("Ag", font: font).y, style: nil
            )]
        case .styled(let document):
            return document.runs.compactMap { run in
                guard let font = resolveFont(for: run.style) else { return nil }
                let fontSize = scaledPointSize(for: run.style)
                return Run(
                    text: run.text, font: font, fontSize: fontSize,
                    lineHeight: max(fontSize * 1.25, 16), style: run.style
                )
            }
        }
    }

    private func resolveFont(for style: MacStyleRecord) -> UnsafeMutablePointer<ImFont>? {
        // The others lean while they are drawn.
        if style.face.contains(.italic), style.fontCategory == .serif, let serifItalic = AppFonts.serifItalic {
            return serifItalic
        }
        switch style.fontCategory {
        case .system:
            return AppFonts.charcoal ?? AppFonts.genevaMedium ?? UI.currentFont
        case .monospace:
            return AppFonts.monospace ?? AppFonts.geneva ?? UI.currentFont
        case .serif:
            return AppFonts.serif ?? AppFonts.genevaMedium ?? AppFonts.geneva ?? UI.currentFont
        case .sansSerif, .symbol:
            if style.face.contains(.bold), let charcoal = AppFonts.charcoal {
                return charcoal
            }
            return AppFonts.genevaMedium ?? AppFonts.geneva ?? UI.currentFont
        }
    }

    private func scaledPointSize(for style: MacStyleRecord) -> Float {
        // Classic Mac 9-36pt mapped smoothly to logical UI points (12pt -> ~14px readable)
        let raw = max(9, min(36, Int(style.fontSize)))
        return max(11.0, min(34.0, Float(raw) * 1.15))
    }

    private func computeLayout(width: Float) -> Layout {
        var lines: [Line] = []
        var characters: [Character] = []
        var line = Line(start: 0, end: 0)
        var penX: Float = 0
        var paragraphNumber = 0
        /// Where the further lines of this paragraph start. `nil` until its second run.
        var indent: Float?

        func addPicture() {
            line.picture = picture(below: paragraphNumber, width: width - (indent ?? 0))
            line.pictureX = indent ?? 0
        }
        func endLine() {
            line.end = characters.count
            lines.append(line)
            penX = indent ?? 0
        }

        for run in runs() {
            // Dear ImGui starts a text at a whole point, so a piece for each word would leave uneven gaps.
            penX = penX.rounded(.up)
            if hangs, indent == nil, penX > 0 { indent = min(penX, (width / 2).rounded(.down)) }
            var startsPiece = true
            func add(_ source: ArraySlice<Character>, width: Float) {
                if !startsPiece, let last = line.pieces.indices.last {
                    line.pieces[last].source += source
                    line.pieces[last].text += Self.expandTabs(String(source))
                    line.pieces[last].width += width
                } else {
                    line.pieces.append(Piece(
                        start: characters.count, source: Array(source), text: Self.expandTabs(String(source)),
                        font: run.font, fontSize: run.fontSize,
                        x: penX, width: width, style: run.style
                    ))
                    startsPiece = false
                }
                line.height = max(line.height, run.lineHeight)
                characters.append(contentsOf: source)
                penX += width
            }
            func measured(_ source: ArraySlice<Character>) -> Float {
                Self.measure(Self.expandTabs(String(source)), font: run.font, size: run.fontSize)
            }

            let runCharacters = Array(run.text)
            for (index, paragraph) in runCharacters.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if index > 0 {
                    line.height = max(line.height, run.lineHeight)
                    addPicture()
                    paragraphNumber += 1
                    indent = nil
                    endLine()
                    characters.append("\n")
                    line = Line(start: characters.count, end: characters.count)
                }
                for token in Self.tokens(paragraph) {
                    if token.first?.isBlank == true {
                        add(token, width: measured(token))
                        continue
                    }
                    var rest = token
                    // A word that is wider than the whole line goes on several lines. Never measure
                    // all of it, because a file can be one long word.
                    while true {
                        let count = max(1, Self.longestPrefix(of: rest.count) { measured(rest.prefix($0)) <= width - (indent ?? 0) })
                        let part = rest.prefix(count)
                        let partWidth = measured(part)
                        if penX > (indent ?? 0), count < rest.count || penX + partWidth > width {
                            endLine()
                            line = Line(start: characters.count, end: characters.count)
                        }
                        add(part, width: partWidth)
                        rest = rest.dropFirst(count)
                        if rest.isEmpty { break }
                        endLine()
                        line = Line(start: characters.count, end: characters.count)
                    }
                }
            }
        }
        addPicture()
        endLine()

        let lineGap: Float = if case .styled = content { 2 } else { 0 }
        var y: Float = 0
        for i in lines.indices {
            lines[i].height = max(lines[i].height, 12)
            lines[i].y = y
            y += lines[i].height + lineGap
            if let picture = lines[i].picture { y += picture.size.y + Self.pictureGap * 2 }
        }
        return Layout(content: content, pictures: pictures, paragraphIDs: paragraphIDs, width: width, characters: characters, lines: lines, height: y)
    }

    private static let pictureGap: Float = 3

    private func picture(below paragraph: Int, width: Float) -> SelectableTextPicture? {
        guard let picture = pictures[paragraph] else { return nil }
        guard picture.size.x > width else { return picture }
        return SelectableTextPicture(id: picture.id, size: ImVec2(width, max(1, (picture.size.y * width / picture.size.x).rounded())))
    }

    /// Splits a paragraph into words and the blanks between them.
    private static func tokens(_ paragraph: ArraySlice<Character>) -> [ArraySlice<Character>] {
        var result: [ArraySlice<Character>] = []
        var start = paragraph.startIndex
        for i in paragraph.indices where i > start && paragraph[i].isBlank != paragraph[i - 1].isBlank {
            result.append(paragraph[start..<i])
            start = i
        }
        if start < paragraph.endIndex { result.append(paragraph[start...]) }
        return result
    }
}

private extension Character {
    var isBlank: Bool { self == " " || self == "\t" }
}

/// The part of `SelectableText` that follows the pointer.
@MainActor
private struct SelectionArea: UIComponent {
    let id: String
    let size: ImVec2
    let layout: SelectableText.Layout
    let state: SelectableTextState
    let onRightClick: ((Int) -> Void)?

    nonisolated func render() {
        MainActor.assumeIsolated {
            let origin = ImGui.GetCursorScreenPos()
            CImGui_PushItemFlagNoTabStop()
            _ = ImGui.InvisibleButton(id, size)
            CImGui_PopItemFlagNoTabStop()

            if ImGui.IsItemHovered(0) || ImGui.IsItemActive() {
                ImGui.SetMouseCursor(ImGuiMouseCursor(ImGuiMouseCursor_TextInput.rawValue))
            }
            let mouse = ImGui.GetMousePos()
            let point = ImVec2(mouse.x - origin.x, mouse.y - origin.y)
            if ImGui.IsItemHovered(0), ImGui.IsMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Right.rawValue), false) {
                let offset = SelectableText.character(at: point, in: layout)
                onRightClick?(layout.characters[..<min(offset, layout.characters.count)].count(where: \.isNewline))
            }
            if ImGui.IsItemActivated() {
                switch ImGui.GetMouseClickedCount(0) {
                case 2:
                    state.selectWord(at: SelectableText.character(at: point, in: layout))
                case 3...:
                    state.selectParagraph(at: SelectableText.character(at: point, in: layout))
                default:
                    let offset = SelectableText.offset(at: point, in: layout)
                    state.focus = offset
                    if !ImGui.GetIO().pointee.KeyShift { state.anchor = offset }
                }
            } else if ImGui.IsItemActive(), ImGui.IsMouseDragging(0, 2) {
                state.focus = SelectableText.offset(at: point, in: layout)
                scrollTowardPointer(mouse)
            }
        }
    }

    /// Scrolls the pane while the pointer is dragged above or below it.
    private func scrollTowardPointer(_ mouse: ImVec2) {
        let top = ImGui.GetWindowPos().y
        let bottom = top + ImGui.GetWindowSize().y
        let distance = mouse.y < top ? mouse.y - top : max(0, mouse.y - bottom)
        guard distance != 0 else { return }
        ImGui.SetScrollY(max(0, min(ImGui.GetScrollMaxY(), ImGui.GetScrollY() + distance * 0.2)))
    }
}
