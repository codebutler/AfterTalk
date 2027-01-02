import CImGui

/// A Mac OS 9 Platinum window header / status bar (CDEF 21) with centered text.
///
/// Renders the authentic beveled Platinum window header (`#DDDDDD` fill, top/left white
/// highlight, bottom/right `#AAAAAA` shadow, crisp black frame when active, flat `#555555`
/// frame + `#777777` text when inactive).
///
/// ```swift
/// StatusBar("5 items, 2.3 MB available")
/// ```
public struct StatusBar: UIComponent {
    private let text: String
    private let height: Float
    private let hasBottomBorder: Bool

    public init(_ text: String, height: Float = 22, hasBottomBorder: Bool = true) {
        self.text = text
        self.height = height
        self.hasBottomBorder = hasBottomBorder
    }

    public func render() {
        let textSize = ImGui.CalcTextSize(text, nil, false, 0)
        let regionMin = ImGui.GetCursorScreenPos()
        let availWidth = max(1, ImGui.GetContentRegionAvail().x)
        let regionMax = ImVec2(regionMin.x + availWidth, regionMin.y + height)

        guard let drawList = ImGui.GetWindowDrawList() else {
            ImGui.Dummy(ImVec2(availWidth, height))
            return
        }

        let isActive = PlatinumIsWindowActive()

        // Share the top, left, and right 1px black frame lines with WDEF 64's inner black content border
        // so the CDEF 21 header sits flush inside the window frame with zero overlap and no double border.
        // Variant 0 draws a 4-sided frame (Icon View); variant 1 omits the bottom black border so List View
        // column headers sit directly flush beneath the #AAAAAA bottom bevel (matching Mac OS 8/9 Finder).
        platinum_draw_window_header(
            drawList,
            Int32(regionMin.x) - 1,
            Int32(regionMin.y) - 1,
            Int32(regionMax.x) + 1,
            Int32(regionMax.y),
            isActive,
            hasBottomBorder ? 0 : 1
        )

        // Centered text (black when window active, #777777 when inactive)
        let textX = regionMin.x + (availWidth - textSize.x) / 2
        let textY = regionMin.y + (height - 1 - textSize.y) / 2
        let textColor: ImU32 = isActive
            ? ImGui.GetColorU32(ImGuiCol(ImGuiCol_Text.rawValue), 1.0)
            : ImGui.GetColorU32(ImGuiCol(ImGuiCol_TextDisabled.rawValue), 1.0)
        drawList.pointee.AddText(nil, 0, ImVec2(textX, textY), textColor, text, nil, 0.0, nil)

        // Advance cursor
        ImGui.Dummy(ImVec2(availWidth, height))
    }
}

/// Draws the gray strip at the top of a window's content.
///
/// Draws an authentic Mac OS 9 Platinum CDEF 21 window header / placard background
/// (`#DDDDDD` fill, `#FFFFFF` top/left highlight, `#AAAAAA` bottom/right shadow,
/// `#000000` frame when active, flat `#555555` frame when inactive) spanning the
/// current content region width without advancing the layout cursor.
public struct PlatinumWindowHeaderBackground: UIComponent {
    private let height: Float

    public init(height: Float) {
        self.height = height
    }

    public func render() {
        guard let drawList = ImGui.GetWindowDrawList() else { return }
        let regionMin = ImGui.GetCursorScreenPos()
        let availWidth = max(1, ImGui.GetContentRegionAvail().x)
        let regionMax = ImVec2(regionMin.x + availWidth, regionMin.y + height)
        let isActive = PlatinumIsWindowActive()

        // Share left/top/right 1px black frame lines with WDEF 64 and stacked CDEF 21 headers
        // so consecutive headers sit flush with zero double borders.
        platinum_draw_window_header(
            drawList,
            Int32(regionMin.x) - 1,
            Int32(regionMin.y) - 1,
            Int32(regionMax.x) + 1,
            Int32(regionMax.y),
            isActive,
            0
        )
    }
}
