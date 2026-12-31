import CImGui

/// The one status light: a crisp `7x7` pixel LED, on its own, on a toolbar button or in a list row.
///
/// Always beside words that say the same thing, never the only sign of a state.
public struct StatusDot: UIComponent {
    public enum State: Equatable, Sendable {
        /// Running or connected (green).
        case active
        /// Starting, or working with a limitation (amber).
        case caution
        /// Failed (red).
        case error
        /// Stopped or offline (gray).
        case inactive
    }

    /// Width and height of the light itself.
    public static let diameter: Float = 7

    private let state: State
    private let size: ImVec2

    /// - Parameter size: the space the light takes in a row; it is centered in it.
    public init(_ state: State, size: ImVec2 = ImVec2(12, 14)) {
        self.state = state
        self.size = size
    }

    public func render() {
        Canvas(width: size.x, height: size.y) { dl, rect in
            Self.draw(
                dl: dl,
                x: rect.minX + ((size.x - Self.diameter) * 0.5).rounded(.down),
                y: rect.minY + ((size.y - Self.diameter) * 0.5).rounded(.down),
                state: state
            )
        }.render()
    }

    /// Draws the light with its top-left corner at `x`, `y`, for controls that draw themselves.
    public static func draw(
        dl: UnsafeMutablePointer<ImDrawList>,
        x: Float,
        y: Float,
        state: State,
        active: Bool = PlatinumIsWindowActive()
    ) {
        let x = x.rounded(), y = y.rounded()
        let alpha: UInt8 = active ? 0xFF : 0xA8
        let outline: ImU32
        let fill: ImU32
        let glint: ImU32
        switch state {
        case .active:
            outline = IM_COL32(0x0B, 0x59, 0x22, alpha)
            fill = IM_COL32(0x22, 0xD6, 0x5A, alpha)
            glint = IM_COL32(0xD4, 0xFF, 0xE0, alpha)
        case .caution:
            outline = IM_COL32(0x78, 0x48, 0x00, alpha)
            fill = IM_COL32(0xF5, 0xA6, 0x18, alpha)
            glint = IM_COL32(0xFF, 0xF2, 0xB8, alpha)
        case .error:
            outline = IM_COL32(0x6E, 0x11, 0x11, alpha)
            fill = IM_COL32(0xE6, 0x39, 0x39, alpha)
            glint = IM_COL32(0xFF, 0xD4, 0xD4, alpha)
        case .inactive:
            let dimAlpha: UInt8 = active ? 0xC8 : 0x88
            if UI.isDarkMode {
                outline = IM_COL32(0x10, 0x12, 0x18, dimAlpha)
                fill = IM_COL32(0x56, 0x5C, 0x70, dimAlpha)
                glint = IM_COL32(0x8C, 0x93, 0xAB, dimAlpha)
            } else {
                outline = IM_COL32(0x4A, 0x4E, 0x5C, dimAlpha)
                fill = IM_COL32(0xB2, 0xB6, 0xC2, dimAlpha)
                glint = IM_COL32(0xFF, 0xFF, 0xFF, dimAlpha)
            }
        }

        // Outer 7x7 stepped 1px ring
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 0, x + 5, y + 1, outline)
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 6, x + 5, y + 7, outline)
        CImGui_DrawListAddRectFilled(dl, x + 1, y + 1, x + 2, y + 2, outline)
        CImGui_DrawListAddRectFilled(dl, x + 5, y + 1, x + 6, y + 2, outline)
        CImGui_DrawListAddRectFilled(dl, x + 1, y + 5, x + 2, y + 6, outline)
        CImGui_DrawListAddRectFilled(dl, x + 5, y + 5, x + 6, y + 6, outline)
        CImGui_DrawListAddRectFilled(dl, x + 0, y + 2, x + 1, y + 5, outline)
        CImGui_DrawListAddRectFilled(dl, x + 6, y + 2, x + 7, y + 5, outline)

        // Inner stepped fill
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 1, x + 5, y + 2, fill)
        CImGui_DrawListAddRectFilled(dl, x + 1, y + 2, x + 6, y + 5, fill)
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 5, x + 5, y + 6, fill)

        // 1x1 highlight
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 2, x + 3, y + 3, glint)
    }
}
