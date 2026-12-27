// CustomizeToolbarDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum dialog allowing users to pin or unpin individual
// 1:1 service buttons on the floating AfterTalk toolbar palette.

import Foundation
import AfterTalkClient
import SwiftImGui
import CImGui

@MainActor
struct CustomizeToolbarDialog: Screen {
    let appState: AppState

    private let dialogWidth: Float = 388
    private let contentWidth: Float = 359

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        if appState.showCustomizeToolbar {
            Window(
                "Customize Toolbar\(AfterTalkWindowID.customizeToolbar)",
                open: appState.$showCustomizeToolbar,
                size: ImVec2(dialogWidth, 0),
                sizeCondition: .always,
                flags: windowFlags
            ) { [self] in
                OnWindowFocused { [self] in
                    appState._focusedWindow = .customizeToolbar
                }

                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    appState.showCustomizeToolbar = false
                }

                let icons = SystemIconTextures.shared
                let services = ToolbarServiceButton.allCases
                let halfCount = (services.count + 1) / 2
                let col2OffsetX: Float = 178

                PlatinumGroupBox("Toolbar Service Buttons", width: contentWidth) { [self] in
                    Caption("Choose which services always appear on the AfterTalk toolbar:", wrapped: true)
                    Spacing()

                    ForEachIndex(0..<halfCount) { row in
                        let leftService = services[row]
                        renderServiceCheckbox(leftService, icons: icons)

                        let rightIdx = row + halfCount
                        if rightIdx < services.count {
                            SameLine(offsetFromStartX: col2OffsetX)
                            renderServiceCheckbox(services[rightIdx], icons: icons)
                        }
                    }

                    Spacing()
                    Caption("Unchecked services still appear automatically while running.", wrapped: true)
                }

                Spacing()

                let isDefaultSet = appState.pinnedToolbarServices == ToolbarServiceButton.defaultPinned
                DialogButtonBar(
                    leading: [
                        DialogButton("Reset to Defaults", minWidth: 132, enabled: !isDefaultSet) { [self] in
                            appState.resetPinnedToolbarServicesToDefaults()
                        },
                    ],
                    trailing: [
                        DialogButton("Done", minWidth: 80, isDefault: true) { [self] in
                            appState.showCustomizeToolbar = false
                        },
                    ],
                    width: contentWidth
                )
                Spacing()
            }
        }
    }

    @UIBuilder private func renderServiceCheckbox(
        _ service: ToolbarServiceButton,
        icons: SystemIconTextures
    ) -> Void {
        let pinnedBinding = Binding<Bool>(
            get: { appState.isToolbarServicePinned(service) },
            set: { newValue in
                appState.setToolbarServicePinned(service, pinned: newValue)
            }
        )
        let iconTex = icons.serviceIcon16(for: service)
        let rowStartY = UI.cursorPos.y
        let iconOffsetY: Float = 2
        Group {
            Checkbox("##pin_\(service.rawValue)", value: pinnedBinding)
            SameLine(spacing: 6)
            SetCursorPosY(rowStartY + iconOffsetY)
            Image(textureID: iconTex, size: ImVec2(16, 16))
            SameLine(spacing: 5)
            SetCursorPosY(rowStartY)
            Text(service.toolbarLabel).alignTextToFramePadding()
        }
    }
}
