// ResourceViewerDialog.swift
// AfterTalkGUI
//
// ResEdit-style Classic Mac Resource Fork browser:
// Lists resource types & IDs, previews icons (ICN#/icl8/icl4/ics#/ics8/ics4),
// decodes vers/STR /STR#/TEXT in MacRoman, and displays hex/ASCII dumps.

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
            Window("Resources — \(session.resourceViewerFileName)###rsrcviewer_\(session.id)",
                   open: session.$showResourceViewer,
                   size: ImVec2(680, 440),
                   sizeCondition: .firstUseEver) { [self] in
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
        } else if session.resourceViewerPreviewTextureID != ImTextureID_Invalid {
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
            let previewWidth = max(160, avail.x - typesWidth - listWidth - 16)
            let paneHeight = max(120, avail.y - UI.windowBottomGutter)

            // Column 1: Resource Types (e.g. 'vers', 'ICN#', 'STR#')
            Child("##rsrc_types", size: ImVec2(typesWidth, paneHeight),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                let prevType = session.resourceViewerSelectedTypeIndex
                ListFontScope { [self] in
                    SelectableList(count: session.resourceViewerTypes.count,
                                   selection: session.$resourceViewerSelectedTypeIndex) { [self] i in
                        let entry = session.resourceViewerTypes[i]
                        Text("\(entry.type)  (\(entry.count))")
                    }
                }
                let _ = {
                    if session.resourceViewerSelectedTypeIndex != prevType {
                        session.resourceViewerSelectedResIndex = 0
                        session.updateSelectedResourcePreview()
                    }
                }()
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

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
                }
                let _ = {
                    if session.resourceViewerSelectedResIndex != prevRes {
                        session.updateSelectedResourcePreview()
                    }
                }()
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

            SameLine(spacing: 8)

            // Column 3: Resource Inspector & Preview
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

                    // Live Classic Mac icon preview if decoded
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
                        if session.resourceViewerShowHex {
                            Separator()
                            Spacing()
                            MonospaceScope {
                                Text(session.resourceViewerSelectedHex)
                            }
                        }
                    } else if !session.resourceViewerSelectedDecoded.isEmpty && !session.resourceViewerShowHex {
                        GenevaScope {
                            TextWrapped(session.resourceViewerSelectedDecoded)
                        }
                    } else {
                        MonospaceScope {
                            Text(session.resourceViewerSelectedHex)
                        }
                        if res.data.count > 8192 {
                            Spacing()
                            Caption("... \(res.data.count - 8192) more bytes not shown ...")
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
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
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
    }
}
