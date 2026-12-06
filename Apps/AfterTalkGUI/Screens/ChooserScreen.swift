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
        SetNextWindowSize(ImVec2(480, 340))
            .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
        Window("Chooser") {
            ContentRegion { avail in
                let leftWidth: Float = 80

                // Left panel: AppleShare icon
                renderAppleShareIcon(width: leftWidth)

                SameLine(spacing: 8)

                // Right panel: Server list
                renderServerList(width: avail.x - leftWidth - 8)

                Spacing()

                // Saved servers
                if !state.savedServerStore.servers.isEmpty {
                    renderSavedServers()
                    Spacing()
                }

                // Transport controls (already declarative)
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
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1, 0.2, 0.2, 1))
                }
            }
        }
    }

    // MARK: - Transport Controls (declarative)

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
                .itemWidth(200)
            Text("Port:")
            InputText("##tcp_port", text: state.$tcpPort)
                .itemWidth(60)
        }
    }

    @UIBuilder private func renderUDPOptions() -> Void {
        HStack(spacing: 8) {
            Text("UDP Address:")
            InputText("##udp_address", text: state.$udpAddress)
                .itemWidth(200)
            Text("Port:")
            InputText("##udp_port", text: state.$udpPort)
                .itemWidth(60)
        }
    }

    // MARK: - Buttons (declarative)

    @UIBuilder private func renderButtons() -> Void {
        Checkbox("Read Only", value: state.$readOnlyMode)
        SameLine(spacing: 16)

        ContentRegion { avail in
            SetCursorPosX(avail.x - 80 * 2 - 8)
            BeginDisabled(!canConnect) { [self] in
                Button("OK", size: ImVec2(80, 0)) {
                    handleConnect()
                }
            }
        }
    }

    private var canConnect: Bool {
        if state.transportMode == 0 {
            return state.selectedServerIndex >= 0 && state.selectedServerIndex < Int32(state.discoveredServers.count)
        } else if state.transportMode == 1 {
            return !state.tcpHost.isEmpty
        } else {
            return !state.udpAddress.isEmpty
        }
    }

    // MARK: - Imperative Rendering (Selectable loops)

    @UIBuilder private func renderAppleShareIcon(width: Float) -> Void {
        Child("##left_panel", size: ImVec2(width, 200),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
            SetCursorPosY(20)
            // Center the 32px icon
            SetCursorPosX((width - 32) / 2)
            Image(textureID: SystemIconTextures.shared.appleShare32, size: ImVec2(32, 32))
            Spacing()
            // Center the label (approximate — "AppleShare" is ~60px)
            SetCursorPosX((width - 60) / 2)
            Text("AppleShare")
        }
    }

    @UIBuilder private func renderServerList(width: Float) -> Void {
        Child("##right_panel", size: ImVec2(width, 200),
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
        }
    }

    @UIBuilder private func renderSavedServers() -> Void {
        Text("Recent Servers:")
        Child("##saved_servers", size: ImVec2(0, 24),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
            SelectableList(count: state.savedServerStore.servers.count, selection: state.$selectedSavedIndex) { [self] i in
                let saved = state.savedServerStore.servers[i]
                let label = "\(saved.name)  (\(saved.connectionDescription))"
                    + (saved.lastVolume.isEmpty ? "" : "  [\(saved.lastVolume)]")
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

        if state.selectedSavedIndex >= 0 && state.selectedSavedIndex < Int32(state.savedServerStore.servers.count) {
            SameLine(spacing: 8)
            SmallButton("Connect") { [self] in
                let saved = state.savedServerStore.servers[Int(state.selectedSavedIndex)]
                state.stopDiscovery()
                state.connectSavedServer(saved)
            }
        }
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
            let port = UInt16(state.tcpPort) ?? 548
            selection = ServerSelection(
                name: state.tcpHost,
                transport: .tcp(host: state.tcpHost, port: port))
        } else {
            let port = UInt16(state.udpPort) ?? 1029
            selection = ServerSelection(
                name: "\(state.udpAddress):\(port)",
                transport: .udp(address: state.udpAddress, port: port))
        }

        state.stopDiscovery()
        state.screen = .login(server: selection)
    }
}
