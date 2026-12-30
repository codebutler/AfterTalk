// QuickLookDialog.swift
// AfterTalkGUI
//
// Sleek, preview-only Mac OS 9 Platinum floating Quick Look panel shared across
// FileBrowserScreen (AFP volumes) and DiskImageBrowserScreen (HFS disk images).
//
// Design:
// - Borderless floating panel (ImGuiWindowFlags_NoTitleBar) with a crisp 1px Classic Mac
//   Platinum border and native window drop shadow.
// - Single compact 28pt draggable header line: Platinum close box, compact Prev/Next
//   steppers, single-line filename + quiet metadata, and 1-2 contextual right actions.
// - Everything below the single header line is pure preview content:
//   * QuickDraw PICT v1/v2 & standard raster images
//   * SimpleText / TeachText ('TEXT' + 'styl') & plain text
//   * Classic Mac Audio ('sfil' System 7 Sound & standalone 'snd ') waveform card
//   * Archives & Disk Images (.sit, .hqx, .bin, .zip, .dsk, .img, .iso, .toast, .hda)
//   * Folders & Unknown/Binary Files (clean Classic Mac fallback icon card)
//   * Pluggable custom preview providers (QuickLookCustomPreview / QuickLookProviderRegistry)

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import ClassicMacArchives
import Utilities

/// Icon provider closure or cache used to render crisp 32x32 Classic Mac icons in Quick Look cards.
@MainActor
enum QuickLookIconSource {
    case browserCache(IconTextureCache)
    case resolver((AFPFileInfo, Float) -> (textureID: ImTextureID, tint: ImVec4))
}

/// Host callbacks wiring `QuickLookDialog` actions back to `BrowserSession` or `DiskImageSession`.
@MainActor
struct QuickLookHostActions {
    let onFocused: () -> Void
    let onStepSelection: (Int) -> Void
    let onLoadFullFile: (AFPFileInfo) -> Void
    let onOpenItem: (AFPFileInfo) -> Void
    let onOpenDiskImageVolume: (HFSVolume, String) -> Void
    let onArchivePrimaryAction: (AFPFileInfo, ClassicMacArchiveFormat) -> Void
    let onViewResources: ((AFPFileInfo) -> Void)?
    let onDownloadOrExtract: ((AFPFileInfo) -> Void)?
    let downloadButtonTitle: String
    let onGetInfo: ((AFPFileInfo) -> Void)?
    let canExtractArchive: Bool
    let archivePrimaryActionLabel: (ClassicMacArchiveFormat) -> String
}

/// Compact contextual button descriptor placed on the right side of the single Quick Look header line.
@MainActor
private struct QuickLookHeaderAction {
    let id: String
    let title: String
    let width: Float
    let isDefault: Bool
    let handler: () -> Void
}

/// Sleek, borderless Mac OS 9 Platinum floating Quick Look preview panel.
@MainActor
struct QuickLookDialog: Screen {
    let controller: QuickLookController
    let windowID: String
    let ownerWindowID: String
    let position: QuickLookPosition?
    let iconSource: QuickLookIconSource
    let actions: QuickLookHostActions

    private static let headerHeight: Float = 28
    private static let closeBoxSize: Float = 13
    private static let closeBoxX: Float = 7
    private static let stepperX: Float = 28
    private static let stepperSegWidth: Float = 19
    private static let stepperHeight: Float = 19
    private static let stepperTotalWidth: Float = stepperSegWidth * 2 - 1 // 37pt sharing 1px center divider
    private static let headerButtonHeight: Float = 19
    private static let infoLabels = [
        "Size:", "Forks:", "Type / Creator:", "Where:", "Modified:"
    ]

    @UIBuilder var body: Void {
        if controller.isOpen {
            let _ = { controller.soundPlayer.updatePlaybackState() }()
            let title = controller.fileName.isEmpty ? "Quick Look" : "\(controller.fileName) — Quick Look"
            let rawDisplayW = UI.io.pointee.DisplaySize.x
            let vpWidth = rawDisplayW > 0 ? rawDisplayW : 1440
            let viewerPos = PlatformBridge.initialWindowPosition(for: .textViewer, viewportWidth: vpWidth)
            let headerActions = buildHeaderActions()
            let showSteppers = (position?.count ?? 0) > 1
            let leftExclude: Float = showSteppers
                ? (Self.stepperX + Self.stepperTotalWidth + 4)
                : (Self.closeBoxX + Self.closeBoxSize + 4)
            let rightExclude: Float = headerActions.isEmpty
                ? 8
                : (8 + headerActions.reduce(Float(0)) { $0 + $1.width } + Float(max(0, headerActions.count - 1)) * 5 + 5)

            let panelFlags = ImGuiWindowFlags(
                ImGuiWindowFlags_NoTitleBar.rawValue |
                ImGuiWindowFlags_NoCollapse.rawValue |
                ImGuiWindowFlags_NoScrollbar.rawValue |
                ImGuiWindowFlags_NoScrollWithMouse.rawValue
            )
            let fitKey = contentFitKey()
            let preferredSize = preferredWindowSize(
                leftExclude: leftExclude,
                rightExclude: rightExclude
            )
            let shouldAutoFit = (fitKey != controller.lastAppliedFitKey)
            if shouldAutoFit {
                let _ = { controller.lastAppliedFitKey = fitKey }()
            }

            Window("\(title)\(windowID)",
                   open: controller.$isOpen,
                   size: preferredSize,
                   sizeCondition: shouldAutoFit ? .always : .firstUseEver,
                   position: viewerPos,
                   positionCondition: .firstUseEver,
                   minSize: ImVec2(360, 160),
                   maxSize: ImVec2(1400, 1000),
                   flags: panelFlags) { [self] in
                OnWindowFocused { [self] in
                    actions.onFocused()
                }

                renderKeyboardShortcuts()
                renderCompactHeaderStrip(
                    actions: headerActions,
                    showSteppers: showSteppers,
                    leftExclude: leftExclude,
                    rightExclude: rightExclude
                )
                renderPreviewBody()
                renderCrispOuterBorder()
            }
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowBorderSize.rawValue), Float(1.0))
            .dragStrip(height: Self.headerHeight, leftExclude: leftExclude, rightExclude: rightExclude)

            if !controller.isOpen {
                let _ = { controller.close() }()
            }
        } else if controller.soundPlayer.isPlaying {
            let _ = { controller.close() }()
        }
    }

    // MARK: - Content-Aware Window Sizing

    /// Stable key identifying the active content payload so the window auto-fits once
    /// per loaded item/mode without fighting user resizing on subsequent frames.
    private func contentFitKey() -> String {
        let itemPart = controller.currentItem.map { "\($0.nodeID)" } ?? controller.fileName
        switch controller.content {
        case .loading(let name):
            return "loading:\(name)"
        case .image(let img):
            return "image:\(itemPart):\(img.width)x\(img.height)"
        case .styledText(let doc):
            return "styled:\(itemPart):\(doc.rawData.count):\(controller.showStyledText)"
        case .plainText(let doc):
            return "text:\(itemPart):\(doc.rawData.count)"
        case .sound(let snd):
            return "sound:\(itemPart):\(snd.entries.count)"
        case .archive(let arc):
            return "archive:\(itemPart):\(arc.summary.topLevelEntries.count)"
        case .hyperCard(let hc):
            return "hypercard:\(itemPart):\(hc.cardWidth)x\(hc.cardHeight)"
        case .fallbackInfo(let info):
            return "fallback:\(itemPart):\(info.item.isDirectory):\(info.wherePath.count):\(info.note?.count ?? 0)"
        case .custom(let custom):
            return "custom:\(itemPart):\(custom.headerSubtitle)"
        }
    }

    /// Computes a snug, clamped window size that fits the current Quick Look payload
    /// without leaving an empty vertical abyss around short files or info cards.
    private func preferredWindowSize(leftExclude: Float, rightExclude: Float) -> ImVec2 {
        let headerH = Self.headerHeight
        let nameFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let metaFont = AppFonts.geneva
        let displayName = controller.fileName.isEmpty ? "Quick Look" : controller.fileName
        let metaText = compactHeaderMeta
        let nameW = UI.calcTextSize(displayName, font: nameFont).x
        let metaW = metaText.isEmpty ? 0 : (8 + UI.calcTextSize(metaText, font: metaFont).x)
        // Ensure the compact Platinum titlebar header fits comfortably without clipping buttons
        let minHeaderW = ceil(leftExclude + rightExclude + nameW + metaW + 52)

        switch controller.content {
        case .loading:
            return ImVec2(max(420, min(560, minHeaderW)), 140)

        case .fallbackInfo(let info):
            let item = info.item
            let labelFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
            let valueFont = AppFonts.genevaList ?? AppFonts.geneva
            let widestLabel = Self.infoLabels.map { UI.calcTextSize($0, font: labelFont).x }.max() ?? 90
            let leftPad: Float = 28
            let valueX = leftPad + widestLabel + 10

            var values: [String] = []
            if item.isDirectory {
                let countStr = item.offspringCount == 1 ? "1 item" : "\(item.offspringCount) items"
                values.append(countStr)
            } else {
                let totalBytes = item.dataForkLength + item.resourceForkLength
                values.append("\(Formatters.formatSize(totalBytes)) (\(Formatters.formatNumber(totalBytes)) bytes)")
                values.append("Data \(Formatters.formatSize(item.dataForkLength)), Resource \(Formatters.formatSize(item.resourceForkLength))")
                values.append("'XXXX' / 'XXXX'")
            }
            if !info.wherePath.isEmpty { values.append(info.wherePath) }
            if let modified = item.modificationDate { values.append(Formatters.formatDate(modified)) }

            let widestValue = values.map { UI.calcTextSize($0, font: valueFont).x }.max() ?? 200
            let contentW = ceil(valueX + widestValue + leftPad + 12)
            let targetW = max(420, min(580, max(minHeaderW, contentW)))

            let availValueW = max(140, targetW - valueX - leftPad)
            let rowLineH = max(17, UI.calcTextSize("Ag", font: valueFont).y + 4)
            var rowsH: Float = 0
            for val in values {
                let wrappedH = UI.calcTextSize(val, font: valueFont, wrapWidth: availValueW).y
                rowsH += max(rowLineH, wrappedH + 4)
            }
            var noteH: Float = 0
            if let note = info.note, !note.isEmpty {
                noteH = 8 + UI.calcTextSize(note, font: AppFonts.geneva, wrapWidth: availValueW).y
            }
            // Top pad (22) + 32px icon header (34) + rule & gaps (22) + rows + note + bottom pad (24)
            let bodyH = ceil(22 + 34 + 22 + rowsH + noteH + 24)
            return ImVec2(targetW, max(172, min(380, headerH + bodyH + 2)))

        case .plainText(let doc):
            return preferredTextWindowSize(doc: doc, isStyled: false, minHeaderW: minHeaderW)

        case .styledText(let doc):
            return preferredTextWindowSize(doc: doc, isStyled: true, minHeaderW: minHeaderW)

        case .sound(let snd):
            let targetW = max(480, min(580, minHeaderW))
            let extraTrackH: Float = snd.entries.count > 1 ? 30 : 0
            let bodyH: Float = 16 + 38 + 14 + 120 + 10 + 22 + extraTrackH + 16
            return ImVec2(targetW, headerH + bodyH)

        case .image(let img):
            let targetW = max(420, min(680, max(minHeaderW, Float(img.width) + 28)))
            let targetH = max(220, min(540, headerH + Float(img.height) + 28))
            return ImVec2(targetW, targetH)

        case .archive(let arc):
            let count = arc.summary.topLevelEntries.count
            if count == 0 {
                return ImVec2(max(460, min(580, minHeaderW)), 176)
            }
            let targetW = max(520, min(620, minHeaderW))
            let tableH = 26 + Float(count) * 21 + 10
            return ImVec2(targetW, max(200, min(456, headerH + tableH)))

        case .hyperCard(let hc):
            let targetW = max(600, min(720, max(minHeaderW, Float(hc.cardWidth) + 56)))
            let targetH = max(456, min(580, headerH + Float(hc.cardHeight) + 96))
            return ImVec2(targetW, targetH)

        case .custom:
            return ImVec2(max(600, minHeaderW), 456)
        }
    }

    private func preferredTextWindowSize(
        doc: QuickLookTextPreview,
        isStyled: Bool,
        minHeaderW: Float
    ) -> ImVec2 {
        let headerH = Self.headerHeight
        let padX: Float = 32
        let padY: Float = 28
        if doc.text.isEmpty {
            return ImVec2(max(400, min(520, minHeaderW)), 160)
        }
        let font = (isStyled && doc.styledDocument != nil && controller.showStyledText)
            ? AppFonts.geneva
            : (AppFonts.monospace ?? AppFonts.geneva)
        // Measure natural longest line width (sampled over first 120 lines to stay O(1) on large files)
        let lines = doc.text.split(separator: "\n", omittingEmptySubsequences: false)
        var maxLineW: Float = 0
        for line in lines.prefix(120) {
            let w = UI.calcTextSize(String(line), font: font).x
            if w > maxLineW { maxLineW = w }
        }
        let targetW = max(420, min(640, max(minHeaderW, ceil(maxLineW + padX + 20))))
        let wrapW = max(200, targetW - padX - 18)
        let sampleText: String = lines.count > 120
            ? lines.prefix(120).joined(separator: "\n")
            : doc.text
        let textH = UI.calcTextSize(sampleText, font: font, wrapWidth: wrapW).y
        let truncH: Float = doc.isTruncated ? 26 : 0
        let targetH = max(168, min(500, ceil(headerH + padY + textH + truncH + 10)))
        return ImVec2(targetW, targetH)
    }

    // MARK: - Keyboard Shortcuts

    @UIBuilder private func renderKeyboardShortcuts() -> Void {
        KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
            closeAndRefocusOwner()
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Space.rawValue), suppressWhenControlFocused: true) { [self] in
            guard !controller.didToggleThisFrame else { return }
            controller.didToggleThisFrame = true
            closeAndRefocusOwner()
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_LeftArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            actions.onStepSelection(-1)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            actions.onStepSelection(-1)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_RightArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            actions.onStepSelection(1)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            actions.onStepSelection(1)
        }
    }

    private func closeAndRefocusOwner() {
        controller.close()
        SetWindowFocus.now(ownerWindowID)
    }

    // MARK: - Single Compact Header Line (28pt)

    private func buildHeaderActions() -> [QuickLookHeaderAction] {
        var result: [QuickLookHeaderAction] = []
        switch controller.content {
        case .loading, .custom:
            break

        case .image(let img):
            let toggleLabel = controller.imageFitToWindow ? "100%" : "Fit"
            result.append(QuickLookHeaderAction(
                id: "##ql_fit",
                title: toggleLabel,
                width: 44,
                isDefault: false,
                handler: { [controller] in
                    controller.imageFitToWindow.toggle()
                }
            ))
            if !img.rgba.isEmpty {
                result.append(QuickLookHeaderAction(
                    id: "##ql_export_png",
                    title: "Export PNG",
                    width: 82,
                    isDefault: false,
                    handler: { [controller] in
                        let stem = (controller.fileName as NSString).deletingPathExtension
                        let defaultName = "\(stem.isEmpty ? "picture" : stem).png"
                        PlatformBridge.chooseSaveURLAsync(title: "Export Image as PNG", defaultName: defaultName) { url in
                            if let url {
                                controller.exportImagePNG(to: url)
                            }
                        }
                    }
                ))
            }

        case .styledText(let doc):
            if doc.styledDocument != nil {
                result.append(QuickLookHeaderAction(
                    id: "##ql_styled",
                    title: controller.showStyledText ? "Plain" : "Styled",
                    width: 52,
                    isDefault: false,
                    handler: { [controller] in
                        controller.showStyledText.toggle()
                    }
                ))
            }
            if !doc.text.isEmpty {
                let textCopy = doc.text
                result.append(QuickLookHeaderAction(
                    id: "##ql_copy",
                    title: "Copy",
                    width: 48,
                    isDefault: false,
                    handler: { PlatformBridge.copyToClipboard(textCopy) }
                ))
            }

        case .plainText(let doc):
            if doc.isTruncated, let item = controller.currentItem {
                result.append(QuickLookHeaderAction(
                    id: "##ql_load_all",
                    title: "Load All",
                    width: 64,
                    isDefault: false,
                    handler: { [actions] in actions.onLoadFullFile(item) }
                ))
            }
            if !doc.text.isEmpty {
                let textCopy = doc.text
                result.append(QuickLookHeaderAction(
                    id: "##ql_copy",
                    title: "Copy",
                    width: 48,
                    isDefault: false,
                    handler: { PlatformBridge.copyToClipboard(textCopy) }
                ))
            }

        case .sound(let snd):
            if !snd.entries.isEmpty {
                let idx = max(0, min(snd.entries.count - 1, Int(controller.selectedSoundIndex)))
                let entry = snd.entries[idx]
                let isPlaying = controller.soundPlayer.isPlaying
                result.append(QuickLookHeaderAction(
                    id: "##ql_play",
                    title: isPlaying ? "Stop" : "Play",
                    width: 50,
                    isDefault: !isPlaying,
                    handler: { [controller] in
                        if controller.soundPlayer.isPlaying {
                            controller.soundPlayer.stop()
                        } else {
                            controller.soundPlayer.play(entry.decoded)
                        }
                    }
                ))
                result.append(QuickLookHeaderAction(
                    id: "##ql_export_wav",
                    title: "Export WAV",
                    width: 82,
                    isDefault: false,
                    handler: {
                        let stem = (entry.name as NSString).deletingPathExtension
                        let base = stem.isEmpty ? "sound_\(entry.id)" : stem
                        PlatformBridge.exportFile(
                            title: "Export Sound as WAV",
                            defaultName: "\(base).wav",
                            data: entry.decoded.wavData()
                        )
                    }
                ))
            }

        case .archive(let arc):
            if let item = controller.currentItem {
                if arc.summary.canOpenInBrowser {
                    result.append(QuickLookHeaderAction(
                        id: "##ql_open_browser",
                        title: "Open in Browser",
                        width: 112,
                        isDefault: true,
                        handler: { [actions] in
                            if let vol = arc.parsedVolume {
                                actions.onOpenDiskImageVolume(vol, item.name)
                            } else {
                                actions.onArchivePrimaryAction(item, .diskImage)
                            }
                        }
                    ))
                } else if actions.canExtractArchive {
                    let shortLabel: String = switch arc.summary.format {
                    case .diskImage: "Open"
                    case .stuffIt: "Extract..."
                    case .macZip: "Unpack..."
                    case .macBinary, .binHex: "Decode..."
                    }
                    result.append(QuickLookHeaderAction(
                        id: "##ql_archive_act",
                        title: shortLabel,
                        width: 74,
                        isDefault: true,
                        handler: { [actions] in
                            actions.onArchivePrimaryAction(item, arc.summary.format)
                        }
                    ))
                } else if let onDownload = actions.onDownloadOrExtract {
                    result.append(QuickLookHeaderAction(
                        id: "##ql_download",
                        title: actions.downloadButtonTitle,
                        width: 84,
                        isDefault: false,
                        handler: { onDownload(item) }
                    ))
                }
            }

        case .hyperCard(let hc):
            result.append(QuickLookHeaderAction(
                id: "##ql_hc_export_png",
                title: "Export PNG",
                width: 82,
                isDefault: false,
                handler: { [controller] in
                    let stem = (controller.fileName as NSString).deletingPathExtension
                    let base = stem.isEmpty ? "card" : stem
                    let defaultName = "\(base)_card_\(hc.cardIndex + 1).png"
                    PlatformBridge.chooseSaveURLAsync(title: "Export HyperCard Card as PNG", defaultName: defaultName) { url in
                        if let url {
                            controller.exportHyperCardCardPNG(to: url)
                        }
                    }
                }
            ))
            if !hc.scripts.isEmpty {
                let stackTitle = controller.fileName.isEmpty ? "Stack" : controller.fileName
                let scriptsText = hc.stack.exportAllScriptsText(stackName: stackTitle)
                result.append(QuickLookHeaderAction(
                    id: "##ql_hc_export_txt",
                    title: "Export .txt",
                    width: 78,
                    isDefault: false,
                    handler: {
                        let stem = (stackTitle as NSString).deletingPathExtension
                        let base = stem.isEmpty ? "hypertalk" : stem
                        PlatformBridge.exportFile(
                            title: "Export HyperTalk Scripts",
                            defaultName: "\(base)_scripts.txt",
                            data: Data(scriptsText.utf8)
                        )
                    }
                ))
            }

        case .fallbackInfo(let info):
            let item = info.item
            if item.isDirectory {
                result.append(QuickLookHeaderAction(
                    id: "##ql_open",
                    title: "Open",
                    width: 54,
                    isDefault: true,
                    handler: { [actions] in actions.onOpenItem(item) }
                ))
            } else if item.resourceForkLength > 0, let onViewResources = actions.onViewResources {
                result.append(QuickLookHeaderAction(
                    id: "##ql_resources",
                    title: "Resources",
                    width: 76,
                    isDefault: true,
                    handler: { onViewResources(item) }
                ))
            } else {
                result.append(QuickLookHeaderAction(
                    id: "##ql_open",
                    title: "Open",
                    width: 54,
                    isDefault: false,
                    handler: { [actions] in actions.onOpenItem(item) }
                ))
            }
            if let onGetInfo = actions.onGetInfo {
                result.append(QuickLookHeaderAction(
                    id: "##ql_getinfo",
                    title: "Get Info",
                    width: 66,
                    isDefault: false,
                    handler: { onGetInfo(item) }
                ))
            } else if let onDownload = actions.onDownloadOrExtract {
                result.append(QuickLookHeaderAction(
                    id: "##ql_download",
                    title: actions.downloadButtonTitle,
                    width: 80,
                    isDefault: false,
                    handler: { onDownload(item) }
                ))
            }
        }
        return result
    }

    private var compactHeaderMeta: String {
        var parts: [String] = []
        if let position, position.count > 1 {
            parts.append("\(position.index + 1)/\(position.count)")
        }
        switch controller.content {
        case .loading:
            parts.append("Loading...")
        case .image(let img):
            if img.formatLabel.hasPrefix("MacPaint") {
                parts.append("MacPaint, \(img.width) x \(img.height)")
            } else {
                parts.append("\(img.width) x \(img.height)")
            }
        case .styledText:
            parts.append("SimpleText")
        case .plainText(let doc):
            parts.append(Formatters.formatSize(doc.totalBytes))
        case .sound(let snd):
            if let first = snd.entries.first {
                parts.append(String(format: "%.2f s", first.decoded.duration))
            }
        case .archive(let arc):
            let shortFormat = arc.summary.formatLabel
                .replacingOccurrences(of: "HFS Disk Image (", with: "")
                .replacingOccurrences(of: ")", with: "")
            if arc.summary.itemCount > 0 {
                parts.append("\(shortFormat), \(arc.summary.itemCount) \(arc.summary.itemCount == 1 ? "item" : "items")")
            } else {
                parts.append(shortFormat)
            }
        case .hyperCard(let hc):
            let total = max(1, hc.stack.cards.count)
            parts.append("HyperCard, Card \(hc.cardIndex + 1)/\(total)")
        case .fallbackInfo(let info):
            parts.append(Formatters.kindString(for: info.item))
        case .custom(let custom):
            if !custom.headerSubtitle.isEmpty {
                parts.append(custom.headerSubtitle)
            }
        }
        return parts.joined(separator: ", ")
    }

    @UIBuilder private func renderCompactHeaderStrip(
        actions headerActions: [QuickLookHeaderAction],
        showSteppers: Bool,
        leftExclude: Float,
        rightExclude: Float
    ) -> Void {
        let winPos = UI.windowPos
        let winSize = UI.windowSize
        let h = Self.headerHeight
        let isActive = PlatinumIsWindowActive()
        let barBgCol = PlatinumGetTitleBarBgU32(isActive)
        let isDark = UI.isDarkMode

        // 1. Authentic WDEF 64 horizontal Platinum titlebar stripes across the entire top strip
        let _ = {
            if let dl = ImGui.GetWindowDrawList() {
                PlatinumDrawTitleBarStripes(
                    dl,
                    winPos.x + 1,
                    winPos.y + 1,
                    winPos.x + winSize.x - 1,
                    winPos.y + h,
                    isActive
                )
            }
        }()

        // 2. Left: Exact WDEF 64 Platinum Close Box (pixel-for-pixel identical to normal windows)
        //    with clean solid bar-background knockout behind the close box.
        let closeX = Self.closeBoxX
        let closeY = floorf((h - Self.closeBoxSize) * 0.5)
        SetCursorPos(ImVec2(closeX, closeY))
        let _ = {
            if let dl = ImGui.GetWindowDrawList() {
                dl.pointee.AddRectFilled(
                    ImVec2(winPos.x + max(2, closeX - 3), winPos.y + 3),
                    ImVec2(winPos.x + closeX + Self.closeBoxSize + 4, winPos.y + h - 3),
                    barBgCol, 0, 0
                )
            }
            let clicked = ImGui.InvisibleButton("##ql_close", ImVec2(Self.closeBoxSize, Self.closeBoxSize))
            let hovered = ImGui.IsItemHovered(0)
            let active = ImGui.IsItemActive()
            if let dl = ImGui.GetWindowDrawList() {
                PlatinumDrawCloseBox(
                    dl,
                    winPos.x + closeX,
                    winPos.y + closeY,
                    Self.closeBoxSize,
                    active && hovered
                )
            }
            if clicked {
                closeAndRefocusOwner()
            }
        }()

        // 3. Fused [◀|▶] Classic Mac Platinum segmented bevel group (shared 1px center divider, zero gap)
        if showSteppers {
            let canPrev = position?.canStepPrevious ?? false
            let canNext = position?.canStepNext ?? false
            let segX = Self.stepperX
            let segY = floorf((h - Self.stepperHeight) * 0.5)
            let segW = Self.stepperSegWidth
            let segH = Self.stepperHeight
            let totalW = Self.stepperTotalWidth

            // Interactive hit boxes (zero gap; right half shares the 1px divider) + fused bevel draw
            let _ = {
                if let dl = ImGui.GetWindowDrawList() {
                    dl.pointee.AddRectFilled(
                        ImVec2(winPos.x + segX - 4, winPos.y + 3),
                        ImVec2(winPos.x + segX + totalW + 4, winPos.y + h - 3),
                        barBgCol, 0, 0
                    )
                }

                ImGui.SetCursorPos(ImVec2(segX, segY))
                let prevClicked = ImGui.InvisibleButton("##ql_prev", ImVec2(segW, segH)) && canPrev
                let prevHovered = ImGui.IsItemHovered(0) && canPrev
                let prevPressed = ImGui.IsItemActive() && prevHovered

                ImGui.SetCursorPos(ImVec2(segX + segW - 1, segY))
                let nextClicked = ImGui.InvisibleButton("##ql_next", ImVec2(segW, segH)) && canNext
                let nextHovered = ImGui.IsItemHovered(0) && canNext
                let nextPressed = ImGui.IsItemActive() && nextHovered

                if let dl = ImGui.GetWindowDrawList() {
                    Self.drawFusedStepperGroup(
                        dl: dl,
                        x0: winPos.x + segX,
                        y0: winPos.y + segY,
                        segW: segW,
                        segH: segH,
                        canPrev: canPrev,
                        prevHovered: prevHovered,
                        prevPressed: prevPressed,
                        canNext: canNext,
                        nextHovered: nextHovered,
                        nextPressed: nextPressed,
                        isDark: isDark
                    )
                }

                if prevClicked {
                    actions.onStepSelection(-1)
                }
                if nextClicked {
                    actions.onStepSelection(1)
                }
            }()
        }

        // 4. Single-line filename + quiet metadata centered in the open stripe span,
        //    with clean ~6pt Platinum bar-bg knockout on both sides (stripes stay visible around it!)
        let spanMinX = leftExclude + 6
        let spanMaxX = max(spanMinX + 24, winSize.x - rightExclude - 6)
        let spanW = max(16, spanMaxX - spanMinX)

        // Single-viewport / WASI fallback drag handle across the stripe/title span
        if !NativeWindowManager.shared.isEnabled {
            SetCursorPos(ImVec2(spanMinX, 1))
            let _ = {
                _ = ImGui.InvisibleButton("##ql_drag", ImVec2(spanW, h - 2))
                if ImGui.IsItemActive() && ImGui.IsMouseDragging(0, 1.0) {
                    let delta = ImGui.GetIO().pointee.MouseDelta
                    ImGui.SetWindowPos(ImVec2(winPos.x + delta.x, winPos.y + delta.y), 0)
                }
            }()
        }

        let nameFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let metaFont = AppFonts.geneva
        let displayName = controller.fileName.isEmpty ? "Quick Look" : controller.fileName
        let metaText = compactHeaderMeta

        let _ = {
            if let dl = ImGui.GetWindowDrawList() {
                let textCol = ImGui.GetColorU32(ImGuiCol(ImGuiCol_Text.rawValue))
                let disabledCol = ImGui.GetColorU32(ImGuiCol(ImGuiCol_TextDisabled.rawValue))

                var nameW: Float = 0
                var nameH: Float = 13
                var nameFontSize: Float = 0
                if let nf = nameFont {
                    ImGui.PushFont(nf)
                    let sz = ImGui.CalcTextSize(displayName, nil, false, 0)
                    nameW = sz.x
                    nameH = sz.y
                    nameFontSize = ImGui.GetFontSize()
                    ImGui.PopFont()
                } else {
                    let sz = ImGui.CalcTextSize(displayName, nil, false, 0)
                    nameW = sz.x
                    nameH = sz.y
                }

                var metaW: Float = 0
                var metaH: Float = 11
                var metaFontSize: Float = 0
                if !metaText.isEmpty {
                    if let mf = metaFont {
                        ImGui.PushFont(mf)
                        let sz = ImGui.CalcTextSize(metaText, nil, false, 0)
                        metaW = sz.x
                        metaH = sz.y
                        metaFontSize = ImGui.GetFontSize()
                        ImGui.PopFont()
                    } else {
                        let sz = ImGui.CalcTextSize(metaText, nil, false, 0)
                        metaW = sz.x
                        metaH = sz.y
                    }
                }

                let metaGap: Float = 8
                let knockoutPad: Float = 6
                let maxContentW = max(16, spanW - knockoutPad * 2)
                let showMeta = !metaText.isEmpty && (nameW + metaGap + metaW <= maxContentW)
                let totalContentW = min(maxContentW, showMeta ? (nameW + metaGap + metaW) : nameW)
                let blockX = floorf(spanMinX + max(knockoutPad, (spanW - totalContentW) * 0.5))

                // Knock out stripes cleanly behind the filename + metadata pill
                let koMinX = max(spanMinX, blockX - knockoutPad)
                let koMaxX = min(spanMaxX, blockX + totalContentW + knockoutPad)
                dl.pointee.AddRectFilled(
                    ImVec2(winPos.x + koMinX, winPos.y + 3),
                    ImVec2(winPos.x + koMaxX, winPos.y + h - 3),
                    barBgCol, 0, 0
                )

                let clipMin = ImVec2(winPos.x + blockX, winPos.y + 2)
                let clipMax = ImVec2(winPos.x + min(spanMaxX - knockoutPad, blockX + totalContentW + 1), winPos.y + h - 2)
                dl.pointee.PushClipRect(clipMin, clipMax, true)

                let nameY = winPos.y + floorf((h - nameH) * 0.5)
                if let nf = nameFont {
                    dl.pointee.AddText(nf, nameFontSize, ImVec2(winPos.x + blockX, nameY), textCol, displayName, nil, 0, nil)
                } else {
                    dl.pointee.AddText(ImVec2(winPos.x + blockX, nameY), textCol, displayName, nil)
                }

                if showMeta {
                    let metaX = blockX + nameW + metaGap
                    let metaY = winPos.y + floorf((h - metaH) * 0.5)
                    if let mf = metaFont {
                        dl.pointee.AddText(mf, metaFontSize, ImVec2(winPos.x + metaX, metaY), disabledCol, metaText, nil, 0, nil)
                    } else {
                        dl.pointee.AddText(ImVec2(winPos.x + metaX, metaY), disabledCol, metaText, nil)
                    }
                }

                dl.pointee.PopClipRect()
            }
        }()

        // 5. Right: 1-2 compact contextual action buttons with clean stripe knockout behind them
        if !headerActions.isEmpty {
            let btnY = floorf((h - Self.headerButtonHeight) * 0.5)
            let totalW = headerActions.reduce(Float(0)) { $0 + $1.width } + Float(max(0, headerActions.count - 1)) * 5
            let btnsStartX = winSize.x - 8 - totalW

            let _ = {
                if let dl = ImGui.GetWindowDrawList() {
                    dl.pointee.AddRectFilled(
                        ImVec2(winPos.x + btnsStartX - 5, winPos.y + 3),
                        ImVec2(winPos.x + winSize.x - 3, winPos.y + h - 3),
                        barBgCol, 0, 0
                    )
                }
            }()

            var curX = btnsStartX
            let _ = { ImGui.PushStyleVar(ImGuiStyleVar(ImGuiStyleVar_FramePadding.rawValue), ImVec2(6, 1)) }()
            WithFont(AppFonts.charcoalSmall ?? AppFonts.charcoal) {
                ForEachIndex(0..<headerActions.count) { i in
                    let act = headerActions[i]
                    SetCursorPos(ImVec2(curX, btnY))
                    let _ = { curX += act.width + 5 }()
                    Button("\(act.title)\(act.id)", size: ImVec2(act.width, Self.headerButtonHeight)) {
                        act.handler()
                    }
                }
            }
            let _ = { ImGui.PopStyleVar(1) }()
        }
    }

    /// Renders Prev (`◀`) and Next (`▶`) fused into one compact Classic Mac OS 9 Platinum
    /// segmented bevel control with a shared 1px center divider and pixel-drawn triangles.
    private static func drawFusedStepperGroup(
        dl: UnsafeMutablePointer<ImDrawList>,
        x0: Float,
        y0: Float,
        segW: Float,
        segH: Float,
        canPrev: Bool,
        prevHovered: Bool,
        prevPressed: Bool,
        canNext: Bool,
        nextHovered: Bool,
        nextPressed: Bool,
        isDark: Bool
    ) {
        let bx0 = floorf(x0)
        let by0 = floorf(y0)
        let midX = bx0 + segW - 1
        let bx1 = bx0 + segW * 2 - 1
        let by1 = by0 + segH

        let borderCol: ImU32 = isDark ? IM_COL32(0x08, 0x08, 0x0A, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF)
        let enabledArrowCol: ImU32 = isDark ? IM_COL32(0xEC, 0xEC, 0xF2, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF)
        let disabledArrowCol: ImU32 = isDark ? IM_COL32(0x66, 0x66, 0x70, 0xFF) : IM_COL32(0x88, 0x88, 0x88, 0xFF)

        func drawHalf(minX: Float, maxX: Float, enabled: Bool, hovered: Bool, pressed: Bool, pointLeft: Bool) {
            let fillCol: ImU32
            let hiCol: ImU32
            let shCol: ImU32
            if pressed {
                fillCol = isDark ? IM_COL32(0x20, 0x20, 0x26, 0xFF) : IM_COL32(0xB4, 0xB4, 0xB4, 0xFF)
                hiCol   = isDark ? IM_COL32(0x14, 0x14, 0x18, 0xFF) : IM_COL32(0x77, 0x77, 0x77, 0xFF)
                shCol   = isDark ? IM_COL32(0x3C, 0x3C, 0x46, 0xFF) : IM_COL32(0xE8, 0xE8, 0xE8, 0xFF)
            } else if hovered {
                fillCol = isDark ? IM_COL32(0x46, 0x46, 0x52, 0xFF) : IM_COL32(0xE8, 0xE8, 0xE8, 0xFF)
                hiCol   = isDark ? IM_COL32(0x5E, 0x5E, 0x6B, 0xFF) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
                shCol   = isDark ? IM_COL32(0x1D, 0x1D, 0x22, 0xFF) : IM_COL32(0x88, 0x88, 0x88, 0xFF)
            } else {
                fillCol = isDark ? IM_COL32(0x3A, 0x3A, 0x43, 0xFF) : IM_COL32(0xDD, 0xDD, 0xDD, 0xFF)
                hiCol   = isDark ? IM_COL32(0x52, 0x52, 0x5E, 0xFF) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
                shCol   = isDark ? IM_COL32(0x1B, 0x1B, 0x20, 0xFF) : IM_COL32(0x99, 0x99, 0x99, 0xFF)
            }

            dl.pointee.AddRectFilled(ImVec2(minX, by0 + 1), ImVec2(maxX, by1 - 1), fillCol, 0, 0)
            // Top & left 1px inner bevel
            dl.pointee.AddRectFilled(ImVec2(minX, by0 + 1), ImVec2(maxX, by0 + 2), hiCol, 0, 0)
            dl.pointee.AddRectFilled(ImVec2(minX, by0 + 1), ImVec2(minX + 1, by1 - 1), hiCol, 0, 0)
            // Bottom & right 1px inner bevel
            dl.pointee.AddRectFilled(ImVec2(minX, by1 - 2), ImVec2(maxX, by1 - 1), shCol, 0, 0)
            dl.pointee.AddRectFilled(ImVec2(maxX - 1, by0 + 1), ImVec2(maxX, by1 - 1), shCol, 0, 0)

            // Crisp 4x7 pixel-drawn Classic Mac triangle centered inside the segment
            let cx = floorf((minX + maxX) * 0.5) + (pressed ? 1 : 0)
            let cy = floorf((by0 + by1) * 0.5) + (pressed ? 1 : 0)
            let arrowCol = enabled ? enabledArrowCol : disabledArrowCol
            for colIdx in 0..<4 {
                let halfH = Float(colIdx)
                let px = pointLeft ? (cx - 2 + Float(colIdx)) : (cx + 1 - Float(colIdx))
                dl.pointee.AddRectFilled(
                    ImVec2(px, cy - halfH),
                    ImVec2(px + 1, cy + halfH + 1),
                    arrowCol, 0, 0
                )
            }
        }

        drawHalf(minX: bx0 + 1, maxX: midX, enabled: canPrev, hovered: prevHovered, pressed: prevPressed, pointLeft: true)
        drawHalf(minX: midX + 1, maxX: bx1 - 1, enabled: canNext, hovered: nextHovered, pressed: nextPressed, pointLeft: false)

        // Crisp 1px outer border & shared 1px center divider
        dl.pointee.AddRect(ImVec2(bx0, by0), ImVec2(bx1, by1), borderCol, 0, 0, 1.0)
        dl.pointee.AddRectFilled(ImVec2(midX, by0 + 1), ImVec2(midX + 1, by1 - 1), borderCol, 0, 0)
    }

    // MARK: - Pure Preview Body

    @UIBuilder private func renderPreviewBody() -> Void {
        let winSize = UI.windowSize
        let bodyW = max(80, winSize.x - 2)
        let bodyH = max(60, winSize.y - Self.headerHeight - 1)
        SetCursorPos(ImVec2(1, Self.headerHeight))

        switch controller.content {
        case .loading(let name):
            renderLoadingView(fileName: name, width: bodyW, height: bodyH)
        case .image(let img):
            renderImageView(img, width: bodyW, height: bodyH)
        case .styledText(let doc):
            renderTextView(doc, isStyled: true, width: bodyW, height: bodyH)
        case .plainText(let doc):
            renderTextView(doc, isStyled: false, width: bodyW, height: bodyH)
        case .sound(let snd):
            renderSoundView(snd, width: bodyW, height: bodyH)
        case .archive(let arc):
            renderArchiveView(arc, width: bodyW, height: bodyH)
        case .hyperCard(let hc):
            HyperCardQuickLookView(controller: controller, preview: hc, width: bodyW, height: bodyH)
        case .fallbackInfo(let info):
            renderFallbackInfoCard(info, width: bodyW, height: bodyH)
        case .custom(let custom):
            Child("##ql_custom_pane", size: ImVec2(bodyW, bodyH), childFlags: 0) {
                custom.renderBody()
            }
        }
    }

    @UIBuilder private func renderCrispOuterBorder() -> Void {
        let winPos = UI.windowPos
        let winSize = UI.windowSize
        let _ = {
            if let dl = ImGui.GetWindowDrawList() {
                let borderCol = ImGui.GetColorU32(ImGuiCol(ImGuiCol_Border.rawValue))
                dl.pointee.AddRect(
                    winPos,
                    ImVec2(winPos.x + winSize.x, winPos.y + winSize.y),
                    borderCol, 0, 0, 1.0
                )
            }
        }()
    }

    // MARK: - Loading View

    @UIBuilder private func renderLoadingView(fileName: String, width: Float, height: Float) -> Void {
        Child("##ql_loading_pane", size: ImVec2(width, height), childFlags: 0) {
            let blockH: Float = 44
            let topY = max(20, floorf((height - blockH) * 0.45))
            SetCursorPos(ImVec2(24, topY))
            Caption("Loading \(fileName.isEmpty ? "preview" : fileName)...")
            SetCursorPosX(24)
            ProgressBar(fraction: -1.0, size: ImVec2(max(120, width - 48), 0))
        }
    }

    // MARK: - Image & QuickDraw PICT Preview (Pure Edge-to-Edge Artwork)

    @UIBuilder private func renderImageView(_ img: QuickLookImagePreview, width: Float, height: Float) -> Void {
        let scrollFlags: ImGuiWindowFlags = controller.imageFitToWindow
            ? 0
            : ImGuiWindowFlags(ImGuiWindowFlags_HorizontalScrollbar.rawValue)

        Child("##ql_image_pane", size: ImVec2(width, height), childFlags: 0, windowFlags: scrollFlags) { [self] in
            ContentRegion { avail in
                let imgW = max(1, Float(img.width))
                let imgH = max(1, Float(img.height))
                let scale: Float
                if controller.imageFitToWindow {
                    let maxW = max(32, avail.x - 24)
                    let maxH = max(32, avail.y - 24)
                    scale = min(1.0, min(maxW / imgW, maxH / imgH))
                } else {
                    scale = 1.0
                }
                let drawW = floorf(imgW * scale)
                let drawH = floorf(imgH * scale)
                let padX = max(12, floorf((avail.x - drawW) * 0.5))
                let padY = max(12, floorf((avail.y - drawH) * 0.5))
                SetCursorPos(ImVec2(padX, padY))
                if img.formatLabel.hasPrefix("MacPaint") {
                    let tex = img.textureID
                    Canvas(width: drawW + 2, height: drawH + 2) { dl, rect in
                        let innerMin = ImVec2(rect.minX + 1, rect.minY + 1)
                        let innerMax = ImVec2(innerMin.x + drawW, innerMin.y + drawH)
                        dl.pointee.AddRectFilled(innerMin, innerMax, 0xFFFFFFFF, 0, 0)
                        if tex != ImTextureID_Invalid {
                            dl.pointee.AddImage(
                                ImTextureRef(tex),
                                innerMin,
                                innerMax,
                                ImVec2(0, 0),
                                ImVec2(1, 1),
                                0xFFFFFFFF
                            )
                        }
                        dl.pointee.AddRect(
                            ImVec2(rect.minX, rect.minY),
                            ImVec2(rect.maxX, rect.maxY),
                            0xFF000000,
                            0, 0, 1.0
                        )
                    }
                } else {
                    Image(textureID: img.textureID, size: ImVec2(drawW, drawH))
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    // MARK: - SimpleText Styled & Plain Text Preview (Pure Document Canvas)

    @UIBuilder private func renderTextView(
        _ doc: QuickLookTextPreview,
        isStyled: Bool,
        width: Float,
        height: Float
    ) -> Void {
        Child("##ql_text_pane", size: ImVec2(width, height),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_AlwaysUseWindowPadding.rawValue)) { [self] in
            if isStyled, let styled = doc.styledDocument, controller.showStyledText {
                ContentRegion { avail in
                    StyledTextView(document: styled, availableWidth: avail.x)
                }
            } else if doc.text.isEmpty {
                Caption("Empty file.")
            } else {
                MonospaceScope {
                    TextWrapped(doc.text)
                }
            }
            if doc.isTruncated {
                Spacing()
                Caption("Showing first \(Formatters.formatSize(Int64(doc.rawData.count))) of \(Formatters.formatSize(doc.totalBytes)).")
            }
        }
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(16, 14))
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    // MARK: - Classic Mac Audio ('sfil' / 'snd ') Preview (Clean Waveform Card)

    @UIBuilder private func renderSoundView(_ preview: QuickLookSoundPreview, width: Float, height: Float) -> Void {
        Child("##ql_sound_pane", size: ImVec2(width, height), childFlags: 0) { [self] in
            let count = preview.entries.count
            let clampedIdx = max(0, min(count - 1, Int(controller.selectedSoundIndex)))
            if count > 0 {
                let entry = preview.entries[clampedIdx]
                let sound = entry.decoded
                let player = controller.soundPlayer
                let waveH: Float = min(148, max(92, height * 0.44))
                let extraTrackH: Float = count > 1 ? 30 : 0
                let contentH: Float = 38 + 14 + waveH + 10 + 18 + extraTrackH
                let topY = max(16, floorf((height - contentH) * 0.48))

                // Centered 32x32 Classic Mac icon + crisp title & format spec
                SetCursorPos(ImVec2(20, topY))
                if let item = controller.currentItem {
                    renderItemIcon(item, size: 32)
                    SameLine(spacing: 12)
                }
                Group {
                    Text(controller.fileName)
                    let channelLabel = sound.channels == 1 ? "Mono" : (sound.channels == 2 ? "Stereo" : "\(sound.channels) ch")
                    let rateLabel = "\(Formatters.formatNumber(Int64(sound.sampleRate.rounded()))) Hz"
                    let durationLabel = String(format: "%.2f s", sound.duration)
                    GenevaScope {
                        Caption("\(sound.encoding), \(rateLabel), \(channelLabel), \(durationLabel)")
                    }
                }

                if count > 1 {
                    SetCursorPosX(20)
                    Dummy(size: ImVec2(0, 6))
                    SetCursorPosX(20)
                    let prevIdx = controller.selectedSoundIndex
                    let labels = preview.entries.map { "#\($0.id) \($0.name)" }
                    Combo("##ql_snd_track", currentItem: controller.$selectedSoundIndex, items: labels)
                        .itemWidth(220)
                    let _ = {
                        if controller.selectedSoundIndex != prevIdx {
                            controller.soundPlayer.stop()
                        }
                    }()
                }

                Dummy(size: ImVec2(0, 12))
                SetCursorPosX(20)
                SoundWaveformView(
                    peaks: entry.peaks,
                    width: max(200, width - 40),
                    height: waveH,
                    isPlaying: player.isPlaying,
                    progress: player.progress
                )

                Dummy(size: ImVec2(0, 8))
                SetCursorPosX(20)
                if player.isPlaying {
                    GenevaScope {
                        Caption(String(format: "Playing %.2f / %.2f s", player.currentTime, sound.duration))
                    }
                } else if !player.statusMessage.isEmpty {
                    GenevaScope {
                        TextWrapped(player.statusMessage)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                    }
                } else {
                    GenevaScope {
                        Caption("Format \(sound.format) (\(sound.headerKind.rawValue)), \(Formatters.formatNumber(Int64(sound.frameCount))) frames")
                    }
                }
            } else {
                SetCursorPos(ImVec2(20, 20))
                Caption("No playable 'snd ' resources found.")
            }
        }
    }

    // MARK: - Archive & Disk Image Preview (Pure Edge-to-Edge Contents List)

    @UIBuilder private func renderArchiveView(_ arc: QuickLookArchivePreview, width: Float, height: Float) -> Void {
        let summary = arc.summary
        if summary.topLevelEntries.isEmpty {
            Child("##ql_archive_empty", size: ImVec2(width, height), childFlags: 0) { [self] in
                let topY = max(24, floorf((height - 72) * 0.45))
                SetCursorPos(ImVec2(24, topY))
                if let item = controller.currentItem {
                    renderItemIcon(item, size: 32)
                    SameLine(spacing: 12)
                }
                Group {
                    Text(summary.formatLabel)
                    GenevaScope {
                        if let detail = summary.detailSubtitle, !detail.isEmpty {
                            Caption(detail)
                        } else if summary.isPartialMetadataOnly {
                            Caption("Large file (\(Formatters.formatSize(arc.totalBytes))) — click Open in Browser to inspect.")
                        } else {
                            Caption("No top-level entries to preview.")
                        }
                    }
                }
            }
        } else {
            let tableFlags = ImGuiTableFlags(
                ImGuiTableFlags_BordersInnerV.rawValue |
                ImGuiTableFlags_PadOuterX.rawValue |
                ImGuiTableFlags_RowBg.rawValue |
                ImGuiTableFlags_ScrollY.rawValue |
                ImGuiTableFlags_SizingStretchProp.rawValue
            )
            ListFontScope {
                Table("##ql_archive_entries", columns: 3, flags: tableFlags, outerSize: ImVec2(width, height)) {
                    TableSetupColumn("Name", flags: 0, initWidthOrWeight: 0.56)
                    TableSetupColumn("Size", flags: 0, initWidthOrWeight: 0.22)
                    TableSetupColumn("Kind", flags: 0, initWidthOrWeight: 0.22)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<summary.topLevelEntries.count) { i in
                        let entry = summary.topLevelEntries[i]
                        TableNextRow()
                        TableNextColumn()
                        Text(entry.isDirectory ? "\(entry.name)/" : entry.name)
                        TableNextColumn()
                        let sizeStr = entry.isDirectory ? "—" : Formatters.formatSize(entry.sizeBytes)
                        let colW = UI.contentRegionAvail.x
                        let sizeW = UI.calcTextSize(sizeStr).x
                        if colW > sizeW + 4 {
                            SetCursorPosX(UI.cursorPos.x + colW - sizeW - 4)
                        }
                        Text(sizeStr)
                        TableNextColumn()
                        Text(entry.kindLabel)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }
        }
    }

    // MARK: - Folders & Unknown/Binary Fallback Icon Card

    @UIBuilder private func renderFallbackInfoCard(_ info: QuickLookFallbackInfo, width: Float, height: Float) -> Void {
        Child("##ql_fallback_pane", size: ImVec2(width, height), childFlags: 0) { [self] in
            let item = info.item
            let labelFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
            let valueFont = AppFonts.genevaList ?? AppFonts.geneva
            let widestLabel = Self.infoLabels.map { UI.calcTextSize($0, font: labelFont).x }.max() ?? 90
            let leftPad: Float = 28
            let labelRightX = leftPad + widestLabel
            let valueX = labelRightX + 10
            let cardH: Float = item.isDirectory ? 136 : 186
            let topY: Float = max(18, floorf((height - cardH) * 0.44))

            SetCursorPos(ImVec2(leftPad, topY))
            renderItemIcon(item, size: 32)
            SameLine(spacing: 12)
            Group {
                Text(item.name)
                GenevaScope {
                    Caption(Formatters.kindString(for: item))
                }
            }

            Dummy(size: ImVec2(0, 10))
            let ruleY = UI.cursorScreenPos.y
            let _ = {
                if let dl = ImGui.GetWindowDrawList() {
                    let wp = UI.windowPos
                    dl.pointee.AddLine(
                        ImVec2(wp.x + leftPad, ruleY),
                        ImVec2(wp.x + width - leftPad, ruleY),
                        UI.platinumHairlineRuleU32, 1.0
                    )
                }
            }()
            Dummy(size: ImVec2(0, 10))

            if item.isDirectory {
                let countStr = item.offspringCount == 1 ? "1 item" : "\(item.offspringCount) items"
                infoRow("Size:", countStr,
                        labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            } else {
                let totalBytes = item.dataForkLength + item.resourceForkLength
                infoRow("Size:", "\(Formatters.formatSize(totalBytes)) (\(Formatters.formatNumber(totalBytes)) bytes)",
                        labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
                infoRow("Forks:", "Data \(Formatters.formatSize(item.dataForkLength)), Resource \(Formatters.formatSize(item.resourceForkLength))",
                        labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)

                let tcStr: String = {
                    guard let fi = item.finderInfo,
                          fi.fileType.value != 0 || fi.creator.value != 0 else {
                        return "—"
                    }
                    let t = fi.fileType.value != 0 ? "'\(fi.fileType.stringValue)'" : "—"
                    let c = fi.creator.value != 0 ? "'\(fi.creator.stringValue)'" : "—"
                    return "\(t) / \(c)"
                }()
                infoRow("Type / Creator:", tcStr,
                        labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            }

            if !info.wherePath.isEmpty {
                infoRow("Where:", info.wherePath,
                        labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            }

            if let modified = item.modificationDate {
                infoRow("Modified:", Formatters.formatDate(modified),
                        labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            }

            if let note = info.note, !note.isEmpty {
                Dummy(size: ImVec2(0, 6))
                SetCursorPosX(valueX)
                GenevaScope {
                    TextWrapped(note)
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                }
            }
        }
    }

    // MARK: - Helpers

    @UIBuilder private func renderItemIcon(_ item: AFPFileInfo, size: Float) -> Void {
        switch iconSource {
        case .browserCache(let cache):
            Icon(for: item, size: size, cache: cache)
        case .resolver(let fn):
            let resolved = fn(item, size)
            Image(textureID: resolved.textureID, size: ImVec2(size, size), tintColor: resolved.tint)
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
        SetCursorPosX(max(12, labelRightX - w))
        WithFont(labelFont) {
            Text(label)
        }
        SameLine(offsetFromStartX: valueX)
        WithFont(valueFont) {
            TextWrapped(value)
        }
    }
}
