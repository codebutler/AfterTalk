// ChatRoom+Native.swift
// AfterTalkGUI
//
// How `ChatRoomService` reaches the network on macOS and Linux (matched by
// `WASI/Backends/ChatRoom+WASI.swift`).

#if !os(WASI)

import AfterTalkChat
import AppleTalkCore

extension ChatRoomService {
    static func makeServer(_ configuration: ChatServerConfiguration, on networks: AppleTalkNetworks) -> ChatServer {
        ChatServer(on: networks, configuration: configuration)
    }

    /// Called when a room of this computer opened or closed.
    static func roomsChanged() {}
}

#endif
