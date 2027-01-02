// AURPForms.swift
// AfterTalkGUI
//
// The fields for an AURP tunnel to a remote router.

import AppleTalkCore
import Foundation
import SwiftImGui

final class AURPAddressForm: AppleTalkAddressForm {
    @State var peer: String = ""
    @State var address: String = ""

    let title = "AURP Tunnel"
    let labels = ["Remote Router:", "Address:"]
    let caption = "Connect through an RFC 1504 AURP router (Apple Internet Router, jrouter, GlobalTalk)."

    func link() throws(LinkFormProblem) -> any AppleTalkLink {
        guard let link = AURPLink(interface: peer) else {
            throw LinkFormProblem("Enter the host name or IP address of the remote router (optional :port).")
        }
        return link
    }

    @UIBuilder func fields(_ layout: AddressFieldLayout, state: AppState) -> Void {
        AddressField(
            label: "Remote Router:", id: "##addr_aurp_peer", hint: "router.example.com or IP[:387]", text: $peer,
            layout: layout, isFirst: true
        )
        AddressField(label: "Address:", id: "##addr_aurp_target", hint: "200.42.250", text: $address, layout: layout)
    }
}

final class AURPToolForm: ToolNetworkForm {
    /// The host, with its port if that isn't the usual one.
    @State var peer: String = ""
    @State var localPort: String = "\(AURPConstants.defaultPort)"

    let title = AURPLink.name

    func show(_ link: any AppleTalkLink) -> Bool {
        guard let link = link as? AURPLink else { return false }
        peer = link.peerPort == AURPConstants.defaultPort ? link.peerHost : "\(link.peerHost):\(link.peerPort)"
        localPort = "\(link.localPort)"
        return true
    }

    func link(on links: NetworkLinks) throws(LinkFormProblem) -> any AppleTalkLink {
        guard let link = AURPLink(interface: peer) else {
            throw LinkFormProblem("Enter the host name or IP address of the remote router.")
        }
        guard let localPort = LinkFormText.port(localPort) else {
            throw LinkFormProblem("Enter a valid AURP local UDP port (1–65535).")
        }
        if let reason = PlatformBridge.validateTCPUDPAddress(link.peerHost) { throw LinkFormProblem(reason) }
        return AURPLink(peerHost: link.peerHost, peerPort: link.peerPort, localPort: localPort)
    }

    @UIBuilder func fields(state: AppState) -> Void {
        let _ = {
            if peer.isEmpty, let known = state.aurpPeers.first.flatMap(AURPLink.init(interface:)) { _ = show(known) }
        }()
        Text("Peer:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(180)
        InputTextWithHint("##at_aurp_peer", hint: "host or host:387", text: $peer)
        SameLine(spacing: 10)
        Text("Local Port:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(58)
        InputText("##at_aurp_local_port", text: $localPort)
    }
}
