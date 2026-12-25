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
    private var _sectionHeaderFont: UnsafeMutablePointer<ImFont>?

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

    /// Optional font override for inline Platinum section headers (e.g. Geneva 13px
    /// when list rows use Charcoal 16px).
    public func sectionHeaderFont(_ font: UnsafeMutablePointer<ImFont>?) -> SelectableList {
        var copy = self
        copy._sectionHeaderFont = font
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
                        let textCol: ImU32 = winActive ? 0xFF000000 : 0xFF555555
                        let tx = floor(cursor.x)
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
                    if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
                        let popupKey = "##sellist_\(ImGui.GetItemID())_row_\(i)"
                        if itemHovered && ImGui.IsMouseReleased(ImGuiMouseButton(ImGuiMouseButton_Right.rawValue)) {
                            selection.value = Int32(i)
                            NativeWindowManager.shared.openPopup(id: popupKey, anchor: ImGui.GetMousePos())
                        }
                        if NativeWindowManager.shared.isPopupOpen(id: popupKey) {
                            NativeWindowManager.shared.enqueueMenuPopup(id: popupKey) {
                                rowContextMenu(i)
                            }
                        }
                    } else if ImGui.BeginPopupContextItem(nil, ImGuiPopupFlags(ImGuiPopupFlags_MouseButtonRight.rawValue)) {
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
