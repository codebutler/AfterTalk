// VolumeSelectScreen.swift
// AfterTalkGUI
//
// Movable modal volume selection dialog after successful AFP login.
// Lets the user choose a volume, destination (AfterTalk vs macOS Finder),
// and per-server Read-Only preference with one unambiguous default action.

import SwiftImGui
import CImGui
import AFPProtocol

@MainActor
struct VolumeSelectScreen: Screen {
    let state: AppState
    let volumeState: VolumeSelectState

    // Outer 420pt -> usable content width = 420 - 29 = 391pt
    private let dialogWidth: Float = 420
    private let contentWidth: Float = 391

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoDocking.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        SetNextWindowSize(ImVec2(dialogWidth, 0))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))
        // Movable modal (no close box, matching LoginScreen — Cancel / Escape dismisses)
        Window("Select Volume\(AfterTalkWindowID.volumeSelect)", flags: windowFlags) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .volumeSelect }

            let canMountFinder = state.fskitService.extensionStatus.isWorking && !hasPasswordVolume
            let effectiveDestination: Int32 = canMountFinder ? volumeState.openDestination : 0
            let rightEdgeX = PlatinumForm.windowPadX + contentWidth

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                state.dismissVolumeSelect()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue)) { [self] in
                if !volumeState.volumes.isEmpty {
                    let next = min(volumeState.volumes.count - 1, Int(volumeState.selectedVolumeIndex) + 1)
                    volumeState.selectedVolumeIndex = Int32(next)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue)) { [self] in
                if !volumeState.volumes.isEmpty {
                    let prev = max(0, Int(volumeState.selectedVolumeIndex) - 1)
                    volumeState.selectedVolumeIndex = Int32(prev)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                if canPerformPrimaryAction { performPrimaryAction(destination: effectiveDestination) }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                if canPerformPrimaryAction { performPrimaryAction(destination: effectiveDestination) }
            }

            Text("Select the volume to open on \"\(volumeState.serverName)\":")
            Caption(volumeState.selection.subtitle)
            Spacing()

            // White Platinum volume list box aligned to contentWidth
            Child("##volumes", size: ImVec2(contentWidth, 140),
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
                        .onDoubleClick { [self] _ in
                            if canPerformPrimaryAction {
                                performPrimaryAction(destination: effectiveDestination)
                            }
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

            // Password field for protected volumes
            if hasPasswordVolume {
                Spacing()
                let passColX = PlatinumForm.labelColumnX(labels: ["Volume Password:"])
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

            // Destination selection: AfterTalk vs macOS Finder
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
                RadioButtonInt("macOS Finder", value: destBinding, buttonValue: 1)
            }

            if !state.fskitService.extensionStatus.isWorking {
                Spacing()
                Caption("Finder Integration is not enabled.").alignTextToFramePadding()
                SameLine(spacing: 10)
                Button("Finder Settings...", size: ImVec2(126, 0)) { [self] in
                    state.openFinderIntegrationWindow()
                }
            } else if hasPasswordVolume {
                Caption("Password-protected volumes open in AfterTalk.")
            }

            Spacing()

            // Per-volume Read-Only option (disabled for Finder mounts until FSKit forwards it)
            BeginDisabled(effectiveDestination == 1) { [self] in
                Checkbox("Open read-only", value: volumeState.$openReadOnly)
            }
            if effectiveDestination == 1 {
                Caption("Read-only is currently supported for AfterTalk windows only.")
            }

            Spacing()
            Separator()
            Spacing()

            let primaryLabel: String = {
                if volumeState.isLoadingVolumes { return "Opening..." }
                if state.fskitService.isMounting { return "Mounting..." }
                return effectiveDestination == 1 ? "Mount" : "Open"
            }()

            let cancelW: Float = 84
            let primaryW: Float = 92
            let btnGap: Float = 12
            let btnStartX = (rightEdgeX - 3) - (cancelW + btnGap + primaryW)

            Dummy(size: ImVec2(0, 0))
            SameLine(offsetFromStartX: btnStartX)
            Button("Cancel", size: ImVec2(cancelW, 0)) { [self] in
                state.dismissVolumeSelect()
            }
            SameLine(spacing: btnGap)
            BeginDisabled(!canPerformPrimaryAction) { [self] in
                Button(primaryLabel, size: ImVec2(primaryW, 0)) {
                    performPrimaryAction(destination: effectiveDestination)
                }
                .isDefault(canPerformPrimaryAction)
            }
            Spacing()
        }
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
