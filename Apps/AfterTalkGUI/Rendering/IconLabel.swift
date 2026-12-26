// IconLabel.swift
// AfterTalkGUI
//
// Declarative component for rendering a centered filename label beneath
// an icon — used in the icon view. Uses Geneva 12px, allows text to extend
// beyond the cell width (no truncation), draws Classic Mac Finder Label
// tint when unlabeled/labeled, and dims selection cleanly when inactive.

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
            let winActive = UI.isWindowActive

            // Reduce gap between icon and label
            CursorOffsetY(-4)

            let cursorScreen = UI.cursorScreenPos
            let labelWidth = nameSize.x
            let labelHeight = nameSize.y
            let padTop: Float = 1
            let padBottom: Float = 2
            let offsetX = (cellWidth - labelWidth) / 2
            let textX = cursorScreen.x + offsetX
            let textY = cursorScreen.y + padTop

            DrawList(.window) { [self] drawList in
                if isSelected {
                    let highlightColor = UI.platinumRowHighlightU32()
                    drawList.pointee.AddRectFilled(
                        ImVec2(textX - 3, cursorScreen.y),
                        ImVec2(textX + labelWidth + 3, cursorScreen.y + labelHeight + padTop + padBottom),
                        highlightColor, 0, 0
                    )
                } else if let labelInfo = finderLabelInfo(for: labelColorIndex) {
                    drawList.pointee.AddRectFilled(
                        ImVec2(textX - 3, cursorScreen.y),
                        ImVec2(textX + labelWidth + 3, cursorScreen.y + labelHeight + padTop + padBottom),
                        labelInfo.tintU32, 0, 0
                    )
                }

                let textColor: ImU32
                if isSelected {
                    textColor = winActive
                        ? IM_COL32(255, 255, 255, 255)
                        : UI.colorU32(UI.platinumInactiveSelectionTextColor)
                } else {
                    textColor = UI.colorU32(ImGuiCol(ImGuiCol_Text.rawValue))
                }
                if let font = UI.currentFont {
                    drawList.pointee.AddText(
                        font, UI.fontSize,
                        ImVec2(textX, textY), textColor, name, nil, 0, nil
                    )
                }
            }

            // Advance cursor past the label area (including vertical pill padding)
            Dummy(size: ImVec2(cellWidth, labelHeight + padTop + padBottom))
        }
    }
}
