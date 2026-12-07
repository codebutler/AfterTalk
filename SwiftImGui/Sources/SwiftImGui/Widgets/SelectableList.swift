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

    /// Returns true for rows that should appear disabled (grayed out).
    public func rowDisabled(_ predicate: @escaping (Int) -> Bool) -> SelectableList {
        var copy = self
        copy._rowDisabled = predicate
        return copy
    }

    public func render() {
        MainActor.assumeIsolated {
            for i in 0..<count {
                ImGui.PushID(Int32(i))

                var isSelected = selection.value == Int32(i)
                let disabled = _rowDisabled?(i) ?? false

                if disabled {
                    ImGui.PushStyleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.5, 0.5, 0.5, 1))
                }

                if ImGui.Selectable("##row", &isSelected, 0, ImVec2(0, 0)) {
                    selection.value = Int32(i)
                }

                // Check interactions while Selectable is still the "last item"
                let itemHovered = ImGui.IsItemHovered(0)

                if let onDoubleClick = _onDoubleClick {
                    if itemHovered && ImGui.IsMouseDoubleClicked(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue)) {
                        selection.value = Int32(i)
                        onDoubleClick(i)
                    }
                }

                if let rowContextMenu = _rowContextMenu {
                    if ImGui.BeginPopupContextItem(nil, ImGuiPopupFlags(ImGuiPopupFlags_MouseButtonRight.rawValue)) {
                        rowContextMenu(i)
                        ImGui.EndPopup()
                    }
                }

                // Render custom content on the same line as the selectable
                ImGui.SameLine(0, 0)
                let invertText = !disabled && (isSelected || itemHovered)
                if invertText {
                    ImGui.PushStyleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                }
                content(i)
                if invertText {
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
