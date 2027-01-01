import Foundation
import CImGui

/// A declarative list of selectable rows with built-in support for
/// selection binding, double-click, and per-row context menus.
///
/// ```swift
/// SelectableList(count: items.count, selection: $selectedIndex) { i in
///     Text(items[i].name)
/// }
/// .onDoubleClick { i in openItem(i) }
/// .rowContextMenu { i in
///     MenuItem("Delete") { delete(i) }
/// }
/// ```
public struct SelectableList: UIComponent {
    private let count: Int
    private let selection: Binding<Int32>
    private let content: @MainActor (Int) -> Void
    private var _onDoubleClick: ((Int) -> Void)?
    private var _rowContextMenu: (@MainActor (Int) -> Void)?
    private var _rowDisabled: ((Int) -> Bool)?
    private var _rowIsDivider: ((Int) -> Bool)?
    private var _rowSectionHeader: ((Int) -> String?)?
    private var _typeAheadLabels: ((Int) -> String?)?
    private var _sectionHeaderFont: UnsafeMutablePointer<ImFont>?
    private var _rowID: ((Int) -> String)?
    private var _rowHeight: Float?
    private var _heightOfRow: ((Int) -> Float)?
    private var _rowInset: Float = 0
    private var _centersRows = false

    public init(
        count: Int,
        selection: Binding<Int32>,
        @UIBuilder content: @escaping @MainActor (Int) -> Void
    ) {
        self.count = count
        self.selection = selection
        self.content = content
    }

    /// Called when a row is double-clicked (or activated via Return/Enter when keyboard-focused).
    public func onDoubleClick(_ action: @escaping (Int) -> Void) -> SelectableList {
        var copy = self
        copy._onDoubleClick = action
        return copy
    }

    /// Builds a context menu for the given row index.
    public func rowContextMenu(@UIBuilder _ builder: @escaping @MainActor (Int) -> Void) -> SelectableList {
        var copy = self
        copy._rowContextMenu = builder
        return copy
    }

    /// Gives each row an ID that stays with its item when rows are added above it. Without it, an open context menu
    /// belongs to the place in the list and can act on another item.
    public func rowID(_ id: @escaping (Int) -> String) -> SelectableList {
        var copy = self
        copy._rowID = id
        return copy
    }

    /// Returns true for rows that should appear disabled (grayed out and non-selectable).
    public func rowDisabled(_ predicate: @escaping (Int) -> Bool) -> SelectableList {
        var copy = self
        copy._rowDisabled = predicate
        return copy
    }

    /// Returns true for rows that should render as a non-selectable visual divider.
    public func rowIsDivider(_ predicate: @escaping (Int) -> Bool) -> SelectableList {
        var copy = self
        copy._rowIsDivider = predicate
        return copy
    }

    /// Returns a non-nil section title for rows that should render as a non-selectable
    /// Platinum inline section header (e.g. "On Network", "Saved Servers").
    public func rowSectionHeader(_ provider: @escaping (Int) -> String?) -> SelectableList {
        var copy = self
        copy._rowSectionHeader = provider
        return copy
    }

    /// Provides searchable text labels for Classic Mac OS type-ahead selection while this list is focused.
    public func typeAheadLabels(_ provider: @escaping (Int) -> String?) -> SelectableList {
        var copy = self
        copy._typeAheadLabels = provider
        return copy
    }

    /// Optional font override for inline Platinum section headers (e.g. Geneva 13px
    /// when list rows use Charcoal 16px).
    public func sectionHeaderFont(_ font: UnsafeMutablePointer<ImFont>?) -> SelectableList {
        var copy = self
        copy._sectionHeaderFont = font
        return copy
    }

    /// Optional explicit minimum height in points for selectable rows.
    public func rowHeight(_ height: Float) -> SelectableList {
        var copy = self
        copy._rowHeight = height
        return copy
    }

    /// A height for each row, for a list with more than one kind of row.
    public func rowHeight(_ height: @escaping (Int) -> Float) -> SelectableList {
        var copy = self
        copy._heightOfRow = height
        return copy
    }

    /// Space between the left edge and the content of a row. The highlight still starts at the edge.
    public func rowInset(_ inset: Float) -> SelectableList {
        var copy = self
        copy._rowInset = inset
        return copy
    }

    /// Puts a line of text in the middle of the row's height instead of at its top.
    public func centersRows(_ centers: Bool = true) -> SelectableList {
        var copy = self
        copy._centersRows = centers
        return copy
    }

    private func isRowSelectable(_ i: Int) -> Bool {
        if _rowSectionHeader?(i) != nil { return false }
        if _rowIsDivider?(i) == true { return false }
        if _rowDisabled?(i) == true { return false }
        return true
    }

    public func render() {
        MainActor.assumeIsolated {
            // Compute selectable indices and a single roving Tab stop for the whole list
            // (authentic Mac OS 9 List Manager behavior: Tab enters on current selection,
            // Up/Down/Home/End/PageUp/PageDown/type-ahead navigate rows, Tab exits to next control).
            var selectableIndices: [Int] = []
            selectableIndices.reserveCapacity(count)
            for i in 0..<count where isRowSelectable(i) {
                selectableIndices.append(i)
            }

            let currentSel = Int(selection.value)
            let tabStopIndex: Int = selectableIndices.contains(currentSel)
                ? currentSel
                : (selectableIndices.first ?? -1)

            var rowIDs: [Int: ImGuiID] = [:]
            rowIDs.reserveCapacity(selectableIndices.count)
            var focusedRowIndex: Int? = nil
            var focusedRowScreenRect: (min: ImVec2, max: ImVec2)? = nil
            var pendingDoubleClickRow: Int? = nil
            let minRowH = max(_rowHeight ?? 18.0, ImGui.GetTextLineHeight())
            let listID: ImGuiID = "##selectable_list".withCString { cstr in
                ImGui.GetID(cstr, cstr + strlen(cstr))
            }

            for i in 0..<count {
                if let id = _rowID?(i) { id.withCString { ImGui.PushID($0) } } else { ImGui.PushID(Int32(i)) }

                if let headerTitle = _rowSectionHeader?(i) {
                    if i > 0 {
                        ImGui.Dummy(ImVec2(0, 2))
                    }
                    if let hdrFont = _sectionHeaderFont {
                        ImGui.PushFont(hdrFont)
                    }
                    let cursor = ImGui.GetCursorScreenPos()
                    let availX = ImGui.GetContentRegionAvail().x
                    let textSz = ImGui.CalcTextSize(headerTitle)
                    let drawTop = (i > 0)
                    let rowH = drawTop ? max(21.0, textSz.y + 7.0) : max(20.0, textSz.y + 6.0)
                    let winActive = PlatinumIsWindowActive()
                    var advanceH = rowH
                    if let dl = ImGui.GetWindowDrawList() {
                        // Authentic Mac OS 9 Appearance Manager beveled Platinum list header bar,
                        // flush edge-to-edge against the list box's inner frame (and scrollbar).
                        let clipMin = dl.pointee.GetClipRectMin()
                        let clipMax = dl.pointee.GetClipRectMax()
                        let x1 = floor(clipMin.x)
                        let x2 = ceil(clipMax.x)
                        let padY = ImGui.GetStyle().pointee.WindowPadding.y
                        let y1 = drawTop ? floor(cursor.y) : floor(cursor.y - max(0.0, padY - 1.0))
                        let y2 = y1 + rowH
                        platinum_draw_list_header_cell(
                            dl,
                            Int32(x1), Int32(y1), Int32(x2), Int32(y2),
                            winActive, false, false,
                            drawTop, false, false
                        )
                        let textCol: ImU32 = winActive
                            ? ImGui.GetColorU32(ImGuiCol(ImGuiCol_Text.rawValue), 1.0)
                            : ImGui.GetColorU32(ImGuiCol(ImGuiCol_TextDisabled.rawValue), 1.0)
                        let tx = floor(cursor.x + _rowInset)
                        let innerTop = drawTop ? (y1 + 2.0) : (y1 + 1.0)
                        let innerBot = y2 - 2.0
                        let ty = floor(innerTop + (innerBot - innerTop - textSz.y) * 0.5)
                        headerTitle.withCString { cstr in
                            dl.pointee.AddText(ImVec2(tx, ty), textCol, cstr, nil)
                        }
                        advanceH = max(0.0, y2 - cursor.y + 2.0)
                    }
                    if _sectionHeaderFont != nil {
                        ImGui.PopFont()
                    }
                    ImGui.Dummy(ImVec2(availX, advanceH))
                    ImGui.PopID()
                    continue
                }

                if _rowIsDivider?(i) == true {
                    let cursor = ImGui.GetCursorScreenPos()
                    let availX = ImGui.GetContentRegionAvail().x
                    if let dl = ImGui.GetWindowDrawList() {
                        // Position the 2px etched Platinum separator symmetrically between
                        // the visual baseline of the previous row and the top of the next row.
                        let x1 = Int32(floor(cursor.x))
                        let x2 = Int32(ceil(cursor.x + availX))
                        let y = Int32(floor(cursor.y - 1.0))
                        platinum_draw_separator(dl, x1, y, x2, y + 1, PlatinumIsWindowActive())
                    }
                    ImGui.Dummy(ImVec2(availX, 3.0))
                    ImGui.PopID()
                    continue
                }

                let rowHeight = max(_heightOfRow?(i) ?? minRowH, ImGui.GetTextLineHeight())
                var isSelected = selection.value == Int32(i)
                let disabled = _rowDisabled?(i) ?? false

                if disabled {
                    let disabledCol = ImGui.GetStyle().pointee.Colors.1  // ImGuiCol_TextDisabled
                    ImGui.PushStyleColor(ImGuiCol(ImGuiCol_Text.rawValue), disabledCol)
                }

                let selectableFlags = disabled
                    ? ImGuiSelectableFlags(ImGuiSelectableFlags_Disabled.rawValue)
                    : ImGuiSelectableFlags(0)
                let pushNoTabStop = !disabled && (i != tabStopIndex)
                if pushNoTabStop {
                    CImGui_PushItemFlagNoTabStop()
                }
                let clicked = ImGui.Selectable("##row", &isSelected, selectableFlags, ImVec2(0, rowHeight))
                if pushNoTabStop {
                    CImGui_PopItemFlagNoTabStop()
                }

                let rowID = ImGui.GetItemID()
                if !disabled {
                    rowIDs[i] = rowID
                }

                let navFocused = !disabled && CImGui_IsNavFocusOnItem(rowID)
                if navFocused {
                    focusedRowIndex = i
                    focusedRowScreenRect = (ImGui.GetItemRectMin(), ImGui.GetItemRectMax())
                    // When Dear ImGui directional nav moves focus to a row via arrow/Home/End/Page keys,
                    // keep the list's selection synchronized with keyboard focus.
                    if CImGui_WasLastItemNavJustMovedByArrow() && selection.value != Int32(i) {
                        selection.setIfChanged(Int32(i))
                        isSelected = true
                    }
                }

                if clicked && !disabled {
                    selection.setIfChanged(Int32(i))
                    isSelected = true
                    // Pressing Enter/Return on a keyboard-focused row with onDoubleClick activates it.
                    if navFocused,
                       _onDoubleClick != nil,
                       (ImGui.IsKeyPressed(ImGuiKey_Enter, false) || ImGui.IsKeyPressed(ImGuiKey_KeypadEnter, false)) {
                        KeyboardNavState.shared.markEnterConsumed()
                        pendingDoubleClickRow = i
                    }
                }

                // Check interactions while Selectable is still the "last item"
                let itemHovered = !disabled && ImGui.IsItemHovered(0)

                if !disabled, let onDoubleClick = _onDoubleClick {
                    if itemHovered && ImGui.IsMouseDoubleClicked(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue)) {
                        selection.setIfChanged(Int32(i))
                        onDoubleClick(i)
                    }
                }

                if !disabled, let rowContextMenu = _rowContextMenu {
                    let io = ImGui.GetIO()
                    let keyboardMenuKey = navFocused && !io.pointee.WantTextInput && (
                        ImGui.IsKeyPressed(ImGuiKey_Menu, false) ||
                        (io.pointee.KeyShift && ImGui.IsKeyPressed(ImGuiKey_F10, false))
                    )
                    if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
                        let popupKey = "##sellist_\(rowID)"
                        if itemHovered && ImGui.IsMouseReleased(ImGuiMouseButton(ImGuiMouseButton_Right.rawValue)) {
                            selection.setIfChanged(Int32(i))
                            NativeWindowManager.shared.openPopup(id: popupKey, anchor: ImGui.GetMousePos())
                        } else if keyboardMenuKey {
                            selection.setIfChanged(Int32(i))
                            let rectMin = ImGui.GetItemRectMin()
                            let rectMax = ImGui.GetItemRectMax()
                            NativeWindowManager.shared.openPopup(id: popupKey, anchor: ImVec2(rectMin.x + 12, rectMax.y))
                        }
                        if NativeWindowManager.shared.isPopupOpen(id: popupKey) {
                            NativeWindowManager.shared.enqueueMenuPopup(id: popupKey) {
                                rowContextMenu(i)
                            }
                        }
                    } else {
                        if keyboardMenuKey {
                            selection.setIfChanged(Int32(i))
                            ImGui.OpenPopup("##sellist_ctx", 0)
                        }
                        if ImGui.BeginPopupContextItem(nil, ImGuiPopupFlags(ImGuiPopupFlags_MouseButtonRight.rawValue)) {
                            rowContextMenu(i)
                            ImGui.EndPopup()
                        }
                        if ImGui.BeginPopup("##sellist_ctx", 0) {
                            rowContextMenu(i)
                            ImGui.EndPopup()
                        }
                    }
                }

                // Render custom content on the same line as the selectable
                // Classic Mac OS 9 Platinum: lists have no hover state; inactive selection dims text.
                ImGui.SameLine(0, 0)
                if _rowInset > 0 {
                    ImGui.SetCursorPosX(ImGui.GetCursorPosX() + _rowInset)
                }
                if _centersRows {
                    let gap = floor((rowHeight - ImGui.GetTextLineHeight()) * 0.5)
                    ImGui.SetCursorPosY(ImGui.GetCursorPosY() + gap)
                }
                let pushedSelColor = !disabled && isSelected
                if pushedSelColor {
                    let selTextColor = UI.platinumRowTextColor(selected: true)
                    ImGui.PushStyleColor(ImGuiCol(ImGuiCol_Text.rawValue), selTextColor)
                }
                content(i)
                if pushedSelColor {
                    ImGui.PopStyleColor(1)
                }

                if disabled {
                    ImGui.PopStyleColor(1)
                }

                ImGui.PopID()
            }

            if let pendingDoubleClickRow {
                _onDoubleClick?(pendingDoubleClickRow)
            }

            // Redraw crisp 2px Platinum focus ring above the row's custom content when keyboard-focused
            if let rect = focusedRowScreenRect, PlatinumIsWindowActive(), let dl = ImGui.GetWindowDrawList() {
                PlatinumDrawFocusRing(dl, rect.min, rect.max, true)
            }

            // Keyboard list navigation (Home / End / PageUp / PageDown + Classic Mac Type-Ahead)
            // when any row in this SelectableList holds keyboard focus.
            let noPopupOpen: Bool = {
                if NativeWindowManager.shared.isEnabled
                    && NativeWindowManager.shared.currentRenderingOverlayKey == nil
                    && NativeWindowManager.shared.hasOpenMenuOrComboPopup {
                    return false
                }
                return !ImGui.IsPopupOpen("", ImGuiPopupFlags(ImGuiPopupFlags_AnyPopupId.rawValue))
            }()

            if let focusedIdx = focusedRowIndex,
               !selectableIndices.isEmpty,
               noPopupOpen,
               !ImGui.GetIO().pointee.WantTextInput {
                let currentPos = selectableIndices.firstIndex(of: focusedIdx) ?? 0
                let visibleRows = max(1, Int(ImGui.GetWindowHeight() / max(16.0, minRowH + ImGui.GetStyle().pointee.ItemSpacing.y)))
                var targetRow: Int? = nil

                if ImGui.IsKeyPressed(ImGuiKey_Home, false) {
                    targetRow = selectableIndices.first
                } else if ImGui.IsKeyPressed(ImGuiKey_End, false) {
                    targetRow = selectableIndices.last
                } else if ImGui.IsKeyPressed(ImGuiKey_PageUp, true) {
                    let nextPos = max(0, currentPos - visibleRows)
                    targetRow = selectableIndices[nextPos]
                } else if ImGui.IsKeyPressed(ImGuiKey_PageDown, true) {
                    let nextPos = min(selectableIndices.count - 1, currentPos + visibleRows)
                    targetRow = selectableIndices[nextPos]
                } else if let labelProvider = _typeAheadLabels {
                    let typed = UI.typedCharacters
                    if !typed.isEmpty {
                        let labels = (0..<count).map { labelProvider($0) ?? "" }
                        targetRow = KeyboardNavState.shared.matchListTypeAhead(
                            listID: listID,
                            typed: typed,
                            labels: labels,
                            isSelectable: { isRowSelectable($0) },
                            currentIndex: focusedIdx
                        )
                    }
                }

                if let targetRow, let targetID = rowIDs[targetRow] {
                    selection.setIfChanged(Int32(targetRow))
                    CImGui_SetNavID(targetID)
                }
            }
        }
    }
}
