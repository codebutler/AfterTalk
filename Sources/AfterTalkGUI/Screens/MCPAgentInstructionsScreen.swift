// MCPAgentInstructionsScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 8/9 Platinum "Agent Setup Instructions" window, opened from the
// "Agent Instructions…" button in Settings → MCP and in the Setup Assistant's
// "AI Assistants (MCP)" step.
//
// Layout (fixed-size, non-resizable Platinum WDEF window):
// - `ServiceHeaderBar` with the 32x32 MCP icon and a one-line description
// - Platinum CDEF 8 `PlatinumTabView` with one tab per agent
//   (Claude Code, Claude Desktop, Codex, Cursor, VS Code, Other), each showing a short
//   Geneva instruction, the config file path (monospace), and read-only selectable
//   monospace code wells with fixed-width in-place "Copy …" → "Copied!" buttons
// - Standard Platinum dialog footer with a default-ringed `Done` button
//
// The tab pane height is computed from the tallest agent's content so switching tabs
// never resizes the window or shifts the footer. All text comes from the shared,
// unit-tested `MCPAgentSetupInstructions` generators in `AfterTalkClient`.

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient

@MainActor
struct MCPAgentInstructionsScreen: Screen {
    let appState: AppState

    private var state: MCPAgentInstructionsState { appState.mcpAgentInstructions }

    private let windowWidth: Float = 640
    /// Platinum CDEF 8 tab header + pane padding (`PlatinumTabView`: 21pt header, 12pt top/bottom padding).
    private let tabChromeHeight: Float = 21 + 12 + 12
    /// Horizontal padding inside the Platinum tab pane (12pt on each side).
    private let tabPanePadX: Float = 12
    /// Platinum CDEF 24 scrollbar thickness reserved when a code line is wider than its well.
    private let scrollbarReserve: Float = 16

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let openBinding = Binding<Bool>(
            get: { appState.showMCPAgentInstructions },
            set: { newValue in
                if !newValue {
                    appState.closeMCPAgentInstructions()
                }
            }
        )

        Window(
            "Agent Setup Instructions\(AfterTalkWindowID.mcpAgentInstructions)",
            open: openBinding,
            size: ImVec2(windowWidth, 0),
            sizeCondition: .always,
            flags: windowFlags
        ) { [self] in
            OnWindowFocused { [self] in
                appState._focusedWindow = .mcpAgentInstructions
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                appState.closeMCPAgentInstructions()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                appState.closeMCPAgentInstructions()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                appState.closeMCPAgentInstructions()
            }

            let availW = UI.contentRegionAvail.x
            let context = state.context(appState: appState)
            let all = MCPAgentSetupInstructions.allInstructions(context: context)
            let innerW = max(200, availW - tabPanePadX * 2)
            let bodyH = all.map { estimatedBodyHeight(for: $0, innerWidth: innerW) }.max() ?? 240

            ServiceHeaderBar(
                id: "agent_instructions",
                icon: SystemIconTextures.shared.mcp32,
                title: "Connect an AI Assistant",
                subtitle: "Choose your assistant, then follow the steps to connect it to AfterTalk.",
                width: availW
            )

            let tabBinding = Binding<Int32>(
                get: { state.selectedTab },
                set: { state.selectTab($0) }
            )
            let selected = all.first { $0.agent == state.selectedAgent } ?? all[0]

            PlatinumTabView(
                "##agent_instructions_tabs",
                tabs: MCPAgentKind.allCases.map(\.displayName),
                selection: tabBinding,
                width: availW,
                height: (tabChromeHeight + bodyH).rounded(.up)
            ) { [self] in
                renderAgentBody(selected, innerWidth: innerW)
            }

            Spacing()

            DialogButtonBar(trailing: [
                DialogButton("Done", minWidth: 80, isDefault: true) { [self] in
                    appState.closeMCPAgentInstructions()
                }
            ])
        }
    }

    // MARK: - Agent Tab Body

    /// Renders one agent's instruction, optional config file path, code wells, and note.
    @UIBuilder
    private func renderAgentBody(_ item: MCPAgentInstructions, innerWidth: Float) -> Void {
        Caption(item.summary, wrapped: true)
        Spacing()

        if let path = item.configFilePath {
            Caption("Config file:")
            SameLine(spacing: 8)
            MonospaceScope {
                Text(path)
            }
            Spacing()
        }

        ForEachIndex(item.snippets.indices) { [self] i in
            renderSnippet(item.snippets[i], innerWidth: innerWidth)
        }

        if let note = item.note {
            Caption(note, wrapped: true)
        }
    }

    /// One labeled read-only monospace code well with a fixed-width, right-aligned Copy button
    /// that swaps its label in place (`"Copy JSON"` → `"Copied!"`) without shifting layout.
    @UIBuilder
    private func renderSnippet(_ snippet: MCPAgentSnippet, innerWidth: Float) -> Void {
        let copyW = copyButtonWidth
        let isCopied = state.copiedSnippetID == snippet.id
        let label = isCopied ? "Copied!###agent_copy_\(snippet.id)" : "\(snippet.copyLabel)###agent_copy_\(snippet.id)"

        Caption(snippet.title).alignTextToFramePadding()
        SameLine(offsetFromStartX: max(0, innerWidth - copyW))
        Button(label, size: ImVec2(copyW, 0)) { [self] in
            state.copy(snippet)
        }

        let textColor = UI.colorU32(ImGuiCol(ImGuiCol_Text.rawValue))
        MonospaceScope { [self] in
            HighlightedTextView(
                "##agent_snippet_\(snippet.id)",
                text: snippet.text,
                size: ImVec2(innerWidth, wellHeight(for: snippet, innerWidth: innerWidth))
            ) { text in
                guard !text.isEmpty else { return [] }
                return [CodeEditorSpan(utf8Range: 0..<text.utf8.count, color: textColor)]
            }
            .contextMenu { [self] in
                MenuItem(snippet.copyLabel) { [self] in
                    state.copy(snippet)
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_FrameBg.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_FrameBgHovered.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_FrameBgActive.rawValue), UI.platinumDocumentBgColor)
        }
        Spacing()
    }

    // MARK: - Measurement

    /// Fixed Copy button width shared by every snippet (sized for the longest label).
    private var copyButtonWidth: Float {
        let widest = ["Copy Command", "Copy JSON", "Copy TOML", "Copy URL", "Copied!"]
            .map { UI.calcTextSize($0).x }
            .max() ?? 90
        return max(112, ceil(widest + 28))
    }

    /// Height of a code well: monospace text block + frame padding, plus room for a
    /// horizontal scrollbar when a line is wider than the well (e.g. long dev build paths).
    private func wellHeight(for snippet: MCPAgentSnippet, innerWidth: Float) -> Float {
        let mono = AppFonts.monospace ?? AppFonts.geneva
        let textSize = UI.calcTextSize(snippet.text, font: mono)
        let framePadY = max(3, (UI.frameHeight - UI.fontSize) * 0.5)
        let framePadX: Float = 8
        let needsHScroll = textSize.x + framePadX * 2 > innerWidth
        return ceil(textSize.y + framePadY * 2 + 4 + (needsHScroll ? scrollbarReserve : 0))
    }

    /// Estimated rendered height of one agent's tab body, used to size the shared tab pane
    /// to the tallest agent so switching tabs never resizes the window.
    private func estimatedBodyHeight(for item: MCPAgentInstructions, innerWidth: Float) -> Float {
        let spacingY = UI.itemSpacing.y
        let geneva = AppFonts.geneva
        var h: Float = 0
        // Summary paragraph + Spacing()
        h += UI.calcTextSize(item.summary, font: geneva, wrapWidth: innerWidth).y + spacingY
        h += spacingY
        // Config file row + Spacing()
        if item.configFilePath != nil {
            h += UI.calcTextSize("Ag", font: geneva).y + spacingY
            h += spacingY
        }
        // Each snippet: title/copy row, code well, Spacing()
        for snippet in item.snippets {
            h += UI.frameHeight + spacingY
            h += wellHeight(for: snippet, innerWidth: innerWidth) + spacingY
            h += spacingY
        }
        if let note = item.note {
            h += UI.calcTextSize(note, font: geneva, wrapWidth: innerWidth).y + spacingY
        }
        return h
    }
}
