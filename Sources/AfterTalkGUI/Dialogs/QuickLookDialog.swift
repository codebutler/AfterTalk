// QuickLookDialog.swift
// AfterTalkGUI
//
// Unified Mac OS 9 Platinum Finder-style Quick Look preview panel shared across
// FileBrowserScreen (AFP volumes) and DiskImageBrowserScreen (HFS disk images).
// Supports:
// - QuickDraw PICT v1/v2 & standard raster images (Fit / 100%, Export PNG)
// - SimpleText / TeachText ('TEXT' + 'styl') & plain text (MacRoman / UTF-8)
// - Classic Mac Audio ('sfil' System 7 Sound & standalone 'snd ') with waveform & playback
// - Archives & Disk Images (.sit, .hqx, .bin, .zip, .dsk, .img, .iso, .toast, .hda)
// - Folders & Unknown/Binary Files (Classic Mac Fallback Info Card)
// - Pluggable custom preview providers (QuickLookCustomPreview / QuickLookProviderRegistry)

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

/// Declarative Mac OS 9 Platinum Quick Look preview window.
@MainActor
struct QuickLookDialog: Screen {
    let controller: QuickLookController
    let windowID: String
    let ownerWindowID: String
    let position: QuickLookPosition?
    let iconSource: QuickLookIconSource
    let actions: QuickLookHostActions

    private static let infoLabels = [
        "Kind:", "Size:", "Data Fork:", "Resource Fork:",
        "Type / Creator:", "Where:", "Created:", "Modified:"
    ]

    @UIBuilder var body: Void {
        if controller.isOpen {
            let _ = { controller.soundPlayer.updatePlaybackState() }()
            let title = controller.fileName.isEmpty ? "Quick Look" : "\(controller.fileName) — Quick Look"
            let rawDisplayW = UI.io.pointee.DisplaySize.x
            let vpWidth = rawDisplayW > 0 ? rawDisplayW : 1440
            let viewerPos = PlatformBridge.initialWindowPosition(for: .textViewer, viewportWidth: vpWidth)

            Window("\(title)\(windowID)",
                   open: controller.$isOpen,
                   size: ImVec2(600, 460),
                   sizeCondition: .firstUseEver,
                   position: viewerPos,
                   positionCondition: .firstUseEver,
                   minSize: ImVec2(420, 300)) { [self] in
                OnWindowFocused { [self] in
                    actions.onFocused()
                }

                renderKeyboardShortcuts()
                renderNavigationHeader()
                Separator()

                switch controller.content {
                case .loading(let name):
                    renderLoadingView(fileName: name)
                case .image(let img):
                    renderImageView(img)
                case .styledText(let doc):
                    renderTextView(doc, isStyled: true)
                case .plainText(let doc):
                    renderTextView(doc, isStyled: false)
                case .sound(let snd):
                    renderSoundView(snd)
                case .archive(let arc):
                    renderArchiveView(arc)
                case .fallbackInfo(let info):
                    renderFallbackInfoCard(info)
                case .custom(let custom):
                    custom.renderBody()
                }
            }

            // If user clicked the window close box, stop audio & release textures immediately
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

    // MARK: - Top Platinum Navigation & Metadata Strip

    @UIBuilder private func renderNavigationHeader() -> Void {
        let canPrev = position?.canStepPrevious ?? false
        let canNext = position?.canStepNext ?? false

        BeginDisabled(!canPrev) {
            ArrowButton("##ql_prev", direction: ImGuiDir(ImGuiDir_Left.rawValue)) { [self] in
                actions.onStepSelection(-1)
            }
        }
        SameLine(spacing: 4)
        BeginDisabled(!canNext) {
            ArrowButton("##ql_next", direction: ImGuiDir(ImGuiDir_Right.rawValue)) { [self] in
                actions.onStepSelection(1)
            }
        }

        if let position {
            SameLine(spacing: 10)
            Caption(position.displayLabel).alignTextToFramePadding()
        }

        let subtitle = controller.content.headerSubtitle
        if !subtitle.isEmpty {
            SameLine(spacing: 12)
            GenevaScope {
                TextDisabled(subtitle).alignTextToFramePadding()
            }
        }
    }

    // MARK: - Loading View

    @UIBuilder private func renderLoadingView(fileName: String) -> Void {
        Spacing()
        Caption("Loading \(fileName.isEmpty ? "preview" : fileName)...")
        ProgressBar(fraction: -1.0, size: ImVec2(-1, 0))
    }

    // MARK: - Image & QuickDraw PICT Preview

    @UIBuilder private func renderImageView(_ img: QuickLookImagePreview) -> Void {
        let formatPrefix = img.formatLabel.isEmpty ? "" : "\(img.formatLabel) · "
        Text("\(formatPrefix)\(img.width) x \(img.height) px")
            .alignTextToFramePadding()
        SameLine(spacing: 10)
        Caption("(\(Formatters.formatSize(img.totalBytes)))")
            .alignTextToFramePadding()
        SameLine(spacing: 14)
        Checkbox("Fit to Window", value: controller.$imageFitToWindow)

        if !img.rgba.isEmpty {
            SameLine(spacing: 10)
            Button("Export PNG...", size: ImVec2(110, 0)) { [self] in
                let controller = self.controller
                let stem = (controller.fileName as NSString).deletingPathExtension
                let defaultName = "\(stem.isEmpty ? "picture" : stem).png"
                PlatformBridge.chooseSaveURLAsync(title: "Export Image as PNG", defaultName: defaultName) { url in
                    if let url {
                        controller.exportImagePNG(to: url)
                    }
                }
            }
        }

        Separator()

        let paneHeight = max(80, UI.usableContentRegionAvail.y)
        let scrollFlags: ImGuiWindowFlags = controller.imageFitToWindow
            ? 0
            : ImGuiWindowFlags(ImGuiWindowFlags_HorizontalScrollbar.rawValue)

        Child("##ql_image_pane", size: ImVec2(-1, paneHeight),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
              windowFlags: scrollFlags) { [self] in
            ContentRegion { avail in
                let imgW = max(1, Float(img.width))
                let imgH = max(1, Float(img.height))
                let scale: Float
                if controller.imageFitToWindow {
                    let maxW = max(32, avail.x - 16)
                    let maxH = max(32, avail.y - 16)
                    scale = min(1.0, min(maxW / imgW, maxH / imgH))
                } else {
                    scale = 1.0
                }
                let drawW = imgW * scale
                let drawH = imgH * scale
                let padX = max(8, (avail.x - drawW) / 2)
                let padY = max(8, (avail.y - drawH) / 2)
                SetCursorPos(ImVec2(padX, padY))
                Image(textureID: img.textureID, size: ImVec2(drawW, drawH))
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    // MARK: - SimpleText Styled & Plain Text Preview

    @UIBuilder private func renderTextView(_ doc: QuickLookTextPreview, isStyled: Bool) -> Void {
        if isStyled, let styled = doc.styledDocument {
            Checkbox("Styled View", value: controller.$showStyledText)
            SameLine(spacing: 12)
            let fontsList = styled.uniqueFontNames.prefix(3).joined(separator: ", ")
            let fontSuffix = fontsList.isEmpty ? "" : " · \(fontsList)"
            Caption("SimpleText (\(styled.runs.count) runs\(fontSuffix))")
                .alignTextToFramePadding()
        } else {
            Text("Encoding:").alignTextToFramePadding()
            SameLine(spacing: 8)
            let prevEnc = controller.encoding
            Combo("##ql_encoding", currentItem: controller.$encoding,
                  items: ["Auto", "MacRoman", "UTF-8"])
                .itemWidth(110)
            let _ = {
                if controller.encoding != prevEnc {
                    controller.redecodeText()
                }
            }()
            SameLine(spacing: 10)
            Caption(Formatters.formatSize(doc.totalBytes)).alignTextToFramePadding()
        }

        if doc.isTruncated, let item = controller.currentItem {
            SameLine(spacing: 10)
            Button("Load Full File", size: ImVec2(106, 0)) { [self] in
                actions.onLoadFullFile(item)
            }
        }

        if !doc.text.isEmpty {
            SameLine(spacing: 10)
            Button("Copy All", size: ImVec2(76, 0)) {
                PlatformBridge.copyToClipboard(doc.text)
            }
        }

        Separator()

        let paneHeight = max(80, UI.usableContentRegionAvail.y)
        Child("##ql_text_pane", size: ImVec2(-1, paneHeight),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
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
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    // MARK: - Classic Mac Audio ('sfil' / 'snd ') Preview

    @UIBuilder private func renderSoundView(_ preview: QuickLookSoundPreview) -> Void {
        let count = preview.entries.count
        let clampedIdx = max(0, min(count - 1, Int(controller.selectedSoundIndex)))
        if count > 0 {
            let entry = preview.entries[clampedIdx]
            let sound = entry.decoded
            let player = controller.soundPlayer

            Spacing()

            // Header with 32x32 Classic Mac sound icon + name + audio specs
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
                    Caption("Format \(sound.format) (\(sound.headerKind.rawValue)) · \(sound.encoding)")
                    Caption("\(rateLabel) · \(channelLabel) · \(durationLabel) · \(Formatters.formatNumber(Int64(sound.frameCount))) frames")
                }
            }

            if count > 1 {
                Spacing()
                Text("Sound:").alignTextToFramePadding()
                SameLine(spacing: 8)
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

            Spacing()

            ContentRegion { avail in
                SoundWaveformView(
                    peaks: entry.peaks,
                    width: max(200, avail.x - 4),
                    height: 112,
                    isPlaying: player.isPlaying,
                    progress: player.progress
                )
            }

            Spacing()

            if player.isPlaying {
                Button("Stop", size: ImVec2(86, 0)) { [self] in
                    controller.soundPlayer.stop()
                }
            } else {
                Button("Play", size: ImVec2(86, 0)) { [self] in
                    controller.soundPlayer.play(sound)
                }
                .isDefault(true)
            }

            SameLine(spacing: 8)
            Button("Export WAV...", size: ImVec2(114, 0)) {
                let stem = (entry.name as NSString).deletingPathExtension
                let base = stem.isEmpty ? "sound_\(entry.id)" : stem
                PlatformBridge.exportFile(
                    title: "Export Sound as WAV",
                    defaultName: "\(base).wav",
                    data: sound.wavData()
                )
            }

            if let item = controller.currentItem, item.resourceForkLength > 0, let onViewResources = actions.onViewResources {
                SameLine(spacing: 8)
                Button("View Resources", size: ImVec2(120, 0)) {
                    onViewResources(item)
                }
            }

            if player.isPlaying {
                SameLine(spacing: 12)
                Caption(String(format: "Playing %.2f / %.2f s", player.currentTime, sound.duration))
                    .alignTextToFramePadding()
            } else if !player.statusMessage.isEmpty {
                Spacing()
                GenevaScope {
                    TextWrapped(player.statusMessage)
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                }
            }
        } else {
            Spacing()
            Caption("No playable 'snd ' resources found.")
        }
    }

    // MARK: - Archive & Disk Image Summary Card

    @UIBuilder private func renderArchiveView(_ arc: QuickLookArchivePreview) -> Void {
        let summary = arc.summary
        Spacing()

        if let item = controller.currentItem {
            renderItemIcon(item, size: 32)
            SameLine(spacing: 12)
        }
        Group {
            Text(controller.fileName)
            GenevaScope {
                var metaParts = [summary.formatLabel]
                if summary.itemCount > 0 {
                    metaParts.append("\(summary.itemCount) \(summary.itemCount == 1 ? "item" : "items")")
                }
                if let total = summary.uncompressedBytes, total > 0 {
                    if summary.format == .diskImage {
                        metaParts.append("\(Formatters.formatSize(total)) capacity")
                    } else {
                        metaParts.append("\(Formatters.formatSize(total)) unpacked")
                    }
                }
                if let free = summary.freeBytes {
                    metaParts.append("\(Formatters.formatSize(free)) available")
                }
                Caption(metaParts.joined(separator: " · "))
                if let detail = summary.detailSubtitle, !detail.isEmpty {
                    Caption(detail)
                }
            }
        }

        Spacing()

        // Action row: "Open in Browser" for disk images, or Extract/Decode for archives
        if let item = controller.currentItem {
            if summary.canOpenInBrowser {
                Button("Open in Browser", size: ImVec2(138, 0)) { [self] in
                    if let vol = arc.parsedVolume {
                        actions.onOpenDiskImageVolume(vol, item.name)
                    } else {
                        actions.onArchivePrimaryAction(item, .diskImage)
                    }
                }
                .isDefault(true)
                SameLine(spacing: 8)
            } else if actions.canExtractArchive {
                let primaryTitle = actions.archivePrimaryActionLabel(summary.format)
                Button(primaryTitle, size: ImVec2(148, 0)) { [self] in
                    actions.onArchivePrimaryAction(item, summary.format)
                }
                .isDefault(true)
                SameLine(spacing: 8)
            }

            if let onDownload = actions.onDownloadOrExtract {
                Button(actions.downloadButtonTitle, size: ImVec2(110, 0)) {
                    onDownload(item)
                }
            }

            if item.resourceForkLength > 0, let onViewResources = actions.onViewResources {
                SameLine(spacing: 8)
                Button("View Resources", size: ImVec2(120, 0)) {
                    onViewResources(item)
                }
            }
        }

        Spacing()
        Separator()

        let paneHeight = max(80, UI.usableContentRegionAvail.y)
        if summary.topLevelEntries.isEmpty {
            Child("##ql_archive_empty", size: ImVec2(-1, paneHeight),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                Spacing()
                SetCursorPosX(12)
                if summary.isPartialMetadataOnly {
                    Caption("Preview skipped for large file (\(Formatters.formatSize(arc.totalBytes))). Click \"Open in Browser\" to inspect.")
                } else {
                    Caption("No top-level entries to preview.")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else {
            let tableFlags = ImGuiTableFlags(
                ImGuiTableFlags_BordersInnerV.rawValue |
                ImGuiTableFlags_PadOuterX.rawValue |
                ImGuiTableFlags_RowBg.rawValue |
                ImGuiTableFlags_ScrollY.rawValue |
                ImGuiTableFlags_SizingStretchProp.rawValue
            )
            ListFontScope {
                Table("##ql_archive_entries", columns: 3, flags: tableFlags, outerSize: ImVec2(0, paneHeight)) {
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

    // MARK: - Folders & Unknown/Binary Classic Mac Fallback Info Card

    @UIBuilder private func renderFallbackInfoCard(_ info: QuickLookFallbackInfo) -> Void {
        let item = info.item
        let labelFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let valueFont = AppFonts.genevaList ?? AppFonts.geneva
        let widestLabel = Self.infoLabels.map { UI.calcTextSize($0, font: labelFont).x }.max() ?? 96
        let labelRightX = PlatinumForm.windowPadX + widestLabel + 8
        let valueX = labelRightX + 10

        Dummy(size: ImVec2(0, 6))

        // Header: 32x32 Classic Mac icon + Name + Kind
        SetCursorPosX(PlatinumForm.windowPadX + 6)
        renderItemIcon(item, size: 32)
        SameLine(spacing: 12)
        Group {
            Text(item.name)
            GenevaScope {
                Caption(Formatters.kindString(for: item))
            }
        }

        Dummy(size: ImVec2(0, 6))
        Separator()
        Dummy(size: ImVec2(0, 6))

        // Metadata table (Classic Mac Get Info proportions)
        infoRow("Kind:", Formatters.kindString(for: item),
                labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)

        if item.isDirectory {
            let countStr = item.offspringCount == 1 ? "1 item" : "\(item.offspringCount) items"
            infoRow("Size:", countStr,
                    labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
        } else {
            let totalBytes = item.dataForkLength + item.resourceForkLength
            let formatted = Formatters.formatSize(totalBytes)
            let exact = Formatters.formatNumber(totalBytes)
            infoRow("Size:", "\(formatted) (\(exact) bytes)",
                    labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            infoRow("Data Fork:", Formatters.formatSize(item.dataForkLength),
                    labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            infoRow("Resource Fork:", Formatters.formatSize(item.resourceForkLength),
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

        Dummy(size: ImVec2(0, 4))

        if !info.wherePath.isEmpty {
            infoRow("Where:", info.wherePath,
                    labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
        }

        if let created = item.creationDate {
            infoRow("Created:", Formatters.formatDate(created),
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

        Dummy(size: ImVec2(0, 10))
        Separator()
        Dummy(size: ImVec2(0, 8))

        // Quick action buttons
        SetCursorPosX(PlatinumForm.windowPadX)
        if item.isDirectory {
            Button("Open", size: ImVec2(88, 0)) { [self] in
                actions.onOpenItem(item)
            }
            .isDefault(true)
        } else {
            Button("Open", size: ImVec2(88, 0)) { [self] in
                actions.onOpenItem(item)
            }
        }

        if !item.isDirectory && item.resourceForkLength > 0, let onViewResources = actions.onViewResources {
            SameLine(spacing: 8)
            Button("View Resources", size: ImVec2(124, 0)) {
                onViewResources(item)
            }
            .isDefault(true)
        }

        if let onDownload = actions.onDownloadOrExtract {
            SameLine(spacing: 8)
            Button(actions.downloadButtonTitle, size: ImVec2(108, 0)) {
                onDownload(item)
            }
        }

        if let onGetInfo = actions.onGetInfo {
            SameLine(spacing: 8)
            Button("Get Info", size: ImVec2(86, 0)) {
                onGetInfo(item)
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
        SetCursorPosX(max(PlatinumForm.windowPadX, labelRightX - w))
        WithFont(labelFont) {
            Text(label)
        }
        SameLine(offsetFromStartX: valueX)
        WithFont(valueFont) {
            TextWrapped(value)
        }
    }
}
