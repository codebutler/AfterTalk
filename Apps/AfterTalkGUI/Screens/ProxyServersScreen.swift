// ProxyServersScreen.swift
// AfterTalkGUI
//
// Proxy Servers Control Panel — re-exports an AFP file server over SMB2/3
// (`aft smb serve`) or WebDAV (`aft webdav serve`). Uses authentic Mac OS 9
// Platinum CDEF 8 tabs, stable BSD interface names, persisted config, and
// safe active-tab-only prefill.

import AppKit
import CImGui
import SwiftImGui

@MainActor
struct ProxyServersScreen: Screen {
    let appState: AppState

    private var proxy: ProxyServerService { appState.proxyService }

    // Outer 516pt -> usable content width = 516 - 29 = 487pt
    private let panelWidth: Float = 516
    private let contentWidth: Float = 487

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

        Window("Proxy Servers\(AfterTalkWindowID.proxyServers)", open: appState.$showProxyServers, flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .proxyServers }

            let activeTabBusy = proxy.selectedTabIndex == 0
                ? (proxy.smbRunning || proxy.smbStarting)
                : (proxy.davRunning || proxy.davStarting)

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

            let rightEdgeX = PlatinumForm.windowPadX + contentWidth
            let hasActiveSource = appState.activeBrowserSession != nil || appState.volumeSelectState != nil

            // Shared AFP server selector bar (disabled when active tab's proxy is running)
            let fillLabelColX = PlatinumForm.labelColumnX(labels: ["Fill from:"])
            let useBtnW: Float = 148
            let pickerW = max(140, rightEdgeX - fillLabelColX - useBtnW - 8)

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

            PlatinumTabView(
                "##proxy_tabs",
                tabs: ["SMB", "WebDAV"],
                selection: proxy.$selectedTabIndex,
                width: contentWidth,
                height: 0
            ) { [self] in
                if proxy.selectedTabIndex == 0 {
                    renderSMBTab()
                } else {
                    renderWebDAVTab()
                }
            }
            Spacing()
        }
    }

    @UIBuilder private func renderSMBTab() -> Void {
        let paneInnerWidth: Float = contentWidth - 24
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["AFP Transport:", "AFP Server:", "Listen On:", "Server Name:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, paneInnerWidth - labelColX)

        Text("Status: \(proxy.smbStatus)")
        Spacing()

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
            let remaining = max(140, paneInnerWidth - guestW - 12 - userLabelW - 6 - 10 - passLabelW - 6)
            let userW = (remaining * 0.48).rounded(.down)
            let passW = max(70, remaining - userW)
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
        SameLine(offsetFromStartX: (paneInnerWidth - 3) - startW)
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

    @UIBuilder private func renderWebDAVTab() -> Void {
        let paneInnerWidth: Float = contentWidth - 24
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["AFP Transport:", "AFP Server:", "Listen On:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, paneInnerWidth - labelColX)

        Text("Status: \(proxy.davStatus)")
        Spacing()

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
        SameLine(offsetFromStartX: (paneInnerWidth - 3) - startW)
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
}
