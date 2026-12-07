// IconLabel.swift
// AfterTalkGUI
//
// Declarative component for rendering a centered filename label beneath
// an icon — used in the icon view. Uses Geneva 9pt, allows text to extend
// beyond the cell width (no truncation), draws Classic Mac Finder Label
// tint when unlabeled/labeled, and uses the active Platinum scheme highlight
// when selected.

import SwiftImGui
import CImGui

/// Renders a centered filename label with optional selection highlight and Finder label tint.
@MainActor
struct IconLabel: Screen {
    let name: String
    let isSelected: Bool
    let cellWidth: Float
    var labelColorIndex: Int = 0

    @UIBuilder var body: Void {
        WithFont(AppFonts.geneva) { [self] in
            let nameSize = UI.calcTextSize(name)

            // Reduce gap between icon and label
            CursorOffsetY(-4)

            let cursorScreen = UI.cursorScreenPos
            let labelWidth = nameSize.x
            let labelHeight = nameSize.y
            let offsetX = (cellWidth - labelWidth) / 2
            let textX = cursorScreen.x + offsetX
            let textY = cursorScreen.y

            DrawList(.window) { [self] drawList in
                if isSelected {
                    let highlightColor = UI.platinumHighlightU32()
                    drawList.pointee.AddRectFilled(
                        ImVec2(textX - 2, textY),
                        ImVec2(textX + labelWidth + 2, textY + labelHeight),
                        highlightColor, 0, 0
                    )
                } else if let labelInfo = finderLabelInfo(for: labelColorIndex) {
                    drawList.pointee.AddRectFilled(
                        ImVec2(textX - 2, textY),
                        ImVec2(textX + labelWidth + 2, textY + labelHeight),
                        labelInfo.tintU32, 0, 0
                    )
                }

                let textColor = isSelected
                    ? IM_COL32(255, 255, 255, 255)
                    : UI.colorU32(ImGuiCol(ImGuiCol_Text.rawValue))
                if let font = UI.currentFont {
                    drawList.pointee.AddText(
                        font, UI.fontSize,
                        ImVec2(textX, textY), textColor, name, nil, 0, nil
                    )
                }
            }

            // Advance cursor past the label area
            Dummy(size: ImVec2(cellWidth, labelHeight))
        }
    }
}
