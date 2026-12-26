// SettingsAppearanceTab.swift
// AfterTalkGUI
//
// Settings Tab 7: Appearance (Classic Mac OS 9 Platinum color variation picker).

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension SettingsScreen {
    // MARK: - Tab 7: Appearance

    @UIBuilder func renderAppearanceTab() -> Void {
        let schemeBinding = Binding<Int32>(
            get: { Int32(appState.currentSchemeIndex) },
            set: { newValue in
                let idx = Int(newValue)
                if idx >= 0 && idx < platinumSchemes.count {
                    appState.selectScheme(idx)
                }
            }
        )

        PlatinumGroupBox("Platinum Variation", width: tabInnerWidth) {
            Caption("Choose the Classic Mac OS 9 highlight and accent color scheme:", wrapped: true)
            Spacing()
            let boxInnerWidth = tabInnerWidth - 20
            Child(
                "##settings_schemes_list",
                size: ImVec2(boxInnerWidth, 210),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) {
                ListFontScope {
                    SelectableList(count: platinumSchemes.count, selection: schemeBinding) { i in
                        let scheme = platinumSchemes[i]
                        let cursor = UI.cursorScreenPos
                        let swatchSize: Float = 12
                        let sy = (cursor.y + 2).rounded()
                        let sx = (cursor.x + 2).rounded()
                        DrawList(.window) { dl in
                            let fillCol = IM_COL32(scheme.c0.0, scheme.c0.1, scheme.c0.2, 255)
                            let accentCol = IM_COL32(scheme.c4.0, scheme.c4.1, scheme.c4.2, 255)
                            let borderCol = IM_COL32(0x00, 0x00, 0x00, 255)
                            dl.pointee.AddRectFilled(
                                ImVec2(sx, sy),
                                ImVec2(sx + swatchSize, sy + swatchSize),
                                fillCol, 0, 0
                            )
                            dl.pointee.AddRectFilled(
                                ImVec2(sx + swatchSize * 0.5, sy),
                                ImVec2(sx + swatchSize, sy + swatchSize),
                                accentCol, 0, 0
                            )
                            dl.pointee.AddRect(
                                ImVec2(sx, sy),
                                ImVec2(sx + swatchSize, sy + swatchSize),
                                borderCol, 0.0, Float(1.0), ImDrawFlags(0)
                            )
                        }
                        Dummy(size: ImVec2(swatchSize + 4, swatchSize))
                        SameLine(spacing: 6)
                        Text(scheme.name)
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
        }
    }

}
