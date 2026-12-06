// VolumeSelectScreen.swift
// AfterTalkGUI
//
// Volume selection dialog after successful AFP login

import SwiftImGui
import CImGui
import AFPProtocol

@MainActor
struct VolumeSelectScreen: Screen {
    let state: AppState
    let volumeState: VolumeSelectState

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoDocking.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        SetNextWindowSize(ImVec2(340, 0))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))
        Window("\(volumeState.serverName)###volume_select", open: volumeState.$isOpen, flags: windowFlags) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .volumeSelect }

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                state.dismissVolumeSelect()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                if !volumeState.volumes.isEmpty && !volumeState.isLoadingVolumes {
                    state.openVolume()
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                if !volumeState.volumes.isEmpty && !volumeState.isLoadingVolumes {
                    state.openVolume()
                }
            }

            Text("Select the items you want to use:")
            if !volumeState.machineType.isEmpty && volumeState.machineType != "Unknown" {
                TextDisabled("Server: \(volumeState.serverName) (\(volumeState.machineType))")
            }
            Spacing()

            // Volume list (white Platinum list box)
            let listHeight = min(max(Float(volumeState.volumes.count) * 22.0 + 12.0, 80.0), 180.0)
            Child("##volumes", size: ImVec2(-1, listHeight),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                SelectableList(count: volumeState.volumes.count, selection: volumeState.$selectedVolumeIndex) { [self] i in
                    let vol = volumeState.volumes[i]
                    let label = vol.hasPassword ? "\(vol.name) (password protected)" : vol.name
                    Text(label)
                }
                .onDoubleClick { [self] _ in
                    state.openVolume()
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

            // Password field for protected volumes
            if hasPasswordVolume {
                Spacing()
                Text("Volume Password:")
                SameLine(spacing: 8)
                SetNextItemWidth(-1)
                InputText("##vol_password", text: volumeState.$volumePassword,
                          flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                    .onSubmit { [self] in
                        if !volumeState.isLoadingVolumes {
                            state.openVolume()
                        }
                    }
            }

            Spacing()

            if !volumeState.error.isEmpty {
                TextWrapped(volumeState.error)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.85, 0.1, 0.1, 1))
                Spacing()
            }

            Separator()
            Spacing()

            // Buttons: Cancel | Open Another | OK (default)
            Button("Cancel", size: ImVec2(76, 0)) { [self] in
                state.dismissVolumeSelect()
            }
            SameLine(spacing: 8)
            if volumeState.volumes.count > 1 {
                BeginDisabled(volumeState.volumes.isEmpty || volumeState.isLoadingVolumes) { [self] in
                    Button("Mount", size: ImVec2(76, 0)) {
                        state.openVolume(keepDialogOpen: true)
                    }
                }
            }
            SameLine(offsetFromStartX: 340 - 102)
            BeginDisabled(volumeState.volumes.isEmpty || volumeState.isLoadingVolumes) { [self] in
                Button(volumeState.isLoadingVolumes ? "Opening..." : "OK", size: ImVec2(84, 0)) {
                    state.openVolume(keepDialogOpen: false)
                }
                .isDefault(!volumeState.volumes.isEmpty && !volumeState.isLoadingVolumes)
            }
            Spacing()
        }
    }

    private var hasPasswordVolume: Bool {
        let volIndex = Int(volumeState.selectedVolumeIndex)
        return volIndex >= 0 && volIndex < volumeState.volumes.count && volumeState.volumes[volIndex].hasPassword
    }
}
