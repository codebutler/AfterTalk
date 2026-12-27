// ANAAudioDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Appearance Manager / Platinum window for Apple Network Assistant 4.0
// Audio Announce (one-way broadcast) and Talk (two-way voice intercom) over opcodes
// `0x0032` and `0x0033`.
//
// Strictly follows Mac OS 8/9 Platinum HIG and uses `SwiftImGui` DSL exclusively
// (never calling `ImGui.` directly).

import Foundation
import SwiftImGui
import AppleNetworkAssistant

/// Classic Mac OS 9 Platinum window for Audio Announce and Two-Way Voice Talk.
@MainActor
struct ANAAudioDialog: Screen {
    static let windowID = "###ana_audio_dialog"

    let appState: AppState

    private var ana: ANAService { appState.anaService }
    private var audio: ANAAudioController { appState.anaService.audioController }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    private func useHelperForTarget() -> Bool {
        guard let id = audio.targetMachineID,
              let machine = ana.machines.first(where: { $0.id == id }) else {
            return false
        }
        let iface = machine.endpoint.interface
        guard !iface.isEmpty, iface != "udp" else { return false }
        return appState.shouldUseHelper(forInterface: iface)
    }

    @UIBuilder var body: Void {
        let contentW: Float = 440
        let title = audio.targetMachineName.isEmpty
            ? "Audio Announce & Talk\(Self.windowID)"
            : "Audio — \(audio.targetMachineName)\(Self.windowID)"

        Window(
            title,
            open: audio.$isOpen,
            size: ImVec2(contentW + 32, 0),
            sizeCondition: .always,
            flags: windowFlags
        ) { [self] in
            // Classic Mac header row: 32×32 icon + workstation name & address
            Image(textureID: SystemIconTextures.shared.remoteControl32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text(audio.targetMachineName.isEmpty ? "Classic Mac Workstation" : audio.targetMachineName)
                Caption(
                    audio.targetAddress.isEmpty
                        ? "Network Assistant 4.0 Audio (Opcodes 0x32 / 0x33)"
                        : "\(audio.targetAddress) · Network Assistant 4.0 Audio"
                )
            }

            Spacing()

            // Session Mode & Wire Codec
            PlatinumGroupBox("Mode & Encoding", width: contentW) {
                BeginDisabled(audio.isStreaming) { [self] in
                    Text("Mode:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: 82)
                    RadioButtonInt("Announce (One-Way)", value: audio.$modeIndex, buttonValue: 0)
                    SameLine(spacing: 14)
                    RadioButtonInt("Talk (Two-Way)", value: audio.$modeIndex, buttonValue: 1)

                    Text("Codec:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: 82)
                    RadioButtonInt("MACE 3:1", value: audio.$codecIndex, buttonValue: 0)
                    SameLine(spacing: 12)
                    RadioButtonInt("8-bit PCM", value: audio.$codecIndex, buttonValue: 1)
                    SameLine(spacing: 12)
                    RadioButtonInt("MACE 6:1", value: audio.$codecIndex, buttonValue: 2)
                }
            }

            Spacing()

            // Audio Source selection (Chime, WAV file picker, or Live Microphone)
            PlatinumGroupBox("Audio Source", width: contentW) {
                BeginDisabled(audio.isStreaming) { [self] in
                    RadioButtonInt("Attention Chime", value: audio.$sourceIndex, buttonValue: 0)
                    SameLine(spacing: 14)
                    RadioButtonInt("WAV File", value: audio.$sourceIndex, buttonValue: 1)
                    SameLine(spacing: 14)
                    RadioButtonInt("Live Microphone", value: audio.$sourceIndex, buttonValue: 2)

                    Spacing()
                    BeginDisabled(audio.sourceIndex != 1) { [self] in
                        Text("File:").alignTextToFramePadding()
                        SameLine(offsetFromStartX: 52)
                        let chooseW: Float = 84
                        SetNextItemWidth(contentW - 52 - chooseW - 26)
                        InputTextWithHint("##ana_audio_wav_path", hint: "/path/to/announcement.wav", text: audio.$wavFilePath)
                        SameLine(spacing: 6)
                        Button("Choose...", size: ImVec2(chooseW, 0)) { [self] in
                            audio.browseForWAVFile()
                        }
                    }
                }
            }

            Spacing()

            // Classic Appearance Manager Audio Level Meters (fixed layout — never shifts height)
            PlatinumGroupBox("Audio Levels", width: contentW) {
                let meterX: Float = 96
                let meterW: Float = contentW - meterX - 24

                Text("Send (TX):").alignTextToFramePadding()
                SameLine(offsetFromStartX: meterX)
                ProgressBar(fraction: audio.txLevel, size: ImVec2(meterW, 14), overlay: "")

                Text("Receive (RX):").alignTextToFramePadding()
                SameLine(offsetFromStartX: meterX)
                ProgressBar(fraction: audio.modeIndex == 1 ? audio.rxLevel : 0, size: ImVec2(meterW, 14), overlay: "")
            }

            Spacing()

            // Fixed single-line Geneva status readout (never causes layout shift)
            GenevaScope {
                Text(audio.statusLine)
            }

            Spacing()

            // Standard Platinum Dialog Button Bar
            let closeW: Float = 80
            let actionW: Float = 128
            SetCursorPosX(PlatinumForm.windowPadX + contentW - closeW - actionW - 12)
            Button("Close", size: ImVec2(closeW, 0)) { [self] in
                audio.stop()
                audio.isOpen = false
            }
            SameLine(spacing: 8)
            if audio.isStreaming {
                Button("Stop", size: ImVec2(actionW, 0)) { [self] in
                    audio.stop()
                }
                .isDefault(true)
            } else {
                let startLabel = audio.modeIndex == 1 ? "Start Talk" : "Start Announce"
                let canStart = audio.sourceIndex != 1 || !audio.wavFilePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                BeginDisabled(!canStart) { [self] in
                    Button(startLabel, size: ImVec2(actionW, 0)) { [self] in
                        audio.start(using: ana, useHelper: useHelperForTarget())
                    }
                    .isDefault(true)
                }
            }
        }
    }
}
