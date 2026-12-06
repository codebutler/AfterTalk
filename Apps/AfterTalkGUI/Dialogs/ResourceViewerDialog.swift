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

    @UIBuilder var body: Void {
        if session.showResourceViewer {
            SetNextWindowSize(ImVec2(680, 440))
                .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
            Window("Resources - \(session.resourceViewerFileName)###rsrcviewer_\(session.id)",
                   open: session.$showResourceViewer,
                   flags: ImGuiWindowFlags(ImGuiWindowFlags_NoCollapse.rawValue)) { [self] in
                if session.resourceViewerIsLoading {
                    Spacing()
                    TextDisabled("Reading resource fork...")
                    ProgressBar(fraction: -1.0, size: ImVec2(-1, 0))
                } else if session.resourceViewerData.isEmpty {
                    Spacing()
                    TextDisabled("This file has no resource fork.")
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
        let _ = { session.updateSelectedResourcePreview() }()

        HStack(spacing: 12) {
            Text("Resource fork: \(Formatters.formatSize(Int64(session.resourceViewerData.count)))")
            TextDisabled("\(session.resourceViewerTypes.count) types, \(session.resourceViewerParsed.count) resources")
            Checkbox("Show Hex", value: session.$resourceViewerShowHex)
        }
        Separator()

        ContentRegion { avail in
            let typesWidth: Float = 110
            let listWidth: Float = 175
            let previewWidth = max(160, avail.x - typesWidth - listWidth - 16)
            let paneHeight = max(120, avail.y - 16)

            // Column 1: Resource Types (e.g. 'vers', 'ICN#', 'STR#')
            Child("##rsrc_types", size: ImVec2(typesWidth, paneHeight),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                let prevType = session.resourceViewerSelectedTypeIndex
                SelectableList(count: session.resourceViewerTypes.count,
                               selection: session.$resourceViewerSelectedTypeIndex) { [self] i in
                    let entry = session.resourceViewerTypes[i]
                    Text("\(entry.type)  (\(entry.count))")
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
                SelectableList(count: resources.count,
                               selection: session.$resourceViewerSelectedResIndex) { i in
                    let r = resources[i]
                    let namePart = (r.name?.isEmpty == false) ? " \"\(r.name!)\"" : ""
                    Text("\(r.id)\(namePart)")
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
                        TextDisabled("Name: \(name)")
                    }
                    Separator()
                    Spacing()

                    // Live Classic Mac icon preview if decoded
                    if session.resourceViewerPreviewTextureID != ImTextureID_Invalid {
                        let w = session.resourceViewerPreviewImageSize.x
                        let h = session.resourceViewerPreviewImageSize.y
                        TextDisabled("Icon Preview (\(Int(w))x\(Int(h))):")
                        Spacing()
                        Image(textureID: session.resourceViewerPreviewTextureID, size: ImVec2(w * 2, h * 2))
                        SameLine(spacing: 16)
                        Image(textureID: session.resourceViewerPreviewTextureID, size: ImVec2(w, h))
                        Spacing()
                        if session.resourceViewerShowHex {
                            Separator()
                            Spacing()
                            Text(session.resourceViewerSelectedHex)
                        }
                    } else if !session.resourceViewerSelectedDecoded.isEmpty && !session.resourceViewerShowHex {
                        TextWrapped(session.resourceViewerSelectedDecoded)
                    } else {
                        Text(session.resourceViewerSelectedHex)
                        if res.data.count > 8192 {
                            Spacing()
                            TextDisabled("... \(res.data.count - 8192) more bytes not shown ...")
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

        Child("##hexdump", size: ImVec2(-1, -1),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
            Text(session.resourceViewerHexDump)
            if session.resourceViewerData.count > 8192 {
                Spacing()
                TextDisabled("... \(session.resourceViewerData.count - 8192) more bytes not shown ...")
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
    }
}
