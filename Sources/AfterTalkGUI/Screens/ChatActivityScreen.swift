// ChatActivityScreen.swift
// AfterTalkGUI
//
// Who uses the chat room of this computer, and from which Mac.

import AfterTalkChat
import AfterTalkClient
import CImGui
import Foundation
import SwiftImGui

/// The Chat Activity window: one row for each login in the room of this computer.
@MainActor
struct ChatActivityScreen: Screen {
    let appState: AppState

    private var chat: ChatRoomService { appState.chatRoomService }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    @UIBuilder var body: Void {
        Window("Chat Activity\(AfterTalkWindowID.chatActivity)",
               style: .utility,
               open: appState.$showChatActivity,
               size: ImVec2(640, 320),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(500, 240),
               maxSize: ImVec2(1400, 1000)) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .chatActivity }

            ContentRegion { [self] avail in
                ServiceHeaderBar(
                    id: "chat_act",
                    icon: SystemIconTextures.shared.chat32,
                    title: chat.isRunning ? "Chat Room is on."
                        : chat.isStarting ? "Opening Chat Room..." : "Chat Room is off.",
                    subtitle: chat.isRunning ? chat.statusLine
                        : chat.isStarting ? "Registering the room on AppleTalk..."
                        : "Open the room here or in Settings > Chat.",
                    width: avail.x,
                    secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open Chat Settings") { [self] in
                        appState.openChatSettingsWindow()
                    },
                    serviceControl: chat.isRunning ? .running { [self] in chat.stop() }
                        : chat.isStarting ? .starting { [self] in chat.stop() }
                        : .stopped(canStart: appState.canStartChatRoom) { [self] in appState.startChatRoom() }
                )
            }

            let rows = rows
            ContentRegion { avail in
                let footerReserve: Float = 30
                ListTable(
                    "##chat_activity_table", columns: 5, size: ImVec2(avail.x, max(110, avail.y - footerReserve))
                ) {
                    TableSetupColumn("Name", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.4)
                    TableSetupColumn("Computer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.6)
                    TableSetupColumn("System", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 60)
                    TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 76)
                    TableSetupColumn("Last Active", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 78)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()
                    ForEachIndex(0..<rows.count) { i in
                        let row = rows[i]
                        TableNextRow()
                        for text in [row.name, row.computer, row.system, row.address, row.lastActive] {
                            TableNextColumn()
                            Text(text)
                        }
                    }
                }
            }

            Spacing()
            ContentRegion { [self] avail in
                let originX = UI.cursorPos.x
                let buttonWidth: Float = 130
                SetCursorPosX(max(originX, originX + avail.x - buttonWidth))
                BeginDisabled(!chat.isRunning) { [self] in
                    Button("Open Chat Window##chat_act_open", size: ImVec2(buttonWidth, 0)) { [self] in
                        chat.openOwnRoom()
                    }
                }
            }
        }
    }

    private struct Row {
        let name, computer, system, address, lastActive: String
    }

    private var rows: [Row] {
        guard let snapshot = chat.snapshot else { return [] }
        let users = Dictionary(snapshot.users.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return snapshot.sessions.map { session in
            let user = users[session.user]
            return Row(
                name: user?.nickname ?? session.login.nickname,
                computer: Self.computer(of: session),
                system: session.login.systemVersion ?? "",
                address: session.node.map { "\($0.network).\($0.node)" } ?? "",
                lastActive: user.map { Self.timeFormatter.string(from: $0.lastActive) } ?? ""
            )
        }
    }

    private static func computer(of session: ChatSession) -> String {
        guard session.node != nil else { return "This computer" }
        let login = session.login
        if !login.machineName.isEmpty { return login.machineName }
        return Int32(exactly: login.machine).flatMap(VintageHardwareIconCatalog.machineName) ?? "Unknown"
    }
}
