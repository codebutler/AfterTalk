// ScreenshotCapture+Chat.swift
// AfterTalkGUI
//
// The chat room, its settings and activity, and the chat rooms in the Chooser, light and dark.

import AfterTalkClient
import AppleTalkCore
import AfterTalkChat
import AppleTalkP2P
import Foundation
import SwiftImGui

extension ScreenshotCapture {
    static func runChatCaptureSequence(appState: AppState, outputDir: URL) async {
        let chat = appState.chatRoomService
        appState.showMainWindow = false
        appState.appearance.selectScheme(10, persist: false)
        chat.seedDemo(interface: "en0")
        func id(_ seed: Int) -> String { ChatRoomService.demoID(seed).p2pHexString }
        chat.peerID = { $0 == ChatRoomService.demoID(1) ? id(21) : nil }
        chat.ownIDs = { .init(peerID: id(20), lobbyID: id(0)) }
        // The room of this computer comes from the demo of the chat service.
        let rooms = [("Mac Room", 42), ("Print Shop", 21)].map { name, node in
            DiscoveredServer(
                object: name, type: GlobalTalkChat.nbpType, zone: "*",
                network: 65280, node: UInt8(node), socket: 130, interface: "en0"
            )
        }
        appState.p2pService.lobbyPeople = 6

        for (name, mode) in [("light", AppearanceMode.light), ("dark", .dark)] {
            let folder = outputDir.appendingPathComponent(name, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            appState.appearance.selectMode(mode, persist: false)
            appState.appearance.selectScheme(10, persist: false)
            await waitFrames(250)

            chat.openDemoWindow()
            await waitFrames(350)
            await snap("chat-room.png", in: folder, focusedOnly: true)

            chat.windows.first?.emojiInput.opensPalette = true
            await waitFrames(350)
            await snap("chat-emoji.png", in: folder)
            NativeWindowManager.shared.dismissAllPopups()
            await waitFrames(150)

            chat.seedDemo(interface: "en0", hasPicture: true)
            chat.openDemoWindow()
            await waitFrames(350)
            await snap("chat-picture.png", in: folder, focusedOnly: true)
            chat.windows.first?.ask(about: ChatRoomService.demoPicture)
            await waitFrames(350)
            await snap("chat-send-picture.png", in: folder)
            NativeWindowManager.shared.dismissAllModals()
            chat.windows.first?.closeDraftPicture()
            await waitFrames(150)
            chat.seedDemo(interface: "en0")

            chat.openDemoLobby()
            await waitFrames(350)
            await snap("chat-lobby.png", in: folder, focusedOnly: true)

            chat.openDemoLobby(hasPictures: true)
            await waitFrames(150)
            await snap("chat-lobby-picture.png", in: folder, focusedOnly: true)
            chat.openDemoLobby()
            await waitFrames(150)

            if let window = chat.windows.first, let computer = window.computer(at: Int(window.selectedPerson)) {
                window.askAboutLink(to: computer)
            }
            await waitFrames(350)
            await snap("chat-lobby-link.png", in: folder)
            NativeWindowManager.shared.dismissAllModals()
            await waitFrames(150)

            for (row, file) in [("Basement", "chat-info-peer"), ("Studio", "chat-info"), ("Grace", "chat-info-mac")] {
                guard let window = chat.windows.first, let person = window.people.first(where: {
                    $0.person?.name == row || $0.kind == .computer && $0.computer?.name == row
                }) else { continue }
                chat.showInfo(about: person, in: window)
                await waitFrames(350)
                await snap("\(file).png", in: folder, focusedOnly: true)
                chat.infos = []
                await waitFrames(150)
            }

            chat.openDemoConversation()
            await waitFrames(350)
            await snap("chat-message.png", in: folder, focusedOnly: true)

            let isPeer = chat.peerID
            chat.openDemoFiles()
            await waitFrames(350)
            if let window = chat.windows.first { SetWindowFocus.now(window.windowID) }
            await waitFrames(150)
            await snap("chat-files.png", in: folder, focusedOnly: true)
            for transfer in chat.transfers {
                SetWindowFocus.now(transfer.windowID)
                await waitFrames(150)
                if transfer.file.canSave {
                    await snap("chat-file-offer.png", in: folder, focusedOnly: true)
                } else {
                    await snap("chat-file-progress.png", in: folder, focusedOnly: true)
                    transfer.close()
                    await waitFrames(350)
                    await snap("chat-file-stop.png", in: folder)
                    NativeWindowManager.shared.dismissAllModals()
                }
            }
            chat.transfers = []
            chat.peerID = isPeer

            chat.windows = []
            await waitFrames(150)

            appState.chatRoomService.activityWindow.isOpen = true
            SetWindowFocus.now(appState.chatRoomService.activityWindow.id)
            await waitFrames(350)
            await snap("chat-activity.png", in: folder, focusedOnly: true)
            appState.chatRoomService.activityWindow.isOpen = false

            appState.selectedSettingsTab = SettingsPane.chat.rawValue
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(350)
            await snap("settings-chat.png", in: folder, focusedOnly: true)
            chat.openDemoBlocks()
            await waitFrames(350)
            await snap("chat-blocked.png", in: folder)
            NativeWindowManager.shared.dismissAllModals()
            await waitFrames(150)
            appState.showSettings = false

            appState.setMainWindowCompact(false, persist: false)
            appState.setMainWindowViewMode(.chooser, persist: false)
            appState.selectChooserService(.chat)
            appState.discovery.nbp.seedDemo(entries: rooms, statuses: [], roomPeople: [3])
            appState.selectedChatRoomID = rooms[0].id
            appState.showMainWindow = true
            SetWindowFocus.now(AfterTalkWindowID.main)
            await waitFrames(350)
            await snap("chooser-chat.png", in: folder, focusedOnly: true)
            appState.showMainWindow = false
            await waitFrames(150)
        }
        chat.clearDemo()
        Application.quit()
    }
}
