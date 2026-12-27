// ANATextChatScreen.swift
// AfterTalkGUI
//
// Authentic Classic Mac OS 8/9 Platinum real-time two-way Text Chat window for
// Apple Network Assistant 4.0 / Apple Remote Desktop 1.0–1.2 (`0x0035` / `0x0036`).
//
// Strictly follows Classic Mac OS 8/9 Appearance Manager / Platinum HIG:
// - Standard `#DDDDDD` (Light) / Dark Platinum chrome with recessed `#FFFFFF` / dark
//   document transcript well (`UI.platinumDocumentBgColor`, `ImGuiChildFlags_Borders`)
// - Crisp Charcoal & Geneva typography; no modern web callouts, pills, or accent bars
// - Fixed-height single-line status footer (zero layout-shifting transient rows)
// - Real-time peer typing line displayed cleanly inside the transcript well as the
//   remote Classic Mac user types in `Text Chat With Administrator`
// - Declarative `SwiftImGui` wrappers only (never calls `ImGui.` directly).

import Foundation
import SwiftImGui
import AppleNetworkAssistant

// MARK: - Dedicated Platinum Text Chat Window

@MainActor
struct ANATextChatView: Screen {
    let window: ANAChatWindow
    let appState: AppState

    private var ana: ANAService { appState.anaService }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    @UIBuilder var body: Void {
        let availSize = ImVec2(480, 340)

        Window("\(window.windowTitle)\(window.windowID)",
               open: window.$isOpen,
               size: availSize,
               sizeCondition: .firstUseEver,
               minSize: ImVec2(400, 260),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .anaTextChat(window) }

            // Header bar: workstation identity & connection state (single fixed line, zero layout shift)
            Text("Chatting with \(window.computerName)")
            SameLine()
            let rightLabel = window.zone.isEmpty || window.zone == "*"
                ? window.addressString
                : "\(window.zone) · \(window.addressString)"
            let labelWidth = UI.calcTextSize(rightLabel).x
            let availX = UI.contentRegionAvail.x
            if availX > labelWidth + 12 {
                Dummy(size: ImVec2(availX - labelWidth - 8, 1))
                SameLine()
            }
            TextDisabled(rightLabel)

            Spacing()

            // Recessed Classic Mac Platinum scrolling transcript well
            // Exact reserve: Spacing(8) + compose row(26) + Spacing/Separator/Spacing(13) + footer row(22) + 1pt default ring = 70
            let footerReserve: Float = 70
            let transcriptHeight = max(120, UI.contentRegionAvail.y - footerReserve)

            Child(
                "##ana_chat_transcript_\(window.id.uuidString)",
                size: ImVec2(0, transcriptHeight),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) { [self] in
                GenevaScope { [self] in
                    if window.messages.isEmpty && window.peerLiveText.isEmpty {
                        TextDisabled("Begin typing your message below. Messages appear live in the remote Mac's \"Text Chat With Administrator\" window.")
                    } else {
                        for msg in window.messages {
                            let stamp = Self.timeFormatter.string(from: msg.timestamp)
                            switch msg.sender {
                            case .local:
                                TextDisabled("[\(stamp)]")
                                SameLine(spacing: 6)
                                Text("\(window.adminName):")
                                SameLine(spacing: 6)
                                TextWrapped(msg.text)
                            case .remote:
                                TextDisabled("[\(stamp)]")
                                SameLine(spacing: 6)
                                Text("\(window.computerName):")
                                SameLine(spacing: 6)
                                TextWrapped(msg.text)
                            case .system:
                                TextDisabled("[\(stamp)] \(msg.text)")
                            }
                        }
                        if !window.peerLiveText.isEmpty {
                            TextDisabled("\(window.computerName) (typing):")
                            SameLine(spacing: 6)
                            TextWrapped(window.peerLiveText)
                        }
                    }

                    if window.scrollToBottom {
                        ScrollHereY(1.0)
                        window.scrollToBottom = false
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

            Spacing()

            // Message compose row (InputText + Send default button)
            let sendButtonWidth: Float = 78
            let inputWidth = max(140, UI.contentRegionAvail.x - sendButtonWidth - 8)
            BeginDisabled(!window.isActive) { [self] in
                SetNextItemWidth(inputWidth)
                InputTextWithHint(
                    "##ana_chat_input_\(window.id.uuidString)",
                    hint: window.isActive ? "Type a message and press Return..." : "Chat session ended",
                    text: window.$inputDraft,
                    flags: ImGuiInputTextFlags(ImGuiInputTextFlags_EnterReturnsTrue.rawValue)
                )
                .onSubmit { [self] in
                    ana.sendChatMessage(in: window)
                }
                SameLine(spacing: 8)
                let canSend = window.isActive && !window.inputDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                BeginDisabled(!canSend) { [self] in
                    Button("Send", size: ImVec2(sendButtonWidth, 0)) { [self] in
                        ana.sendChatMessage(in: window)
                    }
                    .isDefault(canSend)
                }
            }

            Spacing()
            Separator()
            Spacing()

            // Fixed single-line footer: status on left, End Chat / Close on right (never shifts layout)
            let actionTitle = window.isActive ? "End Chat" : "Close"
            let actionButtonWidth: Float = 88
            let footerStatus: String = {
                if !window.isActive {
                    return window.statusText
                }
                if !window.peerLiveText.isEmpty {
                    return "\(window.computerName) is typing..."
                }
                return window.statusText
            }()

            GenevaScope {
                TextDisabled(footerStatus)
            }
            SameLine()
            let rightSpace = UI.contentRegionAvail.x - actionButtonWidth - 8
            if rightSpace > 0 {
                Dummy(size: ImVec2(rightSpace, 1))
                SameLine()
            }
            Button(actionTitle, size: ImVec2(actionButtonWidth, 0)) { [self] in
                ana.closeChatWindow(window)
            }
        }
    }
}
