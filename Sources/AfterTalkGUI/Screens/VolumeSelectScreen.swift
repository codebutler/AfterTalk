// VolumeSelectScreen.swift
// AfterTalkGUI
//
// Movable modal volume selection dialog after successful AFP login.
// Lets the user choose a volume, destination (AfterTalk vs the platform mount),
// and per-server Read-Only preference with one unambiguous default action.

import SwiftImGui
import CImGui
import AFPProtocol
import AfterTalkClient

@MainActor
struct VolumeSelectScreen: Screen {
    let state: AppState
    let volumeState: VolumeSelectState

    private let dialogWidth: Float = 428

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        // Movable modal: the close box, Cancel and Escape all dismiss it.
        let openBinding = Binding<Bool>(
            get: { true },
            set: { [self] isOpen in
                if !isOpen { state.dismissVolumeSelect() }
            }
        )

        Window("Select Volume\(AfterTalkWindowID.volumeSelect)",
               open: openBinding,
               size: ImVec2(dialogWidth, 0),
               sizeCondition: .always,
               isModal: true,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .volumeSelect }

            let canMountFinder = state.fskitService.extensionStatus.isWorking
            let effectiveDestination: Int32 = canMountFinder ? volumeState.openDestination : 0
            let startX = UI.cursorPos.x
            let availW = UI.contentRegionAvail.x
            let rightEdgeX = startX + availW

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                state.dismissVolumeSelect()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue), suppressWhenControlFocused: true) { [self] in
                if !volumeState.volumes.isEmpty {
                    let next = min(volumeState.volumes.count - 1, Int(volumeState.selectedVolumeIndex) + 1)
                    volumeState.selectedVolumeIndex = Int32(next)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue), suppressWhenControlFocused: true) { [self] in
                if !volumeState.volumes.isEmpty {
                    let prev = max(0, Int(volumeState.selectedVolumeIndex) - 1)
                    volumeState.selectedVolumeIndex = Int32(prev)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
                if canPerformPrimaryAction { performPrimaryAction(destination: effectiveDestination) }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
                if canPerformPrimaryAction { performPrimaryAction(destination: effectiveDestination) }
            }

            Text("Select the volume to open on \"\(volumeState.serverName)\":")
            Caption(volumeState.selection.subtitle)
            Spacing()

            // White Platinum volume list box aligned to availW
            Child("##volumes", size: ImVec2(availW, 140),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                if volumeState.volumes.isEmpty {
                    TextDisabled("No volumes available on this server.")
                } else {
                    ListFontScope { [self] in
                        SelectableList(count: volumeState.volumes.count, selection: volumeState.$selectedVolumeIndex) { [self] i in
                            let vol = volumeState.volumes[i]
                            Image(textureID: SystemIconTextures.shared.volume16, size: ImVec2(16, 16))
                            SameLine(spacing: 6)
                            if vol.hasPassword {
                                Text("\(vol.name)  (Password Required)")
                            } else {
                                Text(vol.name)
                            }
                        }
                        .typeAheadLabels { i in volumeState.volumes[i].name }
                        .onDoubleClick { [self] _ in
                            if canPerformPrimaryAction {
                                performPrimaryAction(destination: effectiveDestination)
                            }
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

            // Password field for protected volumes
            if hasPasswordVolume {
                Spacing()
                let passColX = PlatinumForm.labelColumnX(labels: ["Volume Password:"], startX: startX)
                Text("Volume Password:").alignTextToFramePadding()
                SameLine(offsetFromStartX: passColX)
                SetNextItemWidth(max(120, rightEdgeX - passColX))
                InputText("##vol_password", text: volumeState.$volumePassword,
                          flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                    .onSubmit { [self] in
                        if canPerformPrimaryAction {
                            performPrimaryAction(destination: effectiveDestination)
                        }
                    }
            }

            Spacing()

            // Destination selection: AfterTalk vs the platform's mount destination (macOS Finder,
            // Linux FUSE, or the Web Demo desktop). Browser pages with nowhere to mount omit it.
            if canMountFinder || state.mountUIPlatform != .web {
                let labels = state.mountLabels
                Text("Open with:")
                let destBinding = Binding<Int32>(
                    get: { effectiveDestination },
                    set: { newValue in
                        volumeState.openDestination = newValue
                    }
                )
                RadioButtonInt("AfterTalk", value: destBinding, buttonValue: 0)
                SameLine(spacing: 16)
                BeginDisabled(!canMountFinder) {
                    RadioButtonInt(labels.mountDestinationName, value: destBinding, buttonValue: 1)
                }

                if !canMountFinder {
                    Spacing()
                    Caption(labels.volumeSelectDisabledCaption).alignTextToFramePadding()
                    SameLine(spacing: 10)
                    Button(labels.volumeSelectSettingsButton, size: ImVec2(126, 0)) { [self] in
                        state.openFinderIntegrationWindow()
                    }
                }

                Spacing()
            }

            // Per-volume Read-Only option (supported for both AfterTalk windows and mounts)
            Checkbox("Open read-only", value: volumeState.$openReadOnly)

            let primaryLabel: String = {
                if volumeState.isLoadingVolumes { return "Opening..." }
                if state.fskitService.isMounting { return "Mounting..." }
                return effectiveDestination == 1 ? "Mount" : "Open"
            }()

            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 84) { [self] in
                        state.dismissVolumeSelect()
                    },
                    DialogButton(primaryLabel, minWidth: 92, enabled: canPerformPrimaryAction, isDefault: true) { [self] in
                        performPrimaryAction(destination: effectiveDestination)
                    }
                ],
                width: availW
            )
        }
        .dialogPadding()
    }

    private var hasPasswordVolume: Bool {
        let volIndex = Int(volumeState.selectedVolumeIndex)
        return volIndex >= 0 && volIndex < volumeState.volumes.count && volumeState.volumes[volIndex].hasPassword
    }

    private var canPerformPrimaryAction: Bool {
        !volumeState.volumes.isEmpty && !volumeState.isLoadingVolumes && !state.fskitService.isMounting
    }

    private func performPrimaryAction(destination: Int32) {
        volumeState.openDestination = destination
        state.openVolume(keepDialogOpen: false)
    }
}
