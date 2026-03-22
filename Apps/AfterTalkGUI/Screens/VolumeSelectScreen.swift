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

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoDocking.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        SetNextWindowSize(ImVec2(300, 0))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))
        Window("\(state.activeServerName) - Volumes", flags: windowFlags) {
            Text("Select a volume to open:")
            Spacing()

            // Volume list
            Child("##volumes", size: ImVec2(-1, 60),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                SelectableList(count: state.volumes.count, selection: state.$selectedVolumeIndex) { [self] i in
                    let vol = state.volumes[i]
                    let label = vol.hasPassword ? "\(vol.name) (password protected)" : vol.name
                    Text(label)
                }
                .onDoubleClick { [self] _ in
                    state.openVolume()
                }
            }

            // Password field for protected volumes
            if hasPasswordVolume {
                Spacing()
                TextDisabled("Volume Password:")
                SameLine(spacing: 8)
                SetNextItemWidth(-1)
                InputText("##vol_password", text: state.$volumePassword,
                          flags: Int32(ImGuiInputTextFlags_Password.rawValue))
            }

            Spacing()

            if !state.connectionError.isEmpty {
                TextWrapped(state.connectionError)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1, 0.2, 0.2, 1))
                Spacing()
            }

            Separator()
            Spacing()

            // Right-aligned buttons
            Dummy(size: ImVec2(0, 0))
            SameLine(offsetFromStartX: 300 - 168 - 16)
            Button("Cancel", size: ImVec2(80, 0)) { [self] in
                state.goBackToChooser()
            }
            SameLine(spacing: 8)
            BeginDisabled(state.volumes.isEmpty || state.isLoadingVolumes) { [self] in
                Button(state.isLoadingVolumes ? "Opening..." : "Open", size: ImVec2(80, 0)) {
                    state.openVolume()
                }
            }
        }
    }

    private var hasPasswordVolume: Bool {
        let volIndex = Int(state.selectedVolumeIndex)
        return volIndex >= 0 && volIndex < state.volumes.count && state.volumes[volIndex].hasPassword
    }
}
