// AppState+Chat.swift
// AfterTalkGUI
//
// Chat rooms in the Chooser, and the chat room of this computer.

import AfterTalkChat
import AfterTalkClient
import AppleTalkCore
import AppleTalkP2P
import Foundation
import SwiftImGui

extension AppState {
    // MARK: - The room of this computer

    var canStartChatRoom: Bool { chatRoomService.problem == nil }

    func startChatRoom() { chatRoomService.start(on: serviceNetworks) }

    func openChatActivityWindow() {
        showChatActivity = true
        SetWindowFocus.now(AfterTalkWindowID.chatActivity)
    }

    func openChatSettingsWindow() {
        openSettingsWindow(tab: SettingsPane.chat.rawValue)
    }

    // MARK: - The Lobby

    /// Whether the Lobby is turned on. The browser has none yet.
    var hasLobby: Bool {
        #if os(WASI)
        false
        #else
        p2pService.lobbyEnabled
        #endif
    }

    /// The Lobby of this computer, or what to do to get into it.
    var lobbyAccess: ChatRoomService.LobbyAccess {
        if !hasLobby { return .closed("The Lobby is turned off in Settings > Chat.") }
        if let room = p2pService.lobbyRoom { return .open(room) }
        return .closed(
            p2pService.isStarting ? "Opening the Lobby..." : "Start Peer Sharing in Settings > Peers to enter the Lobby."
        )
    }

    /// The Peer ID of a computer in the Lobby, if it is a trusted peer. Peers tell each other their Lobby IDs.
    func lobbyPeerID(_ id: Data) -> String? { p2pService.snapshot.trustedPeers.first { $0.lobbyID == id }?.peerID }

    /// The IDs of this computer, as others see them in Get Info.
    var ownChatIDs: ChatRoomService.ComputerIDs {
        .init(peerID: p2pService.identity?.peerID, lobbyID: p2pService.snapshot.lobby.nodes.first(where: \.isSelf)?.id.p2pHexString)
    }

    /// Asks a computer in the Lobby to become a trusted peer.
    func requestLobbyLink(_ id: Data) async throws {
        #if os(WASI)
        throw LobbyService.Problem.isOff
        #else
        guard let manager = p2pService.manager else { throw LobbyService.Problem.isOff }
        try await manager.requestLink(toLobbyNode: id)
        #endif
    }

    /// Tells a linked peer that the user is writing to it, or not any more.
    func sendLobbyTyping(_ isTyping: Bool, to id: Data) async {
        #if !os(WASI)
        await p2pService.manager?.sendLobbyTyping(isTyping, toNode: id)
        #endif
    }

    /// Offers a file to a linked peer.
    func sendLobbyFile(_ file: URL, to person: ChatCorrespondent, as nickname: String) async throws {
        #if os(WASI)
        throw LobbyService.Problem.isOff
        #else
        guard let manager = p2pService.manager else { throw LobbyService.Problem.isOff }
        try await manager.sendLobbyFile(
            file, to: LobbyPerson(name: person.name), at: person.address.node, named: person.node, as: LobbyPerson(name: nickname)
        )
        #endif
    }

    /// Takes a file that a linked peer offered.
    func acceptLobbyFile(_ id: LobbyStamp) async throws {
        #if os(WASI)
        throw LobbyService.Problem.isOff
        #else
        guard let manager = p2pService.manager else { throw LobbyService.Problem.isOff }
        try await manager.files.accept(id, into: PeerFiles.downloads)
        #endif
    }

    /// Declines a file, or stops it on its way.
    func stopLobbyFile(_ id: LobbyStamp) async {
        #if !os(WASI)
        await p2pService.manager?.files.stop(id)
        #endif
    }

    // MARK: - Rooms in the Chooser

    /// A room that the Chooser lists.
    enum ChooserChatRoom: Identifiable {
        case lobby
        case network(DiscoveredServer)

        var id: String {
            switch self {
            case .lobby: "lobby"
            case .network(let room): room.id
            }
        }

        var displayName: String {
            switch self {
            case .lobby: LobbyRoom.name
            case .network(let room): room.displayName
            }
        }
    }

    /// The Lobby, unless it is turned off, and the rooms on the network.
    var chooserChatRooms: [ChooserChatRoom] {
        // Every AfterTalk opens the Lobby for its Macs. One is enough in the list, if this computer has it open.
        let isOpen = hasLobby && p2pService.lobbyRoom != nil
        let own = p2pService.lobbyPlaces.compactMap(\.address)
        let rooms = chatRooms.filter { room in
            // This computer's own room can have the same name.
            guard AppleTalkNameCodec.equalsCaseInsensitive(room.object, LobbyRoom.name),
                  !chatRoomService.isOwn(room) else { return true }
            return !isOpen && !own.contains(AppleTalkAddress(network: room.network, node: room.node, socket: room.socket))
        }
        return (hasLobby ? [.lobby] : []) + rooms.map(ChooserChatRoom.network)
    }

    /// Whether the list of rooms is on the screen.
    var showsChooserChatRooms: Bool {
        showMainWindow && !isMainWindowCompact && mainWindowViewMode == .chooser && selectedChooserService == .chat
    }

    /// How many people are in a room. `nil` if it doesn't say, as rooms of GlobalTalk Chat.
    func peopleCount(in room: ChooserChatRoom) -> Int? {
        switch room {
        case .lobby: p2pService.lobbyPeople
        case .network(let room): chatRoomService.isOwn(room) ? chatRoomService.userCount : discovery.nbp.people(in: room)
        }
    }

    /// The rooms on the network, and the one of this computer.
    var chatRooms: [DiscoveredServer] {
        var ownWasFound = false
        // This computer's room is on all of its networks. Once is enough in the list.
        let found = discovery.nbp.chatRooms.filter { room in
            guard chatRoomService.isOwn(room) else { return true }
            defer { ownWasFound = true }
            return !ownWasFound
        }
        // A lookup on a network does not always find the names of this computer.
        guard let own = chatRoomService.snapshot, let place = own.places.first,
              !ownWasFound else { return found }
        let room = DiscoveredServer(
            object: own.roomName, type: GlobalTalkChat.nbpType, zone: own.zone,
            network: place.address.network, node: place.address.node, socket: place.address.socket,
            interface: place.interface
        )
        return [room] + found
    }

    /// The room of a Network Map node. AppleTalk Tools can have found it instead of the Chooser. Of a Mac with
    /// several rooms it is the first one that was found.
    func chatRoom(for node: NetworkMapNode) -> DiscoveredServer? {
        guard let id = node.chatRoomID else { return nil }
        if let room = (chatRooms + discovery.nbp.allEntries).first(where: { $0.id == id }) { return room }
        return networkInspector.inspection.entities.first { $0.id == id }.map { entity in
            DiscoveredServer(
                object: entity.object, type: entity.type, zone: entity.zone,
                network: entity.network, node: entity.node, socket: entity.socket,
                interface: entity.interface.isEmpty ? networkInspector.lastScannedInterface : entity.interface
            )
        }
    }

    var selectedChatRoomIndex: Int32 {
        get { chooserChatRooms.firstIndex { $0.id == selectedChatRoomID }.map(Int32.init) ?? -1 }
        set {
            let rooms = chooserChatRooms
            selectedChatRoomID = rooms.indices.contains(Int(newValue)) ? rooms[Int(newValue)].id : nil
        }
    }

    func openChatRoom(_ room: DiscoveredServer) {
        chatRoomService.open(
            room, defaultInterface: links.defaultInterface, useXPC: { self.shouldUseHelper(forInterface: $0) }
        )
    }

    func openChatRoom(_ room: ChooserChatRoom) {
        switch room {
        case .lobby: chatRoomService.openLobby()
        case .network(let room): openChatRoom(room)
        }
    }

    func openSelectedChatRoom() {
        let rooms = chooserChatRooms, index = Int(selectedChatRoomIndex)
        if rooms.indices.contains(index) { openChatRoom(rooms[index]) }
    }
}
