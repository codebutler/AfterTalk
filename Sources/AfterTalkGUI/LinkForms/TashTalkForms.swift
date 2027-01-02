// TashTalkForms.swift
// AfterTalkGUI
//
// The fields for a LocalTalk cable at a TashTalk adapter.

import AppleTalkCore
import Foundation
import SwiftImGui

final class TashTalkAddressForm: AppleTalkAddressForm {
    @State var device: String = ""
    @State var useCustomPath: Bool = false
    @State var address: String = ""

    let title = "TashTalk (USB LocalTalk)"
    let labels = ["USB Device:", "Device Path:", "Address:"]
    let caption = "Direct TashTalk USB LocalTalk serial connection (1,000,000 baud, 8N1, RTS/CTS)."

    func update(from links: NetworkLinks) {
        guard device.isEmpty, !useCustomPath else { return }
        let found = links.serialDevices.map(\.path)
        device = found.contains(links.tashTalkDevice) ? links.tashTalkDevice : found.first ?? ""
    }

    func link() throws(LinkFormProblem) -> any AppleTalkLink {
        let device = LinkFormText.trimmed(device)
        guard !device.isEmpty else {
            throw LinkFormProblem("Select a TashTalk USB serial device or enter its device path.")
        }
        return TashTalkLink(interface: device) ?? TashTalkLink(device: device)
    }

    @UIBuilder func fields(_ layout: AddressFieldLayout, state: AppState) -> Void {
        SerialDevicePicker(
            id: "addr_tt",
            fieldLabel: "USB Device:",
            emptyPlaceholder: "No USB serial devices detected",
            unselectedPlaceholder: "Select USB serial device...",
            devices: state.links.serialDevices,
            devicePath: $device,
            useCustomPath: $useCustomPath,
            labelColX: layout.labelColX,
            fieldWidth: layout.fieldWidth,
            refreshWidth: 68,
            onRefresh: {
                state.refreshSerialDevices()
                return state.links.serialDevices
            },
            onSubmit: layout.submit
        )
        AddressField(
            label: "Address:", id: "##addr_tt_target", hint: "0.142.250", text: $address, layout: layout, isFirst: true
        )
    }
}

final class TashTalkToolForm: ToolNetworkForm {
    @State var device: String = ""

    let title = TashTalkLink.name

    func show(_ link: any AppleTalkLink) -> Bool {
        guard let link = link as? TashTalkLink else { return false }
        device = link.device
        return true
    }

    func link(on links: NetworkLinks) throws(LinkFormProblem) -> any AppleTalkLink {
        let device = LinkFormText.trimmed(device)
        guard !device.isEmpty else { throw LinkFormProblem("Enter the serial device of the TashTalk adapter.") }
        return TashTalkLink(interface: device) ?? TashTalkLink(device: device)
    }

    @UIBuilder func fields(state: AppState) -> Void {
        let _ = {
            if device.isEmpty { device = state.links.tashTalkDevice }
        }()
        Text("Device:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(240)
        InputTextWithHint("##at_tashtalk_device", hint: "Serial port", text: $device)
    }
}
