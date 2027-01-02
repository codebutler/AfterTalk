// CustomizeToolbarDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum dialog allowing users to pin or unpin individual
// 1:1 service buttons on the floating AfterTalk toolbar palette.

import Foundation
import AfterTalkClient
import SwiftImGui
import CImGui

/// Chooses which buttons the toolbar has.
@MainActor
struct CustomizeToolbarDialog: Screen {
    let appState: AppState

    private let dialogWidth: Float = 396

    @UIBuilder var body: Void {
        if appState.showCustomizeToolbar {
            Window(
                "Customize Toolbar\(AfterTalkWindowID.customizeToolbar)",
                style: .dialog,
                open: appState.$showCustomizeToolbar,
                size: ImVec2(dialogWidth, 0),
                sizeCondition: .always
            ) { [self] in
                OnWindowFocused { [self] in
                    appState._focusedWindow = .customizeToolbar
                }

                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    appState.showCustomizeToolbar = false
                }

                let icons = SystemIconTextures.shared
                let services = appState.toolbarServices
                let halfCount = (services.count + 1) / 2
                let availW = UI.contentRegionAvail.x
                let col2OffsetX: Float = 178

                PlatinumGroupBox("Toolbar Service Buttons", width: availW) { [self] in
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

                let isDefaultSet = appState.pinnedToolbarServices == appState.defaultPinnedToolbarServices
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
                    width: availW
                )
            }
        }
    }

    @UIBuilder private func renderServiceCheckbox(
        _ service: any ToolbarService,
        icons: SystemIconTextures
    ) -> Void {
        let button = service.button
        let pinnedBinding = Binding<Bool>(
            get: { appState.isToolbarServicePinned(button) },
            set: { newValue in
                appState.setToolbarServicePinned(button, pinned: newValue)
            }
        )
        let iconTex = icons[keyPath: service.icon.small]
        let rowStartY = UI.cursorPos.y
        let iconOffsetY: Float = 2
        Group {
            Checkbox("##pin_\(button.id)", value: pinnedBinding)
            SameLine(spacing: 6)
            SetCursorPosY(rowStartY + iconOffsetY)
            Image(textureID: iconTex, size: ImVec2(16, 16))
            SameLine(spacing: 5)
            SetCursorPosY(rowStartY)
            Text(button.toolbarLabel).alignTextToFramePadding()
        }
    }
}
