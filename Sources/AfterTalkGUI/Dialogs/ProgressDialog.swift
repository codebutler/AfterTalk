// ProgressDialog.swift
// AfterTalkGUI
//
// Mac OS 9 Platinum file transfer progress window with byte/rate readout and Cancel button

import SwiftImGui
import CImGui

@MainActor
struct ProgressDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        if session.isTransferring {
            Window("\(session.transferStatusLabel)###progress_\(session.id)",
                   size: ImVec2(360, 0),
                   sizeCondition: .always,
                   flags: ImGuiWindowFlags(
                ImGuiWindowFlags_NoResize.rawValue |
                ImGuiWindowFlags_NoCollapse.rawValue |
                ImGuiWindowFlags_NoScrollbar.rawValue |
                ImGuiWindowFlags_NoScrollWithMouse.rawValue |
                ImGuiWindowFlags_AlwaysAutoResize.rawValue
            )) { [self] in
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    session.cancelTransfer()
                }

                Text(session.transferFileName)
                if !session.transferDetailText.isEmpty {
                    Caption(session.transferDetailText, wrapped: true)
                }
                Spacing()
                ProgressBar(fraction: session.transferProgress, size: ImVec2(-1, 16), overlay: "")
                Spacing()

                let statsText: String = {
                    let doneStr = Formatters.formatSize(session.transferBytesDone)
                    let totalStr = session.transferBytesTotal > 0
                        ? " of \(Formatters.formatSize(session.transferBytesTotal))"
                        : ""
                    let rateStr: String = if session.transferRateBytesPerSec >= 1024 {
                        " (\(Formatters.formatSize(Int64(session.transferRateBytesPerSec)))/s)"
                    } else {
                        ""
                    }
                    return "\(doneStr)\(totalStr)\(rateStr)"
                }()

                let rowStartX = UI.cursorPos.x
                let availW = UI.contentRegionAvail.x
                Caption(statsText).alignTextToFramePadding()
                let stopW: Float = 78
                SameLine(offsetFromStartX: max(UI.cursorPos.x + 12, rowStartX + availW - stopW))
                Button("Stop", size: ImVec2(stopW, 0)) { [self] in
                    session.cancelTransfer()
                }
            }
            .dialogPadding()
        }
    }
}
