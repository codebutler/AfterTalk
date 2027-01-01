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

    private let windowWidth: Float = 648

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
            style: .dialog,
            open: openBinding,
            size: ImVec2(windowWidth, 0),
            sizeCondition: .always
        ) { [self] in
            OnWindowFocused { [self] in
                appState._focusedWindow = .mcpAgentInstructions
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                appState.closeMCPAgentInstructions()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
                appState.closeMCPAgentInstructions()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
                appState.closeMCPAgentInstructions()
            }

            let availW = UI.contentRegionAvail.x

            ServiceHeaderBar(
                id: "agent_instructions",
                icon: SystemIconTextures.shared.mcp32,
                title: "Connect an AI Assistant",
                subtitle: "Choose your assistant, then follow the steps to connect it to AfterTalk.",
                width: availW
            )

            MCPAgentInstructionsView(
                appState: appState,
                width: availW
            )

            DialogButtonBar(trailing: [
                DialogButton("Done", minWidth: 80, isDefault: true) { [self] in
                    appState.closeMCPAgentInstructions()
                }
            ])
        }
    }
}

/// Reusable embeddable Platinum tabbed AI assistant setup instructions view.
/// Shared by both the standalone `MCPAgentInstructionsScreen` window and the
/// Setup Assistant's "AI Assistants (MCP)" step.
@MainActor
struct MCPAgentInstructionsView: Screen {
    let appState: AppState
    let width: Float
    var fixedHeight: Float? = nil
    var idPrefix: String = "agent_instructions"
    var sourceOverride: MCPAgentInstructionsSource? = nil
    var commandPathOverride: String? = nil

    private var state: MCPAgentInstructionsState { appState.mcpAgentInstructions }

    /// Platinum CDEF 8 tab header + pane padding (`PlatinumTabView`: 21pt header, 12pt top/bottom padding).
    private let tabChromeHeight: Float = 21 + 12 + 12
    /// Horizontal padding inside the Platinum tab pane (12pt on each side).
    private let tabPanePadX: Float = 12
    /// Platinum CDEF 24 scrollbar thickness reserved when a code line is wider than its well.
    private let scrollbarReserve: Float = 16

    @UIBuilder var body: Void {
        let context = resolvedContext()
        let all = MCPAgentSetupInstructions.allInstructions(context: context)
        let innerW = max(200, width - tabPanePadX * 2)
        let autoHeight = (tabChromeHeight + (all.map { estimatedBodyHeight(for: $0, innerWidth: innerW) }.max() ?? 240)).rounded(.up)
        let tabHeight = fixedHeight ?? autoHeight
        let selected = all.first { $0.agent == state.selectedAgent } ?? all[0]

        let tabBinding = Binding<Int32>(
            get: { state.selectedTab },
            set: { state.selectTab($0) }
        )

        PlatinumTabView(
            "##\(idPrefix)_tabs",
            tabs: MCPAgentKind.allCases.map(\.displayName),
            selection: tabBinding,
            width: width,
            height: tabHeight
        ) { [self] in
            if fixedHeight != nil {
                Child(
                    "##\(idPrefix)_scroll",
                    size: ImVec2(0, 0),
                    windowFlags: ImGuiWindowFlags(ImGuiWindowFlags_NoBackground.rawValue)
                ) { [self] in
                    let scrollInnerW = max(180, UI.contentRegionAvail.x)
                    renderAgentBody(selected, innerWidth: scrollInnerW)
                }
            } else {
                renderAgentBody(selected, innerWidth: innerW)
            }
        }
    }

    private func resolvedContext() -> MCPAgentSetupContext {
        if let sourceOverride {
            let cmd = commandPathOverride ?? state.commandPath
            let httpURL: String?
            switch sourceOverride {
            case .settings:
                let mcp = appState.mcpService
                httpURL = MCPAgentSetupInstructions.localHTTPURL(enabled: mcp.enableLocalHTTP, port: mcp.reachableHTTPPort)
            case .setupWizard:
                let draft = appState.setupWizard.draft
                httpURL = MCPAgentSetupInstructions.localHTTPURL(enabled: draft.mcpEnableLocalHTTP, port: draft.mcpHTTPPort)
            }
            return MCPAgentSetupContext(
                command: cmd, platform: appState.mountUIPlatform, httpURL: httpURL,
                httpToken: httpURL == nil ? "" : appState.mcpService.currentHTTPToken()
            )
        }
        return state.context(appState: appState)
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

        let shown = state.shownSnippet(of: item.snippets.count)
        if item.snippets.count > 1 {
            WithFont(AppFonts.geneva) { [self] in
                SegmentedControl(
                    "##\(idPrefix)_choice",
                    segmentSize: SegmentedControl.textSegmentSize(item.snippets.map(\.choiceTitle)),
                    segments: item.snippets.indices.map { i in
                        .init(.text(item.snippets[i].choiceTitle), isSelected: i == shown) {
                            state.selectSnippet(i)
                        }
                    }
                )
            }
            Spacing()
        }
        if item.snippets.indices.contains(shown) {
            renderSnippet(item.snippets[shown], innerWidth: innerWidth)
        }

        if let note = item.note {
            Caption(note, wrapped: true)
        }
    }

    /// Vertical frame padding for single-line command/URL wells so the monospace text sits
    /// cleanly centered with equal top and bottom interior margins (14px top / 14px bottom @2x).
    private let singleLineWellPadY: Float = 6
    /// Total vertical padding added to single-line command/URL well height so top & bottom
    /// margins around the monospace glyphs are optically identical.
    private let singleLineWellExtraHeight: Float = 14

    /// One labeled read-only monospace code well with a fixed-width Copy button that swaps
    /// its label in place (`"Copy Command"` → `"Copied!"`) without shifting layout.
    /// Single-line command/URL wells place the Copy button cleanly below the input well;
    /// multi-line JSON/TOML config blocks keep it on the label header row.
    @UIBuilder
    private func renderSnippet(_ snippet: MCPAgentSnippet, innerWidth: Float) -> Void {
        let copyW = copyButtonWidth
        let isCopied = state.copiedSnippetID == snippet.id
        let label = isCopied
            ? "Copied!###\(idPrefix)_copy_\(snippet.id)"
            : "\(snippet.copyLabel)###\(idPrefix)_copy_\(snippet.id)"
        let isSingleLine = snippet.lineCount == 1
        let isDark = UI.isDarkMode

        if isSingleLine {
            Caption(snippet.title)

            MonospaceScope { [self] in
                HighlightedTextView(
                    "##\(idPrefix)_snippet_\(snippet.id)",
                    text: snippet.text,
                    size: ImVec2(innerWidth, wellHeight(for: snippet, innerWidth: innerWidth))
                ) { _ in
                    state.highlightedSpans(for: snippet, darkMode: isDark)
                }
                .contextMenu { [self] in
                    MenuItem(snippet.copyLabel) { [self] in
                        state.copy(snippet)
                    }
                }
                .styleVar(ImGuiStyleVar(ImGuiStyleVar_FramePadding.rawValue), ImVec2(6, singleLineWellPadY))
                .styleColor(ImGuiCol(ImGuiCol_FrameBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_FrameBgHovered.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_FrameBgActive.rawValue), UI.platinumDocumentBgColor)
            }

            Spacing()
            Button(label, size: ImVec2(copyW, 0)) { [self] in
                state.copy(snippet)
            }
        } else {
            Caption(snippet.title).alignTextToFramePadding()
            SameLine(offsetFromStartX: max(0, innerWidth - copyW))
            Button(label, size: ImVec2(copyW, 0)) { [self] in
                state.copy(snippet)
            }

            MonospaceScope { [self] in
                HighlightedTextView(
                    "##\(idPrefix)_snippet_\(snippet.id)",
                    text: snippet.text,
                    size: ImVec2(innerWidth, wellHeight(for: snippet, innerWidth: innerWidth))
                ) { _ in
                    state.highlightedSpans(for: snippet, darkMode: isDark)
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
        }
        Spacing()
    }

    // MARK: - Measurement

    /// Fixed Copy button width shared by every snippet (sized for the longest label).
    private var copyButtonWidth: Float {
        let widest = ["Copy Command", "Copy JSON", "Copy TOML", "Copied!"]
            .map { UI.calcTextSize($0).x }
            .max() ?? 90
        return max(112, ceil(widest + 28))
    }

    /// Height of a code well: monospace text block + symmetric frame padding, plus room for a
    /// horizontal scrollbar when a line is wider than the well (e.g. long dev build paths).
    private func wellHeight(for snippet: MCPAgentSnippet, innerWidth: Float) -> Float {
        let mono = AppFonts.monospace ?? AppFonts.geneva
        let textSize = UI.calcTextSize(snippet.text, font: mono)
        let framePadX: Float = 8
        let needsHScroll = textSize.x + framePadX * 2 > innerWidth
        if snippet.lineCount == 1 {
            let lineH = UI.calcTextSize("Ag", font: mono).y
            return ceil(lineH + singleLineWellExtraHeight + (needsHScroll ? scrollbarReserve : 0))
        }
        let framePadY = max(3, (UI.frameHeight - UI.fontSize) * 0.5)
        return ceil(textSize.y + framePadY * 2 + 4 + (needsHScroll ? scrollbarReserve : 0))
    }

    /// Estimated rendered height of one agent's tab body, used to size the shared tab pane
    /// to the tallest agent so switching tabs never resizes the window.
    private func estimatedBodyHeight(for item: MCPAgentInstructions, innerWidth: Float) -> Float {
        let spacingY = UI.itemSpacing.y
        let geneva = AppFonts.geneva
        let genevaLineH = UI.calcTextSize("Ag", font: geneva).y
        var h: Float = 0
        // Summary paragraph + Spacing()
        h += UI.calcTextSize(item.summary, font: geneva, wrapWidth: innerWidth).y + spacingY
        h += spacingY
        // Config file row + Spacing()
        if item.configFilePath != nil {
            h += genevaLineH + spacingY
            h += spacingY
        }
        // One snippet shows at a time: title, code well, Copy button (below for single-line, header row for multi-line), Spacing()
        if item.snippets.count > 1 {
            h += SegmentedControl.textSegmentSize([]).y + spacingY * 2
        }
        h += item.snippets.map { snippet in
            let well = wellHeight(for: snippet, innerWidth: innerWidth) + spacingY * 2
            return snippet.lineCount == 1
                ? genevaLineH + UI.frameHeight + spacingY * 3 + well
                : UI.frameHeight + spacingY + well
        }.max() ?? 0
        if let note = item.note {
            h += UI.calcTextSize(note, font: geneva, wrapWidth: innerWidth).y + spacingY
        }
        return h
    }
}
