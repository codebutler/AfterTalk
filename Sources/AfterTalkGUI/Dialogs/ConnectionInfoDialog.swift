// ConnectionInfoDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum Volume & Connection Info window displaying server
// connection details, active shutdown status, and an AppleShare IP–style
// multi-column Platinum log table (Time | Type | Message) of all received AFP
// server messages so dismissed notices remain readable.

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
    @State var selectedNoticeID: UUID?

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

    private let contentWidth: Float = 448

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

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                entry.isOpen = false
            }

            Dummy(size: ImVec2(0, 2))

            // Classic Mac OS 9 Get Info header: 32x32 Volume icon + Volume & Server title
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

            // Connection & Volume metadata (right-aligned Charcoal labels + black Geneva values)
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
                let totalStr = Formatters.formatSize(Int64(clamping: volInfo.totalBytes))
                let freeStr = Formatters.formatSize(Int64(clamping: volInfo.freeBytes))
                infoRow("Capacity:", "\(totalStr) total, \(freeStr) available",
                        labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)
            }

            let statusText = notices.activeShutdown?.headline() ?? "Connected"
            infoRow("Status:", statusText,
                    labelRightX: labelRightX, valueX: valueX, labelFont: labelFont, valueFont: valueFont)

            Dummy(size: ImVec2(0, 6))
            Separator()
            Dummy(size: ImVec2(0, 4))

            // Server Messages header row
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
                            entry.selectedNoticeID = nil
                        }
                    }
                }
            }

            Dummy(size: ImVec2(0, 3))

            // Classic AppleShare IP–style multi-column Platinum table (Time | Type | Message)
            if history.isEmpty {
                Child("##conn_msg_empty_\(entry.windowID)",
                      size: ImVec2(-1, 168),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                    Dummy(size: ImVec2(0, 4))
                    SetCursorPosX(8)
                    WithFont(valueFont) {
                        TextDisabled("No server messages received during this session.")
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            } else {
                let ordered = Array(history.reversed())
                ListFontScope { [self] in
                    Table(
                        "##conn_msg_table_\(entry.windowID)",
                        columns: 3,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(-1, 168)
                    ) { [self] in
                        TableSetupColumn(
                            "Time",
                            flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                            initWidthOrWeight: 78
                        )
                        TableSetupColumn(
                            "Type",
                            flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                            initWidthOrWeight: 112
                        )
                        TableSetupColumn(
                            "Message",
                            flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue),
                            initWidthOrWeight: 1.0
                        )
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<ordered.count) { [self] idx in
                            let notice = ordered[idx]
                            let isSelected = (entry.selectedNoticeID == notice.id)
                            let textCol = UI.platinumRowTextColor(selected: isSelected)
                            let timeStr = Self.timeFormatter.string(from: notice.receivedAt)
                            let selFlags = ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue
                            )
                            let selBinding = Binding<Bool>(
                                get: { isSelected },
                                set: { if $0 { entry.selectedNoticeID = notice.id } }
                            )

                            TableNextRow()
                            if isSelected {
                                TableSetBgColor(
                                    target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                    color: UI.platinumRowHighlightU32()
                                )
                            }

                            TableNextColumn()
                            Selectable("\(timeStr)##msg_row_\(idx)", selected: selBinding, flags: selFlags)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(notice.categoryLabel)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(notice.summaryText)
                                .wrapped()
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }
            }

            Dummy(size: ImVec2(0, 4))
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
