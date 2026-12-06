// ResourceViewerDialog.swift
// AfterTalkGUI
//
// Window that displays resource fork contents as a hex dump

import SwiftImGui
import CImGui
import AFPProtocol
import Foundation

@MainActor
struct ResourceViewerDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        if session.showResourceViewer {
            SetNextWindowSize(ImVec2(550, 400))
                .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
            Window("Resources - \(session.resourceViewerFileName)###rsrcviewer_\(session.id)",
                   open: session.$showResourceViewer,
                   flags: ImGuiWindowFlags(ImGuiWindowFlags_NoCollapse.rawValue)) {
                Text("Resource fork size: \(Formatters.formatSize(Int64(session.resourceViewerData.count)))")
                Separator()

                Child("##hexdump", size: ImVec2(-1, -1),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                    Text(session.resourceViewerHexDump)

                    if session.resourceViewerData.count > 4096 {
                        Spacing()
                        TextDisabled("... \(session.resourceViewerData.count - 4096) more bytes not shown ...")
                    }
                }
            }
        }
    }
}
