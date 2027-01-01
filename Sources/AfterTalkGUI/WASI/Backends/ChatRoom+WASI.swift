// ChatRoom+WASI.swift
// AfterTalkGUI
//
// How `ChatRoomService` reaches the virtual network of the browser: over the node that all its AppleTalk
// services share.

#if os(WASI)

import AfterTalkChat
import AppleTalkCore

extension ChatRoomService {
    static func makeServer(_ configuration: ChatServerConfiguration, on _: AppleTalkNetworks) -> ChatServer {
        ChatServer(node: WASIVirtualEnvironment.node, interface: "wasm0", configuration: configuration)
    }

    /// Called when a room of this computer opened or closed, so that the Chooser looks again.
    static func roomsChanged() {
        WASIVirtualEnvironment.shared.triggerNBPRefresh()
    }
}

#endif
