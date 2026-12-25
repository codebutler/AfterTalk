// ConnectionInfoDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum Volume & Connection Info window displaying server
// connection details, active shutdown status, and a scrollable history of all
// received AFP server messages so dismissed notices remain readable.

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol

/// State for an open Connection & Volume Info window.
@MainActor
final class ConnectionInfoEntry {
    let windowID = UUID()
    let session: BrowserSession
    let noticeState: ClientNoticeState
    @State var isOpen: Bool = true

    init(session: BrowserSession, noticeState: ClientNoticeState) {
        self.session = session
        self.noticeState = noticeState
    }
}

@MainActor
struct ConnectionInfoDialog: Screen {
    let entry: ConnectionInfoEntry
    var appState: AppState?

    private static let infoLabels = [
        "Server:", "Machine:", "Protocol:", "Volume:", "Capacity:", "Status:"
    ]

    private let contentWidth: Float = 368

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .medium
        return f
    }()

    @UIBuilder var body: Void {
        let session = entry.session
        let notices = entry.noticeState
        let labelFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let valueFont = AppFonts.genevaList ?? AppFonts.geneva
        let widestLabel = Self.infoLabels.map { UI.calcTextSize($0, font: labelFont).x }.max() ?? 72
        let labelRightX = PlatinumForm.windowPadX + widestLabel + 4
        let valueX = labelRightX + 8
        let rightEdgeX = PlatinumForm.windowPadX + contentWidth

        Window("\(session.volumeName) Info###conninfo_\(entry.windowID)",
               open: entry.$isOpen,
               contentSize: ImVec2(contentWidth, 0),
               flags: ImGuiWindowFlags(
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
            | ImGuiWindowFlags_NoScrollbar.rawValue
            | ImGuiWindowFlags_NoResize.rawValue
        )) { [self] in
            OnWindowFocused { [self] in
                appState?._focusedWindow = .connectionInfo(entry)
            }

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                entry.isOpen = false
            }

            Dummy(size: ImVec2(0, 2))

            // Header: 32x32 Volume icon + Volume & Server title
            SetCursorPosX(PlatinumForm.windowPadX + 10)
            Image(textureID: SystemIconTextures.shared.volume32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text(session.volumeName)
                Caption(session.serverName.isEmpty ? "AFP Server" : session.serverName)
            }

            Dummy(size: ImVec2(0, 4))
            Separator()
            Dummy(size: ImVec2(0, 4))

            // Connection & Volume metadata
            infoRow("Server:", session.serverName.isEmpty ? "Unknown" : session.serverName,
                    labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            if !notices.machineType.isEmpty && notices.machineType != "Unknown" {
                infoRow("Machine:", notices.machineType,
                        labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            }
            if !notices.afpVersionString.isEmpty {
                infoRow("Protocol:", notices.afpVersionString,
                        labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            }
            let volDisplay = session.isReadOnly ? "\(session.volumeName) (Read-Only)" : session.volumeName
            infoRow("Volume:", volDisplay,
                    labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)

            if let volInfo = session.volumeInfo, volInfo.totalBytes > 0 {
                let totalStr = Formatters.formatSize(Int64(volInfo.totalBytes))
                let freeStr = Formatters.formatSize(Int64(volInfo.freeBytes))
                infoRow("Capacity:", "\(totalStr) total, \(freeStr) available",
                        labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            }

            if let shutdown = notices.activeShutdown {
                rightAlignedLabel("Status:", rightX: labelRightX, font: labelFont)
                SameLine(offsetFromStartX: valueX)
                WithFont(valueFont) {
                    Text(shutdown.headline())
                        .wrapped()
                        .styleColor(
                            ImGuiCol(ImGuiCol_Text.rawValue),
                            shutdown.isServerCrash
                                ? ImVec4(0.65, 0.08, 0.08, 1.0)
                                : ImVec4(0.55, 0.32, 0.0, 1.0)
                        )
                }
            } else {
                infoRow("Status:", "Connected",
                        labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            }

            Dummy(size: ImVec2(0, 6))
            Separator()
            Dummy(size: ImVec2(0, 4))

            // Server Messages History header row
            let history = notices.history
            ContentRegion { avail in
                let startX = UI.cursorPos.x
                WithFont(labelFont) {
                    Text("Server Messages").alignTextToFramePadding()
                }
                SameLine(spacing: 8)
                Caption(PlatinumForm.plural(history.count, "message")).alignTextToFramePadding()

                let clearW: Float = 56
                SameLine(spacing: 0)
                SetCursorPosX(max(startX + 190, startX + avail.x - clearW))
                BeginDisabled(history.isEmpty) {
                    WithFont(AppFonts.geneva ?? labelFont) {
                        Button("Clear##clear_msg_\(entry.windowID)", size: ImVec2(clearW, 20)) {
                            notices.clearHistory()
                        }
                    }
                }
            }

            Dummy(size: ImVec2(0, 3))

            // Scrollable recessed white Platinum message log (newest first)
            Child("##conn_msg_log_\(entry.windowID)",
                  size: ImVec2(-1, 176),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                if history.isEmpty {
                    Dummy(size: ImVec2(0, 4))
                    SetCursorPosX(8)
                    WithFont(valueFont) {
                        TextDisabled("No server messages received during this session.")
                    }
                } else {
                    let ordered = Array(history.reversed())
                    ForEachIndex(0..<ordered.count) { [self] idx in
                        let notice = ordered[idx]
                        if idx > 0 {
                            Dummy(size: ImVec2(0, 3))
                            Separator()
                            Dummy(size: ImVec2(0, 3))
                        }
                        renderMessageRow(notice: notice, labelFont: labelFont, valueFont: valueFont)
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

            Dummy(size: ImVec2(0, 4))
        }
    }

    @UIBuilder private func renderMessageRow(
        notice: AFPServerNotice,
        labelFont: UnsafeMutablePointer<ImFont>?,
        valueFont: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        let timeStr = Self.timeFormatter.string(from: notice.receivedAt)
        let categoryColor: ImVec4 = notice.isWarning
            ? ImVec4(0.58, 0.25, 0.0, 1.0)
            : ImVec4(0.10, 0.18, 0.42, 1.0)

        ContentRegion { avail in
            let startX = UI.cursorPos.x
            WithFont(labelFont) {
                Text(notice.categoryLabel)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), categoryColor)
            }
            SameLine(spacing: 0)
            WithFont(AppFonts.geneva ?? valueFont) {
                let tw = UI.calcTextSize(timeStr, font: AppFonts.geneva ?? valueFont).x
                SetCursorPosX(max(startX + 120, startX + avail.x - tw - 2))
                TextDisabled(timeStr)
            }
        }

        WithFont(valueFont) {
            Text(notice.summaryText)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.08, 0.08, 0.08, 1.0))
        }
    }

    @UIBuilder private func rightAlignedLabel(
        _ label: String,
        rightX: Float,
        font: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        let width = UI.calcTextSize(label, font: font).x
        SetCursorPosX(max(PlatinumForm.windowPadX, rightX - width))
        WithFont(font) {
            Text(label)
        }
    }

    @UIBuilder private func infoRow(
        _ label: String,
        _ value: String,
        labelRightX: Float,
        valueX: Float,
        labelFont: UnsafeMutablePointer<ImFont>?,
        valueFont: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        rightAlignedLabel(label, rightX: labelRightX, font: labelFont)
        SameLine(offsetFromStartX: valueX)
        WithFont(valueFont) {
            TextWrapped(value)
        }
    }
}
