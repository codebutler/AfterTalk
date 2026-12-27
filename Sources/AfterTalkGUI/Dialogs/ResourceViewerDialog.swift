// ResourceViewerDialog.swift
// AfterTalkGUI
//
// ResEdit-style Classic Mac Resource Fork browser:
// Lists resource types & IDs, previews icons (ICN#/icl8/icl4/ics#/ics8/ics4),
// plays & visualizes 'snd ' audio resources, renders QuickDraw 'PICT' resources,
// inspects SimpleText 'styl' style tables & styled text, decodes vers/STR /STR#/TEXT,
// and displays hex/ASCII dumps.

import SwiftImGui
import CImGui
import AFPProtocol
import Utilities
import Foundation

@MainActor
struct ResourceViewerDialog: Screen {
    let session: BrowserSession
    var appState: AppState? = nil

    @UIBuilder var body: Void {
        if session.showResourceViewer {
            let _ = { session.resourceSoundPlayer.updatePlaybackState() }()
            #if os(WASI)
            let viewerPos: ImVec2? = ImVec2(320, 180)
            #else
            let viewerPos: ImVec2? = nil
            #endif
            Window("Resources — \(session.resourceViewerFileName)###rsrcviewer_\(session.id)",
                   open: session.$showResourceViewer,
                   size: ImVec2(740, 480),
                   sizeCondition: .firstUseEver,
                   position: viewerPos,
                   positionCondition: .firstUseEver) { [self] in
                OnWindowFocused { [self] in
                    appState?._focusedWindow = .resourceViewer(session)
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    session.closeResourceViewer()
                }

                if session.resourceViewerIsLoading {
                    Spacing()
                    Caption("Reading resource fork...")
                    ProgressBar(fraction: -1.0, size: ImVec2(-1, 0))
                } else if session.resourceViewerData.isEmpty {
                    Spacing()
                    Caption("This file has no resource fork.")
                } else if !session.resourceViewerTypes.isEmpty {
                    renderStructuredBrowser()
                } else {
                    renderRawHexFallback()
                }
            }
        } else if session.resourceViewerPreviewTextureID != ImTextureID_Invalid || session.resourceSoundPlayer.isPlaying {
            let _ = { session.closeResourceViewer() }()
        }
    }

    @UIBuilder private func renderStructuredBrowser() -> Void {
        Text("Resource fork: \(Formatters.formatSize(Int64(session.resourceViewerData.count)))")
            .alignTextToFramePadding()
        SameLine(spacing: 12)
        Caption("\(session.resourceViewerTypes.count) types, \(session.resourceViewerParsed.count) resources")
            .alignTextToFramePadding()
        SameLine(spacing: 14)
        Checkbox("Show Hex", value: session.$resourceViewerShowHex)

        Separator()

        ContentRegion { avail in
            let typesWidth: Float = 116
            let listWidth: Float = 178
            let previewWidth = max(200, avail.x - typesWidth - listWidth - 16)
            // `avail.y` already excludes the 15pt Platinum grow gutter via `DecoOuterSizeY2`.
            let paneHeight = max(140, avail.y)

            // Column 1: Resource Types (e.g. 'PICT', 'snd ', 'styl', 'vers', 'ICN#')
            Child("##rsrc_types", size: ImVec2(typesWidth, paneHeight),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                let prevType = session.resourceViewerSelectedTypeIndex
                ListFontScope { [self] in
                    SelectableList(count: session.resourceViewerTypes.count,
                                   selection: session.$resourceViewerSelectedTypeIndex) { [self] i in
                        let entry = session.resourceViewerTypes[i]
                        Text("\(entry.type)  (\(entry.count))")
                    }
                    .typeAheadLabels { i in session.resourceViewerTypes[i].type }
                }
                let _ = {
                    if session.resourceViewerSelectedTypeIndex != prevType {
                        session.resourceViewerSelectedResIndex = 0
                        session.updateSelectedResourcePreview()
                    }
                }()
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

            SameLine(spacing: 8)

            // Column 2: Resource IDs & Names for Selected Type
            let resources = session.resourcesForSelectedType()
            Child("##rsrc_ids", size: ImVec2(listWidth, paneHeight),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                let prevRes = session.resourceViewerSelectedResIndex
                ListFontScope { [self] in
                    SelectableList(count: resources.count,
                                   selection: session.$resourceViewerSelectedResIndex) { i in
                        let r = resources[i]
                        let namePart = (r.name?.isEmpty == false) ? " \"\(r.name!)\"" : ""
                        Text("\(r.id)\(namePart)")
                    }
                    .typeAheadLabels { i in
                        let r = resources[i]
                        return (r.name?.isEmpty == false) ? r.name : "\(r.id)"
                    }
                }
                let _ = {
                    if session.resourceViewerSelectedResIndex != prevRes {
                        session.updateSelectedResourcePreview()
                    }
                }()
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

            SameLine(spacing: 8)

            // Column 3: Resource Inspector & Rich Preview
            Child("##rsrc_preview", size: ImVec2(previewWidth, paneHeight),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                let idx = Int(session.resourceViewerSelectedResIndex)
                if idx >= 0 && idx < resources.count {
                    let res = resources[idx]
                    Text("Type: '\(res.type.stringValue)'   ID: \(res.id)   Size: \(Formatters.formatSize(Int64(res.data.count)))")
                    if let name = res.name, !name.isEmpty {
                        Caption("Name: \(name)")
                    }
                    Separator()
                    Spacing()

                    if session.resourceViewerShowHex && session.resourceViewerPreviewKind == .none {
                        renderHexDumpSection(res)
                    } else {
                        switch session.resourceViewerPreviewKind {
                        case .sound:
                            if let sound = session.resourceViewerDecodedSound {
                                renderSoundPreview(sound: sound, res: res)
                            }
                        case .pict:
                            renderPICTPreview(res: res)
                        case .styledText:
                            renderStyledTextPreview(res: res)
                        case .icon:
                            renderIconPreview()
                        case .none:
                            if !session.resourceViewerSelectedDecoded.isEmpty && !session.resourceViewerShowHex {
                                GenevaScope {
                                    TextWrapped(session.resourceViewerSelectedDecoded)
                                }
                            } else {
                                renderHexDumpSection(res)
                            }
                        }

                        if session.resourceViewerShowHex && session.resourceViewerPreviewKind != .none {
                            Spacing()
                            Separator()
                            Spacing()
                            renderHexDumpSection(res)
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        }
    }

    // MARK: - 'snd ' Sound Player & Waveform Preview

    @UIBuilder private func renderSoundPreview(sound: DecodedMacSound, res: ResourceFork.Resource) -> Void {
        let player = session.resourceSoundPlayer
        let channelLabel = sound.channels == 1 ? "Mono" : (sound.channels == 2 ? "Stereo" : "\(sound.channels) ch")
        let rateLabel = "\(Formatters.formatNumber(Int64(sound.sampleRate.rounded()))) Hz"
        let durationLabel = String(format: "%.2f s", sound.duration)

        GenevaScope {
            Text("Format \(sound.format) (\(sound.headerKind.rawValue)) · \(sound.encoding)")
            Caption("\(rateLabel) · \(channelLabel) · \(durationLabel) · \(Formatters.formatNumber(Int64(sound.frameCount))) frames")
        }

        Spacing()

        // Classic Platinum recessed waveform well rendered via Canvas
        ContentRegion { avail in
            let waveW = max(160, avail.x - 4)
            let waveH: Float = 96
            let peaks = session.resourceViewerSoundPeaks
            let highlightCol = UI.platinumHighlightU32()
            let isPlaying = player.isPlaying
            let playProgress = player.progress

            let wellBgCol = UI.platinumDocumentBgU32
            let bevelShadowCol = UI.platinumRecessedBevelShadowU32
            let bevelHighlightCol = UI.platinumRecessedBevelHighlightU32
            let innerFrameCol = UI.platinumRecessedBorderU32
            let baselineCol = UI.platinumHairlineRuleU32
            let playheadCol = UI.colorU32(UI.platinumErrorTextColor)

            Canvas(width: waveW, height: waveH) { dl, rect in
                let p0 = ImVec2(rect.minX, rect.minY)
                let p1 = ImVec2(rect.maxX, rect.maxY)

                // Authentic Mac OS 9 Platinum recessed beveled well (adapts to Light & Dark Platinum)
                dl.pointee.AddRectFilled(p0, p1, wellBgCol, 0, 0)
                // Outer shadow (top/left) & highlight (bottom/right)
                dl.pointee.AddLine(ImVec2(rect.minX, rect.minY), ImVec2(rect.maxX - 1, rect.minY), bevelShadowCol, 1.0)
                dl.pointee.AddLine(ImVec2(rect.minX, rect.minY), ImVec2(rect.minX, rect.maxY - 1), bevelShadowCol, 1.0)
                dl.pointee.AddLine(ImVec2(rect.minX, rect.maxY - 1), ImVec2(rect.maxX, rect.maxY - 1), bevelHighlightCol, 1.0)
                dl.pointee.AddLine(ImVec2(rect.maxX - 1, rect.minY), ImVec2(rect.maxX - 1, rect.maxY), bevelHighlightCol, 1.0)
                // Inner 1px frame matching Platinum text/list wells
                dl.pointee.AddRect(
                    ImVec2(rect.minX + 1, rect.minY + 1),
                    ImVec2(rect.maxX - 1, rect.maxY - 1),
                    innerFrameCol, 0, 0, 1.0
                )

                // Center zero-amplitude baseline
                let midY = rect.minY + rect.size.y * 0.5
                dl.pointee.AddLine(
                    ImVec2(rect.minX + 4, midY),
                    ImVec2(rect.maxX - 4, midY),
                    baselineCol, 1.0
                )

                // Waveform vertical bars
                if !peaks.isEmpty {
                    let innerLeft = rect.minX + 6
                    let innerW = max(1, rect.size.x - 12)
                    let halfH = max(4, (rect.size.y - 12) * 0.5)
                    let step = innerW / Float(peaks.count)
                    let barW = max(1.0, step - 0.5)

                    for (i, peak) in peaks.enumerated() {
                        let x = innerLeft + Float(i) * step
                        let topY = midY - max(-1, min(1, peak.max)) * halfH
                        let botY = midY - max(-1, min(1, peak.min)) * halfH
                        let yMin = min(topY, botY)
                        let yMax = max(max(topY, botY), yMin + 1.0)
                        dl.pointee.AddRectFilled(
                            ImVec2(x, yMin),
                            ImVec2(x + barW, yMax),
                            highlightCol, 0, 0
                        )
                    }
                }

                // Live playback playhead indicator
                if isPlaying {
                    let headX = rect.minX + 6 + max(0, min(1, playProgress)) * max(1, rect.size.x - 12)
                    dl.pointee.AddLine(
                        ImVec2(headX, rect.minY + 2),
                        ImVec2(headX, rect.maxY - 2),
                        playheadCol, 2.0
                    )
                }
            }
        }

        Spacing()

        // Transport controls: Play / Stop + Export WAV
        if player.isPlaying {
            Button("Stop", size: ImVec2(82, 0)) { [self] in
                session.resourceSoundPlayer.stop()
            }
        } else {
            Button("Play", size: ImVec2(82, 0)) { [self] in
                session.resourceSoundPlayer.play(sound)
            }
        }

        SameLine(spacing: 8)

        Button("Export WAV...", size: ImVec2(114, 0)) {
            let baseName = (res.name?.isEmpty == false) ? res.name! : "snd_\(res.id)"
            let defaultName = baseName.lowercased().hasSuffix(".wav") ? baseName : "\(baseName).wav"
            #if os(WASI)
            WASIAssetRegistry.downloadFile(name: defaultName, data: sound.wavData())
            #else
            if let url = PlatformBridge.chooseSaveURL(title: "Export Sound as WAV", defaultName: defaultName) {
                try? sound.wavData().write(to: url, options: .atomic)
            }
            #endif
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
    }

    // MARK: - 'PICT' Image Preview

    @UIBuilder private func renderPICTPreview(res: ResourceFork.Resource) -> Void {
        let w = Int(session.resourceViewerPreviewImageSize.x)
        let h = Int(session.resourceViewerPreviewImageSize.y)
        let verLabel: String = {
            if let pict = session.resourceViewerDecodedPICT {
                let base = pict.isExtendedV2 ? "PICT v2 (Extended)" : "PICT v\(pict.version)"
                if let qt = pict.embeddedImageFormat {
                    return "\(base) · \(qt)"
                }
                return base
            }
            return "PICT"
        }()

        Caption("\(verLabel) · \(w) x \(h) px")
            .alignTextToFramePadding()
        SameLine(spacing: 10)
        Checkbox("Fit", value: session.$resourceViewerPICTFitToWindow)
        SameLine(spacing: 10)
        Button("Export PNG...", size: ImVec2(110, 0)) { [self] in
            let baseName = (res.name?.isEmpty == false) ? res.name! : "PICT_\(res.id)"
            let defaultName = baseName.lowercased().hasSuffix(".png") ? baseName : "\(baseName).png"
            if let url = PlatformBridge.chooseSaveURL(title: "Export PICT as PNG", defaultName: defaultName) {
                session.exportResourcePreviewPNG(to: url)
            }
        }

        Spacing()

        if session.resourceViewerPreviewTextureID != ImTextureID_Invalid {
            ContentRegion { avail in
                let imgW = max(1, session.resourceViewerPreviewImageSize.x)
                let imgH = max(1, session.resourceViewerPreviewImageSize.y)
                let scale: Float = if session.resourceViewerPICTFitToWindow {
                    min(1.0, min(max(32, avail.x - 8) / imgW, max(32, avail.y - 8) / imgH))
                } else {
                    1.0
                }
                let drawW = imgW * scale
                let drawH = imgH * scale
                let boxH = min(max(120, avail.y - 4), max(120, drawH + 16))
                Child("##rsrc_pict_scroll", size: ImVec2(-1, boxH),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
                      windowFlags: ImGuiWindowFlags(ImGuiWindowFlags_HorizontalScrollbar.rawValue)) { [self] in
                    ContentRegion { inner in
                        let padX = max(4, (inner.x - drawW) / 2)
                        let padY = max(4, (inner.y - drawH) / 2)
                        SetCursorPos(ImVec2(padX, padY))
                        Image(textureID: session.resourceViewerPreviewTextureID, size: ImVec2(drawW, drawH))
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            }
        }
    }

    // MARK: - SimpleText 'styl' Inspector & Styled Preview

    @UIBuilder private func renderStyledTextPreview(res: ResourceFork.Resource) -> Void {
        let records = session.resourceViewerStyleRecords
        let hasDoc = session.resourceViewerStyledDocument != nil

        Caption("\(records.count) style \(records.count == 1 ? "run" : "runs")")
            .alignTextToFramePadding()

        if hasDoc {
            SameLine(spacing: 12)
            Checkbox("Style Table", value: session.$resourceViewerStylShowTable)
        }

        Spacing()

        if let doc = session.resourceViewerStyledDocument, !session.resourceViewerStylShowTable {
            ContentRegion { avail in
                StyledTextView(document: doc, availableWidth: avail.x)
            }
        } else {
            let tableFlags = ImGuiTableFlags(
                ImGuiTableFlags_BordersInnerV.rawValue |
                ImGuiTableFlags_BordersInnerH.rawValue |
                ImGuiTableFlags_BordersOuter.rawValue |
                ImGuiTableFlags_RowBg.rawValue |
                ImGuiTableFlags_SizingStretchProp.rawValue
            )
            ListFontScope {
                Table("##styl_runs", columns: 5, flags: tableFlags) {
                    TableSetupColumn("Offset", flags: 0, initWidthOrWeight: 0.11)
                    TableSetupColumn("Font", flags: 0, initWidthOrWeight: 0.24)
                    TableSetupColumn("Size", flags: 0, initWidthOrWeight: 0.12)
                    TableSetupColumn("Style", flags: 0, initWidthOrWeight: 0.27)
                    TableSetupColumn("Color", flags: 0, initWidthOrWeight: 0.26)
                    TableHeadersRow()

                    ForEachIndex(0..<records.count) { i in
                        let rec = records[i]
                        TableNextRow()
                        TableNextColumn()
                        Text("\(rec.startChar)")
                        TableNextColumn()
                        Text(rec.fontName)
                        TableNextColumn()
                        Text("\(rec.fontSize) pt")
                        TableNextColumn()
                        Text(rec.face.label)
                        TableNextColumn()
                        let colU32 = IM_COL32(rec.color.r, rec.color.g, rec.color.b, 255)
                        let swatchBorderCol = UI.platinumSwatchBorderU32
                        Canvas(width: 12, height: 12) { dl, rect in
                            dl.pointee.AddRectFilled(
                                ImVec2(rect.minX, rect.minY + 1),
                                ImVec2(rect.maxX, rect.maxY - 1),
                                colU32, 0, 0
                            )
                            dl.pointee.AddRect(
                                ImVec2(rect.minX, rect.minY + 1),
                                ImVec2(rect.maxX, rect.maxY - 1),
                                swatchBorderCol, 0, 0, 1.0
                            )
                        }
                        SameLine(spacing: 4)
                        Text(rec.color.hexString)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }
        }
    }

    // MARK: - Classic Mac Icon Preview

    @UIBuilder private func renderIconPreview() -> Void {
        if session.resourceViewerPreviewTextureID != ImTextureID_Invalid {
            let w = session.resourceViewerPreviewImageSize.x
            let h = session.resourceViewerPreviewImageSize.y
            Caption("Icon Preview (\(Int(w)) x \(Int(h))):")
            Spacing()
            Image(textureID: session.resourceViewerPreviewTextureID, size: ImVec2(w * 2, h * 2))
                .pixelArt()
            SameLine(spacing: 16)
            Image(textureID: session.resourceViewerPreviewTextureID, size: ImVec2(w, h))
                .pixelArt()
            Spacing()
        }
    }

    @UIBuilder private func renderHexDumpSection(_ res: ResourceFork.Resource) -> Void {
        MonospaceScope {
            Text(session.resourceViewerSelectedHex)
        }
        if res.data.count > 8192 {
            Spacing()
            Caption("... \(res.data.count - 8192) more bytes not shown ...")
        }
    }

    @UIBuilder private func renderRawHexFallback() -> Void {
        Text("Resource fork size: \(Formatters.formatSize(Int64(session.resourceViewerData.count))) (raw bytes)")
        Separator()

        let paneHeight = max(120, UI.usableContentRegionAvail.y)
        Child("##hexdump", size: ImVec2(-1, paneHeight),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
            MonospaceScope {
                Text(session.resourceViewerHexDump)
            }
            if session.resourceViewerData.count > 8192 {
                Spacing()
                Caption("... \(session.resourceViewerData.count - 8192) more bytes not shown ...")
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }
}
