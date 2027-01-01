// ChatRoomScreen.swift
// AfterTalkGUI
//
// A chat room: what people wrote, who is there, and a field to write in.

import AfterTalkChat
import CImGui
import Foundation
import SwiftImGui

@MainActor
struct ChatRoomScreen: Screen {
    let window: ChatWindow
    let appState: AppState

    private var peopleWidth: Float { window.isLobby ? 210 : 150 }
    private static let buttonWidth: Float = 84
    private static let nicknameDialog = "Join Chat Room"

    private var service: ChatRoomService { appState.chatRoomService }

    @UIBuilder var body: Void {
        Window("\(window.windowTitle)\(window.windowID)",
               style: .utility,
               open: window.$isOpen,
               size: ImVec2(580, 380),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(420, 240)) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .chatRoom(window) }

            if window.isLobby {
                PlatinumBanner(
                    id: "lobby_note", icon: .texture(SystemIconTextures.shared.peers16),
                    headline: LobbyRoom.noteHeadline, detail: LobbyRoom.noteDetail
                )
                Spacing()
            }

            ContentRegion { [self] avail in
                let gap = UI.itemSpacing.y
                let height = max(80, avail.y - UI.frameHeight - gap * 2)
                transcript(size: ImVec2(avail.x - peopleWidth - 8, height))
                SameLine(spacing: 8)
                Group { [self] in
                    if window.isLobby {
                        people(size: ImVec2(peopleWidth, height - UI.frameHeight - gap))
                        linkButton
                    } else {
                        people(size: ImVec2(peopleWidth, height))
                    }
                }
                Spacing()
                messageRow(width: avail.x)
            }

            nicknameModal
            linkQuestion
        }
    }

    @UIBuilder private var linkButton: Void {
        let computer = window.computer(at: Int(window.selectedPerson))
        ListButtonBar(id: "chat_people", width: peopleWidth, others: [
            ListButtonBar.Item(
                "Ask to Link...", enabled: computer != nil,
                tooltip: "Asks the selected computer to become a trusted peer, to share files and printers."
            ) { [self] in
                if let computer { window.askAboutLink(to: computer) }
            },
        ])
    }

    @UIBuilder private var linkQuestion: Void {
        AlertModal(name: "Ask to Link\(window.windowID)", trigger: window.$asksLink) { [self] in
            let computer = window.linkTarget
            return Alert(
                icon: .picture(SystemIconTextures.shared.peers32),
                message: "Ask \"\(EmojiPictures.readable(computer?.name ?? ""))\" to link with this computer?",
                detail: "Only its user sees this request, with your name and the peer code of this computer. "
                    + "If the user approves, the two computers are trusted peers, and share files and printers as set in Peers.",
                action: Alert.Action(title: "Ask", isEnabled: computer != nil) { [self] in
                    if let computer { service.askToLink(computer, from: window) }
                },
                dismiss: {}
            )
        }
    }

    @UIBuilder private func transcript(size: ImVec2) -> Void {
        ListWell("##chat_lines", size: size) { [self] in
            let _ = window.updateTranscript()
            SelectableText(
                "##chat_text", .styled(window.transcript.text), width: UI.contentRegionAvail.x,
                state: window.transcriptState
            )
            if window.scrollsToEnd {
                ScrollHereY(1.0)
                let _ = { window.scrollsToEnd = false }()
            }
        }
    }

    @UIBuilder private func people(size: ImVec2) -> Void {
        PlainList("##chat_people", count: window.people.count, selection: window.$selectedPerson, size: size) { [self] i in
            let row = window.people[i]
            let icons = SystemIconTextures.shared
            let indent: Float = row.kind == .member ? 18 : 0
            let iconWidth: Float = window.isLobby ? 22 : 0
            if indent > 0 { SetCursorPosX(UI.cursorPos.x + indent) }
            if iconWidth > 0 { PlainListIcon(row.kind == .computer ? icons.monitor16 : icons.peer16) }
            Text(TextFit.line(row.name, font: AppFonts.genevaList, maxWidth: size.x - 16 - indent - iconWidth))
                .tooltip(row.detail)
        }
        .typeAheadLabels { [self] i in window.people[i].name }
        .rowContextMenu { [self] i in
            if let computer = window.computer(at: i) {
                MenuItem("Ask to Link...") { [self] in window.askAboutLink(to: computer) }
            }
        }
    }

    @UIBuilder private func messageRow(width: Float) -> Void {
        if case .ended = window.phase {
            BeginDisabled(true) { field(width: width) }
            SameLine(spacing: 8)
            Button("Join Again", size: ImVec2(Self.buttonWidth, 0)) { [self] in service.join(window) }
        } else {
            BeginDisabled(window.phase != .joined) { field(width: width) }
            SameLine(spacing: 8)
            BeginDisabled(!window.canSend) { [self] in
                Button("Send", size: ImVec2(Self.buttonWidth, 0)) { [self] in send() }
                    .isDefault(window.canSend)
            }
        }
    }

    @UIBuilder private func field(width: Float) -> Void {
        SetNextItemWidth(width - Self.buttonWidth - EmojiButton.size.x - 20)
        if window.focusesField, window.phase == .joined {
            SetKeyboardFocusHere()
            let _ = { window.focusesField = false }()
        }
        InputText(
            "##chat_message\(window.fieldVersion)",
            text: window.$draft,
            bufferSize: GlobalTalkChat.maxTextLength * 4
        )
        .onAlways { [self] in window.emojiInput.edit($0) }
        .onSubmit { [self] in send() }
        SameLine(spacing: 8)
        EmojiButton(id: "##chat_emoji", input: window.emojiInput) { [self] in window.focusesField = true }
    }

    private func send() {
        service.send(from: window)
        // Return or a click takes the focus away, but the next message goes in the same field.
        window.focusesField = true
    }

    @UIBuilder private var nicknameModal: Void {
        OpenPopupTrigger(Self.nicknameDialog, trigger: window.$asksNickname)
        PopupModal(Self.nicknameDialog,
                   size: ImVec2(330, 0),
                   sizeCondition: .always,
                   onDismiss: { [self] in window.isOpen = false }) { [self] in
            let nickname = window.nicknameDraft
            let isUsable = ChatRoomService.isUsable(nickname: nickname, in: window)
            let join = { [self] in
                guard ChatRoomService.isUsable(nickname: window.nicknameDraft, in: window) else { return }
                CloseCurrentPopup.now()
                service.join(window, as: window.nicknameDraft)
            }
            TextWrapped("Your name in \(window.isLobby ? "the Lobby" : "\"\(window.title)\"") and other chat rooms:")
            if UI.isWindowAppearing { SetKeyboardFocusHere() }
            SetNextItemWidth(-1)
            InputText("##chat_nickname", text: window.$nicknameDraft)
                .onSubmit { join() }
            Caption("Up to \(GlobalTalkChat.maxNicknameLength) characters that a classic Mac can show.")
            DialogButtonBar(trailing: [
                DialogButton("Cancel", minWidth: 82) { [self] in
                    CloseCurrentPopup.now()
                    window.isOpen = false
                },
                DialogButton("Join", minWidth: 82, enabled: isUsable, isDefault: true) { join() },
            ])
        }
    }
}
