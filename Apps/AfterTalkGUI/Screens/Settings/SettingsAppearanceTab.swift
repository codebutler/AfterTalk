// SettingsAppearanceTab.swift
// AfterTalkGUI
//
// Settings Tab 7: Appearance (Light / Dark Platinum mode, plus Classic Mac OS 9
// Platinum color variation picker with unified System accent color support on
// macOS and Linux / Omarchy).

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension SettingsScreen {
    // MARK: - Pane 9: Appearance

    @UIBuilder func renderAppearanceHeader(width: Float) -> Void {
        let activeMode = appState.effectiveAppearanceMode
        let schemeName: String = {
            if appState.useSystemAccentScheme {
                return appState.systemAccentScheme.name
            }
            let idx = min(max(0, appState.currentSchemeIndex), platinumSchemes.count - 1)
            return platinumSchemes[idx].name
        }()

        renderPaneHeader(
            id: "appearance",
            icon: SystemIconTextures.shared.monitor32,
            title: "Appearance",
            subtitle: "\(activeMode.label) Platinum · \(schemeName)",
            width: width
        )
    }

    @UIBuilder func renderAppearanceBody(width: Float) -> Void {
        let isLinuxUI = appState.mountUIPlatform == .linux
        let activeMode = appState.effectiveAppearanceMode
        let appearanceBinding = Binding<Int32>(
            get: { activeMode.rawValue },
            set: { newValue in
                guard newValue != appState.effectiveAppearanceMode.rawValue,
                      let mode = AppearanceMode(rawValue: newValue) else { return }
                appState.selectAppearanceMode(mode)
            }
        )

        PlatinumGroupBox("Appearance", width: width) {
            ForEachIndex(AppearanceMode.allCases.indices) { i in
                if i > 0 {
                    SameLine(spacing: 18)
                }
                let mode = AppearanceMode.allCases[i]
                RadioButtonInt(mode.label, value: appearanceBinding, buttonValue: mode.rawValue)
            }
            Spacing()
            Caption(activeMode.caption, wrapped: true)
        }

        Spacing()

        // Row 0 = System accent color (macOS accent / Omarchy or GNOME accent on Linux);
        // row 1 = divider; rows 2... = the 21 Classic Mac OS 9 schemes.
        let totalSchemeRows = platinumSchemes.count + 2
        let selectedSchemeRow: Int32 = appState.useSystemAccentScheme
            ? 0
            : Int32(appState.currentSchemeIndex + 2)
        let schemeBinding = Binding<Int32>(
            get: { selectedSchemeRow },
            set: { newValue in
                let row = Int(newValue)
                if row == 0 {
                    if !appState.useSystemAccentScheme {
                        appState.selectSystemAccentScheme()
                    }
                } else if row >= 2 {
                    let idx = row - 2
                    if idx < platinumSchemes.count {
                        if appState.useSystemAccentScheme || appState.currentSchemeIndex != idx {
                            appState.selectScheme(idx)
                        }
                    }
                }
            }
        )

        let listHeight: Float = isLinuxUI ? 248 : 284

        PlatinumGroupBox("Platinum Variation", width: width) {
            Caption("Choose the Classic Mac OS 9 highlight and accent color scheme:", wrapped: true)
            Spacing()
            let boxInnerWidth = width - 20
            Child(
                "##settings_schemes_list",
                size: ImVec2(boxInnerWidth, listHeight),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) {
                ListFontScope {
                    SelectableList(count: totalSchemeRows, selection: schemeBinding) { i in
                        let scheme = (i == 0) ? appState.systemAccentScheme : platinumSchemes[i - 2]
                        renderPlatinumSwatch(c0: scheme.c0, c4: scheme.c4)
                        SameLine(spacing: 6)
                        Text(scheme.name)
                    }
                    .rowIsDivider { $0 == 1 }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

            if isLinuxUI {
                Spacing()
                let refreshW: Float = 76
                let statusText: String = {
                    if let accent = appState.omarchyThemeAccent {
                        return "System accent (Omarchy): \(accent.summaryDescription)"
                    }
                    return "System accent reads active Omarchy theme or desktop accent-color."
                }()
                Caption(statusText).alignTextToFramePadding()
                SameLine(offsetFromStartX: boxInnerWidth - refreshW)
                Button("Refresh##system_accent_refresh", size: ImVec2(refreshW, 0)) {
                    appState.refreshOmarchyThemeAccent()
                }
            }
        }
    }

    /// Renders a classic 12×12 bordered two-tone Appearance Manager color swatch (`c0` | `c4`).
    @UIBuilder private func renderPlatinumSwatch(
        c0: (UInt8, UInt8, UInt8),
        c4: (UInt8, UInt8, UInt8)
    ) -> Void {
        let cursor = UI.cursorScreenPos
        let swatchSize: Float = 12
        let sy = (cursor.y + 2).rounded()
        let sx = (cursor.x + 2).rounded()
        let dark = UI.isDarkMode
        DrawList(.window) { dl in
            let fillCol = IM_COL32(c0.0, c0.1, c0.2, 255)
            let accentCol = IM_COL32(c4.0, c4.1, c4.2, 255)
            let borderCol = dark
                ? IM_COL32(0x58, 0x58, 0x64, 255)
                : IM_COL32(0x00, 0x00, 0x00, 255)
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
