// ServerAddressDialog.swift
// AfterTalkGUI
//
// Dedicated fixed Platinum modal for connecting directly by TCP/IP
// or AppleTalk address (net.node.socket).

import Foundation
import SwiftImGui
import CImGui
import AppleTalkCore

@MainActor
struct ServerAddressDialog: Screen {
    let state: AppState

    private let dialogWidth: Float = 448

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        if state.addressDraft.isOpen {
            Window("Connect To Server\(AfterTalkWindowID.serverAddress)",
                   open: state.addressDraft.$isOpen,
                   size: ImVec2(dialogWidth, 0),
                   sizeCondition: .always,
                   isModal: true,
                   flags: windowFlags) { [self] in
                OnWindowFocused { [self] in
                    state._focusedWindow = .serverAddress
                }

                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    state.addressDraft.close()
                }

                let transportBinding = Binding<Int32>(
                    get: { state.addressDraft.transport },
                    set: { newValue in
                        state.addressDraft.selectTransport(newValue)
                    }
                )

                let transport = state.addressDraft.selectedTransport
                let startX = UI.cursorPos.x
                let availW = UI.contentRegionAvail.x
                let labelColX = PlatinumForm.labelColumnX(
                    labels: [
                        "Connect using:",
                        "Server:",
                        "Port:",
                        "Interface:",
                        "USB Device:",
                        "Device Path:",
                        "Address:",
                        "Multicast Group:",
                        "AURP Peer:"
                    ],
                    startX: startX
                )
                let rightEdgeX = startX + availW
                let fieldWidth = max(120, rightEdgeX - labelColX)

                Text("Connect using:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                Combo("##addr_transport",
                      currentItem: transportBinding,
                      items: ["TCP/IP", "AppleTalk", "LocalTalk over UDP", "AURP Tunnel", "TashTalk (USB LocalTalk)"])
                    .itemWidth(fieldWidth)

                Spacing()

                switch transport {
                case .tcp:
                    Text("Server:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    if UI.isWindowAppearing {
                        SetKeyboardFocusHere()
                    }
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##addr_tcp_host", hint: "192.168.1.10 or hostname", text: state.addressDraft.$host)
                        .onSubmit { [self] in submitIfValid() }

                    Text("Port:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(84)
                    InputTextWithHint("##addr_tcp_port", hint: "548", text: state.addressDraft.$port)
                        .onSubmit { [self] in submitIfValid() }

                    Spacing()
                    Caption("Enter a server name or IP address for AFP over TCP/IP.", wrapped: true)

                case .appleTalk:
                    Text("Interface:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    NetworkInterfacePicker(
                        "##addr_at_iface",
                        items: state.links.interfaceItems,
                        selectedBSDName: state.addressDraft.$interface,
                        width: fieldWidth
                    )

                    Text("Address:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    if UI.isWindowAppearing {
                        SetKeyboardFocusHere()
                    }
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##addr_at_target", hint: "65280.128.250", text: state.addressDraft.$appleTalk)
                        .onSubmit { [self] in submitIfValid() }

                    Spacing()
                    Caption("Enter a network.node.socket AppleTalk address.", wrapped: true)

                case .ltoUDP:
                    Text("Address:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    if UI.isWindowAppearing {
                        SetKeyboardFocusHere()
                    }
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##addr_ltoudp_target", hint: "0.142.250", text: state.addressDraft.$ltoUDPTarget)
                        .onSubmit { [self] in submitIfValid() }

                    Text("Multicast Group:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(124)
                    InputText("##addr_ltoudp_group", text: state.addressDraft.$ltoUDPGroup)
                        .onSubmit { [self] in submitIfValid() }
                    SameLine(spacing: 10)
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    let portW = max(56, rightEdgeX - (labelColX + 124 + 10 + UI.calcTextSize("Port:").x + 6))
                    SetNextItemWidth(portW)
                    InputTextWithHint("##addr_ltoudp_port", hint: "1954", text: state.addressDraft.$ltoUDPPort)
                        .onSubmit { [self] in submitIfValid() }

                    Spacing()
                    Caption("Zero-privilege LocalTalk over UDP multicast (Mini vMac, Snow, TashRouter).", wrapped: true)

                case .aurp:
                    Text("AURP Peer:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    if UI.isWindowAppearing {
                        SetKeyboardFocusHere()
                    }
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##addr_aurp_peer", hint: "router.example.com or IP[:387]", text: state.addressDraft.$aurpPeer)
                        .onSubmit { [self] in submitIfValid() }

                    Text("Address:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##addr_aurp_target", hint: "200.42.250", text: state.addressDraft.$aurpTarget)
                        .onSubmit { [self] in submitIfValid() }

                    Spacing()
                    Caption("Connect through an RFC 1504 AURP router (Apple Internet Router, jrouter, GlobalTalk).", wrapped: true)

                case .tashTalk:
                    SerialDevicePicker(
                        id: "addr_tt",
                        fieldLabel: "USB Device:",
                        emptyPlaceholder: "No USB serial devices detected",
                        unselectedPlaceholder: "Select USB serial device...",
                        devices: state.links.serialDevices,
                        devicePath: state.addressDraft.$tashTalkDevice,
                        useCustomPath: state.addressDraft.$useCustomTashTalkPath,
                        labelColX: labelColX,
                        fieldWidth: fieldWidth,
                        refreshWidth: 68,
                        onRefresh: { [self] in
                            state.refreshSerialDevices()
                            return state.links.serialDevices
                        },
                        onSubmit: { [self] in submitIfValid() }
                    )

                    Text("Address:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    if UI.isWindowAppearing {
                        SetKeyboardFocusHere()
                    }
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##addr_tt_target", hint: "0.142.250", text: state.addressDraft.$tashTalkTarget)
                        .onSubmit { [self] in submitIfValid() }

                    Spacing()
                    Caption("Direct TashTalk USB LocalTalk serial connection (1,000,000 baud, 8N1, RTS/CTS).", wrapped: true)
                }

                if !state.addressDraft.error.isEmpty {
                    Spacing()
                    GenevaScope {
                        TextWrapped(state.addressDraft.error)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                    }
                }

                let canSubmit = state.addressDraft.validatedSelection() != nil
                DialogButtonBar(
                    trailing: [
                        DialogButton("Cancel", minWidth: 84) { [self] in
                            state.addressDraft.close()
                        },
                        DialogButton("Connect", minWidth: 92, enabled: canSubmit, isDefault: true) { [self] in
                            submitIfValid()
                        },
                    ],
                    width: availW
                )
            }
            .dialogPadding()
        }
    }

    private func submitIfValid() {
        guard let selection = state.addressDraft.validatedSelection() else {
            state.addressDraft.error = state.addressDraft.validationFailureMessage()
            return
        }
        if let reason = PlatformBridge.validateServerSelection(selection) {
            state.addressDraft.error = reason
            return
        }
        state.addressDraft.close()
        state.login.begin(for: selection)
    }
}
