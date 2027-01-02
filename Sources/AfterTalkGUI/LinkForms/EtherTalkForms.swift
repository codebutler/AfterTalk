// EtherTalkForms.swift
// AfterTalkGUI
//
// The fields for AppleTalk on an Ethernet interface.

import AppleTalkCore
import Foundation
import SwiftImGui

final class EtherTalkAddressForm: AppleTalkAddressForm {
    @State var interface: String = ""
    @State var address: String = ""

    let title = EtherTalkLink.serverKind
    let labels = ["Interface:", "Address:"]
    let caption = "Enter a network.node.socket AppleTalk address."

    func update(from links: NetworkLinks) {
        if interface.isEmpty || !links.interfaces.contains(interface) { interface = links.defaultInterface }
    }

    func link() throws(LinkFormProblem) -> any AppleTalkLink {
        guard !interface.isEmpty, interface != "(none)" else {
            throw LinkFormProblem("No Ethernet interface is available.")
        }
        return EtherTalkLink(interface: interface)
    }

    @UIBuilder func fields(_ layout: AddressFieldLayout, state: AppState) -> Void {
        Text("Interface:").alignTextToFramePadding()
        SameLine(offsetFromStartX: layout.labelColX)
        NetworkInterfacePicker(
            "##addr_at_iface", items: state.links.interfaceItems, selectedBSDName: $interface, width: layout.fieldWidth
        )
        AddressField(
            label: "Address:", id: "##addr_at_target", hint: "65280.128.250", text: $address, layout: layout, isFirst: true
        )
    }
}

final class EtherTalkToolForm: ToolNetworkForm {
    /// The chosen interface, which may be gone.
    @State var interface: String = ""

    let title = EtherTalkLink.name

    /// The chosen interface, or else the default one.
    func usedInterface(on links: NetworkLinks) -> String {
        !interface.isEmpty && links.interfaces.contains(interface) ? interface : links.defaultInterface
    }

    func show(_ link: any AppleTalkLink) -> Bool {
        guard link is EtherTalkLink else { return false }
        interface = link.interface
        return true
    }

    func link(on links: NetworkLinks) throws(LinkFormProblem) -> any AppleTalkLink {
        let known = links.interfaces.filter { !$0.isEmpty && $0 != "(none)" }
        guard let used = known.first(where: { $0 == usedInterface(on: links) }) ?? known.first else {
            throw LinkFormProblem("No active network interface is available.")
        }
        return EtherTalkLink(interface: used)
    }

    @UIBuilder func fields(state: AppState) -> Void {
        Text("Interface:").alignTextToFramePadding()
        SameLine(spacing: 6)
        NetworkInterfacePicker(
            "##at_tool_iface",
            items: state.links.interfaceItems,
            selectedBSDName: Binding(get: { self.usedInterface(on: state.links) }, set: { self.interface = $0 }),
            width: 240
        )
    }
}
