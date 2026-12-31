// PlatinumLists.swift
// AfterTalkGUI
//
// The one way to make a multi-column list, and the one way to make a white box with a sunken border.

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

/// A white box with a sunken border that scrolls: holds a `SelectableList`, a log, or the text shown
/// when a list has no rows.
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
