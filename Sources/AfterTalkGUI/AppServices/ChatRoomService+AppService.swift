// ChatRoomService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let chat = Self(id: "chat", toolbarLabel: "Chat Room", menuTitle: "Chat Room")
}

extension SettingsPane {
    static let chat = Self(rawValue: 15)
}

extension ChatRoomService: ToolbarService, ActivityService {
    var button: ToolbarServiceButton { .chat }
    var icon: ServiceIcon { ServiceIcon(small: \.chat16, large: \.chat32, largeOff: \.chat32Disabled) }
    var hasError: Bool { !errorMessage.isEmpty }

    func canStart(in app: AppState) -> Bool { app.canStartChatRoom }
    func start(in app: AppState) { app.startChatRoom() }
    func startAtLaunch(in app: AppState) {
        if autoStart, !isRunning, !isStarting { start(in: app) }
    }

    func stopForQuitting() {
        stop(persistStop: false)
        leaveAllRooms()
    }

    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enableChatRoom }

    @UIBuilder func menuItems(in app: AppState) -> Void {
        MenuItem("Open Chat Room", enabled: isRunning) {
            self.openOwnRoom()
        }
        MenuItem("Open Lobby", enabled: app.hasLobby) {
            self.openLobby()
        }
        MenuItem("Chat Activity...") {
            app.openActivityWindow(of: self)
        }
        Separator()
        MenuItem("Chat Settings...") {
            app.openSettingsWindow(.chat)
        }
    }

    func activityScreen(in app: AppState) -> any Screen { ChatActivityScreen(appState: app) }

    var settingsPane: SettingsPane { .chat }
    var settingsTitle: String { "Chat" }

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderChatHeader(width: width)
    }

    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderChatBody(width: width)
    }

    func networkMenuItems(in app: AppState) -> [any MenuBarElement] {
        [
            MenuBarItem("Lobby", isEnabled: { app.hasLobby }) { self.openLobby() },
            MenuBarItem("Chat Room", isEnabled: { self.isRunning }) { self.openOwnRoom() },
            activityMenuItem(in: app),
            settingsMenuItem(in: app),
        ]
    }
}
