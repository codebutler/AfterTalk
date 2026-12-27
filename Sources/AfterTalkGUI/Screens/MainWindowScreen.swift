// MainWindowScreen.swift
// AfterTalkGUI
//
// Unified main "AfterTalk" Classic Mac OS 9 Platinum window consolidating the
// 1:1 customizable top toolbar strip and the resizable Chooser body into a
// single normal-level window with an authentic WDEF 64 titlebar Zoom Box:
// - Expanded mode (default): top toolbar strip + etched Platinum horizontal
//   divider + full Classic Mac OS 9 Chooser (AppleShare, Printers, Remote
//   Control, conditional AppleTalk Zones, and responsive action footer).
// - Zoom-collapsed mode: exact-fit compact toolbar-only window (grow box
//   hidden cleanly, overflowing 1:1 dropdown popups intact). Clicking the
//   titlebar Zoom Box again (or Cmd+0) restores the user's exact expanded size.

import AfterTalkClient
import SwiftImGui
import CImGui

@MainActor
struct MainWindowScreen: Screen {
    let state: AppState

    private let expandedWindowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    private let compactWindowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let isCompact = state.isMainWindowCompact
        let serviceStates = state.allToolbarServiceStates
        let visibleServices = ToolbarServiceButton.visibleServices(
            pinned: state.pinnedToolbarServices,
            states: serviceStates
        )
        let minExpandedW: Float = 580
        let restoreSizeNow = !isCompact && state.pendingMainWindowSizeRestore
        let targetExpandedSize = ImVec2(
            max(minExpandedW, state.mainWindowExpandedSize.x),
            max(404, state.mainWindowExpandedSize.y)
        )

        let vpWidth = ImGui.GetMainViewport()?.pointee.Size.x ?? 1440
        let initialPosition = PlatformBridge.initialWindowPosition(for: .mainChooser, viewportWidth: vpWidth)

        Window(
            "AfterTalk\(AfterTalkWindowID.main)",
            open: state.$showMainWindow,
            size: isCompact ? nil : targetExpandedSize,
            sizeCondition: restoreSizeNow ? .always : .firstUseEver,
            position: initialPosition,
            positionCondition: .firstUseEver,
            minSize: isCompact ? nil : ImVec2(minExpandedW, 404),
            maxSize: isCompact ? nil : ImVec2(1400, 960),
            isPalette: false,
            flags: isCompact ? compactWindowFlags : expandedWindowFlags,
            onZoom: { [self] in
                state.toggleMainWindowCompactMode()
            }
        ) { [self] in
            OnWindowFocused { [self] in
                state._focusedWindow = .mainWindow
            }

            if !isCompact {
                if restoreSizeNow {
                    let _ = { state.pendingMainWindowSizeRestore = false }()
                } else {
                    OnWindowGeometry { [self] _, sz in
                        state.recordMainWindowExpandedSize(sz)
                    }
                }
            }

            // Always-visible 1:1 Platinum top toolbar strip
            MainToolbarStrip(
                appState: state,
                isCompact: isCompact,
                visibleServices: visibleServices,
                serviceStates: serviceStates
            )

            if !isCompact {
                Spacing()
                Separator()
                Spacing()

                ChooserBodyView(state: state)
            }
        }
        .styleVar(
            ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue),
            isCompact ? ImVec2(4, 4) : ImVec2(8, 6)
        )
    }
}
