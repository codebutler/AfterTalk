// TextViewerDialog.swift
// AfterTalkGUI
//
// Window that displays text file contents

import SwiftImGui
import CImGui
import AFPProtocol

@MainActor
struct TextViewerDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        if session.showTextViewer {
            let title = session.textViewerFileName.isEmpty ? "Text" : session.textViewerFileName
            SetNextWindowSize(ImVec2(450, 350))
                .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
            Window("\(title)###textviewer_\(session.id)",
                   open: session.$showTextViewer,
                   flags: ImGuiWindowFlags(ImGuiWindowFlags_NoCollapse.rawValue)) {
                Child("##textcontent", size: ImVec2(-1, -1),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                    Text(session.textViewerContent)
                }
            }
        }
    }
}
