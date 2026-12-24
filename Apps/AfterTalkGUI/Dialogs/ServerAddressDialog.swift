// ServerAddressDialog.swift
// AfterTalkGUI
//
// Dedicated fixed Platinum modal for connecting directly by TCP/IP,
// AppleTalk address (net.node.socket), or AfterTalk UDP Tunnel.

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
        ImGuiWindowFlags_NoDocking.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        if state.showServerAddressModal {
            SetNextWindowSize(ImVec2(dialogWidth, 0))
                .condition(ImGuiCond(ImGuiCond_Always.rawValue))

            Window("Server Address\(AfterTalkWindowID.serverAddress)",
                   open: state.$showServerAddressModal,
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
                    "Address:",
                    "AppleTalk Address:",
                    "Local Bind IP:"
                ])
                let rightEdgeX = PlatinumForm.windowPadX + contentWidth
                let fieldWidth = max(120, rightEdgeX - labelColX)

                Text("Connect using:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                Combo("##addr_transport",
                      currentItem: transportBinding,
                      items: ["TCP/IP", "AppleTalk", "UDP Tunnel (Experimental)"])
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

                case .udp:
                    Text("AppleTalk Address:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    if UI.isWindowAppearing {
                        SetKeyboardFocusHere()
                    }
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##addr_udp_target", hint: "0.226.251", text: state.$addressDraftUDPTarget)
                        .onSubmit { [self] in submitIfValid() }

                    Text("Local Bind IP:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(120)
                    InputText("##addr_udp_bind", text: state.$addressDraftUDPBind)
                        .onSubmit { [self] in submitIfValid() }
                    SameLine(spacing: 10)
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    let portW = max(56, rightEdgeX - (labelColX + 120 + 10 + UI.calcTextSize("Port:").x + 6))
                    SetNextItemWidth(portW)
                    InputTextWithHint("##addr_udp_port", hint: "1029", text: state.$addressDraftUDPPort)
                        .onSubmit { [self] in submitIfValid() }

                    Spacing()
                    Caption("For Classic Macs running AfterTalkDriver over UDP.", wrapped: true)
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
            guard let addr = try? ProxyServerService.parseAppleTalkAddress(state.addressDraftAppleTalk) else {
                return nil
            }
            let label = "\(addr.network).\(addr.node).\(addr.socket)"
            return ServerSelection(name: label, transport: .etherTalk(interface: iface, address: addr))

        case .udp:
            let bindIP = state.addressDraftUDPBind.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bindIP.isEmpty else { return nil }
            let portText = state.addressDraftUDPPort.trimmingCharacters(in: .whitespacesAndNewlines)
            let port: UInt16
            if portText.isEmpty {
                port = 1029
            } else if let parsed = UInt16(portText), parsed > 0 {
                port = parsed
            } else {
                return nil
            }
            guard let targetAddr = try? ProxyServerService.parseAppleTalkAddress(state.addressDraftUDPTarget) else {
                return nil
            }
            let label = "\(targetAddr.network).\(targetAddr.node).\(targetAddr.socket)"
            return ServerSelection(
                name: label,
                transport: .udp(bindAddress: bindIP, bindPort: port, serverAddress: targetAddr)
            )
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
        case .udp:
            if state.addressDraftUDPBind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Enter a local bind IP address (e.g. 0.0.0.0)."
            }
            let portText = state.addressDraftUDPPort.trimmingCharacters(in: .whitespacesAndNewlines)
            if !portText.isEmpty && (UInt16(portText) ?? 0) == 0 {
                return "Enter a valid UDP port (1-65535)."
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
