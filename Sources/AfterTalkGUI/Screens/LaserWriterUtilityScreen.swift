// LaserWriterUtilityScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum LaserWriter Utility window for inspecting and
// administering AppleTalk PostScript printers over PAP:
// - Printer picker bar (discovered AppleTalk LaserWriters + Refresh + Rename...)
// - Printer Diagnostics group box (Product, PostScript Version, Engine Pages,
//   Memory VM Free/Total, Live PAP Status, Startup Page toggle)
// - CDEF 8 Tab Well:
//   - Installed Fonts: filterable Geneva font list, Download Font... (.pfa / .pfb / LWFN),
//     RAM vs. Printer Disk destination selector
//   - PostScript Console: monospace snippet editor, quick diagnostic presets,
//     Run / Clear controls, and separated %stdout / %stderr output well
// - Classic Platinum Rename Printer modal with 31-byte MacRoman NBP counter & validation
// - Bottom Platinum status placard

import Foundation
import CImGui
import SwiftImGui
import AppleTalkCore
import PAPProtocol
import Utilities

@MainActor
struct LaserWriterUtilityScreen: Screen {
    let appState: AppState

    private var utility: LaserWriterUtilityService { appState.laserWriterUtility }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    private static let renameModalID = "Rename Printer###lw_rename_modal"

    @UIBuilder var body: Void {
        Window("LaserWriter Utility\(AfterTalkWindowID.laserWriterUtility)",
               open: appState.$showLaserWriterUtility,
               size: ImVec2(720, 560),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(620, 470),
               maxSize: ImVec2(1280, 960),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .laserWriterUtility }

            let printers = utility.availablePrinters(from: appState)
            let selectedPrinter = utility.resolveSelectedPrinter(from: printers)

            // 1. Top Printer Picker & Quick Actions bar
            renderPrinterPickerBar(printers: printers, selected: selectedPrinter)

            Spacing()

            // 2. Printer Diagnostics Platinum Group Box
            renderDiagnosticsBox(selected: selectedPrinter)

            Spacing()

            // 3. CDEF 8 Tab Well: Installed Fonts | PostScript Console
            ContentRegion { [self] avail in
                let itemGap = UI.itemSpacing.y
                let statusRowH = ceil(UI.calcTextSize("Ag", font: AppFonts.geneva).y) + 2
                let footerHeight = (itemGap * 4 + 1 + statusRowH).rounded(.up)
                let tabHeight = max(180, avail.y - footerHeight)

                let fontsTabLabel = utility.fonts.isEmpty
                    ? "Installed Fonts"
                    : "Installed Fonts (\(utility.fonts.count))"

                PlatinumTabView(
                    "##lw_utility_tabs",
                    tabs: [fontsTabLabel, "PostScript Console"],
                    selection: utility.$selectedTab,
                    width: avail.x,
                    height: tabHeight
                ) { [self] in
                    if utility.selectedTab == 0 {
                        renderFontsTab(selected: selectedPrinter)
                    } else {
                        renderConsoleTab(selected: selectedPrinter)
                    }
                }
            }

            // 4. Bottom Classic Mac status placard
            Spacing()
            Separator()
            Spacing()
            renderStatusFooter(selected: selectedPrinter)

            // 5. Classic Mac Rename Printer modal
            OpenPopupTrigger(Self.renameModalID, trigger: utility.$triggerRenameModal)
            renderRenameModal(selected: selectedPrinter)
        }
    }

    // MARK: - Top Printer Picker Bar

    @UIBuilder private func renderPrinterPickerBar(
        printers: [LaserWriterTargetPrinter],
        selected: LaserWriterTargetPrinter?
    ) -> Void {
        let icons = SystemIconTextures.shared
        let rowStartY = UI.cursorPos.y
        let rowH = UI.frameHeight
        if icons.laserWriter16 != ImTextureID_Invalid {
            // Anchor the line origin at `rowStartY` before vertically offsetting the 16x16 icon
            // so `SameLine` keeps "Printer:", the Combo, and buttons pinned to `rowStartY`.
            Dummy(size: ImVec2(0, rowH))
            SameLine(spacing: 0)
            let iconOffsetY = max(0, ((rowH - 16) * 0.5).rounded())
            SetCursorPosY(rowStartY + iconOffsetY)
            Image(textureID: icons.laserWriter16, size: ImVec2(16, 16))
            SameLine(spacing: 6)
        }
        Text("Printer:").alignTextToFramePadding()
        SameLine(spacing: 6)

        let renameW: Float = 86
        let refreshW: Float = 84
        let rightButtonsW = renameW + refreshW + 16

        ContentRegion { [self] avail in
            let comboW = max(180, avail.x - rightButtonsW)
            let pickerItems = printers.isEmpty
                ? ["(No PostScript printers discovered)"]
                : printers.map(\.pickerLabel)

            let selectionBinding = Binding<Int32>(
                get: { utility.selectedPrinterIndex },
                set: { newIdx in
                    let i = Int(newIdx)
                    if i >= 0 && i < printers.count {
                        let changed = (utility.selectedPrinterID != printers[i].id)
                        utility.selectedPrinterIndex = newIdx
                        utility.selectedPrinterID = printers[i].id
                        if changed {
                            utility.refreshAll(appState: appState)
                        }
                    }
                }
            )

            BeginDisabled(printers.isEmpty || utility.isBusy) {
                SetNextItemWidth(comboW)
                Combo("##lw_printer_picker", currentItem: selectionBinding, items: pickerItems)
            }

            SameLine(spacing: 8)
            BeginDisabled(selected == nil || utility.isBusy) { [self] in
                Button(utility.isBusy ? "Querying..." : "Refresh", size: ImVec2(refreshW, 0)) { [self] in
                    utility.refreshAll(appState: appState)
                }
                SameLine(spacing: 8)
                Button("Rename...", size: ImVec2(renameW, 0)) { [self] in
                    utility.beginRename(appState: appState)
                }
            }
        }
    }

    // MARK: - Printer Diagnostics Group Box

    @UIBuilder private func renderDiagnosticsBox(selected: LaserWriterTargetPrinter?) -> Void {
        let diag = utility.diagnostics

        ContentRegion { [self] avail in
            let boxW = max(320, avail.x)
            let innerW = boxW - 24
            let col2X = (innerW * 0.51).rounded(.down)
            let labelColW: Float = 106

            PlatinumGroupBox("Printer Diagnostics", width: boxW) { [self] in
                let originX = UI.cursorPos.x

                // Row 1: Product | Memory (VM)
                let row1Y = UI.cursorPos.y
                renderDiagnosticField(
                    label: "Product:",
                    value: diag?.product ?? (selected != nil ? "—" : "No printer selected"),
                    originX: originX,
                    labelWidth: labelColW
                )
                SameLine(spacing: 0)
                SetCursorPos(ImVec2(originX + col2X, row1Y))
                let vmText: String = {
                    if let free = diag?.vmFreeBytes, let total = diag?.vmTotalBytes {
                        return "\(Formatters.formatSize(Int64(free))) free / \(Formatters.formatSize(Int64(total)))"
                    }
                    if let total = diag?.vmTotalBytes {
                        return Formatters.formatSize(Int64(total))
                    }
                    return "—"
                }()
                renderDiagnosticField(
                    label: "Memory (VM):",
                    value: vmText,
                    originX: originX + col2X,
                    labelWidth: labelColW
                )

                // Row 2: PostScript | PAP Status
                let row2Y = UI.cursorPos.y
                renderDiagnosticField(
                    label: "PostScript:",
                    value: diag?.formattedPostScriptVersion ?? "—",
                    originX: originX,
                    labelWidth: labelColW
                )
                SameLine(spacing: 0)
                SetCursorPos(ImVec2(originX + col2X, row2Y))
                let statusStr: String = {
                    if let status = diag?.papStatus, !status.isEmpty {
                        return status
                    }
                    return "—"
                }()
                renderDiagnosticField(
                    label: "PAP Status:",
                    value: statusStr,
                    originX: originX + col2X,
                    labelWidth: labelColW
                )

                // Row 3: Engine Pages | Startup Page toggle
                let row3Y = UI.cursorPos.y
                let pagesText: String = {
                    if let count = diag?.pageCount {
                        return Self.formatPageCount(count)
                    }
                    return "—"
                }()
                renderDiagnosticField(
                    label: "Engine Pages:",
                    value: pagesText,
                    originX: originX,
                    labelWidth: labelColW
                )
                SameLine(spacing: 0)
                SetCursorPos(ImVec2(originX + col2X, row3Y))
                Text("Startup Page:").alignTextToFramePadding()
                SameLine(spacing: 0)
                SetCursorPosX(originX + col2X + labelColW)

                let canToggleStartPage = (selected != nil && !utility.isBusy)
                let startPageBinding = Binding<Bool>(
                    get: { utility.doStartPageToggle },
                    set: { newValue in
                        utility.doStartPageToggle = newValue
                        utility.setStartupPage(enabled: newValue, appState: appState)
                    }
                )
                BeginDisabled(!canToggleStartPage) {
                    GenevaScope {
                        Checkbox("Print on power-up##lw_dostartpage", value: startPageBinding)
                    }
                }
            }
        }
    }

    @UIBuilder private func renderDiagnosticField(
        label: String,
        value: String,
        originX: Float,
        labelWidth: Float
    ) -> Void {
        Text(label).alignTextToFramePadding()
        SameLine(spacing: 0)
        SetCursorPosX(originX + labelWidth)
        GenevaScope {
            Text(value).alignTextToFramePadding()
        }
    }

    // MARK: - Tab 0: Installed Fonts & Font Downloader

    @UIBuilder private func renderFontsTab(selected: LaserWriterTargetPrinter?) -> Void {
        let filtered = utility.filteredFonts
        let icons = SystemIconTextures.shared

        // Top controls bar: Search filter | Destination Combo | Download Font...
        ContentRegion { [self] avail in
            let downloadBtnW: Float = 122
            let destComboW: Float = 112
            let filterLabelW: Float = 44
            let searchW = max(120, avail.x - filterLabelW - destComboW - downloadBtnW - 30)

            Text("Filter:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(searchW)
            InputTextWithHint("##lw_font_filter", hint: "Filter installed fonts...", text: utility.$fontSearchFilter)

            SameLine(spacing: 8)
            SetNextItemWidth(destComboW)
            Combo("##lw_font_dest", currentItem: utility.$fontDestinationIndex, items: ["Printer RAM", "Printer Disk"])

            SameLine(spacing: 8)
            BeginDisabled(selected == nil || utility.isBusy) { [self] in
                Button("Download Font...", size: ImVec2(downloadBtnW, 0)) { [self] in
                    utility.promptAndDownloadFont(appState: appState)
                }
            }
        }

        Spacing()

        // Main scrollable beveled white font well
        ContentRegion { [self] avail in
            let wellH = max(84, avail.y - 2)
            if filtered.isEmpty {
                Child(
                    "##lw_fonts_empty",
                    size: ImVec2(avail.x, wellH),
                    childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                ) { [self] in
                    GenevaScope { [self] in
                        if utility.fonts.isEmpty {
                            TextDisabled("No fonts loaded yet. Click Refresh to query FontDirectory over PAP.")
                            TextDisabled("Supports downloading Type 1 .pfa, .pfb, and Classic Mac LWFN fonts.")
                        } else {
                            TextDisabled("No installed fonts match \"\(utility.fontSearchFilter)\".")
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            } else {
                Child(
                    "##lw_fonts_list",
                    size: ImVec2(avail.x, wellH),
                    childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                ) { [self] in
                    ListFontScope { [self] in
                        SelectableList(count: filtered.count, selection: utility.$selectedFontIndex) { i in
                            let fontName = filtered[i]
                            if icons.document16 != ImTextureID_Invalid {
                                Image(textureID: icons.document16, size: ImVec2(14, 14))
                                SameLine(spacing: 6)
                            }
                            Text(fontName)
                        }
                        .typeAheadLabels { i in filtered[i] }
                        .rowContextMenu { i in
                            if i >= 0 && i < filtered.count {
                                MenuItem("Copy Font Name") {
                                    PlatformBridge.copyToClipboard(filtered[i])
                                }
                            }
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            }
        }
    }

    // MARK: - Tab 1: PostScript Console

    @UIBuilder private func renderConsoleTab(selected: LaserWriterTargetPrinter?) -> Void {
        // Quick preset buttons + Run / Clear
        ContentRegion { [self] avail in
            let runW: Float = 72
            let clearW: Float = 66

            BeginDisabled(utility.isBusy) { [self] in
                Button("Page Count", size: ImVec2(84, 0)) { [self] in
                    utility.consoleInput = "statusdict begin pagecount == end flush"
                }
                SameLine(spacing: 6)
                Button("VM Status", size: ImVec2(78, 0)) { [self] in
                    utility.consoleInput = "vmstatus == == == flush"
                }
                SameLine(spacing: 6)
                Button("Font Count", size: ImVec2(82, 0)) { [self] in
                    utility.consoleInput = "FontDirectory length == flush"
                }
                SameLine(spacing: 6)
                Button("Printer Info", size: ImVec2(84, 0)) { [self] in
                    utility.consoleInput = "statusdict begin product == version == revision == end flush"
                }
            }

            let rightX = max(356, avail.x - runW - clearW - 8)
            SameLine(offsetFromStartX: rightX)
            Button("Clear", size: ImVec2(clearW, 0)) { [self] in
                utility.consoleOutput = ""
                utility.consoleHasError = false
            }
            SameLine(spacing: 8)
            BeginDisabled(selected == nil || utility.isBusy) { [self] in
                Button("Run", size: ImVec2(runW, 0)) { [self] in
                    utility.runConsoleSnippet(appState: appState)
                }
            }
        }

        Spacing()

        // Split Monospace PostScript Input (top) + Printer Output Well (bottom)
        ContentRegion { [self] avail in
            let totalH = max(100, avail.y - 2)
            let inputH = max(56, (totalH * 0.44).rounded(.down))
            let outputH = max(44, totalH - inputH - 8)

            MonospaceScope { [self] in
                InputTextMultiline(
                    "##lw_ps_console_input",
                    text: utility.$consoleInput,
                    bufferSize: 16_384,
                    size: ImVec2(avail.x, inputH)
                )
                .styleColor(ImGuiCol(ImGuiCol_FrameBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_FrameBgHovered.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_FrameBgActive.rawValue), UI.platinumDocumentBgColor)
            }

            Spacing()

            Child(
                "##lw_ps_console_output",
                size: ImVec2(avail.x, outputH),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) { [self] in
                if utility.consoleOutput.isEmpty {
                    GenevaScope {
                        TextDisabled("PostScript %stdout and %%[ Error: ... ]%% output will appear here.")
                    }
                } else {
                    MonospaceScope { [self] in
                        if utility.consoleHasError {
                            Text(utility.consoleOutput)
                                .wrapped()
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                        } else {
                            Text(utility.consoleOutput)
                                .wrapped()
                        }
                    }
                    PopupContextWindow("##lw_ps_output_ctx", allowOverItems: true) { [self] in
                        MenuItem("Copy Output") { [self] in
                            PlatformBridge.copyToClipboard(utility.consoleOutput)
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        }
    }

    // MARK: - Bottom Status Footer

    @UIBuilder private func renderStatusFooter(selected: LaserWriterTargetPrinter?) -> Void {
        let icons = SystemIconTextures.shared
        let hasError = !utility.errorMessage.isEmpty
        if hasError && icons.stop32 != ImTextureID_Invalid {
            Image(textureID: icons.stop32, size: ImVec2(14, 14))
            SameLine(spacing: 6)
        }
        if hasError {
            GenevaScope {
                Text(utility.errorMessage)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }
        } else {
            Caption(utility.statusMessage)
        }

        let rightText: String = {
            if let selected {
                let iface = selected.interface.isEmpty ? "AppleTalk" : NetworkInterfaceDisplay.shortLabel(for: selected.interface)
                return "\(selected.addressString)  ·  \(iface)"
            }
            if !utility.activePrinterAddress.isEmpty {
                return utility.activePrinterAddress
            }
            return "PAP"
        }()

        let rightW = UI.calcTextSize(rightText, font: AppFonts.geneva).x
        let contentStartX = UI.cursorPos.x
        let contentRight = contentStartX + UI.contentRegionAvail.x
        let leftText = hasError ? utility.errorMessage : utility.statusMessage
        let leftW = (hasError ? Float(20) : 0) + UI.calcTextSize(leftText, font: AppFonts.geneva).x
        let rightX = max(contentStartX + leftW + 16, contentRight - rightW)
        SameLine(offsetFromStartX: rightX)
        Caption(rightText)
    }

    // MARK: - Classic Mac Rename Printer Modal

    @UIBuilder private func renderRenameModal(selected: LaserWriterTargetPrinter?) -> Void {
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_AlwaysAutoResize.rawValue |
            ImGuiWindowFlags_NoResize.rawValue
        )
        PopupModal(Self.renameModalID, flags: modalFlags) { [self] in
            let modalW: Float = 380
            let icons = SystemIconTextures.shared
            if icons.laserWriter32 != ImTextureID_Invalid {
                Image(textureID: icons.laserWriter32, size: ImVec2(32, 32))
                SameLine(spacing: 10)
            }
            Group {
                Text("Rename AppleTalk Printer")
                let current = selected?.name ?? "LaserWriter"
                Caption("Sends exitserver + setprintername to \"\(current)\".")
            }

            Spacing()
            Separator()
            Spacing()

            Text("New Name:").alignTextToFramePadding()
            SameLine(spacing: 8)
            SetNextItemWidth(modalW - 96)
            InputText("##lw_rename_input", text: utility.$renameDraft, bufferSize: 128)

            let byteCount = AppleTalkNameCodec.encode(
                utility.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                maxBytes: Int.max
            ).count
            let counterText = "\(byteCount) / \(LaserWriterPostScriptBuilder.maxNBPNameBytes) MacRoman bytes (NBP limit; no : @ = * ≈)"
            GenevaScope {
                if byteCount > LaserWriterPostScriptBuilder.maxNBPNameBytes {
                    Text(counterText)
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                } else {
                    TextDisabled(counterText)
                }
            }

            Spacing()
            Text("Password:").alignTextToFramePadding()
            SameLine(spacing: 12)
            SetNextItemWidth(100)
            InputText("##lw_rename_pw", text: utility.$renamePasswordDraft, bufferSize: 32)
            SameLine(spacing: 8)
            Caption("(default 0)")

            if !utility.renameError.isEmpty {
                Spacing()
                GenevaScope {
                    Text(utility.renameError)
                        .wrapped()
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                }
            }

            Spacing()
            Separator()
            Spacing()

            let canSubmit = !utility.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && byteCount <= LaserWriterPostScriptBuilder.maxNBPNameBytes
            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 80) { [self] in
                        utility.renameError = ""
                        CloseCurrentPopup.now()
                    },
                    DialogButton("Rename", minWidth: 86, enabled: canSubmit, isDefault: canSubmit) { [self] in
                        if utility.submitRename(appState: appState) {
                            CloseCurrentPopup.now()
                        }
                    },
                ],
                spacing: 8
            )
        }
    }

    // MARK: - Formatting Helper

    private static func formatPageCount(_ count: Int) -> String {
        let raw = String(count)
        guard raw.count > 3 else { return raw }
        var chars: [Character] = []
        for (offset, ch) in raw.reversed().enumerated() {
            if offset > 0 && offset % 3 == 0 {
                chars.append(",")
            }
            chars.append(ch)
        }
        return String(chars.reversed())
    }
}
