// ProgressDialog.swift
// AfterTalkGUI

import SwiftImGui
import CImGui

@MainActor
struct ProgressDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        if session.isTransferring {
            SetNextWindowSize(ImVec2(300, 100))
                .condition(ImGuiCond(ImGuiCond_Always.rawValue))
            Window("Transferring...###progress_\(session.id)", flags: ImGuiWindowFlags(
                ImGuiWindowFlags_NoResize.rawValue |
                ImGuiWindowFlags_NoCollapse.rawValue
            )) {
                Text(session.transferFileName)
                ProgressBar(fraction: session.transferProgress, size: ImVec2(-1, 0))

                if !session.operationError.isEmpty {
                    TextWrapped(session.operationError)
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1, 0.2, 0.2, 1))
                }
            }
        }
    }
}
