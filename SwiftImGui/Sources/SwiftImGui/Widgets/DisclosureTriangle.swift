import CImGui

/// A Mac OS 9 Platinum Disclosure Triangle (CDEF 4) for expandable list view folders.
public struct DisclosureTriangle: UIComponent {
    private let id: String
    private let isOpen: Bool
    private let size: Float
    private let onToggle: () -> Void

    public init(_ id: String, isOpen: Bool, size: Float = 12, onToggle: @escaping () -> Void) {
        self.id = id
        self.isOpen = isOpen
        self.size = size
        self.onToggle = onToggle
    }

    public func render() {
        let pos = ImGui.GetCursorScreenPos()
        let safeSize = max(size, 12)
        let clicked = ImGui.InvisibleButton(id, ImVec2(safeSize, safeSize), ImGuiButtonFlags(ImGuiButtonFlags_EnableNav.rawValue))
        let itemID = ImGui.GetItemID()
        let held = ImGui.IsItemActive()
        let hovered = ImGui.IsItemHovered(0)
        let navFocused = CImGui_IsNavFocusOnItem(itemID)
        let winActive = PlatinumIsWindowActive()

        if let dl = ImGui.GetWindowDrawList() {
            platinum_draw_disclosure_triangle(
                dl,
                Int32(pos.x),
                Int32(pos.y),
                Int32(pos.x + safeSize),
                Int32(pos.y + safeSize),
                isOpen,
                winActive,
                held && hovered
            )
            if winActive && navFocused {
                PlatinumDrawFocusRing(dl, pos, ImVec2(pos.x + safeSize, pos.y + safeSize), false)
            }
        }

        if clicked {
            MainActor.assumeIsolated {
                KeyboardNavState.shared.markEnterConsumed()
            }
            onToggle()
        } else if navFocused && !ImGui.GetIO().pointee.WantTextInput {
            if !isOpen && ImGui.IsKeyPressed(ImGuiKey_RightArrow, false) {
                onToggle()
            } else if isOpen && ImGui.IsKeyPressed(ImGuiKey_LeftArrow, false) {
                onToggle()
            }
        }
    }
}
