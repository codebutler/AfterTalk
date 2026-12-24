// SettingsScreen.swift
// AfterTalkGUI
//
// Single unified AfterTalk Settings window (Cmd+,) with 5 authentic Mac OS 9 Platinum CDEF 8 tabs:
// - AppleTalk:  automatic multi-interface discovery, live interface status with inline Helper setup,
//               and Advanced options (Network Access routing, Local Node with validation).
// - Finder:     AfterTalk File System (FSKit) extension and AfterTalk Helper status.
// - AppleShare: AFP 2.x local folder sharing setup (Network Identity, Shared Folders, Access).
// - Proxies:    SMB & WebDAV proxy server setup (Protocol radio switch — no nested tabs).
// - Appearance: Classic Mac OS 9 Platinum color variation picker with live color swatches.

import AppKit
import Foundation
import SwiftImGui
import CImGui

@MainActor
struct SettingsScreen: Screen {
    let appState: AppState

    private var fskit: FSKitMountService { appState.fskitService }
    private var sharing: FileSharingService { appState.fileSharingService }
    private var proxy: ProxyServerService { appState.proxyService }

    // Outer 532pt -> usable content width = 532 - 29 = 503pt (fits all 5 top tabs cleanly on one row)
    private let panelWidth: Float = 532
    private let contentWidth: Float = 503
    // Inside PlatinumTabView (panePadX = 12 each side): 503 - 24 = 479pt
    private let tabInnerWidth: Float = 479

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoDocking.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        SetNextWindowSize(ImVec2(panelWidth, 0))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))

        Window("Settings\(AfterTalkWindowID.settings)", open: appState.$showSettings, flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .settings }

            let tabBinding = Binding<Int32>(
                get: { appState.selectedSettingsTab },
                set: { newValue in
                    appState.selectedSettingsTab = newValue
                    if (newValue == 0 || newValue == 2 || newValue == 3) && appState.availableInterfaces.isEmpty {
                        appState.refreshInterfaces()
                    } else if newValue == 1 {
                        appState.fskitService.refreshAll()
                    }
                }
            )

            PlatinumTabView(
                "##aftertalk_settings_tabs",
                tabs: ["AppleTalk", "Finder", "AppleShare", "Proxies", "Appearance"],
                selection: tabBinding,
                width: contentWidth
            ) { [self] in
                switch appState.selectedSettingsTab {
                case 0:
                    renderAppleTalkTab()
                case 1:
                    renderFinderTab()
                case 2:
                    renderAppleShareTab()
                case 3:
                    renderProxiesTab()
                default:
                    renderAppearanceTab()
                }
            }
            Spacing()
        }
    }

    // MARK: - Tab 0: AppleTalk

    @UIBuilder private func renderAppleTalkTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Connect via:", "Network Access:", "Local Node:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)
        let isAutomaticScope = (appState.browseScope == .automatic)

        PlatinumGroupBox("Setup", width: tabInnerWidth) { [self] in
            Text("Connect via:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            let scopePreview: String = {
                switch appState.browseScope {
                case .automatic:
                    return "Automatic (All Active)"
                case .interface(let bsd):
                    return NetworkInterfaceDisplay.label(for: bsd)
                }
            }()
            SetNextItemWidth(fieldWidth)
            Combo("##at_panel_scope", previewValue: scopePreview) { [self] in
                Selectable("Automatic (All Active)", selected: .constant(isAutomaticScope)) {
                    appState.setBrowseScope(.automatic)
                }
                if !appState.interfaceItems.isEmpty {
                    Separator()
                    ForEachIndex(appState.interfaceItems.indices) { i in
                        let item = appState.interfaceItems[i]
                        let sel = (appState.browseScope == .interface(item.bsdName))
                        Selectable(item.label, selected: .constant(sel)) {
                            appState.setBrowseScope(.interface(item.bsdName))
                        }
                    }
                }
            }

            let statuses = appState.nbpBrowser.interfaceStatuses
            if !statuses.isEmpty {
                Spacing()
                GenevaScope {
                    let statusLabels = statuses.map { "\(NetworkInterfaceDisplay.label(for: $0.interface)):" }
                    let statusColX = max(labelColX, PlatinumForm.labelColumnX(labels: statusLabels, startX: 0, gap: 10))
                    ForEachIndex(statuses.indices) { i in
                        let st = statuses[i]
                        let ifaceLabel = NetworkInterfaceDisplay.label(for: st.interface)
                        let detail: String = {
                            switch st.state {
                            case .browsing:
                                return st.serverCount > 0
                                    ? "Browsing (\(PlatinumForm.plural(st.serverCount, "server")))"
                                    : "Browsing"
                            case .starting:
                                return "Starting..."
                            case .needsHelper:
                                return "Needs AfterTalk Helper"
                            case .failed(let msg):
                                return PlatinumForm.friendlyError(msg)
                            }
                        }()
                        Text("\(ifaceLabel):")
                        SameLine(offsetFromStartX: statusColX)
                        if st.state == .needsHelper {
                            Text(detail).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.55, 0.25, 0.05, 1.0))
                        } else {
                            Text(detail)
                        }
                    }
                }

                // Inline Helper action directly where needed
                if statuses.contains(where: { $0.state == .needsHelper }) {
                    Spacing()
                    if fskit.helperStatus == .notRegistered {
                        let btnW: Float = 132
                        Dummy(size: ImVec2(0, 0))
                        SameLine(offsetFromStartX: boxInnerWidth - btnW)
                        Button("Enable Helper", size: ImVec2(btnW, 0)) { [self] in
                            fskit.registerHelperDaemon()
                        }
                    } else if fskit.helperStatus == .requiresApproval {
                        let btnW: Float = 164
                        Dummy(size: ImVec2(0, 0))
                        SameLine(offsetFromStartX: boxInnerWidth - btnW)
                        Button("Open System Settings...", size: ImVec2(btnW, 0)) { [self] in
                            fskit.openSystemExtensionSettings()
                        }
                    }
                }
            }
        }

        Spacing()

        PlatinumGroupBox("Advanced", width: tabInnerWidth) { [self] in
            let accessBinding = Binding<Int32>(
                get: { appState.networkAccessMode },
                set: { newValue in
                    appState.setNetworkAccessMode(newValue)
                }
            )
            Text("Network Access:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            Combo(
                "##at_panel_access",
                currentItem: accessBinding,
                items: NetworkAccessMode.allCases.map(\.label)
            )
            .itemWidth(fieldWidth)

            Spacing()
            Caption(accessModeDescription, wrapped: true)
            Spacing()

            let localNodeBinding = Binding<String>(
                get: { appState.globalLocalNode },
                set: { newValue in
                    let digitsOnly = String(newValue.filter(\.isNumber).prefix(3))
                    appState.globalLocalNode = digitsOnly
                    if appState.isGlobalLocalNodeValid {
                        appState.persistAppleTalkPreferences()
                    }
                }
            )
            Text("Local Node:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            SetNextItemWidth(72)
            InputText("##at_panel_node", text: localNodeBinding)
            SameLine(spacing: 8)
            if appState.isGlobalLocalNodeValid {
                Caption("1–254 (default 1)").alignTextToFramePadding()
            } else {
                Text("Enter 1–254")
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
                    .alignTextToFramePadding()
            }
        }
    }

    // MARK: - Tab 1: Finder

    @UIBuilder private func renderFinderTab() -> Void {
        let boxInnerWidth = tabInnerWidth - 20

        PlatinumGroupBox("AfterTalk File System", width: tabInnerWidth) { [self] in
            Image(textureID: SystemIconTextures.shared.finder32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Status: \(extensionStatusCopy)")
                Caption("Allows AFP volumes to mount natively in macOS Finder.", wrapped: true)
                if let hint = extensionGuidanceCopy {
                    Caption(hint, wrapped: true)
                }
            }

            if fskit.extensionStatus == .disabled {
                Spacing()
                let settingsW: Float = 164
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - settingsW)
                Button("Open System Settings...", size: ImVec2(settingsW, 0)) { [self] in
                    fskit.openSystemExtensionSettings()
                }
            }
        }

        Spacing()

        PlatinumGroupBox("AfterTalk Helper", width: tabInnerWidth) { [self] in
            Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Status: \(helperStatusCopy)")
                Caption("Provides background network access for Finder mounts and EtherTalk.", wrapped: true)
                if let hint = helperGuidanceCopy {
                    Caption(hint, wrapped: true)
                }
            }

            if fskit.helperStatus == .notRegistered {
                Spacing()
                let actionW: Float = 132
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - actionW)
                Button("Enable Helper", size: ImVec2(actionW, 0)) { [self] in
                    fskit.registerHelperDaemon()
                }
            } else if fskit.helperStatus == .requiresApproval {
                Spacing()
                let actionW: Float = 164
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - actionW)
                Button("Open System Settings...", size: ImVec2(actionW, 0)) { [self] in
                    fskit.openSystemExtensionSettings()
                }
            }
        }
    }

    // MARK: - Tab 2: AppleShare (Setup)

    @UIBuilder private func renderAppleShareTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Server Name:", "Share on:", "Network:", "Volume Name:", "Username:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)

        // Header with AppleShare icon, status, Activity monitor shortcut, and Start/Stop button
        Image(textureID: SystemIconTextures.shared.appleShare32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            if sharing.isRunning {
                Text("AppleShare is on.")
                let displayName = sharing.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
                let namePart = displayName.isEmpty ? "AppleShare" : "\"\(displayName)\""
                Caption("Sharing \(namePart) · \(PlatinumForm.plural(sharing.connectedSessions.count, "connected user")).")
            } else if sharing.isStarting {
                Text("Starting AppleShare...")
                Caption("Waiting for AppleTalk network registration...")
            } else {
                Text("AppleShare is off.")
                if !sharing.statusMessage.isEmpty && sharing.statusMessage != "AppleShare is off." {
                    Caption(sharing.statusMessage)
                } else {
                    Caption("Shares local folders over AppleTalk.")
                }
            }
        }

        let startBtnW: Float = 84
        let actBtnW: Float = 88
        if sharing.isRunning {
            SameLine(offsetFromStartX: tabInnerWidth - startBtnW - actBtnW - 8)
            Button("Activity...", size: ImVec2(actBtnW, 0)) { [self] in
                appState.openAppleShareActivityWindow()
            }
            SameLine(spacing: 8)
            Button("Stop", size: ImVec2(startBtnW, 0)) { [self] in
                sharing.stop()
            }
        } else {
            SameLine(offsetFromStartX: tabInnerWidth - startBtnW)
            let canStart = !sharing.isStarting && !sharing.volumes.isEmpty && !appState.availableInterfaces.isEmpty
            if sharing.isStarting {
                Button("Cancel", size: ImVec2(startBtnW, 0)) { [self] in
                    sharing.stop()
                }
            } else {
                BeginDisabled(!canStart) { [self] in
                    Button("Start", size: ImVec2(startBtnW, 0)) { [self] in
                        let iface = sharing.selectedInterface.isEmpty ? appState.selectedInterfaceName : sharing.selectedInterface
                        sharing.start(
                            availableInterfaces: appState.availableInterfaces,
                            useXPC: appState.shouldUseHelper(forInterface: iface)
                        )
                    }
                }
            }
        }

        Spacing()

        let ifaceBinding = Binding<String>(
            get: {
                if !sharing.selectedInterface.isEmpty && appState.availableInterfaces.contains(sharing.selectedInterface) {
                    return sharing.selectedInterface
                }
                return appState.selectedInterfaceName
            },
            set: { newBSD in
                sharing.selectedInterface = newBSD
                sharing.persistConfig()
            }
        )

        PlatinumGroupBox("Network Identity", width: tabInnerWidth) { [self] in
            BeginDisabled(sharing.isRunning || sharing.isStarting) { [self] in
                let nameBinding = Binding<String>(
                    get: { sharing.serverName },
                    set: { sharing.serverName = $0; sharing.persistConfig() }
                )
                Text("Server Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldWidth)
                InputText("##fs_server_name", text: nameBinding)

                Text("Share on:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                NetworkInterfacePicker(
                    "##fs_iface",
                    items: appState.interfaceItems,
                    selectedBSDName: ifaceBinding,
                    width: fieldWidth
                )

                let netBinding = Binding<String>(
                    get: { sharing.networkNumber },
                    set: { sharing.networkNumber = String($0.filter(\.isNumber).prefix(5)); sharing.persistConfig() }
                )
                let nodeBinding = Binding<String>(
                    get: { sharing.localNode },
                    set: { sharing.localNode = String($0.filter(\.isNumber).prefix(3)); sharing.persistConfig() }
                )
                Text("Network:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(84)
                InputText("##fs_net", text: netBinding)
                SameLine(spacing: 12)
                Text("Node:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(56)
                InputText("##fs_node", text: nodeBinding)
            }
        }

        Spacing()

        PlatinumGroupBox("Shared Folders", width: tabInnerWidth) { [self] in
            Child("##shared_folders", size: ImVec2(boxInnerWidth, 84),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                if sharing.volumes.isEmpty {
                    TextDisabled("No folders added. Click Add... to share a folder.")
                } else {
                    ListFontScope { [self] in
                        SelectableList(count: sharing.volumes.count, selection: sharing.$selectedVolumeIndex) { [self] i in
                            let v = sharing.volumes[i]
                            Image(textureID: SystemIconTextures.shared.folder16, size: ImVec2(16, 16))
                            SameLine(spacing: 6)
                            Text(v.name).tooltip(v.path)
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

            Spacing()

            BeginDisabled(sharing.isRunning || sharing.isStarting) { [self] in
                Button("Add...", size: ImVec2(76, 0)) { [self] in
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = true
                    panel.prompt = "Share Folder"
                    if panel.runModal() == .OK {
                        for url in panel.urls {
                            sharing.addVolume(url: url)
                        }
                    }
                }
                SameLine(spacing: 8)
                BeginDisabled(!hasSelectedVolume) { [self] in
                    Button("Remove", size: ImVec2(76, 0)) { [self] in
                        sharing.removeSelectedVolume()
                    }
                }
            }

            Spacing()

            BeginDisabled(sharing.isRunning || sharing.isStarting || !hasSelectedVolume) { [self] in
                let volNameBinding = Binding<String>(
                    get: {
                        let idx = Int(sharing.selectedVolumeIndex)
                        guard idx >= 0 && idx < sharing.volumes.count else { return "" }
                        return sharing.volumes[idx].name
                    },
                    set: { newValue in
                        let idx = Int(sharing.selectedVolumeIndex)
                        guard idx >= 0 && idx < sharing.volumes.count else { return }
                        sharing.volumes[idx].name = newValue
                        sharing.persistConfig()
                    }
                )
                Text("Volume Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldWidth)
                InputTextWithHint("##fs_vol_name", hint: "(select a folder above)", text: volNameBinding)
            }
        }

        Spacing()

        PlatinumGroupBox("Access", width: tabInnerWidth) { [self] in
            BeginDisabled(sharing.isRunning || sharing.isStarting) { [self] in
                let guestBinding = Binding<Bool>(
                    get: { sharing.allowGuest },
                    set: { sharing.allowGuest = $0; sharing.persistConfig() }
                )
                let roBinding = Binding<Bool>(
                    get: { sharing.readOnly },
                    set: { sharing.readOnly = $0; sharing.persistConfig() }
                )
                Checkbox("Allow guests", value: guestBinding)
                SameLine(spacing: 24)
                Checkbox("Read-only access", value: roBinding)

                Spacing()

                let halfGap: Float = 10
                let passLabelW = UI.calcTextSize("Password:").x
                let availForInputs = max(140, boxInnerWidth - labelColX - halfGap - passLabelW - 6)
                let userW = (availForInputs * 0.5).rounded(.down)
                let passW = max(70, availForInputs - userW)

                let userBinding = Binding<String>(
                    get: { sharing.authUsername },
                    set: { sharing.authUsername = $0; sharing.persistConfig() }
                )
                Text("Username:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(userW)
                InputTextWithHint("##fs_user", hint: sharing.allowGuest ? "optional" : "required", text: userBinding)
                SameLine(spacing: halfGap)
                Text("Password:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(passW)
                InputText("##fs_pass", text: sharing.$authPassword,
                          flags: Int32(ImGuiInputTextFlags_Password.rawValue))
            }
        }

        if !sharing.errorMessage.isEmpty {
            Spacing()
            Text(sharing.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
        }
    }

    // MARK: - Tab 3: Proxies (SMB / WebDAV via Radio Selector — No Nested Tabs)

    @UIBuilder private func renderProxiesTab() -> Void {
        let activeTabBusy = proxy.selectedTabIndex == 0
            ? (proxy.smbRunning || proxy.smbStarting)
            : (proxy.davRunning || proxy.davStarting)
        let hasActiveSource = appState.activeBrowserSession != nil || appState.volumeSelectState != nil

        KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
            if proxy.selectedTabIndex == 0 && !proxy.smbRunning && !proxy.smbStarting {
                startSMBFromPanel()
            } else if proxy.selectedTabIndex == 1 && !proxy.davRunning && !proxy.davStarting {
                startWebDAVFromPanel()
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
            if proxy.selectedTabIndex == 0 && !proxy.smbRunning && !proxy.smbStarting {
                startSMBFromPanel()
            } else if proxy.selectedTabIndex == 1 && !proxy.davRunning && !proxy.davStarting {
                startWebDAVFromPanel()
            }
        }

        // Top row: Protocol radio selector (SMB vs WebDAV) + live running summary
        Text("Protocol:").alignTextToFramePadding()
        SameLine(spacing: 12)
        RadioButtonInt("SMB", value: proxy.$selectedTabIndex, buttonValue: 0)
        SameLine(spacing: 18)
        RadioButtonInt("WebDAV", value: proxy.$selectedTabIndex, buttonValue: 1)

        Spacing()

        // Shared AFP server prefill bar (disabled while selected proxy is running)
        let fillLabelColX = PlatinumForm.labelColumnX(labels: ["Fill from:"], startX: 0, gap: 10)
        let useBtnW: Float = 148
        let pickerW = max(140, tabInnerWidth - fillLabelColX - useBtnW - 8)

        BeginDisabled(activeTabBusy) { [self] in
            Text("Fill from:").alignTextToFramePadding()
            SameLine(offsetFromStartX: fillLabelColX)
            SetNextItemWidth(pickerW)
            Combo("##proxy_saved_picker", previewValue: "Saved Server...") { [self] in
                let eligible = appState.savedServerStore.servers.filter { $0.transportType != "udp" }
                if eligible.isEmpty {
                    TextDisabled("No saved TCP or AppleTalk servers.")
                } else {
                    ForEachIndex(eligible.indices) { i in
                        let srv = eligible[i]
                        Selectable(PlatinumForm.formatSavedServer(srv)) {
                            appState.prefillProxy(from: srv)
                        }
                    }
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(!hasActiveSource) { [self] in
                Button("Use Current Server", size: ImVec2(useBtnW, 0)) { [self] in
                    _ = appState.prefillProxyFromCurrentConnection()
                }
            }
        }

        Spacing()

        if proxy.selectedTabIndex == 0 {
            renderSMBProxyBox()
        } else {
            renderWebDAVProxyBox()
        }
    }

    @UIBuilder private func renderSMBProxyBox() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["AFP Transport:", "AFP Server:", "Listen On:", "Server Name:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)

        let smbIfaceBinding = Binding<String>(
            get: {
                if !proxy.smbInterface.isEmpty && appState.availableInterfaces.contains(proxy.smbInterface) {
                    return proxy.smbInterface
                }
                return appState.selectedInterfaceName
            },
            set: { newBSD in
                proxy.smbInterface = newBSD
                proxy.persistConfig()
            }
        )

        PlatinumGroupBox("SMB Proxy", width: tabInnerWidth) { [self] in
            Text("Status: \(proxy.smbStatus)")
            Spacing()

            BeginDisabled(proxy.smbRunning || proxy.smbStarting) { [self] in
                Text("AFP Transport:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                let txW: Float = 112
                Combo("##smb_afp_tx", currentItem: proxy.$smbAFPTransport, items: ["TCP/IP", "AppleTalk"])
                    .itemWidth(txW)
                if proxy.smbAFPTransport == 1 {
                    SameLine(spacing: 8)
                    NetworkInterfacePicker(
                        "##smb_iface",
                        items: appState.interfaceItems,
                        selectedBSDName: smbIfaceBinding,
                        width: max(120, fieldWidth - txW - 8)
                    )
                }

                Text("AFP Server:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                if proxy.smbAFPTransport == 0 {
                    let portLabelW = UI.calcTextSize("Port:").x
                    let portW: Float = 66
                    let hostW = max(120, fieldWidth - portLabelW - portW - 14)
                    SetNextItemWidth(hostW)
                    InputTextWithHint("##smb_afp_host", hint: "192.168.1.10", text: proxy.$smbAFPHost)
                    SameLine(spacing: 8)
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(portW)
                    InputText("##smb_afp_port", text: proxy.$smbAFPPort)
                } else {
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##smb_afp_host", hint: "65280.128.250", text: proxy.$smbAFPHost)
                }

                Checkbox("Guest##smb", value: proxy.$smbGuest)
                SameLine(spacing: 12)
                let guestW = UI.calcTextSize("Guest").x + 26
                let userLabelW = UI.calcTextSize("Username:").x
                let passLabelW = UI.calcTextSize("Password:").x
                let remaining = max(120, boxInnerWidth - guestW - 12 - userLabelW - 6 - 10 - passLabelW - 6)
                let userW = (remaining * 0.48).rounded(.down)
                let passW = max(64, remaining - userW)
                BeginDisabled(proxy.smbGuest) { [self] in
                    Text("Username:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(userW)
                    InputText("##smb_user", text: proxy.$smbUsername)
                    SameLine(spacing: 10)
                    Text("Password:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(passW)
                    InputText("##smb_pass", text: proxy.$smbPassword,
                              flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                }

                Spacing()
                Separator()
                Spacing()

                let portLabelW = UI.calcTextSize("Port:").x
                let portW: Float = 66
                let bindW = max(120, fieldWidth - portLabelW - portW - 14)

                Text("Listen On:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(bindW)
                InputText("##smb_bind", text: proxy.$smbBindHost)
                SameLine(spacing: 8)
                Text("Port:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(portW)
                InputText("##smb_port", text: proxy.$smbPort)

                Text("Server Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldWidth)
                InputText("##smb_name", text: proxy.$smbServerName)

                Checkbox("Read-only access##smb", value: proxy.$smbReadOnly)
                if ProcessInfo.processInfo.environment["AFTERTALK_DEBUG_UI"] == "1" {
                    SameLine(spacing: 16)
                    Checkbox("In-Memory Test Mode", value: proxy.$smbTestMode)
                }
            }

            if !proxy.smbError.isEmpty {
                Spacing()
                Text(proxy.smbError)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            } else if proxy.smbRunning, !proxy.smbConnectURL.isEmpty {
                Spacing()
                Caption(proxy.smbConnectURL)
            }

            Spacing()
            Separator()
            Spacing()

            let openW: Float = 118
            let copyW: Float = 84
            let startW: Float = 104

            BeginDisabled(!proxy.smbRunning || proxy.smbConnectURL.isEmpty) { [self] in
                Button("Open in Finder", size: ImVec2(openW, 0)) { [self] in
                    if let url = URL(string: proxy.smbConnectURL) {
                        NSWorkspace.shared.open(url)
                    }
                }
                SameLine(spacing: 8)
                Button("Copy URL", size: ImVec2(copyW, 0)) { [self] in
                    proxy.copyToClipboard(proxy.smbConnectURL)
                }
            }
            SameLine(offsetFromStartX: (boxInnerWidth - 3) - startW)
            if proxy.smbRunning {
                Button("Stop SMB", size: ImVec2(startW, 0)) { [self] in
                    proxy.stopSMB()
                }
            } else if proxy.smbStarting {
                Button("Cancel", size: ImVec2(startW, 0)) { [self] in
                    proxy.stopSMB()
                }
            } else {
                Button("Start SMB", size: ImVec2(startW, 0)) { [self] in
                    startSMBFromPanel()
                }
                .isDefault(true)
            }
        }
    }

    @UIBuilder private func renderWebDAVProxyBox() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["AFP Transport:", "AFP Server:", "Listen On:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)

        let davIfaceBinding = Binding<String>(
            get: {
                if !proxy.davInterface.isEmpty && appState.availableInterfaces.contains(proxy.davInterface) {
                    return proxy.davInterface
                }
                return appState.selectedInterfaceName
            },
            set: { newBSD in
                proxy.davInterface = newBSD
                proxy.persistConfig()
            }
        )

        PlatinumGroupBox("WebDAV Proxy", width: tabInnerWidth) { [self] in
            Text("Status: \(proxy.davStatus)")
            Spacing()

            BeginDisabled(proxy.davRunning || proxy.davStarting) { [self] in
                Text("AFP Transport:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                let txW: Float = 112
                Combo("##dav_afp_tx", currentItem: proxy.$davAFPTransport, items: ["TCP/IP", "AppleTalk"])
                    .itemWidth(txW)
                if proxy.davAFPTransport == 1 {
                    SameLine(spacing: 8)
                    NetworkInterfacePicker(
                        "##dav_iface",
                        items: appState.interfaceItems,
                        selectedBSDName: davIfaceBinding,
                        width: max(120, fieldWidth - txW - 8)
                    )
                }

                Text("AFP Server:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                if proxy.davAFPTransport == 0 {
                    let portLabelW = UI.calcTextSize("Port:").x
                    let portW: Float = 66
                    let hostW = max(120, fieldWidth - portLabelW - portW - 14)
                    SetNextItemWidth(hostW)
                    InputTextWithHint("##dav_afp_host", hint: "192.168.1.10", text: proxy.$davAFPHost)
                    SameLine(spacing: 8)
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(portW)
                    InputText("##dav_afp_port", text: proxy.$davAFPPort)
                } else {
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##dav_afp_host", hint: "65280.128.250", text: proxy.$davAFPHost)
                }

                Caption("Sign in from a WebDAV client using your AFP username and password.", wrapped: true)

                Spacing()
                Separator()
                Spacing()

                let portLabelW = UI.calcTextSize("Port:").x
                let portW: Float = 66
                let bindW = max(120, fieldWidth - portLabelW - portW - 14)

                Text("Listen On:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(bindW)
                InputText("##dav_bind", text: proxy.$davBindHost)
                SameLine(spacing: 8)
                Text("Port:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(portW)
                InputText("##dav_port", text: proxy.$davPort)

                Checkbox("Read-only access##dav", value: proxy.$davReadOnly)
            }

            if !proxy.davError.isEmpty {
                Spacing()
                Text(proxy.davError)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            } else if proxy.davRunning, !proxy.webdavConnectURL.isEmpty {
                Spacing()
                Caption(proxy.webdavConnectURL)
            }

            Spacing()
            Separator()
            Spacing()

            let openW: Float = 118
            let copyW: Float = 84
            let startW: Float = 112

            BeginDisabled(!proxy.davRunning || proxy.webdavConnectURL.isEmpty) { [self] in
                Button("Open in Finder##dav", size: ImVec2(openW, 0)) { [self] in
                    if let url = URL(string: proxy.webdavConnectURL) {
                        NSWorkspace.shared.open(url)
                    }
                }
                SameLine(spacing: 8)
                Button("Copy URL##dav", size: ImVec2(copyW, 0)) { [self] in
                    proxy.copyToClipboard(proxy.webdavConnectURL)
                }
            }
            SameLine(offsetFromStartX: (boxInnerWidth - 3) - startW)
            if proxy.davRunning {
                Button("Stop WebDAV", size: ImVec2(startW, 0)) { [self] in
                    proxy.stopWebDAV()
                }
            } else if proxy.davStarting {
                Button("Cancel##dav", size: ImVec2(startW, 0)) { [self] in
                    proxy.stopWebDAV()
                }
            } else {
                Button("Start WebDAV", size: ImVec2(startW, 0)) { [self] in
                    startWebDAVFromPanel()
                }
                .isDefault(true)
            }
        }
    }

    // MARK: - Tab 4: Appearance

    @UIBuilder private func renderAppearanceTab() -> Void {
        let schemeBinding = Binding<Int32>(
            get: { Int32(appState.currentSchemeIndex) },
            set: { newValue in
                let idx = Int(newValue)
                if idx >= 0 && idx < platinumSchemes.count {
                    appState.selectScheme(idx)
                }
            }
        )

        PlatinumGroupBox("Platinum Variation", width: tabInnerWidth) {
            Caption("Choose the Classic Mac OS 9 highlight and accent color scheme:", wrapped: true)
            Spacing()
            let boxInnerWidth = tabInnerWidth - 20
            Child(
                "##settings_schemes_list",
                size: ImVec2(boxInnerWidth, 210),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) {
                ListFontScope {
                    SelectableList(count: platinumSchemes.count, selection: schemeBinding) { i in
                        let scheme = platinumSchemes[i]
                        let cursor = UI.cursorScreenPos
                        let swatchSize: Float = 12
                        let sy = (cursor.y + 2).rounded()
                        let sx = (cursor.x + 2).rounded()
                        DrawList(.window) { dl in
                            let fillCol = IM_COL32(scheme.c0.0, scheme.c0.1, scheme.c0.2, 255)
                            let accentCol = IM_COL32(scheme.c4.0, scheme.c4.1, scheme.c4.2, 255)
                            let borderCol = IM_COL32(0x00, 0x00, 0x00, 255)
                            dl.pointee.AddRectFilled(
                                ImVec2(sx, sy),
                                ImVec2(sx + swatchSize, sy + swatchSize),
                                fillCol, 0, 0
                            )
                            dl.pointee.AddRectFilled(
                                ImVec2(sx + swatchSize * 0.5, sy),
                                ImVec2(sx + swatchSize, sy + swatchSize),
                                accentCol, 0, 0
                            )
                            dl.pointee.AddRect(
                                ImVec2(sx, sy),
                                ImVec2(sx + swatchSize, sy + swatchSize),
                                borderCol, 0, 0, 1.0
                            )
                        }
                        Dummy(size: ImVec2(swatchSize + 4, swatchSize))
                        SameLine(spacing: 6)
                        Text(scheme.name)
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
        }
    }

    // MARK: - Helpers

    private var hasSelectedVolume: Bool {
        sharing.selectedVolumeIndex >= 0 && sharing.selectedVolumeIndex < Int32(sharing.volumes.count)
    }

    private func startSMBFromPanel() {
        let iface: String? = proxy.smbAFPTransport == 1
            ? (proxy.smbInterface.isEmpty ? appState.selectedInterfaceName : proxy.smbInterface)
            : nil
        proxy.startSMB(
            availableInterfaces: appState.availableInterfaces,
            useXPC: appState.shouldUseHelper(forInterface: iface),
            localNode: appState.parsedGlobalLocalNode
        )
    }

    private func startWebDAVFromPanel() {
        let iface: String? = proxy.davAFPTransport == 1
            ? (proxy.davInterface.isEmpty ? appState.selectedInterfaceName : proxy.davInterface)
            : nil
        proxy.startWebDAV(
            availableInterfaces: appState.availableInterfaces,
            useXPC: appState.shouldUseHelper(forInterface: iface),
            localNode: appState.parsedGlobalLocalNode
        )
    }

    private var accessModeDescription: String {
        switch NetworkAccessMode(rawValue: appState.networkAccessMode) ?? .automatic {
        case .automatic:
            return "Automatically routes physical Ethernet through AfterTalk Helper and virtual interfaces directly."
        case .direct:
            return "Connects directly without routing through AfterTalk Helper."
        case .helper:
            return "Routes all AppleTalk and TCP/IP traffic through AfterTalk Helper."
        }
    }

    private var extensionStatusCopy: String {
        switch fskit.extensionStatus {
        case .checking: return "Checking..."
        case .enabled: return "Enabled"
        case .disabled: return "Disabled"
        case .notInstalled: return "Not Installed"
        case .unavailable: return "Requires macOS 15.4+"
        case .error: return "Unavailable"
        }
    }

    private var extensionGuidanceCopy: String? {
        switch fskit.extensionStatus {
        case .disabled:
            return "Enable AfterTalk in System Settings → Login Items & Extensions."
        case .notInstalled:
            return fskit.isRunningFromApplications
                ? "Reopen AfterTalk from /Applications to finish registering the Finder extension."
                : "Move AfterTalk.app into /Applications to register the Finder extension."
        case .unavailable:
            return "Native Finder mounting requires macOS 15.4 or later."
        case .error(let msg):
            return PlatinumForm.friendlyError(msg)
        case .checking, .enabled:
            return nil
        }
    }

    private var helperStatusCopy: String {
        switch fskit.helperStatus {
        case .checking: return "Checking..."
        case .enabled: return "Enabled"
        case .requiresApproval: return "Approval Required"
        case .notRegistered: return "Disabled"
        case .notFound: return "Not Installed"
        case .error: return "Unavailable"
        }
    }

    private var helperGuidanceCopy: String? {
        switch fskit.helperStatus {
        case .requiresApproval:
            return "Approve AfterTalk Helper in System Settings → Login Items & Extensions."
        case .notRegistered:
            return "Click Enable Helper to register the background service."
        case .notFound:
            return fskit.isRunningFromApplications
                ? "The helper service is missing from this build."
                : "Move AfterTalk.app into /Applications to enable the helper service."
        case .error(let msg):
            return PlatinumForm.friendlyError(msg)
        case .checking, .enabled:
            return nil
        }
    }
}
