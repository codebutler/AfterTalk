// IconLabel.swift
// AfterTalkGUI
//
// Declarative component for rendering a centered filename label beneath
// an icon — used in the icon view. Uses Geneva 9pt, allows text to extend
// beyond the cell width (no truncation), and draws the selection highlight
// manually so Selectable padding is eliminated.

import SwiftImGui
import CImGui

/// Renders a centered filename label with optional selection highlight.
///
/// Text is rendered using Geneva 9pt (lighter than Charcoal, matching
/// classic Finder icon labels). The selection highlight is a filled rect
/// behind the text. No truncation or padding is applied — the label can
/// be wider than the cell.
///
/// ```swift
/// IconLabel(name: item.name, isSelected: true, cellWidth: 80)
/// ```
struct IconLabel: UIComponent {
    let name: String
    let isSelected: Bool
    let cellWidth: Float

    func render() {
        MainActor.assumeIsolated {
            // Push Geneva 9pt for icon labels (falls back to current font if unavailable)
            if let geneva = AppFonts.geneva {
                ImGui.PushFont(geneva)
            }

            let nameSize = ImGui.CalcTextSize(name, nil, false, 0)

            // Reduce gap between icon and label
            ImGui.SetCursorPosY(ImGui.GetCursorPosY() - 4)

            let cursorScreen = ImGui.GetCursorScreenPos()
            let labelWidth = nameSize.x
            let labelHeight = nameSize.y

            // Center the label horizontally within the cell
            let offsetX = (cellWidth - labelWidth) / 2
            let textX = cursorScreen.x + offsetX
            let textY = cursorScreen.y

            let drawList = ImGui.GetWindowDrawList()!

            // Selection highlight background
            if isSelected {
                let highlightColor = ImGui.GetColorU32(ImGuiCol(ImGuiCol_Header.rawValue), 1.0)
                drawList.pointee.AddRectFilled(
                    ImVec2(textX - 1, textY),
                    ImVec2(textX + labelWidth + 1, textY + labelHeight),
                    highlightColor, 0, 0
                )
            }

            let textColor = isSelected
                ? IM_COL32(255, 255, 255, 255)
                : ImGui.GetColorU32(ImGuiCol(ImGuiCol_Text.rawValue), 1.0)
            let font = ImGui.GetFont()!
            let fontSize = ImGui.GetFontSize()
            drawList.pointee.AddText(font, fontSize,
                                     ImVec2(textX, textY), textColor, name, nil, 0, nil)

            // Advance cursor past the label area
            ImGui.Dummy(ImVec2(cellWidth, labelHeight))

            if AppFonts.geneva != nil {
                ImGui.PopFont()
            }
        }
    }
}
