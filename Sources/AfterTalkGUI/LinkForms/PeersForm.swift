// PeersForm.swift
// AfterTalkGUI
//
// The choice of the links to peers.

import AppleTalkCore
import Foundation
import SwiftImGui

final class PeersToolForm: ToolNetworkForm {
    /// All peers, or the one that a map or a list led to. `nil` only if the name of the node were wrong.
    private var peers = PeersLink()

    let title = "Peers"

    func show(_ link: any AppleTalkLink) -> Bool {
        guard let link = link as? PeersLink else { return false }
        peers = link
        return true
    }

    func wasChosen() { peers = PeersLink() }

    func link(on links: NetworkLinks) throws(LinkFormProblem) -> any AppleTalkLink {
        guard PeerAppleTalkNode.host != nil, let peers else { throw LinkFormProblem("Peer Sharing is not running.") }
        return peers
    }

    @UIBuilder func fields(state: AppState) -> Void {
        Caption(peers == PeersLink() ? "All connected peers" : "One connected peer").alignTextToFramePadding()
    }
}
