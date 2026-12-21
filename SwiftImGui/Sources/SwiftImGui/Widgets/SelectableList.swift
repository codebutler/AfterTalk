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

    public init(
        count: Int,
        selection: Binding<Int32>,
        @UIBuilder content: @escaping @MainActor (Int) -> Void
    ) {
        self.count = count
        self.selection = selection
        self.content = content
    }

    /// Called when a row is double-clicked, with the row index.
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

    public func render() {
        MainActor.assumeIsolated {
            for i in 0..<count {
                ImGui.PushID(Int32(i))

                if let headerTitle = _rowSectionHeader?(i) {
                    if i > 0 {
                        ImGui.Dummy(ImVec2(0, 2))
                    }
                    let cursor = ImGui.GetCursorScreenPos()
                    let availX = ImGui.GetContentRegionAvail().x
                    let textSz = ImGui.CalcTextSize(headerTitle)
                    let rowH = max(17.0, textSz.y + 4.0)
                    let winActive = PlatinumIsWindowActive()
                    if let dl = ImGui.GetWindowDrawList() {
                        // Match Selectable's horizontal highlight span (-4pt .. +4pt) so headers align flush
                        let x1 = (cursor.x - 4.0).rounded()
                        let x2 = (cursor.x + availX + 4.0).rounded()
                        let y1 = cursor.y.rounded()
                        let y2 = (cursor.y + rowH).rounded()
                        let bgCol: ImU32 = winActive ? 0xFFEEEEEE : 0xFFF3F3F3
                        let ruleCol: ImU32 = winActive ? 0xFFCCCCCC : 0xFFDDDDDD
                        let textCol: ImU32 = winActive ? 0xFF444444 : 0xFF777777
                        dl.pointee.AddRectFilled(ImVec2(x1, y1), ImVec2(x2, y2), bgCol)
                        if i > 0 {
                            dl.pointee.AddRectFilled(ImVec2(x1, y1), ImVec2(x2, y1 + 1), ruleCol)
                        }
                        dl.pointee.AddRectFilled(ImVec2(x1, y2 - 1), ImVec2(x2, y2), ruleCol)
                        let tx = (cursor.x + 2.0).rounded()
                        let ty = (y1 + (rowH - textSz.y) * 0.5).rounded()
                        headerTitle.withCString { cstr in
                            dl.pointee.AddText(ImVec2(tx, ty), textCol, cstr, nil)
                        }
                    }
                    ImGui.Dummy(ImVec2(availX, rowH))
                    ImGui.PopID()
                    continue
                }

                if _rowIsDivider?(i) == true {
                    ImGui.Spacing()
                    ImGui.Separator()
                    ImGui.Spacing()
                    ImGui.PopID()
                    continue
                }

                var isSelected = selection.value == Int32(i)
                let disabled = _rowDisabled?(i) ?? false

                if disabled {
                    ImGui.PushStyleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.5, 0.5, 0.5, 1))
                }

                let selectableFlags = disabled
                    ? ImGuiSelectableFlags(ImGuiSelectableFlags_Disabled.rawValue)
                    : ImGuiSelectableFlags(0)
                let minRowH = max(18.0, ImGui.GetTextLineHeight())
                if ImGui.Selectable("##row", &isSelected, selectableFlags, ImVec2(0, minRowH)), !disabled {
                    selection.value = Int32(i)
                }

                // Check interactions while Selectable is still the "last item"
                let itemHovered = !disabled && ImGui.IsItemHovered(0)

                if !disabled, let onDoubleClick = _onDoubleClick {
                    if itemHovered && ImGui.IsMouseDoubleClicked(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue)) {
                        selection.value = Int32(i)
                        onDoubleClick(i)
                    }
                }

                if !disabled, let rowContextMenu = _rowContextMenu {
                    if ImGui.BeginPopupContextItem(nil, ImGuiPopupFlags(ImGuiPopupFlags_MouseButtonRight.rawValue)) {
                        rowContextMenu(i)
                        ImGui.EndPopup()
                    }
                }

                // Render custom content on the same line as the selectable
                // Classic Mac OS 9 Platinum: lists have no hover state; inactive selection dims text.
                ImGui.SameLine(0, 0)
                let winActive = PlatinumIsWindowActive()
                let pushedSelColor = !disabled && isSelected
                if pushedSelColor {
                    let selTextColor = winActive
                        ? ImVec4(1.0, 1.0, 1.0, 1.0)
                        : ImVec4(0.27, 0.27, 0.27, 1.0)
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
        }
    }
}
