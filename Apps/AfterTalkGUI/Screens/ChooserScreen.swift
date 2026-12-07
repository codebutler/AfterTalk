// ChooserScreen.swift
// AfterTalkGUI
//
// Classic Mac OS Chooser-style server selection dialog

import SwiftImGui
import CImGui
import AFPProtocol
import AppleTalkCore

@MainActor
struct ChooserScreen: Screen {
    let state: AppState

    @UIBuilder var body: Void {
        let _ = state.autoStartDiscoveryIfNeeded()
        SetNextWindowSize(ImVec2(480, 0))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))
        Window("Chooser", open: state.hasOpenBrowser ? state.$showChooser : nil, flags: ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_NoCollapse.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .chooser }

            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                if canConnect { handleConnect() }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                if canConnect { handleConnect() }
            }
            if state.hasOpenBrowser {
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    state.stopDiscovery()
                    state.showChooser = false
                }
            }

            ContentRegion { avail in
                let leftWidth: Float = 86

                // Left panel: AppleShare icon (white Platinum list box)
                renderAppleShareIcon(width: leftWidth)

                SameLine(spacing: 8)

                // Right panel: Server list (white Platinum list box)
                renderServerList(width: avail.x - leftWidth - 8)

                Spacing()

                // Saved servers
                if !state.savedServerStore.servers.isEmpty {
                    renderSavedServers()
                    Spacing()
                }

                // Transport controls
                renderTransportControls()

                Spacing()
                Separator()
                Spacing()

                // Buttons
                renderButtons()

                // Error display
                if !state.discoveryError.isEmpty {
                    Spacing()
                    TextWrapped(state.discoveryError)
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.85, 0.1, 0.1, 1))
                }
            }
        }
    }

    // MARK: - Transport Controls

    @UIBuilder private func renderTransportControls() -> Void {
        HStack(spacing: 8) {
            Text("Connect via:")
            Combo("##transport", currentItem: state.$transportMode,
                  items: ["AppleTalk", "TCP/IP", "UDP Tunnel"])
                .itemWidth(150)
        }

        if state.transportMode == 0 {
            renderAppleTalkOptions()
        } else if state.transportMode == 1 {
            renderTCPOptions()
        } else {
            renderUDPOptions()
        }
    }

    @UIBuilder private func renderAppleTalkOptions() -> Void {
        HStack(spacing: 8) {
            Text("Interface:")
            Combo("##interface", currentItem: state.$selectedInterfaceIndex,
                  items: state.availableInterfaces)
                .itemWidth(150)
            Button(state.isDiscovering ? "Stop" : "Discover") { [self] in
                if state.isDiscovering { state.stopDiscovery() }
                else { state.startDiscovery() }
            }
        }
    }

    @UIBuilder private func renderTCPOptions() -> Void {
        HStack(spacing: 8) {
            Text("Server Address:")
            InputText("##tcp_host", text: state.$tcpHost)
                .onSubmit { [self] in
                    if canConnect { handleConnect() }
                }
                .itemWidth(200)
            Text("Port:")
            InputText("##tcp_port", text: state.$tcpPort)
                .onSubmit { [self] in
                    if canConnect { handleConnect() }
                }
                .itemWidth(60)
        }
    }

    @UIBuilder private func renderUDPOptions() -> Void {
        HStack(spacing: 8) {
            Text("UDP Address:")
            InputText("##udp_address", text: state.$udpAddress)
                .onSubmit { [self] in
                    if canConnect { handleConnect() }
                }
                .itemWidth(200)
            Text("Port:")
            InputText("##udp_port", text: state.$udpPort)
                .onSubmit { [self] in
                    if canConnect { handleConnect() }
                }
                .itemWidth(60)
        }
    }

    // MARK: - Buttons

    @UIBuilder private func renderButtons() -> Void {
        Checkbox("Read Only", value: state.$readOnlyMode)
        SameLine(offsetFromStartX: max(140, UI.windowSize.x - 102))
        BeginDisabled(!canConnect) { [self] in
            Button("OK", size: ImVec2(80, 0)) {
                handleConnect()
            }
            .isDefault(canConnect)
        }
        Spacing()
    }

    private var canConnect: Bool {
        if state.transportMode == 0 {
            return state.selectedServerIndex >= 0 && state.selectedServerIndex < Int32(state.discoveredServers.count)
        } else if state.transportMode == 1 {
            return !state.tcpHost.trimmingCharacters(in: .whitespaces).isEmpty
        } else {
            return !state.udpAddress.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    // MARK: - Panels

    @UIBuilder private func renderAppleShareIcon(width: Float) -> Void {
        Child("##left_panel", size: ImVec2(width, 165),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
            SetCursorPosY(24)
            SetCursorPosX((width - 32) / 2)
            Image(textureID: SystemIconTextures.shared.appleShare32, size: ImVec2(32, 32))
            Spacing()
            let labelSize = UI.calcTextSize("AppleShare")
            SetCursorPosX(max(4, (width - labelSize.x) / 2))
            Text("AppleShare")
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
    }

    @UIBuilder private func renderServerList(width: Float) -> Void {
        Child("##right_panel", size: ImVec2(width, 165),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
            Text("Select a file server:")
            Separator()

            if state.discoveredServers.isEmpty && state.isDiscovering {
                TextDisabled("Searching...")
            } else if state.discoveredServers.isEmpty && !state.isDiscovering {
                if state.transportMode == 0 {
                    TextDisabled("No servers found. Click 'Discover' to search.")
                } else {
                    TextDisabled("Enter a server address below.")
                }
            }

            SelectableList(count: state.discoveredServers.count, selection: state.$selectedServerIndex) { [self] i in
                Text(state.discoveredServers[i].displayName)
            }
            .rowDisabled { [self] i in state.discoveredServers[i].isUnavailable }
            .onDoubleClick { [self] i in
                state.selectedServerIndex = Int32(i)
                if canConnect { handleConnect() }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
    }

    @UIBuilder private func renderSavedServers() -> Void {
        HStack(spacing: 8) {
            Text("Recent Servers:")
            if state.selectedSavedIndex >= 0 && state.selectedSavedIndex < Int32(state.savedServerStore.servers.count) {
                SmallButton("Connect") { [self] in
                    let saved = state.savedServerStore.servers[Int(state.selectedSavedIndex)]
                    state.stopDiscovery()
                    state.connectSavedServer(saved)
                }
            }
        }
        let listHeight = min(Float(max(1, state.savedServerStore.servers.count)) * 22.0 + 10.0, 76.0)
        Child("##saved_servers", size: ImVec2(0, listHeight),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
            SelectableList(count: state.savedServerStore.servers.count, selection: state.$selectedSavedIndex) { [self] i in
                let saved = state.savedServerStore.servers[i]
                let address = saved.connectionDescription
                let base = saved.name == address ? saved.name : "\(saved.name)  (\(address))"
                let label = base + (saved.lastVolume.isEmpty ? "" : "  [\(saved.lastVolume)]")
                Text(label)
            }
            .onDoubleClick { [self] i in
                state.selectedSavedIndex = Int32(i)
                state.stopDiscovery()
                state.connectSavedServer(state.savedServerStore.servers[i])
            }
            .rowContextMenu { [self] i in
                if i >= 0 && i < state.savedServerStore.servers.count {
                    let savedKey = state.savedServerStore.servers[i].key
                    MenuItem("Remove from Recent") {
                        state.savedServerStore.deferredRemove(key: savedKey)
                    }
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
    }

    // MARK: - Connection Logic

    private func handleConnect() {
        let selection: ServerSelection

        if state.transportMode == 0 {
            let srvIdx = Int(state.selectedServerIndex)
            let ifIdx = Int(state.selectedInterfaceIndex)
            guard srvIdx >= 0 && srvIdx < state.discoveredServers.count,
                  ifIdx >= 0 && ifIdx < state.availableInterfaces.count else {
                return
            }
            let server = state.discoveredServers[srvIdx]
            let interface = state.availableInterfaces[ifIdx]
            let address = AppleTalkAddress(
                network: server.network, node: server.node, socket: server.socket)
            selection = ServerSelection(
                name: server.displayName,
                transport: .etherTalk(interface: interface, address: address))
        } else if state.transportMode == 1 {
            let host = state.tcpHost.trimmingCharacters(in: .whitespaces)
            let port = UInt16(state.tcpPort.trimmingCharacters(in: .whitespaces)) ?? 548
            selection = ServerSelection(
                name: host,
                transport: .tcp(host: host, port: port))
        } else {
            let addr = state.udpAddress.trimmingCharacters(in: .whitespaces)
            let port = UInt16(state.udpPort.trimmingCharacters(in: .whitespaces)) ?? 1029
            selection = ServerSelection(
                name: "\(addr):\(port)",
                transport: .udp(address: addr, port: port))
        }

        state.beginLogin(for: selection)
    }
}
