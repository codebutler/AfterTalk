// HyperCardQuickLookView.swift
// AfterTalkGUI
//
// Interactive Classic Mac OS 9 Platinum previewer for HyperCard 1.x / 2.x ('STAK') stacks
// rendered inside `QuickLookDialog` (shared across File Browser and Disk Image Browser).
//
// Features:
// - Authentic Platinum CDEF 8 `PlatinumTabView` ("Card" | "Scripts" | "Stack Info")
// - Card-by-card navigation (`Prev` / `Next` + `Card X of Y` + card title)
// - Composite 1-bit WOBA background + card bitmap with toggleable field/button overlays
// - Read-only 2-pane HyperTalk script inspector (Stack, Backgrounds, Cards, Buttons, Fields)
// - 1-click Copy Script, Export Card PNG, and Export All Scripts (.txt) via `PlatformBridge`

import Foundation
import CImGui
import SwiftImGui
import Utilities

/// Interactive Platinum preview body for a parsed ``HyperCardStack`` inside `QuickLookDialog`.
@MainActor
struct HyperCardQuickLookView: UIComponent {
    let controller: QuickLookController
    let preview: QuickLookHyperCardPreview
    let width: Float
    let height: Float

    private static let infoLabels = [
        "Format:", "Created By:", "Modified By:", "Card Size:",
        "Contents:", "User Level:", "Protection:", "Blocks:",
    ]

    func render() {
        renderBody()
    }

    @UIBuilder private func renderBody() -> Void {
        let scriptCount = preview.scripts.count
        let scriptsTabTitle = scriptCount > 0 ? "Scripts (\(scriptCount))" : "Scripts"

        Child("##ql_hc_root", size: ImVec2(width, height), childFlags: 0,
              windowFlags: ImGuiWindowFlags(
                  ImGuiWindowFlags_NoScrollbar.rawValue |
                  ImGuiWindowFlags_NoScrollWithMouse.rawValue
              )) { [self] in
            SetCursorPos(ImVec2(8, 8))
            PlatinumTabView(
                "##ql_hc_tabs",
                tabs: ["Card", scriptsTabTitle, "Stack Info"],
                selection: controller.$hyperCardTabIndex,
                width: max(120, width - 16),
                height: max(120, height - 16)
            ) { [self] in
                switch controller.hyperCardTabIndex {
                case 0:
                    renderCardTab()
                case 1:
                    renderScriptsTab()
                default:
                    renderStackInfoTab()
                }
            }
        }
    }

    // MARK: - Tab 0: Interactive Card View

    @UIBuilder private func renderCardTab() -> Void {
        let stack = preview.stack
        let totalCards = stack.cards.count
        let clampedIdx = totalCards > 0 ? max(0, min(totalCards - 1, preview.cardIndex)) : 0
        let activeCard = totalCards > 0 ? stack.cards[clampedIdx] : nil
        let activeBkgnd = activeCard.flatMap { stack.background(for: $0) }

        // Compact Platinum card navigation strip (zero layout shift)
        let canPrev = totalCards > 1 && clampedIdx > 0
        let canNext = totalCards > 1 && clampedIdx + 1 < totalCards

        BeginDisabled(!canPrev) { [self] in
            Button("Prev##hc_prev", size: ImVec2(54, 0)) { [self] in
                controller.stepHyperCardCard(delta: -1)
            }
        }
        SameLine(spacing: 4)
        BeginDisabled(!canNext) { [self] in
            Button("Next##hc_next", size: ImVec2(54, 0)) { [self] in
                controller.stepHyperCardCard(delta: 1)
            }
        }
        SameLine(spacing: 10)

        let cardLabel: String = {
            guard totalCards > 0 else { return "No cards" }
            let base = "Card \(clampedIdx + 1) of \(totalCards)"
            if let name = activeCard?.name, !name.isEmpty {
                return "\(base) — \(name)"
            }
            return base
        }()
        Text(cardLabel).alignTextToFramePadding()

        // Right-aligned compact view controls: Overlays checkbox + Fit / 1:1 toggle
        let rightControlsW: Float = 144
        let availW = UI.contentRegionAvail.x
        if availW > rightControlsW + 8 {
            SameLine(offsetFromStartX: UI.cursorPos.x + availW - rightControlsW)
        } else {
            SameLine(spacing: 10)
        }
        Checkbox("Overlays##hc_ov", value: controller.$hyperCardShowPartOverlays)
        SameLine(spacing: 6)
        let zoomLabel = controller.imageFitToWindow ? "1:1##hc_zoom" : "Fit##hc_zoom"
        Button(zoomLabel, size: ImVec2(44, 0)) { [self] in
            controller.imageFitToWindow.toggle()
        }

        Spacing()

        // Card viewport (1-bit artwork + crisp Retina field & button overlays)
        ContentRegion { [self] avail in
            let viewW = max(80, avail.x)
            let viewH = max(80, avail.y)
            let scrollFlags: ImGuiWindowFlags = controller.imageFitToWindow
                ? 0
                : ImGuiWindowFlags(ImGuiWindowFlags_HorizontalScrollbar.rawValue)

            Child("##hc_card_viewport",
                  size: ImVec2(viewW, viewH),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
                  windowFlags: scrollFlags) { [self] in
                ContentRegion { [self] inner in
                    let cardW = max(1, Float(preview.cardWidth))
                    let cardH = max(1, Float(preview.cardHeight))
                    let scale: Float = if controller.imageFitToWindow {
                        min(1.0, min(max(32, inner.x - 16) / cardW, max(32, inner.y - 16) / cardH))
                    } else {
                        1.0
                    }
                    let drawW = floorf(cardW * scale)
                    let drawH = floorf(cardH * scale)
                    let padX = max(8, floorf((inner.x - (drawW + 2)) * 0.5))
                    let padY = max(8, floorf((inner.y - (drawH + 2)) * 0.5))
                    SetCursorPos(ImVec2(padX, padY))

                    let showOverlays = controller.hyperCardShowPartOverlays
                    let texID = preview.cardTextureID
                    let bkgndParts = activeBkgnd?.parts.filter(\.isVisible) ?? []
                    let cardParts = activeCard?.parts.filter(\.isVisible) ?? []
                    let cardSnapshot = activeCard
                    let bkgndSnapshot = activeBkgnd

                    Canvas(width: drawW + 2, height: drawH + 2) { dl, rect in
                        let cardMin = ImVec2(rect.minX + 1, rect.minY + 1)
                        let cardMax = ImVec2(cardMin.x + drawW, cardMin.y + drawH)

                        // Authentic Classic Mac crisp white card paper
                        dl.pointee.AddRectFilled(cardMin, cardMax, 0xFFFFFFFF, 0, 0)

                        // Composited 1-bit WOBA background + card artwork layer
                        if texID != ImTextureID_Invalid {
                            dl.pointee.AddImage(
                                ImTextureRef(texID),
                                cardMin,
                                cardMax,
                                ImVec2(0, 0),
                                ImVec2(1, 1),
                                0xFFFFFFFF
                            )
                        }

                        // Crisp Retina field & button overlays in authentic 1-bit HyperCard style
                        if showOverlays, let card = cardSnapshot {
                            dl.pointee.PushClipRect(cardMin, cardMax, true)
                            for part in bkgndParts {
                                let text = stack.resolvedText(for: part, on: card, background: bkgndSnapshot)
                                Self.drawPartOverlay(
                                    dl: dl,
                                    part: part,
                                    text: text,
                                    origin: cardMin,
                                    scale: scale
                                )
                            }
                            for part in cardParts {
                                let text = stack.resolvedText(for: part, on: card, background: bkgndSnapshot)
                                Self.drawPartOverlay(
                                    dl: dl,
                                    part: part,
                                    text: text,
                                    origin: cardMin,
                                    scale: scale
                                )
                            }
                            dl.pointee.PopClipRect()
                        }

                        // Crisp 1px Classic Macintosh card border
                        dl.pointee.AddRect(
                            ImVec2(rect.minX, rect.minY),
                            ImVec2(rect.maxX, rect.maxY),
                            0xFF000000,
                            0, 0, 1.0
                        )
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumWindowBgColor)
        }
    }

    // MARK: - Tab 1: Read-Only HyperTalk Script Inspector

    @UIBuilder private func renderScriptsTab() -> Void {
        let scripts = preview.scripts
        if scripts.isEmpty {
            Spacing()
            Caption("This stack contains no HyperTalk scripts.")
        } else {
            ContentRegion { [self] avail in
                let listW: Float = min(216, max(165, avail.x * 0.37))
                let codeW = max(140, avail.x - listW - 8)
                let paneH = max(100, avail.y)

                // Left pane: standard Classic Mac Platinum single-column Table of scripted objects
                let scriptTableFlags = PlatinumForm.tableFlags & ~Int32(ImGuiTableFlags_Resizable.rawValue)
                let selIdx = max(0, min(scripts.count - 1, Int(controller.hyperCardSelectedScriptIndex)))
                ListFontScope { [self] in
                    Table(
                        "##hc_script_table",
                        columns: 1,
                        flags: scriptTableFlags,
                        outerSize: ImVec2(listW, paneH)
                    ) { [self] in
                        TableSetupColumn(
                            "Script",
                            flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue),
                            initWidthOrWeight: 1.0
                        )
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<scripts.count) { i in
                            let entry = scripts[i]
                            let isSelected = (i == selIdx)
                            let rowTextCol = UI.platinumRowTextColor(selected: isSelected)
                            let label: String = if entry.ownerKind == "Stack" {
                                "Stack Script (\(entry.lineCount)L)"
                            } else if !entry.ownerName.isEmpty {
                                "\(entry.ownerKind): \(entry.ownerName)"
                            } else {
                                "\(entry.ownerKind) #\(entry.ownerID)"
                            }

                            TableNextRow()
                            if isSelected {
                                TableSetBgColor(
                                    target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                    color: UI.platinumRowHighlightU32()
                                )
                            }

                            TableNextColumn()
                            Selectable(
                                "##hc_script_row_\(i)",
                                selected: .constant(isSelected),
                                flags: ImGuiSelectableFlags(
                                    ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                    ImGuiSelectableFlags_AllowOverlap.rawValue
                                )
                            ) { [self] in
                                controller.hyperCardSelectedScriptIndex = Int32(i)
                            }
                            .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))
                            SameLine(spacing: 0)
                            Text(label)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }

                SameLine(spacing: 8)

                let selected = scripts[selIdx]

                // Right pane: header + Copy button + syntax-highlighted read-only HyperTalk source well
                Group {
                    let cardSuffix = selected.cardIndex.map { ", Card \($0 + 1)" } ?? ""
                    Text("\(selected.displayTitle)\(cardSuffix)").alignTextToFramePadding()
                    let copyBtnW: Float = 58
                    SameLine(offsetFromStartX: max(120, codeW - copyBtnW))
                    let scriptCopy = selected.script
                    Button("Copy##hc_copy_script", size: ImVec2(copyBtnW, 0)) {
                        PlatformBridge.copyToClipboard(scriptCopy)
                    }

                    let codeH = max(60, paneH - 28)
                    let isDark = UI.isDarkMode
                    MonospaceScope {
                        HighlightedTextView(
                            "##hc_script_code_\(selIdx)",
                            text: selected.script,
                            size: ImVec2(codeW, codeH)
                        ) { source in
                            Self.highlightHyperTalk(source, darkMode: isDark)
                        }
                        .contextMenu {
                            MenuItem("Copy Script") {
                                PlatformBridge.copyToClipboard(scriptCopy)
                            }
                        }
                        .styleColor(ImGuiCol(ImGuiCol_FrameBg.rawValue), UI.platinumDocumentBgColor)
                        .styleColor(ImGuiCol(ImGuiCol_FrameBgHovered.rawValue), UI.platinumDocumentBgColor)
                        .styleColor(ImGuiCol(ImGuiCol_FrameBgActive.rawValue), UI.platinumDocumentBgColor)
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: Stack Metadata Summary (Classic Get Info Form Layout)

    @UIBuilder private func renderStackInfoTab() -> Void {
        let stack = preview.stack
        let labelFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let valueFont = AppFonts.genevaList ?? AppFonts.geneva
        let widestLabel = Self.infoLabels.map { UI.calcTextSize($0, font: labelFont).x }.max() ?? 88
        let labelRightX = 14 + widestLabel
        let valueX = labelRightX + 10

        Child("##hc_info_pane", size: ImVec2(0, 0), childFlags: 0) { [self] in
            Spacing()
            let fmtLabel = stack.isHyperCard2
                ? "HyperCard 2.x (format v\(stack.formatVersion))"
                : "HyperCard 1.x (format v\(stack.formatVersion))"
            infoRow("Format:", fmtLabel, labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            infoRow("Created By:", "HyperCard \(stack.createdByVersion)", labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            infoRow("Modified By:", "HyperCard \(stack.modifiedByVersion)", labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            infoRow("Card Size:", "\(stack.cardWidth) x \(stack.cardHeight) pixels", labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)

            let cardWord = stack.cards.count == 1 ? "card" : "cards"
            let bgWord = stack.backgrounds.count == 1 ? "background" : "backgrounds"
            let bmWord = stack.bitmaps.count == 1 ? "bitmap" : "bitmaps"
            let scWord = preview.scripts.count == 1 ? "script" : "scripts"
            infoRow(
                "Contents:",
                "\(stack.cards.count) \(cardWord), \(stack.backgrounds.count) \(bgWord), \(stack.bitmaps.count) \(bmWord), \(preview.scripts.count) \(scWord)",
                labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont
            )
            infoRow("User Level:", stack.userLevelLabel, labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)

            var flagNames: [String] = []
            if stack.isPasswordProtected { flagNames.append("Password Protected") }
            if stack.cantModify { flagNames.append("Can't Modify") }
            if stack.cantDelete { flagNames.append("Can't Delete") }
            if stack.privateAccess { flagNames.append("Private Access") }
            if stack.cantAbort { flagNames.append("Can't Abort") }
            if stack.cantPeek { flagNames.append("Can't Peek") }
            let protText = flagNames.isEmpty ? "None" : flagNames.joined(separator: ", ")
            infoRow("Protection:", protText, labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)

            let blocksSummary = stack.blockCounts
                .sorted { $0.key < $1.key }
                .map { "\($0.key): \($0.value)" }
                .joined(separator: ", ")
            infoRow("Blocks:", blocksSummary, labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
        }
    }

    @UIBuilder private func infoRow(
        _ label: String,
        _ value: String,
        labelRightX: Float,
        valueX: Float,
        labelFont: UnsafeMutablePointer<ImFont>?,
        valueFont: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        let w = UI.calcTextSize(label, font: labelFont).x
        SetCursorPosX(max(8, labelRightX - w))
        WithFont(labelFont) {
            Text(label)
        }
        SameLine(offsetFromStartX: valueX)
        WithFont(valueFont) {
            TextWrapped(value)
        }
    }

    // MARK: - HyperTalk Syntax Color Mapping (Light & Dark Platinum)

    /// Maps pure-Swift `HyperTalkSyntaxHighlighter` tokens to Light and Dark Platinum
    /// Classic Mac Script Editor colors for `HighlightedTextView`.
    private static func highlightHyperTalk(_ source: String, darkMode: Bool) -> [CodeEditorSpan] {
        HyperTalkSyntaxHighlighter.tokenize(source).map { tok in
            CodeEditorSpan(
                utf8Range: tok.utf8Range,
                color: hyperTalkColor(for: tok.kind, darkMode: darkMode),
                isBold: tok.isBold
            )
        }
    }

    private static func hyperTalkColor(for kind: HyperTalkTokenKind, darkMode: Bool) -> ImU32 {
        if darkMode {
            switch kind {
            case .keyword:        return CodeEditorSpan.packColor(r: 0x7A, g: 0xA8, b: 0xFF) // Crisp periwinkle blue
            case .handlerName:    return CodeEditorSpan.packColor(r: 0xD2, g: 0x9B, b: 0xFF) // Soft lavender
            case .builtin:        return CodeEditorSpan.packColor(r: 0x56, g: 0xD4, b: 0xE8) // Bright sky cyan
            case .string:         return CodeEditorSpan.packColor(r: 0xFF, g: 0x85, b: 0x7A) // Warm coral red
            case .number:         return CodeEditorSpan.packColor(r: 0x7D, g: 0xE2, b: 0xB8) // Mint emerald
            case .comment:        return CodeEditorSpan.packColor(r: 0x8E, g: 0x96, b: 0xA4) // Soft cool gray
            case .operatorSymbol: return CodeEditorSpan.packColor(r: 0xA6, g: 0xAA, b: 0xBB) // Cool silver
            case .plain:          return CodeEditorSpan.packColor(r: 0xEC, g: 0xEC, b: 0xF2) // Crisp off-white
            }
        } else {
            switch kind {
            case .keyword:        return CodeEditorSpan.packColor(r: 0x00, g: 0x00, b: 0xA8) // Classic Script Editor navy
            case .handlerName:    return CodeEditorSpan.packColor(r: 0x6B, g: 0x3F, b: 0xA0) // Deep plum
            case .builtin:        return CodeEditorSpan.packColor(r: 0x00, g: 0x5A, b: 0x8D) // Royal blue-teal
            case .string:         return CodeEditorSpan.packColor(r: 0xA3, g: 0x15, b: 0x15) // Deep crimson
            case .number:         return CodeEditorSpan.packColor(r: 0x09, g: 0x69, b: 0x5B) // Deep emerald teal
            case .comment:        return CodeEditorSpan.packColor(r: 0x5C, g: 0x66, b: 0x70) // Muted slate gray
            case .operatorSymbol: return CodeEditorSpan.packColor(r: 0x4A, g: 0x4A, b: 0x52) // Crisp slate
            case .plain:          return CodeEditorSpan.packColor(r: 0x00, g: 0x00, b: 0x00) // Black
            }
        }
    }

    // MARK: - Classic 1-Bit HyperCard Part Overlay Renderer

    private static func drawPartOverlay(
        dl: UnsafeMutablePointer<ImDrawList>,
        part: HyperCardPart,
        text: String,
        origin: ImVec2,
        scale: Float
    ) {
        let r = part.rect
        guard !r.isEmpty else { return }
        let x0 = floorf(origin.x + Float(r.left) * scale)
        let y0 = floorf(origin.y + Float(r.top) * scale)
        let x1 = floorf(origin.x + Float(r.right) * scale)
        let y1 = floorf(origin.y + Float(r.bottom) * scale)
        guard x1 > x0 && y1 > y0 else { return }

        let black: ImU32 = 0xFF000000
        let white: ImU32 = 0xFFFFFFFF
        let lightRule: ImU32 = 0xFFAAAAAA
        let isInvertedButton = (part.kind == .button && part.hilite &&
            (part.style == .roundRect || part.style == .standard || part.style == .defaultButton
             || part.style == .rectangle || part.style == .shadow))
        let fillCol: ImU32 = isInvertedButton ? black : white
        let inkCol: ImU32 = isInvertedButton ? white : black

        switch part.style {
        case .transparent:
            break
        case .opaque:
            dl.pointee.AddRectFilled(ImVec2(x0, y0), ImVec2(x1, y1), fillCol, 0, 0)
        case .rectangle:
            dl.pointee.AddRectFilled(ImVec2(x0, y0), ImVec2(x1, y1), fillCol, 0, 0)
            dl.pointee.AddRect(ImVec2(x0, y0), ImVec2(x1, y1), black, 0, 0, 1.0)
        case .shadow:
            let sh = max(2, floorf(3 * scale))
            dl.pointee.AddRectFilled(ImVec2(x0 + sh, y0 + sh), ImVec2(x1 + sh, y1 + sh), black, 0, 0)
            dl.pointee.AddRectFilled(ImVec2(x0, y0), ImVec2(x1, y1), fillCol, 0, 0)
            dl.pointee.AddRect(ImVec2(x0, y0), ImVec2(x1, y1), black, 0, 0, 1.0)
        case .roundRect, .standard, .defaultButton, .popup:
            let radius = max(3, floorf(6 * scale))
            if part.style == .defaultButton {
                dl.pointee.AddRect(
                    ImVec2(x0 - 3, y0 - 3),
                    ImVec2(x1 + 3, y1 + 3),
                    black,
                    radius + 2,
                    0,
                    2.0
                )
            }
            dl.pointee.AddRectFilled(ImVec2(x0, y0), ImVec2(x1, y1), fillCol, radius, 0)
            dl.pointee.AddRect(ImVec2(x0, y0), ImVec2(x1, y1), black, radius, 0, 1.0)
        case .scrolling:
            dl.pointee.AddRectFilled(ImVec2(x0, y0), ImVec2(x1, y1), white, 0, 0)
            dl.pointee.AddRect(ImVec2(x0, y0), ImVec2(x1, y1), black, 0, 0, 1.0)
            let sbW = max(10, floorf(15 * scale))
            if x1 - x0 > sbW + 8 {
                let sbX = x1 - sbW
                dl.pointee.AddLine(ImVec2(sbX, y0), ImVec2(sbX, y1), black, 1.0)
                // Classic top/bottom scrollbar arrow divider boxes
                if y1 - y0 > sbW * 2 + 4 {
                    dl.pointee.AddLine(ImVec2(sbX, y0 + sbW), ImVec2(x1, y0 + sbW), black, 1.0)
                    dl.pointee.AddLine(ImVec2(sbX, y1 - sbW), ImVec2(x1, y1 - sbW), black, 1.0)
                }
            }
        case .checkBox:
            let sz = max(8, floorf(11 * scale))
            let bx = x0 + 2
            let by = floorf((y0 + y1 - sz) * 0.5)
            dl.pointee.AddRectFilled(ImVec2(bx, by), ImVec2(bx + sz, by + sz), white, 0, 0)
            dl.pointee.AddRect(ImVec2(bx, by), ImVec2(bx + sz, by + sz), black, 0, 0, 1.0)
            if part.hilite {
                dl.pointee.AddLine(ImVec2(bx + 2, by + 2), ImVec2(bx + sz - 2, by + sz - 2), black, 1.0)
                dl.pointee.AddLine(ImVec2(bx + sz - 2, by + 2), ImVec2(bx + 2, by + sz - 2), black, 1.0)
            }
        case .radioButton:
            let rad = max(4, floorf(5.5 * scale))
            let cx = x0 + 2 + rad
            let cy = floorf((y0 + y1) * 0.5)
            dl.pointee.AddCircleFilled(ImVec2(cx, cy), rad, white, 16)
            dl.pointee.AddCircle(ImVec2(cx, cy), rad, black, 16, 1.0)
            if part.hilite {
                dl.pointee.AddCircleFilled(ImVec2(cx, cy), max(2, rad * 0.5), black, 12)
            }
        case .oval:
            let rad = min(x1 - x0, y1 - y0) * 0.5
            dl.pointee.AddRect(ImVec2(x0, y0), ImVec2(x1, y1), black, rad, 0, 1.0)
        case .unknown:
            dl.pointee.AddRect(ImVec2(x0, y0), ImVec2(x1, y1), black, 0, 0, 1.0)
        }

        // Draw crisp button title or field text inside the part bounds
        let font: UnsafeMutablePointer<ImFont>? = if part.kind == .button {
            AppFonts.charcoalSmall ?? AppFonts.charcoal
        } else if part.textFontID == 4 {
            AppFonts.monospace ?? AppFonts.geneva
        } else if part.textFontID == 0 {
            AppFonts.charcoalSmall ?? AppFonts.charcoal
        } else {
            AppFonts.genevaList ?? AppFonts.geneva
        }
        let baseFontSize = max(9.0, min(22.0, Float(max(9, part.textSize)) * scale))
        let measuredLineH: Float = if let f = font {
            max(baseFontSize, f.pointee.CalcTextSizeA(baseFontSize, Float.greatestFiniteMagnitude, 0, "Ag", nil, nil).y)
        } else {
            baseFontSize + 2
        }

        // Subtle field baseline lines aligned cleanly below each text line when showLines is enabled
        if part.kind == .field && part.showLines {
            let lineStep = measuredLineH
            let lineRight = part.style == .scrolling ? (x1 - max(10, floorf(15 * scale)) - 2) : (x1 - 3)
            var ly = floorf(y0 + 4 + lineStep)
            while ly < y1 - 2 {
                dl.pointee.AddLine(ImVec2(x0 + 3, ly), ImVec2(lineRight, ly), lightRule, 1.0)
                ly += lineStep
            }
        }

        if part.kind == .button {
            guard part.showName, !part.name.isEmpty else { return }
            let clipMin = ImVec2(x0 + 2, y0 + 1)
            let clipMax = ImVec2(x1 - 2, y1 - 1)
            dl.pointee.PushClipRect(clipMin, clipMax, true)
            let tx: Float
            if part.style == .checkBox || part.style == .radioButton {
                tx = x0 + max(14, floorf(18 * scale))
            } else {
                let measuredW: Float = if let f = font {
                    f.pointee.CalcTextSizeA(baseFontSize, Float.greatestFiniteMagnitude, 0, part.name, nil, nil).x
                } else {
                    UI.calcTextSize(part.name).x
                }
                tx = max(x0 + 4, floorf((x0 + x1 - measuredW) * 0.5))
            }
            let ty = floorf((y0 + y1 - measuredLineH) * 0.5)
            if let f = font {
                dl.pointee.AddText(f, baseFontSize, ImVec2(tx, ty), inkCol, part.name, nil, 0, nil)
            } else {
                dl.pointee.AddText(ImVec2(tx, ty), inkCol, part.name, nil)
            }
            dl.pointee.PopClipRect()
        } else if !text.isEmpty {
            let rightEdge = part.style == .scrolling ? (x1 - max(12, floorf(17 * scale))) : (x1 - 4)
            let wrapW = max(16, rightEdge - (x0 + 5))
            let clipMin = ImVec2(x0 + 3, y0 + 2)
            let clipMax = ImVec2(max(x0 + 4, rightEdge), y1 - 2)
            dl.pointee.PushClipRect(clipMin, clipMax, true)
            if let f = font {
                if part.textAlign == .center || part.textAlign == .right {
                    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                    var curY = y0 + 4
                    for rawLine in lines {
                        let lineStr = String(rawLine)
                        let lw = f.pointee.CalcTextSizeA(baseFontSize, Float.greatestFiniteMagnitude, 0, lineStr, nil, nil).x
                        let lx: Float = if part.textAlign == .center {
                            max(x0 + 4, floorf((x0 + rightEdge - lw) * 0.5))
                        } else {
                            max(x0 + 4, floorf(rightEdge - lw - 2))
                        }
                        dl.pointee.AddText(f, baseFontSize, ImVec2(lx, curY), inkCol, lineStr, nil, 0, nil)
                        curY += measuredLineH
                        if curY >= y1 { break }
                    }
                } else {
                    dl.pointee.AddText(f, baseFontSize, ImVec2(x0 + 5, y0 + 4), inkCol, text, nil, wrapW, nil)
                }
            } else {
                dl.pointee.AddText(ImVec2(x0 + 5, y0 + 4), inkCol, text, nil)
            }
            dl.pointee.PopClipRect()
        }
    }
}
