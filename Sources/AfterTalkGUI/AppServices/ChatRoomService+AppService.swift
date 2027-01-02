// ChatRoomService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let chat = Self(id: "chat", toolbarLabel: "Chat Room", menuTitle: "Chat Room")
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
        MenuItem("Chat Activity...") {
            app.openActivityWindow(of: self)
        }
        Separator()
        MenuItem("Chat Settings...") {
            app.openChatSettingsWindow()
        }
    }

    func activityScreen(in app: AppState) -> any Screen { ChatActivityScreen(appState: app) }
}
