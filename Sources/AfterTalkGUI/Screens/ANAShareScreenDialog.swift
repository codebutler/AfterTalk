// ANAShareScreenDialog.swift
// AfterTalkGUI
//
// Authentic Mac OS 9 Platinum Share Screen modal dialog modeled after Apple Network
// Assistant 4.0 Admin's "Share Screen" dialog (`0x23 sub=4` + `0x03` tile/rect streaming),
// accessible from Chooser -> Remote Control and the live `ANARemoteScreenView` toolbar.
//
// Strictly follows AfterTalk's Classic Mac OS 8/9 Appearance Manager / Platinum HIG:
// - Standard `#DDDDDD` Platinum chrome, crisp black Charcoal/Geneva text, classic monitor icon
// - No direct `ImGui.*` calls, no colored callout banners, no pill badges, no layout-shifting rows.

import Foundation
import SwiftImGui
import AppleNetworkAssistant

/// Classic Mac OS 9 Platinum **Share Screen** modal dialog (`ANAService.shareScreen`).
@MainActor
struct ANAShareScreenModal: Screen {
    let appState: AppState

    private var ana: ANAService { appState.anaService }
    private var share: ANAShareScreenGUIState { ana.shareScreen }

    private func targetMachine() -> ANALabMachine? {
        if let id = share.targetMachineID, let m = ana.machines.first(where: { $0.id == id }) {
            return m
        }
        return ana.selectedMachine
    }

    private func useHelper(for machine: ANALabMachine?) -> Bool {
        guard let iface = machine?.endpoint.interface, !iface.isEmpty, iface != "udp" else {
            return false
        }
        return appState.shouldUseHelper(forInterface: iface)
    }

    @UIBuilder var body: Void {
        OpenPopupTrigger("Share Screen###ana_share_screen_modal", trigger: share.$showModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Share Screen###ana_share_screen_modal", flags: modalFlags) { [self] in
            let modalW: Float = 420
            let labelColW: Float = 72
            let controlW: Float = modalW - labelColW
            let machine = targetMachine()
            let targetName = machine?.endpoint.name
                ?? (share.targetMachineName.isEmpty ? "Selected Workstation" : share.targetMachineName)

            let remoteSources = ana.shareableRemoteSourceWindows(excludingMachineID: machine?.id)
            let isSharingToThisMachine = share.isSharing && share.activeTargetMachineID == machine?.id

            // Classic Platinum dialog header (32×32 monitor icon + prompt line matching ANA 4.0)
            Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Select a screen to share with \"\(targetName)\".")
                Caption("Broadcasts via Apple Network Assistant 4.0 / ARD Share Screen.")
            }

            Spacing()
            Separator()
            Spacing()

            // Screen Source selector (This Screen / Image File / Active Remote Screen)
            let sourceItems = ["This Screen", "Image File...", "Active Remote Screen"]
            Text("Screen:").alignTextToFramePadding()
            SameLine(offsetFromStartX: PlatinumForm.windowPadX + labelColW)
            SetNextItemWidth(controlW)
            BeginDisabled(share.isSharing) {
                Combo("##ana_share_source", currentItem: share.$sourceKindRaw, items: sourceItems)
            }

            // Secondary source row (fixed height across all modes so dialog layout never jumps)
            let sourceKind = share.sourceKind
            switch sourceKind {
            case .hostDisplay:
                let displays = ANAHostScreenCapture.listDisplays()
                let desc = displays.first?.name ?? "Main Display"
                Text("Display:").alignTextToFramePadding()
                SameLine(offsetFromStartX: PlatinumForm.windowPadX + labelColW)
                BeginDisabled(true) {
                    var displayText = desc
                    SetNextItemWidth(controlW)
                    InputText("##ana_share_display_ro", text: Binding(get: { displayText }, set: { displayText = $0 }))
                }

            case .imageFile:
                let chooseBtnW: Float = 86
                Text("Image:").alignTextToFramePadding()
                SameLine(offsetFromStartX: PlatinumForm.windowPadX + labelColW)
                BeginDisabled(share.isSharing) {
                    SetNextItemWidth(controlW - chooseBtnW - 6)
                    InputTextWithHint("##ana_share_image_path", hint: "/path/to/image.png", text: share.$imageFilePath)
                    SameLine(spacing: 6)
                    Button("Choose...", size: ImVec2(chooseBtnW, 0)) { [self] in
                        let urls = PlatformBridge.chooseOpenURLs(
                            title: "Choose PNG Image to Share",
                            prompt: "Choose",
                            canChooseFiles: true,
                            canChooseDirectories: false,
                            allowsMultipleSelection: false
                        )
                        if let first = urls.first {
                            share.imageFilePath = first.path
                            share.errorMessage = ""
                        }
                    }
                }

            case .activeRemoteScreen:
                let remoteNames = remoteSources.isEmpty
                    ? ["(No other remote screen windows open)"]
                    : remoteSources.map { "\($0.computerName) (\($0.screenWidth)×\($0.screenHeight))" }
                Text("Window:").alignTextToFramePadding()
                SameLine(offsetFromStartX: PlatinumForm.windowPadX + labelColW)
                SetNextItemWidth(controlW)
                BeginDisabled(share.isSharing || remoteSources.isEmpty) {
                    Combo("##ana_share_remote_win", currentItem: share.$remoteWindowIndex, items: remoteNames)
                }
            }

            // Color depth / wire mode & FPS controls
            let qualityItems = [
                "Auto (Recommended)",
                "Thousands (16-bit Tiles)",
                "256 Colors (8-bit Classic CLUT)",
            ]
            Text("Color:").alignTextToFramePadding()
            SameLine(offsetFromStartX: PlatinumForm.windowPadX + labelColW)
            SetNextItemWidth(controlW)
            BeginDisabled(share.isSharing) {
                Combo("##ana_share_quality", currentItem: share.$qualityIndex, items: qualityItems)
            }

            let fpsItems = ["2 fps (Low Bandwidth)", "5 fps (Balanced)", "10 fps (Smooth)"]
            Text("Rate:").alignTextToFramePadding()
            SameLine(offsetFromStartX: PlatinumForm.windowPadX + labelColW)
            SetNextItemWidth(controlW)
            BeginDisabled(share.isSharing) {
                Combo("##ana_share_fps", currentItem: share.$fpsIndex, items: fpsItems)
            }

            SetCursorPosX(PlatinumForm.windowPadX + labelColW)
            BeginDisabled(share.isSharing) {
                Checkbox("Scale to fit Classic Mac display", value: share.$scaleToFit)
            }

            Spacing()

            // Fixed-height classic Platinum status line (always present to avoid layout shifting)
            PlatinumGroupBox("Status", width: modalW) {
                let statusLine: String = {
                    if !share.errorMessage.isEmpty {
                        return share.errorMessage
                    }
                    if share.isSharing && !share.statusSummary.isEmpty {
                        return share.statusSummary
                    }
                    if let m = machine {
                        return "Ready to share with \(m.endpoint.name) (\(m.endpoint.addressString))."
                    }
                    return "Ready to share screen."
                }()
                GenevaScope {
                    Text(statusLine)
                }
            }

            Spacing()

            // Standard Classic Mac OS 9 Dialog Button Bar (Cancel / Share or Stop Sharing)
            let primaryW: Float = isSharingToThisMachine ? 116 : 84
            let cancelW: Float = 84
            SetCursorPosX(PlatinumForm.windowPadX + modalW - primaryW - cancelW - 8)
            Button(share.isSharing ? "Close" : "Cancel", size: ImVec2(cancelW, 0)) { [self] in
                share.showModal = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            if isSharingToThisMachine {
                Button("Stop Sharing", size: ImVec2(primaryW, 0)) { [self] in
                    ana.stopShareScreen()
                }
                .isDefault(true)
            } else {
                let canStart = machine != nil && !share.isSharing
                BeginDisabled(!canStart) {
                    Button("Share", size: ImVec2(primaryW, 0)) { [self] in
                        if let m = machine {
                            ana.startShareScreen(for: m, useHelper: useHelper(for: m))
                            if share.errorMessage.isEmpty && !ana.showPasswordModal {
                                // Keep modal open while sharing so user sees live status & Stop Sharing button.
                            } else if ana.showPasswordModal {
                                share.showModal = false
                                CloseCurrentPopup.now()
                            }
                        }
                    }
                    .isDefault(true)
                }
            }
        }
    }
}
