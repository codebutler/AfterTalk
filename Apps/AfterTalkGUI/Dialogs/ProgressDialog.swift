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
            SetNextWindowSize(ImVec2(340, 0))
                .condition(ImGuiCond(ImGuiCond_Always.rawValue))
            Window("\(session.transferStatusLabel)###progress_\(session.id)", flags: ImGuiWindowFlags(
                ImGuiWindowFlags_NoResize.rawValue |
                ImGuiWindowFlags_NoCollapse.rawValue |
                ImGuiWindowFlags_AlwaysAutoResize.rawValue
            )) { [self] in
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    session.cancelTransfer()
                }

                Text(session.transferFileName)
                Spacing()
                ProgressBar(fraction: session.transferProgress, size: ImVec2(-1, 16), overlay: "")
                Spacing()

                let statsText: String = {
                    let doneStr = Formatters.formatSize(session.transferBytesDone)
                    let totalStr = session.transferBytesTotal > 0
                        ? " of \(Formatters.formatSize(session.transferBytesTotal))"
                        : ""
                    let rateStr: String = if session.transferRateBytesPerSec >= 1024 {
                        "  (\(Formatters.formatSize(Int64(session.transferRateBytesPerSec)))/s)"
                    } else {
                        ""
                    }
                    return "\(doneStr)\(totalStr)\(rateStr)"
                }()

                TextDisabled(statsText)
                SameLine(offsetFromStartX: max(180, UI.windowSize.x - 94))
                Button("Stop", size: ImVec2(78, 0)) { [self] in
                    session.cancelTransfer()
                }
                Spacing()
            }
        }
    }
}
