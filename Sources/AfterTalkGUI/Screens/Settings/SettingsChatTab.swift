// SettingsChatTab.swift
// AfterTalkGUI
//
// Settings pane for the chat room of this computer.

import AfterTalkChat
import AfterTalkClient
import CImGui
import Foundation
import SwiftImGui

extension SettingsScreen {
    // MARK: - Pane 15: Chat

    @UIBuilder func renderChatHeader(width: Float) -> Void {
        renderPaneHeader(
            id: "chat",
            icon: SystemIconTextures.shared.chat32,
            title: chat.isRunning ? "Chat Room is on." : chat.isStarting ? "Opening Chat Room..." : "Chat Room is off.",
            subtitle: chat.isRunning ? chat.statusLine
                : chat.isStarting ? "Registering the room on AppleTalk..."
                : "A room where Macs on your network talk to each other and to you.",
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open Chat Activity") { [self] in
                appState.openChatActivityWindow()
            },
            serviceControl: chat.isRunning ? .running { [self] in chat.stop() }
                : chat.isStarting ? .starting { [self] in chat.stop() }
                : .stopped(canStart: appState.canStartChatRoom) { [self] in appState.startChatRoom() }
        )
    }

    @UIBuilder func renderChatBody(width: Float) -> Void {
        let innerWidth: Float = width - 20
        let fieldX = PlatinumForm.labelColumnX(labels: ["Room Name:", "Nickname:"], startX: 0, gap: 10)
        let fieldWidth = max(140, innerWidth - fieldX)

        PlatinumGroupBox("Chat Room", width: width) { [self] in
            BeginDisabled(chat.isRunning || chat.isStarting) { [self] in
                Text("Room Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: fieldX)
                SetNextItemWidth(fieldWidth)
                InputText("##chat_room_name", text: Binding(
                    get: { chat.roomName },
                    set: { chat.roomName = $0; chat.persistConfig() }
                ))
            }
            if let problem = chat.problem { ErrorText(problem) }
        }

        Spacing()

        PlatinumGroupBox("You", width: width) { [self] in
            Text("Nickname:").alignTextToFramePadding()
            SameLine(offsetFromStartX: fieldX)
            SetNextItemWidth(fieldWidth)
            InputText("##chat_nickname", text: Binding(
                get: { chat.nickname },
                set: { chat.nickname = $0; chat.persistConfig() }
            ))
            Caption(
                "Your name in every room, also in the rooms of others. Rooms that you enter later use it.", wrapped: true
            )
            if !chat.nickname.isEmpty, !ChatRoomService.isUsable(nickname: chat.nickname) {
                ErrorText("Use at most \(GlobalTalkChat.maxNicknameLength) characters that a classic Mac can show.")
            }
        }

        #if !os(WASI)
        Spacing()

        PlatinumGroupBox("Lobby", width: width) { [self] in
            Checkbox("Show the Lobby", value: Binding(
                get: { appState.p2pService.lobbyEnabled },
                set: { appState.p2pService.lobbyEnabled = $0; appState.p2pService.applySettingsChanges() }
            ))
            Caption(
                "A room shared with your peers, and with their peers. Others see you only while its window is open. "
                    + "Macs on your network find it too.",
                wrapped: true
            )
        }
        #endif

        renderPaneError(chat.errorMessage.isEmpty ? chat.networkWarning : chat.errorMessage)

        renderBottomSoftwareLinks(
            prefix: "Classic Mac software:",
            links: [
                ExternalLinkItem(label: "GlobalTalk Chat (System 7+)", url: "https://github.com/kalleboo/GlobalTalk-Chat/releases"),
            ]
        )
    }
}
