// PlatinumLists.swift
// AfterTalkGUI
//
// The one way to make a multi-column list, a list without column headers, and a white box with a sunken
// border.

import SwiftImGui
import CImGui

/// A multi-column list with headers: Geneva text, striped rows and Platinum colors.
///
/// ```swift
/// ListTable("##ports", columns: 2, size: ImVec2(width, 120)) {
///     TableSetupColumn("Port", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue))
///     TableHeadersRow()
///     ListTableRow(selected: isSelected)
///     TableNextColumn()
///     Text(port.name)
/// }
/// ```
@MainActor
struct ListTable: Screen {
    enum Style {
        /// A bordered list inside a window or dialog.
        case bordered
        /// A list that fills its window to the edges, like the Finder's list view.
        case fullWindow
        /// A bordered list as tall as its rows, for a pane that scrolls as a whole.
        case unscrolled
        /// Icons under section headers, without stripes or row lines.
        case sections
    }

    let id: String
    let columns: Int32
    let size: ImVec2
    let style: Style
    /// A click on a column header sorts; handle it with `OnTableSortSpecs`.
    let isSortable: Bool
    /// Fixed-width text, for code listings.
    let isMonospaced: Bool
    let content: () -> Void

    init(
        _ id: String,
        columns: Int32,
        size: ImVec2 = ImVec2(0, 0),
        style: Style = .bordered,
        isSortable: Bool = false,
        isMonospaced: Bool = false,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.id = id
        self.columns = columns
        self.size = size
        self.style = style
        self.isSortable = isSortable
        self.isMonospaced = isMonospaced
        self.content = content
    }

    @UIBuilder var body: Void {
        if isMonospaced {
            MonospaceScope { table }
        } else {
            ListFontScope { table }
        }
    }

    @UIBuilder private var table: Void {
        if style == .unscrolled {
            // The header is drawn over the top line of the border, so draw the border again on top.
            // The margin keeps the right line clear of the scroll bar of the pane around the list.
            let width: Float = UI.contentRegionAvail.x - 6
            let origin = UI.cursorScreenPos
            table(size: ImVec2(width, 0))
            let bottom: Float = UI.cursorScreenPos.y - UI.itemSpacing.y
            DrawList(.window) { dl in
                dl.pointee.AddRect(
                    origin, ImVec2(origin.x + width, bottom),
                    UI.colorU32(ImGuiCol(ImGuiCol_Border.rawValue)), 0, 0, 1.0
                )
            }
        } else {
            table(size: size)
        }
    }

    @UIBuilder private func table(size: ImVec2) -> Void {
        Table(id, columns: columns, flags: flags, outerSize: size, content: content)
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
    }

    private var flags: ImGuiTableFlags {
        var flags = ImGuiTableFlags_RowBg.rawValue
            | ImGuiTableFlags_BordersInnerV.rawValue
            | ImGuiTableFlags_Resizable.rawValue
            | ImGuiTableFlags_SizingStretchProp.rawValue
        switch style {
        case .bordered:
            flags |= ImGuiTableFlags_BordersInnerH.rawValue
                | ImGuiTableFlags_BordersOuter.rawValue
                | ImGuiTableFlags_ScrollY.rawValue
        case .fullWindow:
            flags |= ImGuiTableFlags_PadOuterX.rawValue | ImGuiTableFlags_ScrollY.rawValue
        case .unscrolled:
            flags |= ImGuiTableFlags_BordersInnerH.rawValue | ImGuiTableFlags_BordersOuter.rawValue
        case .sections:
            flags = ImGuiTableFlags_BordersOuter.rawValue | ImGuiTableFlags_ScrollY.rawValue
        }
        if isSortable {
            flags |= ImGuiTableFlags_Sortable.rawValue
        }
        return ImGuiTableFlags(flags)
    }
}

/// Starts a `ListTable` row that can be selected. Rows that can't be selected use `TableNextRow`.
@MainActor
struct ListTableRow: Screen {
    let selected: Bool
    /// Background of an unselected row, such as the color of a Finder label.
    var tint: UInt32? = nil

    @UIBuilder var body: Void {
        TableNextRow()
        if let color = selected ? UI.platinumRowHighlightU32() : tint {
            TableSetBgColor(
                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                color: color
            )
        }
    }
}

/// A list without columns or headers: Geneva text, and a highlight that reaches the border.
///
/// ```swift
/// PlainList("##volumes", count: volumes.count, selection: $selected, size: ImVec2(width, 120),
///           emptyText: "No volumes.") { i in
///     PlainListIcon(SystemIconTextures.shared.volume16)
///     Text(volumes[i].name)
/// }
/// .typeAheadLabels { i in volumes[i].name }
/// ```
@MainActor
struct PlainList: Screen {
    private static let rowInset: Float = 6

    private let id: String
    private let size: ImVec2
    /// Shown when the list has no rows.
    private let emptyText: String
    private let count: Int
    private var list: SelectableList

    init(
        _ id: String,
        count: Int,
        selection: Binding<Int32>,
        size: ImVec2,
        emptyText: String = "",
        @UIBuilder row: @escaping @MainActor (Int) -> Void
    ) {
        self.id = id
        self.size = size
        self.emptyText = emptyText
        self.count = count
        self.list = SelectableList(count: count, selection: selection, content: row)
            .rowInset(Self.rowInset)
            .centersRows()
    }

    /// Double click, or Return.
    func onDoubleClick(_ action: @escaping (Int) -> Void) -> PlainList {
        with { $0.onDoubleClick(action) }
    }

    func rowContextMenu(@UIBuilder _ content: @escaping @MainActor (Int) -> Void) -> PlainList {
        with { $0.rowContextMenu(content) }
    }

    /// An ID for each row that stays with its item, so that an open context menu does too when rows come and go.
    func rowID(_ id: @escaping (Int) -> String) -> PlainList {
        with { $0.rowID(id) }
    }

    /// Rows of their own height, whose content starts at the top of the row.
    func rowHeight(_ height: @escaping (Int) -> Float) -> PlainList {
        with { $0.rowHeight(height).centersRows(false) }
    }

    /// Rows that are a line between two groups.
    func rowIsDivider(_ isDivider: @escaping (Int) -> Bool) -> PlainList {
        with { $0.rowIsDivider(isDivider) }
    }

    /// Text of each row, to select a row by typing the start of it.
    func typeAheadLabels(_ label: @escaping (Int) -> String?) -> PlainList {
        with { $0.typeAheadLabels(label) }
    }

    private func with(_ change: (SelectableList) -> SelectableList) -> PlainList {
        var copy = self
        copy.list = change(list)
        return copy
    }

    @UIBuilder var body: Void {
        if count == 0 {
            ListWell(id, size: size) {
                ListFontScope { TextDisabled(emptyText) }
            }
        } else {
            ListWell(id, size: size, padding: ImVec2(0, 1)) {
                ListFontScope { list }
            }
        }
    }
}

/// The small icon before the text of a `PlainList` row, level with the middle of the text.
@MainActor
struct PlainListIcon: Screen {
    private static let size: Float = 16
    private let draw: (UnsafeMutablePointer<ImDrawList>, _ topLeft: ImVec2) -> Void

    init(_ texture: ImTextureID) {
        self.init { dl, topLeft in
            guard texture != ImTextureID_Invalid else { return }
            dl.pointee.AddImage(
                ImTextureRef(texture), topLeft, ImVec2(topLeft.x + Self.size, topLeft.y + Self.size),
                ImVec2(0, 0), ImVec2(1, 1), 0xFFFF_FFFF
            )
        }
    }

    /// Draws in a square of 16 points that starts at `topLeft`.
    init(draw: @escaping (UnsafeMutablePointer<ImDrawList>, _ topLeft: ImVec2) -> Void) {
        self.draw = draw
    }

    @UIBuilder var body: Void {
        let lineHeight = UI.calcTextSize("X").y
        let y = UI.cursorPos.y
        Canvas(width: Self.size, height: lineHeight) { dl, rect in
            draw(dl, ImVec2(rect.minX, (rect.minY + (lineHeight - Self.size) / 2).rounded()))
        }
        SameLine(spacing: 6)
        SetCursorPosY(y)
    }
}

/// A white box with a sunken border that scrolls: holds a log, or the text shown when a list has no
/// rows. For a list, use `PlainList`.
@MainActor
struct ListWell: Screen {
    let id: String
    let size: ImVec2
    /// Space between the border and the contents, where the standard one doesn't fit.
    let padding: ImVec2?
    let scrollsHorizontally: Bool
    let content: () -> Void

    init(
        _ id: String,
        size: ImVec2,
        padding: ImVec2? = nil,
        scrollsHorizontally: Bool = false,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.id = id
        self.size = size
        self.padding = padding
        self.scrollsHorizontally = scrollsHorizontally
        self.content = content
    }

    @UIBuilder var body: Void {
        if let padding {
            well.styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), padding)
        } else {
            well
        }
    }

    private var well: some UIComponent {
        Child(
            id,
            size: size,
            childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
            windowFlags: scrollsHorizontally
                ? ImGuiWindowFlags(ImGuiWindowFlags_HorizontalScrollbar.rawValue)
                : 0,
            content: content
        )
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }
}
