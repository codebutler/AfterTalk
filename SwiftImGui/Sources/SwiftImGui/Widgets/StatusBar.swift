import CImGui

/// A horizontal status bar with centered text and a bottom separator line.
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
        let availWidth = ImGui.GetContentRegionAvail().x
        let regionMax = ImVec2(regionMin.x + availWidth, regionMin.y + height)

        let drawList = ImGui.GetWindowDrawList()!

        // Separator line at bottom
        drawList.pointee.AddLine(
            ImVec2(regionMin.x, regionMax.y),
            ImVec2(regionMax.x, regionMax.y),
            ImGui.GetColorU32(ImGuiCol(ImGuiCol_Separator.rawValue), 1.0), 1
        )

        // Centered text
        let textX = regionMin.x + (availWidth - textSize.x) / 2
        let textY = regionMin.y + (height - textSize.y) / 2
        let textColor = ImGui.GetColorU32(ImGuiCol(ImGuiCol_TextDisabled.rawValue), 1.0)
        drawList.pointee.AddText(nil, 0, ImVec2(textX, textY), textColor, text, nil)

        // Advance cursor
        ImGui.Dummy(ImVec2(availWidth, height))
    }
}
