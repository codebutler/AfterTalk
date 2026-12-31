// ChatRoom+Native.swift
// AfterTalkGUI
//
// How `ChatRoomService` reaches the network on macOS and Linux (matched by
// `WASI/Backends/ChatRoom+WASI.swift`).

#if !os(WASI)

import AFPSession
import AfterTalkChat
import AppleTalkCore

extension ChatRoomService {
    static func makeServer(
        _ configuration: ChatServerConfiguration, interface: String, useXPC: Bool, for run: ServiceRunner.Run
    ) throws -> ChatServer {
        let io = try PlatformBridge.makeAppleTalkIO(
            interface: interface, useXPC: useXPC,
            replySocket: configuration.socket ?? ChatServerConfiguration.defaultStandaloneSocket, isServerNode: true
        ).io
        run.onStop { await io.close() }
        return ChatServer(io: io, interface: interface, configuration: configuration)
    }

    /// Called when a room of this computer opened or closed.
    static func roomsChanged() {}
}

#endif
