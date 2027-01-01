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

    private var peopleWidth: Float { window.correspondent != nil ? 0 : window.isLobby ? 210 : 150 }
    private static let buttonWidth: Float = 84
    private static let reactions = [
        (emoji: "👍", name: "Thumbs Up"), (emoji: "👎", name: "Thumbs Down"), (emoji: "😂", name: "Laughing"), (emoji: "🎉", name: "Party"),
        (emoji: "😮", name: "Surprised"), (emoji: "😢", name: "Sad"), (emoji: "👀", name: "Looking"), (emoji: "🙏", name: "Thanks"),
    ]
    private static let nicknameDialog = "Join Chat Room"

    private var service: ChatRoomService { appState.chatRoomService }

    @UIBuilder var body: Void {
        Window("\(window.windowTitle)\(window.windowID)",
               style: .utility,
               open: window.$isOpen,
               size: ImVec2(580, 380),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(420, 240),
               takesFocus: !window.opensBehind) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .chatRoom(window) }

            if window.isLobby {
                PlatinumBanner(
                    id: "lobby_note", icon: .texture(SystemIconTextures.shared.peers16),
                    headline: LobbyRoom.noteHeadline, detail: LobbyRoom.noteDetail
                )
                Spacing()
            } else if let person = window.correspondent {
                personBanner(person)
            }

            ContentRegion { [self] avail in
                let gap = UI.itemSpacing.y
                let height = max(80, avail.y - UI.frameHeight - gap * 2)
                transcript(size: ImVec2(avail.x - (peopleWidth > 0 ? peopleWidth + 8 : 0), height))
                if peopleWidth > 0 {
                    SameLine(spacing: 8)
                    Group { [self] in
                        if window.isLobby {
                            people(size: ImVec2(peopleWidth, height - UI.frameHeight - gap))
                            personButtons
                        } else {
                            people(size: ImVec2(peopleWidth, height))
                        }
                    }
                }
                Spacing()
                messageRow(width: avail.x)
            }

            nicknameModal
            LinkQuestion(id: window.windowID, computer: window.linkTarget, trigger: window.$asksLink) { [self] in
                service.askToLink($0, from: window)
            }
        }
    }

    /// Says that the user should not trust the other computer, also for someone at a vintage Mac behind it.
    @UIBuilder private func personBanner(_ person: ChatCorrespondent) -> Void {
        let id = person.address.node
        let name = EmojiPictures.readable(person.node)
        if service.isBlocked(id) {
            let actions = [PlatinumBannerAction("Unblock") { [self] in service.setBlocked(false, id, name: person.node) }]
            PlatinumBanner(
                id: "chat_blocked", icon: .caution,
                headline: PlatinumBanner.line(name, actions: actions) { "\($0) is blocked." }, actions: actions
            )
            Spacing()
        } else if !service.isPeer(id) {
            let actions = [
                PlatinumBannerAction("Trust...") { [self] in window.askAboutLink(to: .init(id: id, name: person.node)) },
                PlatinumBannerAction("Block", tooltip: "Hides everything that comes from \(name). Its user is not told.") { [self] in
                    service.setBlocked(true, id, name: person.node)
                },
            ]
            PlatinumBanner(
                id: "chat_stranger", icon: .caution,
                headline: PlatinumBanner.line(name, actions: actions) { "\($0) is not a trusted peer." }, actions: actions
            )
            Spacing()
        }
    }

    @UIBuilder private var personButtons: Void {
        let row = Int(window.selectedPerson)
        let computer = window.computer(at: row), person = window.correspondent(at: row)
        ListButtonBar(id: "chat_people", width: peopleWidth, others: [
            ListButtonBar.Item(
                "Message...", enabled: person != nil,
                tooltip: "Writes to the selected person alone. They need AfterTalk."
            ) { [self] in
                if let person { service.openConversation(with: person) }
            },
            ListButtonBar.Item(
                "Trust...", enabled: computer.map { !service.isPeer($0.id) } ?? false,
                tooltip: "Makes the selected computer a trusted peer, to share files and printers, once the person there agrees."
            ) { [self] in
                if let computer { window.askAboutLink(to: computer) }
            },
        ])
    }

    @UIBuilder private func transcript(size: ImVec2) -> Void {
        ListWell("##chat_lines", size: size) { [self] in
            let _ = window.updateTranscript(isAtEnd: UI.isScrolledToEnd)
            SelectableText(
                "##chat_text", .styled(window.transcript.text), width: UI.contentRegionAvail.x,
                state: window.transcriptState
            )
            .menu { [self] in
                let quote = window.quote(atParagraph: window.transcriptState.menuParagraph)
                MenuItem("Reply", enabled: quote != nil) { [self] in
                    window.answered = quote
                    window.notice = ""
                    window.focusesField = true
                }
                Menu("React", enabled: quote != nil) {
                    ForEachIndex(Self.reactions.indices) { i in
                        MenuItem("\(Self.reactions[i].emoji)  \(Self.reactions[i].name)") { [self] in
                            if let quote { service.react(Self.reactions[i].emoji, to: quote.line, in: window) }
                        }
                    }
                }
            }
            if window.answered != nil {
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    window.answered = nil
                    window.focusesField = true
                }
            }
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
        .onDoubleClick { [self] i in
            if let person = window.correspondent(at: i) { service.openConversation(with: person) }
        }
        .rowContextMenu { [self] i in
            if let nickname = window.people.indices.contains(i) ? window.people[i].nickname : nil {
                MenuItem("Mention in Message", enabled: window.phase == .joined) { [self] in
                    window.emojiInput.insert("@\(nickname) ")
                    window.focusesField = true
                }
                if window.computer(at: i) != nil { Separator() }
            }
            if let computer = window.computer(at: i) {
                let person = window.correspondent(at: i), isBlocked = service.isBlocked(computer.id)
                MenuItem("Message...", enabled: person != nil) { [self] in
                    if let person { service.openConversation(with: person) }
                }
                MenuItem("Trust...", enabled: !isBlocked && !service.isPeer(computer.id)) { [self] in
                    window.askAboutLink(to: computer)
                }
                Separator()
                MenuItem("\(isBlocked ? "Unblock" : "Block") \(EmojiPictures.readable(computer.name))") { [self] in
                    service.setBlocked(!isBlocked, computer.id, name: computer.name)
                }
            }
            if window.people.indices.contains(i) {
                let row = window.people[i]
                if row.nickname != nil || row.computer != nil { Separator() }
                MenuItem("Get Info") { [self] in service.showInfo(about: row, in: window) }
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
        SetNextItemWidth(width - Self.buttonWidth - EmojiButton.size.x - StyleButtons.width - 28)
        if window.focusesField, window.phase == .joined {
            SetKeyboardFocusHere()
            let _ = { window.focusesField = false }()
        }
        let rowHeight = UI.frameHeight
        // Charcoal is bold already, so bold words would look like the others. Geneva is taller, and the row must stay as high.
        WithFont(AppFonts.genevaMedium) { [self] in
            InputText(
                "##chat_message\(window.fieldVersion)",
                text: window.$draft,
                bufferSize: GlobalTalkChat.maxTextLength * 4
            )
            .onAlways { [self] in
                window.emojiInput.edit($0)
                window.styleInput.edit($0)
            }
            .styled { [self] in window.styleInput.runs(of: $0) }
            .onSubmit { [self] in send() }
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_FramePadding.rawValue), ImVec2(4, max(0, (rowHeight - UI.fontSize) / 2)))
        }
        let _ = service.noteTyping(in: window)
        SameLine(spacing: 8)
        StyleButtons(id: "##chat_style", input: window.styleInput, isEnabled: window.canStyle) { [self] in window.focusesField = true }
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
            TextWrapped("Your name in \(window.isLobby || window.correspondent != nil ? "the Lobby" : "\"\(window.title)\"") and other chat rooms:")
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
