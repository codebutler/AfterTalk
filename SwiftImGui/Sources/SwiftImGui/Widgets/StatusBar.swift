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

    public init(_ text: String, height: Float = 22) {
        self.text = text
        self.height = height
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

        // Render authentic Mac OS 9 CDEF 21 Window Header (variant 0 = 4-sided header bar)
        platinum_draw_window_header(
            drawList,
            Int32(regionMin.x),
            Int32(regionMin.y),
            Int32(regionMax.x),
            Int32(regionMax.y),
            isActive,
            0
        )

        // Centered text (black when window active, #777777 when inactive)
        let textX = regionMin.x + (availWidth - textSize.x) / 2
        let textY = regionMin.y + (height - textSize.y) / 2
        let textColor: ImU32 = isActive
            ? ImGui.GetColorU32(ImGuiCol(ImGuiCol_Text.rawValue), 1.0)
            : ImGui.GetColorU32(ImGuiCol(ImGuiCol_TextDisabled.rawValue), 1.0)
        drawList.pointee.AddText(nil, 0, ImVec2(textX, textY), textColor, text, nil)

        // Advance cursor
        ImGui.Dummy(ImVec2(availWidth, height))
    }
}
