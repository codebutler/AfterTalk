// AppState+Chat.swift
// AfterTalkGUI
//
// Chat rooms in the Chooser, and the chat room of this computer.

import AfterTalkChat
import AppleTalkCore
import Foundation
import SwiftImGui

extension AppState {
    // MARK: - The room of this computer

    /// The interface that the chat room uses, or would use if it was started now.
    var chatRoomInterface: String {
        let interfaces = printSharingInterfaces
        for candidate in [chatRoomService.selectedInterface, links.defaultInterface] where interfaces.contains(candidate) {
            return candidate
        }
        return interfaces.first ?? ""
    }

    var canStartChatRoom: Bool { !chatRoomInterface.isEmpty && chatRoomService.problem == nil }

    func startChatRoom() {
        chatRoomService.selectedInterface = chatRoomInterface
        chatRoomService.start(
            availableInterfaces: printSharingInterfaces, useXPC: { self.shouldUseHelper(forInterface: $0) }
        )
    }

    func openChatActivityWindow() {
        showChatActivity = true
        SetWindowFocus.now(AfterTalkWindowID.chatActivity)
    }

    func openChatSettingsWindow() {
        openSettingsWindow(tab: SettingsPane.chat.rawValue)
    }

    // MARK: - Rooms in the Chooser

    /// The rooms on the network, and the one of this computer.
    var chatRooms: [DiscoveredServer] {
        let found = discovery.nbp.chatRooms
        guard let own = chatRoomService.snapshot, let address = own.boundAddress,
              !found.contains(where: chatRoomService.isOwn) else { return found }
        let room = DiscoveredServer(
            object: own.roomName, type: GlobalTalkChat.nbpType, zone: own.zone,
            network: address.network, node: address.node, socket: address.socket, interface: chatRoomService.interface
        )
        return [room] + found
    }

    var selectedChatRoomIndex: Int32 {
        get { chatRooms.firstIndex { $0.id == selectedChatRoomID }.map(Int32.init) ?? -1 }
        set {
            let rooms = chatRooms
            selectedChatRoomID = rooms.indices.contains(Int(newValue)) ? rooms[Int(newValue)].id : nil
        }
    }

    func openChatRoom(_ room: DiscoveredServer) {
        chatRoomService.open(
            room, defaultInterface: links.defaultInterface, useXPC: { self.shouldUseHelper(forInterface: $0) }
        )
    }

    func openSelectedChatRoom() {
        let rooms = chatRooms, index = Int(selectedChatRoomIndex)
        if rooms.indices.contains(index) { openChatRoom(rooms[index]) }
    }
}
