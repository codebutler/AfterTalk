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
    private static let arrowButtonSize: Float = 18
    private static let headerButtonHeight: Float = 20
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
            let leftExclude: Float = showSteppers ? (8 + Self.closeBoxSize + 8 + Self.arrowButtonSize * 2 + 2 + 6) : (8 + Self.closeBoxSize + 6)
            let rightExclude: Float = headerActions.isEmpty
                ? 8
                : (8 + headerActions.reduce(Float(0)) { $0 + $1.width } + Float(max(0, headerActions.count - 1)) * 5 + 6)

            let panelFlags = ImGuiWindowFlags(
                ImGuiWindowFlags_NoTitleBar.rawValue |
                ImGuiWindowFlags_NoCollapse.rawValue |
                ImGuiWindowFlags_NoScrollbar.rawValue |
                ImGuiWindowFlags_NoScrollWithMouse.rawValue
            )

            Window("\(title)\(windowID)",
                   open: controller.$isOpen,
                   size: ImVec2(560, 400),
                   sizeCondition: .firstUseEver,
                   position: viewerPos,
                   positionCondition: .firstUseEver,
                   minSize: ImVec2(380, 240),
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
            parts.append("\(img.width) x \(img.height)")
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
                parts.append("\(shortFormat) · \(arc.summary.itemCount) \(arc.summary.itemCount == 1 ? "item" : "items")")
            } else {
                parts.append(shortFormat)
            }
        case .fallbackInfo(let info):
            parts.append(Formatters.kindString(for: info.item))
        case .custom(let custom):
            if !custom.headerSubtitle.isEmpty {
                parts.append(custom.headerSubtitle)
            }
        }
        return parts.joined(separator: " · ")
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

        // Paint sleek 28pt Platinum header surface + subtle top bevel highlight + crisp bottom hairline
        let _ = {
            if let dl = ImGui.GetWindowDrawList() {
                let bgCol = UI.colorU32(UI.platinumWindowBgColor)
                dl.pointee.AddRectFilled(
                    ImVec2(winPos.x + 1, winPos.y + 1),
                    ImVec2(winPos.x + winSize.x - 1, winPos.y + h),
                    bgCol, 0, 0
                )
                // Crisp 1px top highlight inside outer border
                dl.pointee.AddLine(
                    ImVec2(winPos.x + 1, winPos.y + 1),
                    ImVec2(winPos.x + winSize.x - 1, winPos.y + 1),
                    UI.platinumRecessedBevelHighlightU32, 1.0
                )
                // Crisp 1px bottom hairline separating header from pure preview area
                dl.pointee.AddLine(
                    ImVec2(winPos.x + 1, winPos.y + h - 1),
                    ImVec2(winPos.x + winSize.x - 1, winPos.y + h - 1),
                    UI.platinumHairlineRuleU32, 1.0
                )
            }
        }()

        // 1. Left: Authentic Mac OS 9 Platinum 13x13 beveled close box
        let closeY = floorf((h - Self.closeBoxSize) * 0.5)
        SetCursorPos(ImVec2(8, closeY))
        let _ = {
            let clicked = ImGui.InvisibleButton("##ql_close", ImVec2(Self.closeBoxSize, Self.closeBoxSize))
            let hovered = ImGui.IsItemHovered(0)
            let active = ImGui.IsItemActive()
            if let dl = ImGui.GetWindowDrawList() {
                let p0 = ImVec2(winPos.x + 8, winPos.y + closeY)
                let p1 = ImVec2(p0.x + Self.closeBoxSize, p0.y + Self.closeBoxSize)
                let borderCol = UI.platinumSwatchBorderU32
                let fillCol = active
                    ? UI.platinumRecessedBevelShadowU32
                    : (hovered ? UI.platinumDocumentBgU32 : UI.colorU32(UI.platinumWindowBgColor))
                dl.pointee.AddRectFilled(p0, p1, fillCol, 0, 0)
                dl.pointee.AddRect(p0, p1, borderCol, 0, 0, 1.0)
                if !active {
                    dl.pointee.AddLine(
                        ImVec2(p0.x + 1, p0.y + 1),
                        ImVec2(p1.x - 2, p0.y + 1),
                        UI.platinumRecessedBevelHighlightU32, 1.0
                    )
                    dl.pointee.AddLine(
                        ImVec2(p0.x + 1, p0.y + 1),
                        ImVec2(p0.x + 1, p1.y - 2),
                        UI.platinumRecessedBevelHighlightU32, 1.0
                    )
                    dl.pointee.AddLine(
                        ImVec2(p0.x + 2, p1.y - 2),
                        ImVec2(p1.x - 1, p1.y - 2),
                        UI.platinumRecessedBevelShadowU32, 1.0
                    )
                    dl.pointee.AddLine(
                        ImVec2(p1.x - 2, p0.y + 2),
                        ImVec2(p1.x - 2, p1.y - 1),
                        UI.platinumRecessedBevelShadowU32, 1.0
                    )
                }
            }
            if clicked {
                closeAndRefocusOwner()
            }
        }()

        // 2. Compact Prev/Next stepper arrows (when folder has 2+ items)
        if showSteppers {
            let canPrev = position?.canStepPrevious ?? false
            let canNext = position?.canStepNext ?? false
            let arrowY = floorf((h - Self.arrowButtonSize) * 0.5)
            let prevX: Float = 8 + Self.closeBoxSize + 8

            let _ = { ImGui.PushStyleVar(ImGuiStyleVar(ImGuiStyleVar_FramePadding.rawValue), ImVec2(2, 1)) }()
            SetCursorPos(ImVec2(prevX, arrowY))
            BeginDisabled(!canPrev) {
                ArrowButton("##ql_prev", direction: ImGuiDir(ImGuiDir_Left.rawValue)) { [self] in
                    actions.onStepSelection(-1)
                }
            }
            SetCursorPos(ImVec2(prevX + Self.arrowButtonSize + 2, arrowY))
            BeginDisabled(!canNext) {
                ArrowButton("##ql_next", direction: ImGuiDir(ImGuiDir_Right.rawValue)) { [self] in
                    actions.onStepSelection(1)
                }
            }
            let _ = { ImGui.PopStyleVar(1) }()
        }

        // 3. Single-line filename + quiet metadata + single-viewport drag region
        let titleStartX = leftExclude + 2
        let titleEndX = max(titleStartX + 24, winSize.x - rightExclude - 4)
        let dragW = max(16, titleEndX - titleStartX)

        // Single-viewport / WASI fallback drag handle (native OS mode handles drag via .dragStrip)
        if !NativeWindowManager.shared.isEnabled {
            SetCursorPos(ImVec2(titleStartX, 1))
            let _ = {
                _ = ImGui.InvisibleButton("##ql_drag", ImVec2(dragW, h - 2))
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
                let clipMin = ImVec2(winPos.x + titleStartX, winPos.y + 2)
                let clipMax = ImVec2(winPos.x + titleEndX, winPos.y + h - 2)
                dl.pointee.PushClipRect(clipMin, clipMax, true)

                let textCol = ImGui.GetColorU32(ImGuiCol(ImGuiCol_Text.rawValue))
                let disabledCol = ImGui.GetColorU32(ImGuiCol(ImGuiCol_TextDisabled.rawValue))

                let nameWidth: Float
                if let nf = nameFont {
                    ImGui.PushFont(nf)
                    let sz = ImGui.CalcTextSize(displayName, nil, false, 0)
                    let fSize = ImGui.GetFontSize()
                    let nameY = winPos.y + floorf((h - sz.y) * 0.5)
                    dl.pointee.AddText(nf, fSize, ImVec2(winPos.x + titleStartX, nameY), textCol, displayName, nil, 0, nil)
                    nameWidth = sz.x
                    ImGui.PopFont()
                } else {
                    let sz = ImGui.CalcTextSize(displayName, nil, false, 0)
                    let nameY = winPos.y + floorf((h - sz.y) * 0.5)
                    dl.pointee.AddText(ImVec2(winPos.x + titleStartX, nameY), textCol, displayName, nil)
                    nameWidth = sz.x
                }

                let metaX = titleStartX + nameWidth + 10
                if !metaText.isEmpty && metaX + 32 < titleEndX {
                    if let mf = metaFont {
                        ImGui.PushFont(mf)
                        let sz = ImGui.CalcTextSize(metaText, nil, false, 0)
                        let fSize = ImGui.GetFontSize()
                        let metaY = winPos.y + floorf((h - sz.y) * 0.5)
                        dl.pointee.AddText(mf, fSize, ImVec2(winPos.x + metaX, metaY), disabledCol, metaText, nil, 0, nil)
                        ImGui.PopFont()
                    } else {
                        let sz = ImGui.CalcTextSize(metaText, nil, false, 0)
                        let metaY = winPos.y + floorf((h - sz.y) * 0.5)
                        dl.pointee.AddText(ImVec2(winPos.x + metaX, metaY), disabledCol, metaText, nil)
                    }
                }

                dl.pointee.PopClipRect()
            }
        }()

        // 4. Right: 1-2 compact contextual action buttons
        if !headerActions.isEmpty {
            let btnY = floorf((h - Self.headerButtonHeight) * 0.5)
            let totalW = headerActions.reduce(Float(0)) { $0 + $1.width } + Float(max(0, headerActions.count - 1)) * 5
            var curX = winSize.x - 8 - totalW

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
                let drawW = imgW * scale
                let drawH = imgH * scale
                let padX = max(12, floorf((avail.x - drawW) * 0.5))
                let padY = max(12, floorf((avail.y - drawH) * 0.5))
                SetCursorPos(ImVec2(padX, padY))
                Image(textureID: img.textureID, size: ImVec2(drawW, drawH))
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
                        Caption("\(sound.encoding) · \(rateLabel) · \(channelLabel) · \(durationLabel)")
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
                        Caption("Format \(sound.format) (\(sound.headerKind.rawValue)) · \(Formatters.formatNumber(Int64(sound.frameCount))) frames")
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
            let topY = max(20, floorf((height - cardH) * 0.44))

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
                infoRow("Forks:", "Data \(Formatters.formatSize(item.dataForkLength)) · Resource \(Formatters.formatSize(item.resourceForkLength))",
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
