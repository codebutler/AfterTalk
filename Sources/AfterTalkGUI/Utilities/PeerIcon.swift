// PeerIcon.swift
// AfterTalkGUI
//
// A peer in a list: status light and icon.

import SwiftImGui
import CImGui
import AppleTalkP2P

/// A peer in a list: status light and icon.
@MainActor
struct PeerIcon: Screen {
    let state: PeerConnectionState

    @UIBuilder var body: Void {
        StatusDot(state.dot, size: ImVec2(8, 14))
        SameLine(spacing: 4)
        Image(textureID: SystemIconTextures.shared.peer16, size: ImVec2(14, 14))
    }
}

extension PeerConnectionState {
    var dot: StatusDot.State {
        switch self {
        case .connectedDirect: .active
        case .connectedRelayed, .connecting: .caution
        case .natBlockedTurnNeeded, .incompatible: .error
        case .offline: .inactive
        }
    }
}

extension SignalingRelayStatus.State {
    var dot: StatusDot.State {
        switch self {
        case .connected: .active
        case .connecting: .caution
        case .failed: .error
        case .disconnected: .inactive
        }
    }
}
