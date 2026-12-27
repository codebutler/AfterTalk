// ScriptEditorScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum Script Editor window for authoring, syntax-checking,
// and executing remote AppleScripts against Classic Macs via Program Linking
// (AppleTalk ADSP & Mac OS 9 eppc://):
// - Top toolbar: Check Syntax, Run, Stop, Open Dictionary...
// - Target Host / Program Linking selector bar
// - Real-time syntax-highlighted AppleScript editor (`SyntaxHighlightedCodeEditor`)
//   legible in both Light Platinum and Dark Platinum
// - Bottom CDEF 8 Tab Well: Result | Event Log
// - Bottom Platinum status placard with cursor Line/Column indicator

import Foundation
import CImGui
import SwiftImGui
import AppleScriptEngine
import PPCToolbox

@MainActor
struct ScriptEditorScreen: Screen {
    let appState: AppState

    private var editor: ScriptEditorService { appState.scriptEditorService }
    private var ppc: PPCService { appState.ppcService }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        Window("Script Editor\(AfterTalkWindowID.scriptEditor)",
               open: appState.$showScriptEditor,
               size: ImVec2(760, 580),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(620, 440),
               maxSize: ImVec2(1440, 1080),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .scriptEditor }

            // 1. Top Platinum action toolbar: Check Syntax | Run | Stop | Open Dictionary...
            renderToolbar()

            Spacing()

            // 2. Target Host bar
            renderTargetBar()

            Spacing()

            // 3. Main split body: Syntax-Highlighted Script Editor (top) + Result / Event Log tabs (bottom)
            // (`avail.y` already excludes the 15pt Platinum grow gutter via `DecoOuterSizeY2`).
            ContentRegion { [self] avail in
                let itemGap = UI.itemSpacing.y
                let statusRowH = ceil(UI.calcTextSize("Ag", font: AppFonts.geneva).y) + 2
                // Exact height below ContentRegion: ItemSpacing.y + Spacing() + Separator(1 + ItemSpacing.y) + Spacing() + statusRowH
                let footerHeight = (itemGap * 4 + 1 + statusRowH).rounded(.up)
                let bodyHeight = max(240, avail.y - footerHeight)
                let editorHeight = max(140, (bodyHeight * 0.50).rounded(.down))
                let bottomHeight = max(100, bodyHeight - editorHeight - 8)

                // Real-time syntax-highlighted AppleScript code editor
                let isDark = UI.isDarkMode
                MonospaceScope { [self] in
                    SyntaxHighlightedCodeEditor(
                        "##applescript_source_editor",
                        text: editor.$scriptText,
                        size: ImVec2(avail.x, editorHeight)
                    ) { src in
                        editor.highlightedSpans(for: src, darkMode: isDark)
                    }
                    .errorLine(editor.errorLine)
                    .onChange { _ in
                        editor.errorLine = nil
                    }
                    .onCursorChange { info in
                        editor.cursorLine = info.line
                        editor.cursorColumn = info.column
                    }
                    .styleColor(ImGuiCol(ImGuiCol_FrameBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_FrameBgHovered.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_FrameBgActive.rawValue), UI.platinumDocumentBgColor)
                }

                Spacing()

                // Bottom CDEF 8 Tab Well: Result | Event Log
                let logLabel = editor.eventLog.isEmpty ? "Event Log" : "Event Log (\(editor.eventLog.count))"
                PlatinumTabView(
                    "##script_editor_bottom_tabs",
                    tabs: ["Result", logLabel],
                    selection: editor.$selectedBottomTab,
                    width: avail.x,
                    height: bottomHeight
                ) { [self] in
                    if editor.selectedBottomTab == 0 {
                        renderResultPane()
                    } else {
                        renderEventLogPane()
                    }
                }
            }

            // 4. Bottom Classic Mac status placard
            Spacing()
            Separator()
            Spacing()
            renderStatusFooter()
        }
    }

    // MARK: - Top Action Toolbar

    @UIBuilder private func renderToolbar() -> Void {
        let running = editor.isRunning

        BeginDisabled(running) { [self] in
            Button("Check Syntax", size: ImVec2(102, 0)) { [self] in
                editor.checkSyntax()
            }
            SameLine(spacing: 8)
            Button(running ? "Running..." : "Run", size: ImVec2(76, 0)) { [self] in
                let defaultIface = appState.programLinkingInterfaces.first ?? appState.selectedInterfaceName
                editor.runScript(
                    ppcService: ppc,
                    defaultInterface: defaultIface,
                    useHelper: { iface in appState.shouldUseHelper(forInterface: iface) }
                )
            }
        }

        SameLine(spacing: 8)
        BeginDisabled(!running) { [self] in
            Button("Stop", size: ImVec2(64, 0)) { [self] in
                editor.stop()
            }
        }

        // Right-aligned Open Dictionary... button linking cleanly to Program Linking's AETE viewer
        let btnWidth: Float = 136
        let rightX = max(276, UI.contentRegionAvail.x + UI.cursorPos.x - btnWidth)
        SameLine(offsetFromStartX: rightX)
        Button("Open Dictionary...", size: ImVec2(btnWidth, 0)) { [self] in
            appState.openDictionaryFromScriptEditor()
        }
    }

    // MARK: - Target Host Bar

    @UIBuilder private func renderTargetBar() -> Void {
        let choices = editor.targetChoices(from: ppc)
        let labels = choices.map(\.label)
        let active = editor.activeTargetChoice(from: ppc)

        Text("Target:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(active.kind == .customEPPC ? 210 : 280)
        Combo("##script_target_host", currentItem: editor.$selectedTargetIndex, items: labels)

        if active.kind == .customEPPC {
            SameLine(spacing: 8)
            SetNextItemWidth(190)
            InputTextWithHint("##script_custom_eppc", hint: "eppc://192.168.1.50:3031", text: editor.$customEPPCAddress)
        }

        // Right-aligned Program Linking... button aligned flush with Open Dictionary... above
        let btnWidth: Float = 136
        let minLeftX: Float = active.kind == .customEPPC ? 468 : 346
        let rightX = max(minLeftX, UI.contentRegionAvail.x + UI.cursorPos.x - btnWidth)
        SameLine(offsetFromStartX: rightX)
        Button("Program Linking...", size: ImVec2(btnWidth, 0)) { [self] in
            appState.openProgramLinkingWindow()
        }
    }

    // MARK: - Bottom Tab 0: Result Pane

    @UIBuilder private func renderResultPane() -> Void {
        let icons = SystemIconTextures.shared
        let isDark = UI.isDarkMode
        ContentRegion { [self] avail in
            let wellHeight = max(56, avail.y - 2)
            if !editor.errorMessage.isEmpty {
                Child(
                    "##script_result_error_well",
                    size: ImVec2(avail.x, wellHeight),
                    childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                ) { [self] in
                    if icons.stop32 != ImTextureID_Invalid {
                        Image(textureID: icons.stop32, size: ImVec2(16, 16))
                        SameLine(spacing: 8)
                    }
                    MonospaceScope { [self] in
                        Text(editor.errorMessage)
                            .wrapped()
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                    }
                    PopupContextWindow("##script_result_err_ctx", allowOverItems: true) { [self] in
                        MenuItem("Copy Error") { [self] in
                            PlatformBridge.copyToClipboard(editor.errorMessage)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            } else if !editor.resultText.isEmpty {
                MonospaceScope { [self] in
                    HighlightedTextView(
                        "##script_result_view",
                        text: editor.resultText,
                        size: ImVec2(avail.x, wellHeight)
                    ) { text in
                        editor.highlightedResultSpans(for: text, darkMode: isDark)
                    }
                    .contextMenu { [self] in
                        MenuItem("Copy Result") { [self] in
                            PlatformBridge.copyToClipboard(editor.resultText)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_FrameBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_FrameBgHovered.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_FrameBgActive.rawValue), UI.platinumDocumentBgColor)
                }
            } else {
                Child(
                    "##script_result_empty_well",
                    size: ImVec2(avail.x, wellHeight),
                    childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                ) {
                    GenevaScope {
                        TextDisabled("Run a script to see its formatted AppleScript result here.")
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            }
        }
    }

    // MARK: - Bottom Tab 1: Event Log Pane

    @UIBuilder private func renderEventLogPane() -> Void {
        let isDark = UI.isDarkMode
        ContentRegion { [self] avail in
            let wellHeight = max(56, avail.y - 2)
            if editor.eventLog.isEmpty {
                Child(
                    "##script_event_log_empty_well",
                    size: ImVec2(avail.x, wellHeight),
                    childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                ) {
                    GenevaScope {
                        TextDisabled("Sent Apple Events, decoded replies, and `log` output will appear here.")
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            } else {
                let formatted = editor.formattedEventLog(darkMode: isDark)
                MonospaceScope {
                    HighlightedTextView(
                        "##script_event_log_view",
                        text: formatted.text,
                        size: ImVec2(avail.x, wellHeight)
                    ) { _ in
                        formatted.spans
                    }
                    .contextMenu {
                        MenuItem("Copy Event Log") {
                            PlatformBridge.copyToClipboard(formatted.text)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_FrameBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_FrameBgHovered.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_FrameBgActive.rawValue), UI.platinumDocumentBgColor)
                }
            }
        }
    }

    // MARK: - Bottom Status Footer

    @UIBuilder private func renderStatusFooter() -> Void {
        let icons = SystemIconTextures.shared
        let hasErrorIcon = !editor.errorMessage.isEmpty && icons.stop32 != ImTextureID_Invalid
        if hasErrorIcon {
            Image(textureID: icons.stop32, size: ImVec2(14, 14))
            SameLine(spacing: 6)
        }
        Caption(editor.statusMessage)

        let authText: String = switch ppc.currentAuth {
        case .guest: "Guest"
        case .registeredUser(let user, _): "Signed in as \(user)"
        }
        let rightText = "\(authText)  ·  Ln \(editor.cursorLine), Col \(editor.cursorColumn)"
        let rightWidth = UI.calcTextSize(rightText, font: AppFonts.geneva).x
        let iconWidth: Float = hasErrorIcon ? 20 : 0
        let leftWidth = iconWidth + UI.calcTextSize(editor.statusMessage, font: AppFonts.geneva).x
        let contentStartX = UI.cursorPos.x
        let contentRightEdge = contentStartX + UI.contentRegionAvail.x
        let rightX = max(contentStartX + leftWidth + 16, contentRightEdge - rightWidth)
        SameLine(offsetFromStartX: rightX)
        Caption(rightText)
    }
}
