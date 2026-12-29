// ResourceViewerDialog.swift
// AfterTalkGUI
//
// Period-authentic Mac OS 8/9 Platinum ResEdit-style Resource Fork browser:
// - Structured visual & decoded previews for DLOG/DITL, ALRT, WIND, MENU/MBAR,
//   CURS/crsr, PAT /ppat, cicn/icl8/icl4/ICN#/ics8/ics4/ics#, NFNT/FONT,
//   clut/pltt, vers, STR /STR#, BNDL/FREF, SIZE, cfrg, PICT, snd , styl, TEXT
// - Pure-Swift Motorola 68000 disassembler for CODE/DRVR/WDEF/CDEF/MDEF/LDEF/INIT/cdev
//   with Classic Mac A-line Toolbox & OS trap annotations
// - 1-click Export (.wav, .png, .s, .txt, raw .bin) & Copy buttons
// - Shared ResourceViewerBody reused by both live AFP BrowserSession and HFS DiskImageSession.

import SwiftImGui
import CImGui
import AFPProtocol
import ClassicMacArchives
import Utilities
import Foundation

/// Top-level Resource Viewer window for live AFP `BrowserSession` files.
@MainActor
struct ResourceViewerDialog: Screen {
    let session: BrowserSession
    var appState: AppState? = nil

    @UIBuilder var body: Void {
        let state = session.resourceViewer
        if state.isOpen {
            let _ = { state.soundPlayer.updatePlaybackState() }()
            let vpWidth = UI.io.pointee.DisplaySize.x
            let viewerPos = PlatformBridge.initialWindowPosition(for: .resourceViewer, viewportWidth: vpWidth)
            Window("Resources — \(state.fileName)###rsrcviewer_\(session.id)",
                   open: state.$isOpen,
                   size: ImVec2(920, 580),
                   sizeCondition: .firstUseEver,
                   position: viewerPos,
                   positionCondition: .firstUseEver) { [self] in
                OnWindowFocused { [self] in
                    appState?._focusedWindow = .resourceViewer(session)
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    session.closeResourceViewer()
                }
                ResourceViewerBody(state: state)
            }
        } else if state.primaryTextureID != ImTextureID_Invalid || state.soundPlayer.isPlaying {
            let _ = { session.closeResourceViewer() }()
        }
    }
}

/// Reusable ResEdit-style 3-pane Resource Viewer body shared by `ResourceViewerDialog`
/// (live AFP files) and `DiskImageBrowserScreen` (HFS `.dsk`/`.img` files).
@MainActor
struct ResourceViewerBody: UIComponent {
    let state: ResourceViewerState

    func render() {
        renderBody()
    }

    @UIBuilder private func renderBody() -> Void {
        if state.isLoading {
            Spacing()
            Caption("Reading resource fork...")
            ProgressBar(fraction: -1.0, size: ImVec2(-1, 0))
        } else if state.rawForkData.isEmpty {
            Spacing()
            Caption("This file has no resource fork.")
        } else if !state.resourceTypes.isEmpty {
            renderStructuredBrowser()
        } else {
            renderRawHexFallback()
        }
    }

    @UIBuilder private func renderStructuredBrowser() -> Void {
        Text("Resource fork: \(Formatters.formatSize(Int64(state.rawForkData.count)))")
            .alignTextToFramePadding()
        SameLine(spacing: 12)
        Caption("\(state.resourceTypes.count) types, \(state.parsedResources.count) resources")
            .alignTextToFramePadding()

        Separator()

        ContentRegion { avail in
            let typesWidth: Float = 114
            let listWidth: Float = 178
            let previewWidth = max(240, avail.x - typesWidth - listWidth - 16)
            let paneHeight = max(160, avail.y)

            // Column 1: Resource Types ('CODE', 'DLOG', 'DITL', 'PICT', 'snd ', 'vers', ...)
            Child("##rsrc_types", size: ImVec2(typesWidth, paneHeight),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                let prevType = state.selectedTypeIndex
                ListFontScope { [self] in
                    SelectableList(count: state.resourceTypes.count,
                                   selection: state.$selectedTypeIndex) { [self] i in
                        let entry = state.resourceTypes[i]
                        Text("\(entry.type)  (\(entry.count))")
                    }
                    .typeAheadLabels { i in state.resourceTypes[i].type }
                }
                let _ = {
                    if state.selectedTypeIndex != prevType {
                        state.selectedResIndex = 0
                        state.updateSelectedResourcePreview()
                    }
                }()
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

            SameLine(spacing: 8)

            // Column 2: Resource IDs & Names for Selected Type
            let resources = state.resourcesForSelectedType()
            Child("##rsrc_ids", size: ImVec2(listWidth, paneHeight),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                let prevRes = state.selectedResIndex
                ListFontScope { [self] in
                    SelectableList(count: resources.count,
                                   selection: state.$selectedResIndex) { i in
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
                    if state.selectedResIndex != prevRes {
                        state.updateSelectedResourcePreview()
                    }
                }()
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

            SameLine(spacing: 8)

            // Column 3: Resource Inspector, Platinum CDEF 8 Tabs & Rich Previews
            Child("##rsrc_preview", size: ImVec2(previewWidth, paneHeight),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
                  windowFlags: ImGuiWindowFlags(ImGuiWindowFlags_NoScrollbar.rawValue | ImGuiWindowFlags_NoScrollWithMouse.rawValue)) { [self] in
                if let res = state.currentResource() {
                    renderInspectorHeader(res)
                    Spacing()
                    renderInspectorTabs(res)
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumWindowBgColor)
        }
    }

    // MARK: - Inspector Header & 1-Click Copy / Export Bar

    @UIBuilder private func renderInspectorHeader(_ res: ResourceFork.Resource) -> Void {
        Text("'\(res.type.stringValue)'  ID \(res.id), \(Formatters.formatSize(Int64(res.data.count)))")
            .alignTextToFramePadding()
        if let name = res.name, !name.isEmpty {
            SameLine(spacing: 10)
            Caption("\"\(name)\"").alignTextToFramePadding()
        }

        // Action bar: 1-click Copy + format-aware Export + Export Raw
        let showingHex = (state.decodedResource == nil || state.activeInspectorTab == 1)
        let copyText: String = if showingHex {
            state.selectedHexDump
        } else if !state.selectedFormattedText.isEmpty {
            state.selectedFormattedText
        } else {
            state.selectedHexDump
        }
        let copyLabel = state.isShowingCopyFeedback(tag: "copy_main")
            ? "Copied!###rsrc_copy"
            : (showingHex ? "Copy Hex###rsrc_copy" : "Copy Text###rsrc_copy")

        Button(copyLabel, size: ImVec2(88, 0)) { [self] in
            state.copyToClipboard(copyText, tag: "copy_main")
        }

        if case .sound(let sound) = state.decodedResource {
            SameLine(spacing: 6)
            Button("Export WAV...", size: ImVec2(106, 0)) { [self] in
                state.exportCurrentWAV(sound: sound, res: res)
            }
        } else if state.canExportPNG {
            SameLine(spacing: 6)
            Button("Export PNG...", size: ImVec2(104, 0)) { [self] in
                state.exportCurrentPNG(for: res)
            }
        } else if case .code68k(let disasm) = state.decodedResource {
            SameLine(spacing: 6)
            Button("Export .s...", size: ImVec2(92, 0)) { [self] in
                state.exportText(disasm.formattedAssembly(), res: res, ext: "s", title: "Export 68K Disassembly")
            }
        } else if !state.selectedFormattedText.isEmpty {
            SameLine(spacing: 6)
            Button("Export .txt...", size: ImVec2(96, 0)) { [self] in
                state.exportText(state.selectedFormattedText, res: res, ext: "txt", title: "Export Decoded Resource")
            }
        }

        SameLine(spacing: 6)
        Button("Export Raw...", size: ImVec2(96, 0)) { [self] in
            state.exportRawBytes(for: res)
        }

        if showingHex {
            SameLine(spacing: 6)
            Button("Export Hex...", size: ImVec2(96, 0)) { [self] in
                state.exportText(MacResourceDecoder.formatHexDump(res.data, limit: res.data.count), res: res, ext: "txt", title: "Export Hex Dump")
            }
        }
    }

    // MARK: - Platinum CDEF 8 Tabbed Inspector Pane

    @UIBuilder private func renderInspectorTabs(_ res: ResourceFork.Resource) -> Void {
        let hasStructured = (state.decodedResource != nil)
        let primaryTabTitle: String = {
            if case .code68k = state.decodedResource { return "68K Disassembly" }
            return "Preview"
        }()

        if hasStructured {
            let tabs = [primaryTabTitle, "Hex Dump"]
            let _ = {
                if state.activeInspectorTab < 0 || Int(state.activeInspectorTab) >= tabs.count {
                    state.activeInspectorTab = 0
                }
            }()
            ContentRegion { avail in
                PlatinumTabView("##rsrc_tabs", tabs: tabs, selection: state.$activeInspectorTab, width: avail.x, height: max(120, avail.y)) { [self] in
                    if state.activeInspectorTab == 0, let decoded = state.decodedResource {
                        // Self-scrolling views (68K disassembly table, PICT, plain text) own
                        // their own flush scrollbars; multi-section views scroll cleanly with zero extra padding.
                        switch decoded {
                        case .code68k, .pict, .plainText, .styledText:
                            renderDecodedPreview(decoded, res: res)
                        default:
                            Child("##rsrc_tab_scroll", size: ImVec2(-1, -1)) { [self] in
                                renderDecodedPreview(decoded, res: res)
                            }
                            .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))
                        }
                    } else {
                        renderHexDumpWell(res)
                    }
                }
            }
        } else {
            renderHexDumpWell(res)
        }
    }

    // MARK: - Decoded Preview Dispatcher

    @UIBuilder private func renderDecodedPreview(_ decoded: DecodedMacResource, res: ResourceFork.Resource) -> Void {
        switch decoded {
        case .dlog(let dlog, let ditl):
            ResourceViewerPreviews.renderDLOG(dlog, ditl: ditl, state: state)
        case .ditl(let ditl):
            ResourceViewerPreviews.renderDITL(ditl, state: state)
        case .alrt(let alrt, let ditl):
            ResourceViewerPreviews.renderALRT(alrt, ditl: ditl, state: state)
        case .wind(let wind):
            ResourceViewerPreviews.renderWIND(wind)
        case .menu(let menu):
            ResourceViewerPreviews.renderMENU(menu)
        case .mbar(let mbar, let menus):
            ResourceViewerPreviews.renderMBAR(mbar, menus: menus)
        case .curs(let curs):
            ResourceViewerPreviews.renderCursor(
                width: curs.width,
                height: curs.height,
                pixelSize: 1,
                hotspot: curs.hotspot,
                invertedPixels: curs.invertedPixelCount,
                state: state
            )
        case .crsr(let crsr):
            ResourceViewerPreviews.renderCursor(
                width: crsr.width,
                height: crsr.height,
                pixelSize: crsr.pixelSize,
                hotspot: crsr.hotspot,
                invertedPixels: crsr.monochromeFallback.invertedPixelCount,
                state: state
            )
        case .pat(let pat):
            let hexRows = pat.rows.map { $0.hex(2) }.joined(separator: " ")
            ResourceViewerPreviews.renderPattern(
                tileWidth: 8,
                tileHeight: 8,
                pixelSize: 1,
                subtitle: "Pattern bytes: \(hexRows)",
                state: state
            )
        case .ppat(let ppat):
            ResourceViewerPreviews.renderPattern(
                tileWidth: ppat.width,
                tileHeight: ppat.height,
                pixelSize: ppat.pixelSize,
                subtitle: "Color PixPat (type \(ppat.patternType), \(ppat.colorTable?.entries.count ?? 0) colors)",
                state: state
            )
        case .cicn(let cicn):
            ResourceViewerPreviews.renderIconAndMask(
                width: cicn.width,
                height: cicn.height,
                subtitle: "Color Icon ('cicn', \(cicn.pixelSize)-bit, \(cicn.colorTable?.entries.count ?? 0) colors + 1-bit mask)",
                state: state
            )
        case .icon(let icon, let mask):
            ResourceViewerPreviews.renderIconAndMask(
                width: icon.width,
                height: icon.height,
                subtitle: "Icon Family ('\(res.type.stringValue)')\(mask != nil ? " with 1-bit mask" : "")",
                state: state
            )
        case .font(let font):
            ResourceViewerPreviews.renderFont(font, state: state)
        case .clut(let clut):
            ResourceViewerPreviews.renderCLUT(clut, state: state)
        case .pltt(let pltt):
            ResourceViewerPreviews.renderPLTT(pltt, state: state)
        case .vers(let vers):
            ResourceViewerPreviews.renderVers(vers)
        case .str(let str):
            ResourceViewerPreviews.renderSTR(str)
        case .strList(let list):
            ResourceViewerPreviews.renderSTRList(list)
        case .bndl(let bndl):
            ResourceViewerPreviews.renderBNDL(bndl)
        case .fref(let fref):
            ResourceViewerPreviews.renderFREF(fref)
        case .size(let size):
            ResourceViewerPreviews.renderSIZE(size)
        case .cfrg(let cfrg):
            ResourceViewerPreviews.renderCFRG(cfrg)
        case .code68k(let disasm):
            ResourceViewerPreviews.renderDisassembly(disasm, state: state)
        case .sound(let sound):
            renderSoundPreview(sound: sound, res: res)
        case .pict(let pict):
            renderPICTPreview(pict: pict)
        case .styledText(let records, let doc):
            renderStyledTextPreview(records: records, document: doc)
        case .plainText(let text):
            renderPlainTextPreview(text)
        }
    }

    // MARK: - 'snd ' Sound Player & Waveform Preview

    @UIBuilder private func renderSoundPreview(sound: DecodedMacSound, res: ResourceFork.Resource) -> Void {
        let player = state.soundPlayer
        let channelLabel = sound.channels == 1 ? "Mono" : (sound.channels == 2 ? "Stereo" : "\(sound.channels) ch")
        let rateLabel = "\(Formatters.formatNumber(Int64(sound.sampleRate.rounded()))) Hz"
        let durationLabel = "\(sound.duration.fixed(2)) s"

        GenevaScope {
            Text("Format \(sound.format) (\(sound.headerKind.rawValue)), \(sound.encoding)")
            Caption("\(rateLabel), \(channelLabel), \(durationLabel), \(Formatters.formatNumber(Int64(sound.frameCount))) frames")
        }

        Spacing()

        ContentRegion { avail in
            SoundWaveformView(
                peaks: state.soundPeaks,
                width: max(160, avail.x - 4),
                height: 96,
                isPlaying: player.isPlaying,
                progress: player.progress
            )
        }

        Spacing()

        if player.isPlaying {
            Button("Stop", size: ImVec2(82, 0)) { [self] in
                state.soundPlayer.stop()
            }
        } else {
            Button("Play", size: ImVec2(82, 0)) { [self] in
                state.soundPlayer.play(sound)
            }
        }

        if player.isPlaying {
            SameLine(spacing: 12)
            Caption("Playing \(player.currentTime.fixed(2)) / \(sound.duration.fixed(2)) s")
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

    @UIBuilder private func renderPICTPreview(pict: DecodedPICT) -> Void {
        let w = Int(state.primaryTextureSize.x)
        let h = Int(state.primaryTextureSize.y)
        let base = pict.isExtendedV2 ? "PICT v2 (Extended)" : "PICT v\(pict.version)"
        let verLabel = pict.embeddedImageFormat.map { "\(base), \($0)" } ?? base

        Caption("\(verLabel), \(w) x \(h) px")
            .alignTextToFramePadding()
        SameLine(spacing: 10)
        Checkbox("Fit", value: state.$pictFitToWindow)

        Spacing()

        if state.primaryTextureID != ImTextureID_Invalid {
            ContentRegion { avail in
                let imgW = max(1, state.primaryTextureSize.x)
                let imgH = max(1, state.primaryTextureSize.y)
                let scale: Float = if state.pictFitToWindow {
                    min(1.0, min(max(32, avail.x - 8) / imgW, max(32, avail.y - 8) / imgH))
                } else {
                    1.0
                }
                let drawW = imgW * scale
                let drawH = imgH * scale
                let boxH = max(120, avail.y - 4)
                Child("##rsrc_pict_scroll", size: ImVec2(-1, boxH),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
                      windowFlags: ImGuiWindowFlags(ImGuiWindowFlags_HorizontalScrollbar.rawValue)) { [self] in
                    ContentRegion { inner in
                        let padX = max(4, (inner.x - drawW) / 2)
                        let padY = max(4, (inner.y - drawH) / 2)
                        SetCursorPos(ImVec2(padX, padY))
                        Image(textureID: state.primaryTextureID, size: ImVec2(drawW, drawH))
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            }
        }
    }

    // MARK: - SimpleText 'styl' & Plain 'TEXT' Preview

    @UIBuilder private func renderStyledTextPreview(
        records: [MacStyleRecord],
        document: DecodedMacStyledText?
    ) -> Void {
        Caption("\(records.count) style \(records.count == 1 ? "run" : "runs")")
            .alignTextToFramePadding()

        if document != nil {
            SameLine(spacing: 12)
            Checkbox("Style Table", value: state.$stylShowTable)
        }

        Spacing()

        if let doc = document, !state.stylShowTable {
            ContentRegion { avail in
                StyledTextView(document: doc, availableWidth: avail.x)
            }
        } else {
            let tableFlags = ImGuiTableFlags(
                PlatinumForm.tableFlags |
                Int32(ImGuiTableFlags_SizingStretchProp.rawValue)
            )
            ContentRegion { avail in
                ListFontScope {
                    Table("##styl_runs", columns: 5, flags: tableFlags, outerSize: ImVec2(avail.x, max(120, avail.y))) {
                        TableSetupColumn("Offset", flags: 0, initWidthOrWeight: 0.11)
                        TableSetupColumn("Font", flags: 0, initWidthOrWeight: 0.24)
                        TableSetupColumn("Size", flags: 0, initWidthOrWeight: 0.12)
                        TableSetupColumn("Style", flags: 0, initWidthOrWeight: 0.27)
                        TableSetupColumn("Color", flags: 0, initWidthOrWeight: 0.26)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<records.count) { i in
                            let rec = records[i]
                            TableNextRow()
                            TableNextColumn(); Text("\(rec.startChar)")
                            TableNextColumn(); Text(rec.fontName)
                            TableNextColumn(); Text("\(rec.fontSize) pt")
                            TableNextColumn(); Text(rec.face.label)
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
    }

    @UIBuilder private func renderPlainTextPreview(_ text: String) -> Void {
        ContentRegion { avail in
            Child("##rsrc_plain_text", size: ImVec2(-1, max(120, avail.y - 4)),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                GenevaScope {
                    TextWrapped(text)
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        }
    }

    // MARK: - Hex Dump Well

    @UIBuilder private func renderHexDumpWell(_ res: ResourceFork.Resource) -> Void {
        ContentRegion { avail in
            Child("##rsrc_hex_scroll", size: ImVec2(-1, max(120, avail.y - 4)),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                MonospaceScope {
                    Text(state.selectedHexDump)
                }
                if res.data.count > 8192 {
                    Spacing()
                    Caption("... \(res.data.count - 8192) more bytes not shown (use Export Hex... or Export Raw...) ...")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        }
    }

    @UIBuilder private func renderRawHexFallback() -> Void {
        Text("Resource fork size: \(Formatters.formatSize(Int64(state.rawForkData.count))) (raw bytes)")
        Separator()

        let paneHeight = max(120, UI.usableContentRegionAvail.y)
        Child("##hexdump", size: ImVec2(-1, paneHeight),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
            MonospaceScope {
                Text(state.forkHexDump)
            }
            if state.rawForkData.count > 8192 {
                Spacing()
                Caption("... \(state.rawForkData.count - 8192) more bytes not shown ...")
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }
}
