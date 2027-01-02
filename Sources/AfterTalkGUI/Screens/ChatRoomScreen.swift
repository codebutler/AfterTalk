// ChatRoomScreen.swift
// AfterTalkGUI
//
// A chat room: what people wrote, who is there, and a field to write in.

import AfterTalkChat
import CImGui
import Foundation
import SwiftImGui

/// A chat room: what people wrote, who is there, and a field to write in.
@MainActor
struct ChatRoomScreen: Screen {
    let window: ChatWindow
    let appState: AppState

    private var peopleWidth: Float { window.correspondent != nil ? 0 : window.isLobby || window.isOwn ? 210 : 150 }
    private static let buttonWidth: Float = 84
    private static let reactions = [
        (emoji: "👍", name: "Thumbs Up"), (emoji: "👎", name: "Thumbs Down"), (emoji: "😂", name: "Laughing"), (emoji: "🎉", name: "Party"),
        (emoji: "😮", name: "Surprised"), (emoji: "😢", name: "Sad"), (emoji: "👀", name: "Looking"), (emoji: "🙏", name: "Thanks"),
    ]
    private static let pictureButtonSize = ImVec2(28, 22)
    private static let pictureDialog = "Send Picture"
    #if os(macOS)
    private static let showLabel = "Show in Finder"
    #else
    private static let showLabel = "Show in Folder"
    #endif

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
                    headline: LobbyRoom.note
                )
                Spacing()
            } else if let person = window.correspondent {
                personBanner(person)
                fileBanners(from: EmojiPictures.readable(person.node))
            }

            let availW = UI.contentRegionAvail.x
            BottomDockedLayout("##chat_room_layout_\(window.windowID)", spacing: 8, minContentHeight: 80) { [self] height in
                transcript(size: ImVec2(availW - (peopleWidth > 0 ? peopleWidth + 8 : 0), height))
                if peopleWidth > 0 {
                    SameLine(spacing: 8)
                    people(size: ImVec2(peopleWidth, height))
                }
            } footer: { [self] in
                messageRow(width: availW)
            }

            pictureModal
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

    /// Asks about files that were offered, and shows those on their way. Two at a time, so that the text keeps its room.
    @UIBuilder private func fileBanners(from computer: String) -> Void {
        let files = window.files.sorted { $0.key < $1.key }.map(\.value)
        let moving = files.filter { $0.transfer.step == .accepted }
        let shown = (moving + files.filter { !$0.isOwn && $0.transfer.step == .offered }).prefix(2)
        ForEachIndex(shown.indices) { i in
            let file = shown[i], isMoving = file.transfer.step == .accepted
            let actions = isMoving ? [PlatinumBannerAction("Stop") { [self] in service.stop(file) }] : [
                PlatinumBannerAction("Save", tooltip: "Saves it in the Downloads folder.") { [self] in service.saveFile(file, in: window) },
                PlatinumBannerAction("Decline") { [self] in service.stop(file) },
            ]
            let name = EmojiPictures.readable(file.file.name)
            PlatinumBanner(
                id: "chat_file_\(i)", icon: .texture(SystemIconTextures.shared.document16),
                headline: PlatinumBanner.line(name, actions: actions) {
                    isMoving ? "\(file.isOwn ? "Sending" : "Saving") \"\($0)\"" : "\(computer) offers you \"\($0)\""
                },
                detail: isMoving ? file.progressLine : Formatters.formatSize(file.file.total), actions: actions
            )
            Spacing()
        }
    }

    /// What can be done with the file of a line.
    @UIBuilder private func fileItems(_ file: ChatFile) -> Void {
        if file.canSave { MenuItem("Save") { [self] in service.saveFile(file, in: window) } }
        if file.canStop {
            MenuItem(!file.isOwn && file.transfer.step == .offered ? "Decline" : "Stop") { [self] in service.stop(file) }
        }
        if let saved = file.savedFile {
            MenuItem(Self.showLabel) { PlatformBridge.revealInFileManager(saved) }
        }
        Separator()
    }

    @UIBuilder private func transcript(size: ImVec2) -> Void {
        ListWell("##chat_lines", size: size) { [self] in
            let _ = window.updateTranscript(isAtEnd: UI.isScrolledToEnd)
            SelectableText(
                "##chat_text", .styled(window.transcript.text), width: UI.contentRegionAvail.x,
                state: window.transcriptState
            )
            .hangsBelowSecondRun()
            .pictures(window.transcript.pictures) { [self] in window.texture(of: $0) }
            .menu { [self] in
                let quote = window.quote(atParagraph: window.transcriptState.menuParagraph)
                if let file = quote.flatMap({ window.files[$0.line] }) { fileItems(file) }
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
            ChatPersonRowView(row: window.people[i], isSelected: window.selectedPerson == Int32(i))
        }
        .rowHeight { [self] i in ChatPersonRowView.height(of: window.people[i]) }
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
        let sendsFiles = service.canSendFiles(in: window)
        let pictureWidth = window.isOwn || sendsFiles ? Self.pictureButtonSize.x + 8 : 0
        SetNextItemWidth(width - Self.buttonWidth - EmojiButton.size.x - StyleButtons.width - 28 - pictureWidth)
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
        if window.isOwn {
            SameLine(spacing: 8)
            PlatinumBevelButton(
                "##chat_picture", icon: SystemIconTextures.shared.document16, iconSize: 16, enabled: window.canSendPictures,
                size: Self.pictureButtonSize, tooltip: "Send Picture...",
                action: { [self] in service.choosePicture(for: window) }
            )
        }
        if sendsFiles {
            SameLine(spacing: 8)
            PlatinumBevelButton(
                "##chat_file", icon: SystemIconTextures.shared.document16, iconSize: 16, enabled: window.phase == .joined,
                size: Self.pictureButtonSize, tooltip: "Send File...",
                action: { [self] in service.chooseFile(for: window) }
            )
        }
        // Text goes in the field by itself.
        KeyboardShortcut(ImGuiKey(ImGuiKey_V.rawValue), modifiers: .command, allowInTextInput: true) { [self] in
            guard PlatformBridge.readClipboardText() == nil, let picture = PlatformBridge.readClipboardImagePNG() else { return }
            service.offerPicture(in: window) { picture }
        }
    }

    private func send() {
        service.send(from: window)
        // Return or a click takes the focus away, but the next message goes in the same field.
        window.focusesField = true
    }

    @UIBuilder private var pictureModal: Void {
        OpenPopupTrigger(Self.pictureDialog, trigger: window.$asksPicture)
        PopupModal(Self.pictureDialog, size: ImVec2(364, 0), sizeCondition: .always,
                   onDismiss: { [self] in window.closeDraftPicture() }) { [self] in
            if let picture = window.draftPicture, let texture = window.draftTexture {
                let scale = min(1, UI.contentRegionAvail.x / Float(picture.size.width), 255 / Float(picture.size.height))
                let size = ImVec2(max(1, Float(picture.size.width) * scale), max(1, Float(picture.size.height) * scale))
                SetCursorPosX(UI.cursorPos.x + max(0, (UI.contentRegionAvail.x - size.x) / 2))
                Image(textureID: texture, size: size)
                Spacing()
            }
            TextWrapped("Everyone in \"\(EmojiPictures.readable(window.title))\" will see this picture.")
            DialogButtonBar(trailing: [
                DialogButton("Cancel", minWidth: 82) { [self] in
                    CloseCurrentPopup.now()
                    window.closeDraftPicture()
                },
                DialogButton("Send", minWidth: 82, enabled: window.canSendPictures, isDefault: true) { [self] in
                    CloseCurrentPopup.now()
                    service.sendPicture(from: window)
                    window.closeDraftPicture()
                    window.focusesField = true
                },
            ])
        }
    }
}
