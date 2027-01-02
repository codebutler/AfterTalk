// LToUDPForms.swift
// AfterTalkGUI
//
// The fields for LocalTalk over UDP.

import AppleTalkCore
import Foundation
import SwiftImGui

final class LToUDPAddressForm: AppleTalkAddressForm {
    @State var group: String = LToUDPConstants.defaultMulticastGroup
    @State var port: String = "\(LToUDPConstants.defaultPort)"
    @State var address: String = ""

    let title = LToUDPLink.longName
    let labels = ["Address:", "Multicast Group:"]
    let caption = "Zero-privilege LocalTalk over UDP multicast (Mini vMac, Snow, TashRouter)."

    func link() throws(LinkFormProblem) -> any AppleTalkLink {
        let group = LinkFormText.trimmed(group)
        guard !group.isEmpty else { throw LinkFormProblem("Enter a multicast group address (e.g. 239.192.76.84).") }
        guard let port = LinkFormText.port(port, default: LToUDPConstants.defaultPort) else {
            throw LinkFormProblem("Enter a valid UDP port (1-65535).")
        }
        return LToUDPLink(group: group, port: port)
    }

    @UIBuilder func fields(_ layout: AddressFieldLayout, state: AppState) -> Void {
        AddressField(
            label: "Address:", id: "##addr_ltoudp_target", hint: "0.142.250", text: $address, layout: layout, isFirst: true
        )
        AddressField(
            label: "Multicast Group:", id: "##addr_ltoudp_group", hint: "", text: $group, layout: layout, width: 124
        )
        SameLine(spacing: 10)
        Text("Port:").alignTextToFramePadding()
        SameLine(spacing: 6)
        let portX = layout.labelColX + 124 + 10 + UI.calcTextSize("Port:").x + 6
        SetNextItemWidth(max(56, layout.rightEdgeX - portX))
        InputTextWithHint("##addr_ltoudp_port", hint: "1954", text: $port)
            .onSubmit(layout.submit)
    }
}

final class LToUDPToolForm: ToolNetworkForm {
    @State var group: String = LToUDPConstants.defaultMulticastGroup
    @State var port: String = "\(LToUDPConstants.defaultPort)"

    let title = LToUDPLink.name

    func show(_ link: any AppleTalkLink) -> Bool {
        guard let link = link as? LToUDPLink else { return false }
        group = link.group
        port = "\(link.port)"
        return true
    }

    func link(on links: NetworkLinks) throws(LinkFormProblem) -> any AppleTalkLink {
        let group = LinkFormText.trimmed(group)
        guard !group.isEmpty else {
            throw LinkFormProblem("Enter an LToUDP multicast group (default \(LToUDPConstants.defaultMulticastGroup)).")
        }
        guard let port = LinkFormText.port(port) else {
            throw LinkFormProblem("Enter a valid LToUDP UDP port (1–65535).")
        }
        return LToUDPLink(group: group, port: port)
    }

    @UIBuilder func fields(state: AppState) -> Void {
        Text("Group:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(136)
        InputText("##at_ltoudp_group", text: $group)
        SameLine(spacing: 10)
        Text("Port:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(58)
        InputText("##at_ltoudp_port", text: $port)
    }
}
