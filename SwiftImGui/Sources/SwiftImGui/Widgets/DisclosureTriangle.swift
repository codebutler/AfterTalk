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
        let clicked = ImGui.InvisibleButton(id, ImVec2(safeSize, safeSize), 0)
        let held = ImGui.IsItemActive()
        let hovered = ImGui.IsItemHovered(0)

        if let dl = ImGui.GetWindowDrawList() {
            platinum_draw_disclosure_triangle(
                dl,
                Int32(pos.x),
                Int32(pos.y),
                Int32(pos.x + safeSize),
                Int32(pos.y + safeSize),
                isOpen,
                PlatinumIsWindowActive(),
                held && hovered
            )
        }

        if clicked {
            onToggle()
        }
    }
}
