// SettingsScreen.swift
// AfterTalkGUI
//
// Single unified AfterTalk Settings window (Cmd+,) with 4 authentic Mac OS 9 Platinum CDEF 8 tabs:
// - AppleTalk:  automatic multi-interface discovery, live interface status with inline Helper setup,
//               and Advanced options (Network Access routing, Local Node with validation).
// - Finder:     AfterTalk File System (FSKit) extension and AfterTalk Helper status.
// - AppleShare: AFP 2.x local folder sharing setup (Network Identity, Shared Folders, Access).
// - Appearance: Classic Mac OS 9 Platinum color variation picker with live color swatches.

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

@MainActor
struct SettingsScreen: Screen {
    let appState: AppState

    var fskit: FSKitMountService { appState.fskitService }
    var sharing: FileSharingService { appState.fileSharingService }
    var printing: PrintSharingService { appState.printSharingService }
    var macip: MacIPGatewayService { appState.macIPGatewayService }
    var timeServer: TimeServerService { appState.timeServerService }
    var netBoot: NetBootSharingService { appState.netBootService }
    var proxy: RetroProxyService { appState.retroProxyService }

    // Outer 856pt -> usable content width = 856 - 29 = 827pt (fits all 11 top tabs cleanly on one row)
    private let panelWidth: Float = 856
    private let contentWidth: Float = 827
    // Inside PlatinumTabView (panePadX = 12 each side): 827 - 24 = 803pt
    let tabInnerWidth: Float = 803

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        Window("Settings\(AfterTalkWindowID.settings)",
               open: appState.$showSettings,
               size: ImVec2(panelWidth, 0),
               sizeCondition: .always,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .settings }

            let tabBinding = Binding<Int32>(
                get: { appState.selectedSettingsTab },
                set: { newValue in
                    appState.selectedSettingsTab = newValue
                    if (newValue == 0 || newValue == 2 || newValue == 3 || newValue == 4 || newValue == 5) && appState.availableInterfaces.isEmpty {
                        appState.refreshInterfaces()
                    } else if newValue == 0 || newValue == 8 {
                        appState.refreshSerialDevices()
                    } else if newValue == 1 {
                        appState.fskitService.refreshAll()
                    }
                    if newValue == 3 {
                        appState.printSharingService.refreshCUPSPrinters()
                    } else if newValue == 7 {
                        appState.netBootService.rescanImages()
                    } else if newValue == 9 {
                        appState.refreshOmarchyThemeAccent()
                    } else if newValue == 10 {
                        Task { await appState.mcpService.refreshApprovalSnapshot() }
                    }
                }
            )

            let labels = appState.mountLabels
            PlatinumTabView(
                "##aftertalk_settings_tabs",
                tabs: ["AppleTalk", labels.settingsTabTitle, "AppleShare", "Printing", "MacIP", "Time", "Proxy", "NetBoot", "Dial-In", "Appearance", "MCP"],
                selection: tabBinding,
                width: contentWidth
            ) { [self] in
                switch appState.selectedSettingsTab {
                case 0:
                    renderAppleTalkTab()
                case 1:
                    if appState.mountUIPlatform == .linux {
                        renderLinuxFuseTab()
                    } else {
                        renderFinderTab()
                    }
                case 2:
                    renderAppleShareTab()
                case 3:
                    renderPrintingTab()
                case 4:
                    renderMacIPTab()
                case 5:
                    renderTimeTab()
                case 6:
                    renderProxyTab()
                case 7:
                    renderNetBootTab()
                case 8:
                    renderARAPTab()
                case 9:
                    renderAppearanceTab()
                default:
                    renderMCPTab()
                }
            }
            Spacing()
        }
    }
}
