// ChatInfoScreen.swift
// AfterTalkGUI
//
// Get Info for a person or a computer in a chat room.

import AfterTalkChat
import AfterTalkClient
import CImGui
import Foundation
import SwiftImGui

/// Get Info for a person or a computer in a chat room.
@MainActor
struct ChatInfoScreen: Screen {
    let info: ChatInfo
    let appState: AppState

    private static let contentWidth: Float = 336

    private var service: ChatRoomService { appState.chatRoomService }
    private var facts: [ChatInfo.Fact] {
        info.facts + (service.status(of: info).map { [ChatInfo.Fact(label: "Status:", value: $0)] } ?? [])
    }

    @UIBuilder var body: Void {
        Window("\(info.windowTitle)\(info.windowID)",
               style: .dialog,
               open: info.$isOpen,
               contentSize: ImVec2(Self.contentWidth, 0)) { [self] in
            OnWindowFocused { [self] in
                appState._focusedWindow = .dialog(id: info.windowID) { info.isOpen = false }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) { [self] in info.isOpen = false }

            header
            ForEachIndex(0..<facts.count) { [self] i in
                LabelValueRow(facts[i].label, facts[i].value, labelRightX: labelRightX)
            }
            let ids = service.ids(for: info)
            if let id = ids.peerID { idBox("Peer ID", id, state: info.peerIDText) }
            if let id = ids.lobbyID { idBox("Lobby ID", id, state: info.lobbyIDText) }
            if let advice = advice(ids) {
                Spacing()
                Caption(advice, wrapped: true)
            }
            if info.computer != nil { buttons }
            LinkQuestion(id: info.windowID, computer: info.computer, trigger: info.$asksLink) { [self] _ in
                service.askToLink(from: info)
            }
        }
    }

    private var labelRightX: Float {
        let widest = facts.map { UI.calcTextSize($0.label, font: FieldLabel.font).x }.max() ?? 0
        return DialogButtonBar.dialogWindowPadding.x + max(84, widest)
    }

    @UIBuilder private var header: Void {
        let icons = SystemIconTextures.shared
        let model = info.mac.map { mac in
            icons.vintageHardwareIcon32(for: VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: mac) ?? .macDesktop)
        }
        Image(textureID: model ?? icons.peer32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        CursorOffsetY(8)
        WithFont(AppFonts.charcoal) { [self] in
            Text(TextFit.line(
                EmojiPictures.readable(info.name), font: AppFonts.charcoal, maxWidth: Self.contentWidth - 44
            ))
        }
        Dummy(size: ImVec2(0, 4))
    }

    /// An ID in groups of four, to read it out, and to select and copy it.
    @UIBuilder private func idBox(_ title: String, _ id: String, state: SelectableTextState) -> Void {
        let lines = P2PService.formattedFullPublicKey(id)
        Spacing()
        PlatinumGroupBox(title, width: Self.contentWidth) {
            SelectableText(
                // One line of text, so that a copy can be pasted into a command. It wraps after eight of the sixteen groups.
                "##\(title)", .plain("\(lines.line1) \(lines.line2)"), width: 260, state: state
            )
        }
    }

    /// What the IDs are for.
    private func advice(_ ids: ChatRoomService.ComputerIDs) -> String? {
        if info.isHere {
            return ids == .init() ? nil : "Your trusted peers see this Peer ID in Get Info, everyone else in the Lobby only the Lobby ID."
        }
        guard let computer = info.computer else { return nil }
        let name = EmojiPictures.readable(computer.name)
        let check = "To be sure that this is \(name), compare the ID with the one that Get Info shows there for the first computer in the list."
        return ids.peerID == nil ? check + " Only trusted peers see each other's Peer ID." : check
    }

    @UIBuilder private var buttons: Void {
        let isBlocked = info.computer.map { service.isBlocked($0.id) } ?? false
        let canAsk = info.computer.map { !service.isPeer($0.id) } ?? false
        let isAsked = info.linkRequest == .sent || info.linkRequest == .sending
        DialogButtonBar(
            leading: [
                DialogButton(isBlocked ? "Unblock" : "Block", minWidth: 82) { [self] in
                    if let computer = info.computer { service.setBlocked(!isBlocked, computer.id, name: computer.name) }
                },
            ],
            trailing: [
                DialogButton("Trust...", minWidth: 82, enabled: canAsk && !isBlocked && !isAsked) { [self] in
                    info.asksLink = true
                },
                DialogButton("Message...", minWidth: 82, enabled: info.correspondent != nil) { [self] in
                    if let person = info.correspondent { service.openConversation(with: person) }
                },
            ]
        )
    }
}

/// Asks whether to trust a computer in the Lobby, whose user then has to agree.
@MainActor
struct LinkQuestion: Screen {
    /// The ID of the window that it belongs to.
    let id: String
    let computer: ChatPersonRow.Computer?
    let trigger: Binding<Bool>
    let ask: (ChatPersonRow.Computer) -> Void

    @UIBuilder var body: Void {
        AlertModal(name: "Trust Computer\(id)", trigger: trigger) { [self] in
            Alert(
                icon: .picture(SystemIconTextures.shared.peers32),
                message: "Trust \"\(EmojiPictures.readable(computer?.name ?? ""))\"?",
                detail: "The person there has to agree first. They see your name and the peer code of this computer. "
                    + "Trusted peers share files and printers as set in Peers.",
                action: Alert.Action(title: "Trust", isEnabled: computer != nil) { [self] in
                    if let computer { ask(computer) }
                },
                dismiss: {}
            )
        }
    }
}
