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
                    Text(buildHexDump())

                    if session.resourceViewerData.count > 4096 {
                        Spacing()
                        TextDisabled("... \(session.resourceViewerData.count - 4096) more bytes not shown ...")
                    }
                }
            }
        }
    }

    private func buildHexDump() -> String {
        let data = session.resourceViewerData
        let displaySize = min(data.count, 4096)
        var lines: [String] = []

        var offset = 0
        while offset < displaySize {
            let lineEnd = min(offset + 16, displaySize)
            let lineBytes = data[offset..<lineEnd]

            var line = String(format: "%04X: ", offset)

            for (i, byte) in lineBytes.enumerated() {
                line += String(format: "%02X ", byte)
                if i == 7 { line += " " }
            }

            let missing = 16 - lineBytes.count
            if missing > 0 {
                for i in 0..<missing {
                    line += "   "
                    if lineBytes.count + i == 7 { line += " " }
                }
            }

            line += " "
            for byte in lineBytes {
                if byte >= 0x20 && byte <= 0x7E {
                    line += String(UnicodeScalar(byte))
                } else {
                    line += "."
                }
            }

            lines.append(line)
            offset += 16
        }

        return lines.joined(separator: "\n")
    }
}
