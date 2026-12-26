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

    // Outer 440pt -> usable content width = 440 - 29 = 411pt
    private let dialogWidth: Float = 440
    private let contentWidth: Float = 411

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        if state.showServerAddressModal {
            Window("Server Address\(AfterTalkWindowID.serverAddress)",
                   open: state.$showServerAddressModal,
                   size: ImVec2(dialogWidth, 0),
                   sizeCondition: .always,
                   isModal: true,
                   flags: windowFlags) { [self] in
                OnWindowFocused { [self] in
                    state._focusedWindow = .serverAddress
                }

                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    state.addressDraftError = ""
                    state.showServerAddressModal = false
                }

                let transportBinding = Binding<Int32>(
                    get: { state.addressDraftTransport },
                    set: { newValue in
                        state.addressDraftTransport = newValue
                        state.addressDraftError = ""
                        state.persistAddressDraftTransport()
                    }
                )

                let transport = ServerAddressTransport(rawValue: state.addressDraftTransport) ?? .tcp
                let labelColX = PlatinumForm.labelColumnX(labels: [
                    "Connect using:",
                    "Server:",
                    "Port:",
                    "Interface:",
                    "USB Device:",
                    "Device Path:",
                    "Address:",
                    "Multicast Group:",
                    "AURP Peer:"
                ])
                let rightEdgeX = PlatinumForm.windowPadX + contentWidth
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
                    InputTextWithHint("##addr_tcp_host", hint: "192.168.1.10 or hostname", text: state.$addressDraftHost)
                        .onSubmit { [self] in submitIfValid() }

                    Text("Port:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(84)
                    InputTextWithHint("##addr_tcp_port", hint: "548", text: state.$addressDraftPort)
                        .onSubmit { [self] in submitIfValid() }

                    Spacing()
                    Caption("Enter a server name or IP address for AFP over TCP/IP.", wrapped: true)

                case .appleTalk:
                    Text("Interface:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    NetworkInterfacePicker(
                        "##addr_at_iface",
                        items: state.interfaceItems,
                        selectedBSDName: state.$addressDraftInterface,
                        width: fieldWidth
                    )

                    Text("Address:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    if UI.isWindowAppearing {
                        SetKeyboardFocusHere()
                    }
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##addr_at_target", hint: "65280.128.250", text: state.$addressDraftAppleTalk)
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
                    InputTextWithHint("##addr_ltoudp_target", hint: "0.142.250", text: state.$addressDraftLToUDPTarget)
                        .onSubmit { [self] in submitIfValid() }

                    Text("Multicast Group:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(124)
                    InputText("##addr_ltoudp_group", text: state.$addressDraftLToUDPGroup)
                        .onSubmit { [self] in submitIfValid() }
                    SameLine(spacing: 10)
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    let portW = max(56, rightEdgeX - (labelColX + 124 + 10 + UI.calcTextSize("Port:").x + 6))
                    SetNextItemWidth(portW)
                    InputTextWithHint("##addr_ltoudp_port", hint: "1954", text: state.$addressDraftLToUDPPort)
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
                    InputTextWithHint("##addr_aurp_peer", hint: "router.example.com or IP[:387]", text: state.$addressDraftAURPPeer)
                        .onSubmit { [self] in submitIfValid() }

                    Text("Address:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##addr_aurp_target", hint: "200.42.250", text: state.$addressDraftAURPTarget)
                        .onSubmit { [self] in submitIfValid() }

                    Spacing()
                    Caption("Connect through an RFC 1504 AURP router (Apple Internet Router, jrouter, GlobalTalk).", wrapped: true)

                case .tashTalk:
                    let devices = state.availableSerialDevices
                    let refreshW: Float = 68
                    let pickerW = max(100, fieldWidth - refreshW - 8)
                    let devPreview: String = {
                        if let m = devices.first(where: { $0.path == state.addressDraftTashTalkDevice }) {
                            return m.displayLabel
                        }
                        return devices.isEmpty ? "No USB serial devices detected" : state.addressDraftTashTalkDevice
                    }()
                    Text("USB Device:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(pickerW)
                    Combo("##addr_tt_picker", previewValue: devPreview) { [self] in
                        if devices.isEmpty {
                            Selectable(
                                "No USB serial devices detected",
                                selected: .constant(false),
                                flags: ImGuiSelectableFlags(ImGuiSelectableFlags_Disabled.rawValue)
                            ) {}
                        } else {
                            ForEachIndex(devices.indices) { i in
                                let dev = devices[i]
                                Selectable(dev.displayLabel, selected: .constant(dev.path == state.addressDraftTashTalkDevice)) {
                                    state.addressDraftTashTalkDevice = dev.path
                                }
                            }
                        }
                    }
                    SameLine(spacing: 8)
                    Button("Refresh", size: ImVec2(refreshW, 0)) { [self] in
                        state.refreshSerialDevices()
                    }

                    Text("Device Path:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##addr_tt_path", hint: "/dev/cu.usbserial-...", text: state.$addressDraftTashTalkDevice)
                        .onSubmit { [self] in submitIfValid() }

                    Text("Address:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    if UI.isWindowAppearing {
                        SetKeyboardFocusHere()
                    }
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##addr_tt_target", hint: "0.142.250", text: state.$addressDraftTashTalkTarget)
                        .onSubmit { [self] in submitIfValid() }

                    Spacing()
                    Caption("Direct TashTalk USB LocalTalk serial connection (1,000,000 baud, 8N1, RTS/CTS).", wrapped: true)
                }

                if !state.addressDraftError.isEmpty {
                    Spacing()
                    GenevaScope {
                        TextWrapped(state.addressDraftError)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.1, 0.1, 1.0))
                    }
                }

                Spacing()
                Separator()
                Spacing()

                let canSubmit = validatedSelection() != nil
                let cancelW: Float = 84
                let connectW: Float = 92
                let btnGap: Float = 12
                let btnStartX = (rightEdgeX - 3) - (cancelW + btnGap + connectW)

                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: btnStartX)
                Button("Cancel", size: ImVec2(cancelW, 0)) { [self] in
                    state.addressDraftError = ""
                    state.showServerAddressModal = false
                }
                SameLine(spacing: btnGap)
                BeginDisabled(!canSubmit) { [self] in
                    Button("Connect", size: ImVec2(connectW, 0)) {
                        submitIfValid()
                    }
                    .isDefault(canSubmit)
                }
                Spacing()
            }
        }
    }

    private func validatedSelection() -> ServerSelection? {
        let transport = ServerAddressTransport(rawValue: state.addressDraftTransport) ?? .tcp
        switch transport {
        case .tcp:
            let host = state.addressDraftHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else { return nil }
            let portText = state.addressDraftPort.trimmingCharacters(in: .whitespacesAndNewlines)
            let port: UInt16
            if portText.isEmpty {
                port = 548
            } else if let parsed = UInt16(portText), parsed > 0 {
                port = parsed
            } else {
                return nil
            }
            return ServerSelection(name: host, transport: .tcp(host: host, port: port))

        case .appleTalk:
            let iface = state.addressDraftInterface
            guard !iface.isEmpty, iface != "(none)" else { return nil }
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(state.addressDraftAppleTalk) else {
                return nil
            }
            let label = "\(addr.network).\(addr.node).\(addr.socket)"
            return ServerSelection(name: label, transport: .etherTalk(interface: iface, address: addr))

        case .ltoUDP:
            let group = state.addressDraftLToUDPGroup.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !group.isEmpty else { return nil }
            let portText = state.addressDraftLToUDPPort.trimmingCharacters(in: .whitespacesAndNewlines)
            let port: UInt16
            if portText.isEmpty {
                port = LToUDPConstants.defaultPort
            } else if let parsed = UInt16(portText), parsed > 0 {
                port = parsed
            } else {
                return nil
            }
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(state.addressDraftLToUDPTarget) else {
                return nil
            }
            let label = "\(addr.network).\(addr.node).\(addr.socket)"
            return ServerSelection(name: label, transport: .ltoUDP(group: group, port: port, address: addr))

        case .aurp:
            guard let peer = AURPConstants.parseSpec(state.addressDraftAURPPeer) else { return nil }
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(state.addressDraftAURPTarget) else {
                return nil
            }
            let label = "\(addr.network).\(addr.node).\(addr.socket)"
            return ServerSelection(
                name: label,
                transport: .aurp(
                    peerHost: peer.peerHost,
                    peerPort: peer.peerPort,
                    localPort: peer.localPort,
                    address: addr
                )
            )

        case .tashTalk:
            let rawDev = state.addressDraftTashTalkDevice.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawDev.isEmpty else { return nil }
            let devPath = TashTalkConstants.parseSpec(rawDev) ?? rawDev
            guard let addr = try? PlatinumForm.parseAppleTalkAddress(state.addressDraftTashTalkTarget) else {
                return nil
            }
            let label = "\(addr.network).\(addr.node).\(addr.socket)"
            return ServerSelection(name: label, transport: .tashTalk(device: devPath, address: addr))
        }
    }

    private func validationFailureMessage() -> String {
        let transport = ServerAddressTransport(rawValue: state.addressDraftTransport) ?? .tcp
        switch transport {
        case .tcp:
            let host = state.addressDraftHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if host.isEmpty { return "Enter a server name or IP address." }
            return "Enter a valid TCP port (1-65535)."
        case .appleTalk:
            if state.addressDraftInterface.isEmpty || state.addressDraftInterface == "(none)" {
                return "No Ethernet interface is available."
            }
            return "Enter a valid AppleTalk address (net.node.socket)."
        case .ltoUDP:
            if state.addressDraftLToUDPGroup.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Enter a multicast group address (e.g. 239.192.76.84)."
            }
            let portText = state.addressDraftLToUDPPort.trimmingCharacters(in: .whitespacesAndNewlines)
            if !portText.isEmpty && (UInt16(portText) ?? 0) == 0 {
                return "Enter a valid UDP port (1-65535)."
            }
            return "Enter a valid AppleTalk address (net.node.socket)."
        case .aurp:
            if AURPConstants.parseSpec(state.addressDraftAURPPeer) == nil {
                return "Enter an AURP peer host or IP (optional :port)."
            }
            return "Enter a valid AppleTalk address (net.node.socket)."
        case .tashTalk:
            if state.addressDraftTashTalkDevice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Select a TashTalk USB serial device or enter its device path."
            }
            return "Enter a valid AppleTalk address (net.node.socket)."
        }
    }

    private func submitIfValid() {
        guard let selection = validatedSelection() else {
            state.addressDraftError = validationFailureMessage()
            return
        }
        state.addressDraftError = ""
        state.showServerAddressModal = false
        state.beginLogin(for: selection)
    }
}
