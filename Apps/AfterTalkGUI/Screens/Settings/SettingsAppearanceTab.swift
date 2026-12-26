// SettingsAppearanceTab.swift
// AfterTalkGUI
//
// Settings Tab 7: Appearance (Classic Mac OS 9 Platinum color variation picker,
// plus optional Omarchy Linux theme accent matching on Linux).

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
        let isLinuxUI = appState.mountUIPlatform == .linux
        let isOmarchyOverrideActive = isLinuxUI
            && appState.matchOmarchyThemeAccent
            && appState.omarchyThemeAccent != nil

        let schemeBinding = Binding<Int32>(
            get: { Int32(appState.currentSchemeIndex) },
            set: { newValue in
                let idx = Int(newValue)
                if idx >= 0 && idx < platinumSchemes.count {
                    appState.selectScheme(idx)
                }
            }
        )

        let listHeight: Float = isLinuxUI ? 172 : 210

        PlatinumGroupBox("Platinum Variation", width: tabInnerWidth) {
            Caption("Choose the Classic Mac OS 9 highlight and accent color scheme:", wrapped: true)
            Spacing()
            let boxInnerWidth = tabInnerWidth - 20
            BeginDisabled(isOmarchyOverrideActive) {
                Child(
                    "##settings_schemes_list",
                    size: ImVec2(boxInnerWidth, listHeight),
                    childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                ) {
                    ListFontScope {
                        SelectableList(count: platinumSchemes.count, selection: schemeBinding) { i in
                            let scheme = platinumSchemes[i]
                            renderPlatinumSwatch(c0: scheme.c0, c4: scheme.c4)
                            SameLine(spacing: 6)
                            Text(scheme.name)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            }
        }

        if isLinuxUI {
            Spacing()
            renderOmarchyThemeAccentBox()
        }
    }

    @UIBuilder private func renderOmarchyThemeAccentBox() -> Void {
        let boxInnerWidth = tabInnerWidth - 20
        let matchBinding = Binding<Bool>(
            get: { appState.matchOmarchyThemeAccent },
            set: { appState.setMatchOmarchyThemeAccent($0) }
        )

        PlatinumGroupBox("Omarchy Desktop Theme", width: tabInnerWidth) {
            Checkbox("Match Omarchy Theme Accent", value: matchBinding)
            let refreshW: Float = 76
            SameLine(offsetFromStartX: boxInnerWidth - refreshW)
            Button("Refresh##omarchy_theme_refresh", size: ImVec2(refreshW, 0)) {
                appState.refreshOmarchyThemeAccent()
            }

            Spacing()

            GenevaScope {
                if let accent = appState.omarchyThemeAccent {
                    let ramp = accent.platinumRamp
                    renderPlatinumSwatch(
                        c0: (ramp.c0.red, ramp.c0.green, ramp.c0.blue),
                        c4: (ramp.c4.red, ramp.c4.green, ramp.c4.blue)
                    )
                    SameLine(spacing: 6)
                    Text("Detected theme: \(accent.summaryDescription)")
                } else {
                    TextDisabled("No Omarchy theme detected in ~/.config/omarchy/current/theme/")
                }
            }

            Spacing()
            Caption(
                "Reads colors.toml, hyprland.conf, waybar.css, or alacritty.toml from the active Omarchy theme and maps its accent to Classic Platinum highlights.",
                wrapped: true
            )
        }
    }

    /// Renders a classic 12×12 black-bordered two-tone Appearance Manager color swatch (`c0` | `c4`).
    @UIBuilder private func renderPlatinumSwatch(
        c0: (UInt8, UInt8, UInt8),
        c4: (UInt8, UInt8, UInt8)
    ) -> Void {
        let cursor = UI.cursorScreenPos
        let swatchSize: Float = 12
        let sy = (cursor.y + 2).rounded()
        let sx = (cursor.x + 2).rounded()
        DrawList(.window) { dl in
            let fillCol = IM_COL32(c0.0, c0.1, c0.2, 255)
            let accentCol = IM_COL32(c4.0, c4.1, c4.2, 255)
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
    }
}
