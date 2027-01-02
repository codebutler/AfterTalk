// ChatTransferScreen.swift
// AfterTalkGUI
//
// A file that a trusted peer offers, or that is on its way: one window for each.

import AfterTalkChat
import CImGui
import Foundation
import SwiftImGui

/// Asks about a file that was offered, or shows how far it is. Closing it asks whether to stop the file.
@MainActor
struct ChatTransferScreen: Screen {
    let transfer: ChatTransfer
    let appState: AppState

    private static let contentWidth: Float = 336

    private var service: ChatRoomService { appState.chatRoomService }
    private var file: ChatFile { transfer.file }

    @UIBuilder var body: Void {
        // It opens by itself, while the user may be typing elsewhere.
        Window("\(transfer.windowTitle)\(transfer.windowID)",
               style: .dialog,
               open: Binding(get: { transfer.isOpen }, set: { if !$0 { transfer.close() } }),
               contentSize: ImVec2(Self.contentWidth, 0),
               takesFocus: false) { [self] in
            OnWindowFocused { [self] in
                appState._focusedWindow = .dialog(id: transfer.windowID) { transfer.close() }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) { [self] in transfer.close() }

            Image(textureID: SystemIconTextures.shared.document32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group { [self] in
                WithFont(AppFonts.charcoal) { [self] in
                    Text(TextFit.line(
                        EmojiPictures.readable(file.file.name), font: AppFonts.charcoal, maxWidth: Self.contentWidth - 44
                    ))
                }
                details
            }
            DialogButtonBar(trailing: buttons)

            AlertModal(name: "\(transfer.stopTitle) File\(transfer.windowID)", trigger: transfer.$asksToStop) { [self] in
                Alert(
                    icon: .caution, message: transfer.question.message, detail: transfer.question.detail,
                    action: Alert.Action(title: transfer.stopTitle) { [self] in service.stop(file) },
                    dismiss: {}
                )
            }
        }
    }

    @UIBuilder private var details: Void {
        let size = Formatters.formatSize(file.file.total), computer = EmojiPictures.readable(transfer.person.node)
        Spacing()
        switch file.transfer.step {
        case .offered where file.isOwn: Caption("\(size), waiting for \(computer) to answer.", wrapped: true)
        case .offered: Caption("\(computer) offers you this file, \(size).", wrapped: true)
        case .accepted:
            ProgressBar(
                fraction: file.file.total > 0 ? Float(Double(file.progress ?? 0) / Double(file.file.total)) : 0,
                size: ImVec2(-1, 14), overlay: ""
            )
            Spacing()
            Caption(file.progressLine, wrapped: true)
        case .arrived, .ended: Caption(file.state, wrapped: true)
        }
        if !transfer.problem.isEmpty {
            Spacing()
            ErrorText(transfer.problem)
        }
    }

    private var buttons: [DialogButton] {
        guard file.canStop else {
            let ok = DialogButton("OK", minWidth: 80, isDefault: true) { [self] in transfer.isOpen = false }
            return file.canSave ? [DialogButton("Try Again", minWidth: 80) { [self] in save() }, ok] : [ok]
        }
        let stop = DialogButton(transfer.stopTitle, minWidth: 80) { [self] in service.stop(file) }
        guard file.canSave else { return [stop] }
        return [stop, DialogButton("Save", minWidth: 80, isDefault: true, tooltip: "Saves it in the Downloads folder.") { [self] in save() }]
    }

    private func save() { service.save(file, from: transfer.person) }
}
