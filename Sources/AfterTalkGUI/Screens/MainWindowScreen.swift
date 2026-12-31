// MainWindowScreen.swift
// AfterTalkGUI
//
// Unified main "AfterTalk" Classic Mac OS 9 Platinum window consolidating the
// 48x42 icon-only top toolbar strip and the frameless edge-to-edge Network Map
// / Chooser body into a single normal-level window with an authentic WDEF 64 Zoom Box:
// - Expanded mode (default): unified 48x42 large 32x32 icon-only top toolbar
//   (Connect... on left, Mounts + services, Utilities + icon-only Map | Chooser
//   segmented bevel toggle on right) directly above the frameless edge-to-edge
//   Network Map canvas (default) or Classic Mac OS 9 Chooser body — zero footer
//   bar, zero status bar, zero horizontal dividers.
// - Zoom-collapsed mode: exact-fit mini toolbar-only window using the identical
//   48x42 icon-only buttons (Map | Chooser hidden, grow box hidden, overflowing
//   1:1 dropdown popups intact). Clicking the titlebar Zoom Box again (or Cmd+0)
//   restores the user's exact expanded size with zero button morph.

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
        // Reserve 20pt horizontal Platinum WDEF outer frame chrome alongside toolbar width so Map | Chooser never clips
        let toolbarMinW = MainToolbarStrip.minimumExpandedWidth(serviceCount: visibleServices.count) + 20
        let minExpandedW: Float = max(580, toolbarMinW)
        let restoreSizeNow = !isCompact && state.pendingMainWindowSizeRestore
        let targetExpandedSize = ImVec2(
            max(minExpandedW, state.mainWindowExpandedSize.x),
            max(404, state.mainWindowExpandedSize.y)
        )

        let vpWidth = ImGui.GetMainViewport()?.pointee.Size.x ?? 1440
        let initialPosition = PlatformBridge.initialWindowPosition(for: .mainChooser, viewportWidth: vpWidth)

        Window(
            state.windowTitle("AfterTalk", windowID: AfterTalkWindowID.main),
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

            KeyboardShortcut(ImGuiKey(ImGuiKey_K.rawValue), modifiers: .command) { [self] in
                state.openServerAddressModal()
            }

            if !isCompact {
                KeyboardShortcut(ImGuiKey(ImGuiKey_1.rawValue), modifiers: .command) { [self] in
                    state.setMainWindowViewMode(.map)
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_2.rawValue), modifiers: .command) { [self] in
                    state.setMainWindowViewMode(.chooser)
                }
                if restoreSizeNow {
                    let _ = { state.pendingMainWindowSizeRestore = false }()
                } else {
                    OnWindowGeometry { [self] _, sz in
                        state.recordMainWindowExpandedSize(sz)
                    }
                }
            }

            let contentOrigin = UI.cursorPos
            var offsetY: Float = 0

            // When attached to a remote daemon, place the Platinum Remote Host banner ABOVE the toolbar
            // directly beneath the window titlebar so it scopes the entire toolbar + content below.
            if case .remote(let remoteSession) = state.remoteHost.sessionMode {
                let barW = max(200, UI.contentRegionAvail.x)
                let showSwitchHost = !PlatformBridge.isBrowserHosted || !state.remoteHost.savedHosts.isEmpty
                let bannerH = RemoteHostHeaderBar.bannerHeight(
                    for: remoteSession,
                    width: barW,
                    hasSwitchHost: showSwitchHost
                )
                RemoteHostHeaderBar(
                    session: remoteSession,
                    width: barW,
                    onSwitchHost: showSwitchHost ? { [self] in
                        state.remoteHost.openSwitcher()
                    } : nil,
                    onDisconnect: { [self] in
                        state.remoteHost.disconnect()
                    }
                )
                offsetY += bannerH
            }

            // Always-visible unified 48x42 icon-only Platinum top toolbar strip
            SetCursorPos(ImVec2(contentOrigin.x, contentOrigin.y + offsetY))
            MainToolbarStrip(
                appState: state,
                isCompact: isCompact,
                visibleServices: visibleServices,
                serviceStates: serviceStates
            )
            offsetY += MainToolbarStrip.stripHeight

            if !isCompact {
                // Edge-to-edge frameless body directly beneath the unified top toolbar
                SetCursorPos(ImVec2(contentOrigin.x, contentOrigin.y + offsetY))
                switch state.mainWindowViewMode {
                case .map:
                    NetworkMapView(state: state)
                case .chooser:
                    ChooserBodyView(state: state)
                }
                // The Chooser and the Network Map both ask for passwords and notes with these.
                ANAActionModals(appState: state)
                TimbuktuActionModals(appState: state)
            }
        }
        .styleVar(
            ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue),
            ImVec2(0, 0)
        )
    }
}
