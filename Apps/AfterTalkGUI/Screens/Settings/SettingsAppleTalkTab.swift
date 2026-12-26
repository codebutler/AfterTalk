// SettingsAppleTalkTab.swift
// AfterTalkGUI
//
// Settings Tab 0: Network (AppleTalk interfaces, LocalTalk over UDP, TashTalk USB LocalTalk,
// AURP Tunnels, and Advanced network access / Local Node settings) organized with Classic Mac OS 9
// CDEF 8 tabs (General, TashTalk, AURP, Advanced).

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension SettingsScreen {
    // MARK: - Pane 0: Network

    @UIBuilder func renderAppleTalkHeader(width: Float) -> Void {
        let scopeText: String = {
            switch appState.browseScope {
            case .automatic:
                let count = max(appState.nbpBrowser.interfaceStatuses.count, appState.interfaceItems.count)
                return count > 0
                    ? "Automatic (\(PlatinumForm.plural(count, "interface")))"
                    : "Automatic (All Active)"
            case .interfaces(let set):
                if set.isEmpty {
                    return "No interfaces selected"
                }
                if set.count == 1, let only = set.first {
                    return NetworkInterfaceDisplay.label(for: only)
                }
                return "\(PlatinumForm.plural(set.count, "interface")) selected"
            }
        }()
        renderPaneHeader(
            id: "network",
            icon: SystemIconTextures.shared.appleTalk32,
            title: "Network",
            subtitle: scopeText,
            width: width,
            monitor: SettingsMonitorAction("Tools...", tooltip: "Open AppleTalk Tools") { [self] in
                appState.openAppleTalkToolsWindow()
            }
        )
    }

    @UIBuilder func renderAppleTalkBody(width: Float) -> Void {
        let tabInnerWidth = max(320, width - 24)
        let labels = appState.mountLabels
        let labelColX = PlatinumForm.labelColumnX(
            labels: labels.supportsHelperDaemon
                ? ["Connect via:", "Network Access:", "Local Node:", "USB Device:", "Device Path:"]
                : ["Connect via:", "Local Node:", "USB Device:", "Device Path:"],
            startX: 0,
            gap: 10
        )

        PlatinumTabView(
            "##settings_network_tabs",
            tabs: ["Interfaces", "LocalTalk", "Advanced"],
            selection: appState.$selectedNetworkSettingsTab,
            width: width,
            height: -2
        ) { [self] in
            switch appState.selectedNetworkSettingsTab {
            case 0:
                renderNetworkInterfacesTab(innerWidth: tabInnerWidth)
            case 1:
                renderNetworkLocalTalkTab(innerWidth: tabInnerWidth, labelColX: labelColX)
            default:
                renderNetworkAdvancedTab(innerWidth: tabInnerWidth, labelColX: labelColX)
            }
        }
    }

    // MARK: - Tab 0: Interfaces

    @UIBuilder private func renderNetworkInterfacesTab(innerWidth: Float) -> Void {
        let labels = appState.mountLabels
        let isAutomaticScope = (appState.browseScope == .automatic)
        let statuses = appState.nbpBrowser.interfaceStatuses
        let statusByInterface: [String: InterfaceBrowseStatus] = Dictionary(
            uniqueKeysWithValues: statuses.map { ($0.interface, $0) }
        )
        let needsHelperRow = labels.supportsHelperDaemon && statuses.contains(where: { $0.state == .needsHelper })

        // Top row: Automatic checkbox + Refresh button
        let topOriginX = UI.cursorPos.x
        let autoBinding = Binding<Bool>(
            get: { isAutomaticScope },
            set: { newVal in
                guard newVal != isAutomaticScope else { return }
                appState.setAutomaticBrowseScope(newVal)
            }
        )
        Checkbox("Automatically use all active interfaces", value: autoBinding)
        let refreshW: Float = 74
        SameLine(spacing: 0)
        SetCursorPosX(max(UI.cursorPos.x + 8, topOriginX + innerWidth - refreshW))
        Button("Refresh##net_ifaces_refresh", size: ImVec2(refreshW, 0)) { [self] in
            appState.refreshInterfaces()
        }

        Spacing()

        // Full-height multi-select interface table with live per-interface status
        ContentRegion { [self] rem in
            let helperReserve: Float = needsHelperRow ? 32 : 0
            let tableH = max(120, rem.y - helperReserve)
            let items = appState.interfaceItems

            BeginDisabled(isAutomaticScope) { [self] in
                ListFontScope { [self] in
                    Table(
                        "##network_interfaces_table",
                        columns: 3,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(innerWidth, tableH)
                    ) { [self] in
                        TableSetupColumn("On", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 32)
                        TableSetupColumn("Interface", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.44)
                        TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.56)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        if items.isEmpty {
                            TableNextRow()
                            TableNextColumn()
                            TableNextColumn()
                            TextDisabled("No active network interfaces detected.")
                            TableNextColumn()
                        } else {
                            ForEachIndex(items.indices) { i in
                                let item = items[i]
                                let isChecked: Bool = {
                                    switch appState.browseScope {
                                    case .automatic:
                                        return true
                                    case .interfaces(let set):
                                        return set.contains(item.bsdName)
                                    }
                                }()
                                let checkBinding = Binding<Bool>(
                                    get: { isChecked },
                                    set: { newVal in
                                        guard newVal != isChecked else { return }
                                        appState.setInterfaceEnabled(item.bsdName, enabled: newVal)
                                    }
                                )
                                let st = statusByInterface[item.bsdName]

                                TableNextRow()

                                TableNextColumn()
                                Checkbox("##iface_chk_\(i)", value: checkBinding)

                                TableNextColumn()
                                Text(item.label).alignTextToFramePadding()

                                TableNextColumn()
                                if !isChecked {
                                    TextDisabled("Off").alignTextToFramePadding()
                                } else if let st {
                                    let detail: String = {
                                        switch st.state {
                                        case .browsing:
                                            let base = st.serverCount > 0
                                                ? "Browsing (\(PlatinumForm.plural(st.serverCount, "server")))"
                                                : "Browsing"
                                            if let router = appState.nbpBrowser.routerInfo(for: st.interface) {
                                                if let zone = router.defaultZone, !zone.isEmpty {
                                                    return "\(base) · Zone: \(zone)"
                                                }
                                                return "\(base) · Net \(router.networkRange.start)–\(router.networkRange.end)"
                                            }
                                            return base
                                        case .starting:
                                            return "Starting..."
                                        case .needsHelper:
                                            return "Needs AfterTalk Helper"
                                        case .failed(let msg):
                                            return PlatinumForm.friendlyError(msg)
                                        }
                                    }()
                                    if st.state == .needsHelper {
                                        Text(detail)
                                            .alignTextToFramePadding()
                                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumWarningTextColor)
                                    } else {
                                        Text(detail).alignTextToFramePadding()
                                    }
                                } else {
                                    TextDisabled("Ready").alignTextToFramePadding()
                                }
                            }
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }
            }

            // Inline Helper action directly where needed (macOS only)
            if needsHelperRow {
                Spacing()
                let helperOriginX = UI.cursorPos.x
                if fskit.helperStatus == .notRegistered {
                    let btnW: Float = 164
                    Dummy(size: ImVec2(0, 0))
                    SameLine(offsetFromStartX: max(0, helperOriginX + innerWidth - btnW))
                    Button("Enable Helper", size: ImVec2(btnW, 0)) { [self] in
                        fskit.registerHelperDaemon()
                    }
                } else if fskit.helperStatus == .requiresApproval {
                    let btnW: Float = 164
                    Dummy(size: ImVec2(0, 0))
                    SameLine(offsetFromStartX: max(0, helperOriginX + innerWidth - btnW))
                    Button("Open System Settings...", size: ImVec2(btnW, 0)) { [self] in
                        fskit.openSystemExtensionSettings()
                    }
                }
            }
        }
    }

    // MARK: - Tab 1: LocalTalk (LocalTalk over UDP + TashTalk USB LocalTalk)

    @UIBuilder private func renderNetworkLocalTalkTab(innerWidth: Float, labelColX: Float) -> Void {
        let labels = appState.mountLabels
        let boxInnerWidth = max(240, innerWidth - 20)

        PlatinumGroupBox("LocalTalk over UDP", width: innerWidth) { [self] in
            let ltoUDPBinding = Binding<Bool>(
                get: { appState.enableLToUDP },
                set: { appState.setEnableLToUDP($0) }
            )
            Checkbox("Enable LocalTalk over UDP", value: ltoUDPBinding)
            Caption(labels.ltoUDPCaption, wrapped: true)
        }

        Spacing()

        PlatinumGroupBox("TashTalk (USB LocalTalk)", width: innerWidth) { [self] in
            let tashTalkBinding = Binding<Bool>(
                get: { appState.enableTashTalk },
                set: { appState.setEnableTashTalk($0) }
            )
            Checkbox("Enable TashTalk USB LocalTalk", value: tashTalkBinding)
            Caption("1,000,000 baud · 8N1 · RTS/CTS hardware flow control (direct USB serial, no Helper required).", wrapped: true)

            Spacing()

            let refreshW: Float = 72
            let pickerW = max(120, boxInnerWidth - labelColX - refreshW - 8)
            let devices = appState.availableSerialDevices
            let currentPath = appState.tashTalkDevicePath

            let pickerPreview: String = {
                if let match = devices.first(where: { $0.path == currentPath }) {
                    return match.displayLabel
                }
                if devices.isEmpty {
                    return "No USB serial devices detected"
                }
                if !currentPath.isEmpty {
                    return currentPath
                }
                return "Select USB serial device..."
            }()

            Text("USB Device:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            SetNextItemWidth(pickerW)
            Combo("##at_tashtalk_picker", previewValue: pickerPreview) { [self] in
                if devices.isEmpty {
                    Selectable(
                        "No USB serial devices detected",
                        selected: .constant(false),
                        flags: ImGuiSelectableFlags(ImGuiSelectableFlags_Disabled.rawValue)
                    ) {}
                } else {
                    ForEachIndex(devices.indices) { i in
                        let dev = devices[i]
                        let isSelected = (dev.path == currentPath)
                        Selectable(dev.displayLabel, selected: .constant(isSelected)) {
                            appState.setTashTalkDevicePath(dev.path)
                        }
                    }
                }
            }
            SameLine(spacing: 8)
            Button("Refresh", size: ImVec2(refreshW, 0)) { [self] in
                appState.refreshSerialDevices()
            }

            let devicePathBinding = Binding<String>(
                get: { appState.tashTalkDevicePath },
                set: { appState.setTashTalkDevicePath($0) }
            )
            let manualHint: String = {
                #if os(Linux)
                return "/dev/ttyUSB0 or /dev/ttyACM0"
                #else
                return "/dev/cu.usbserial-... or /dev/cu.usbmodem..."
                #endif
            }()
            Text("Device Path:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            SetNextItemWidth(max(120, boxInnerWidth - labelColX))
            InputTextWithHint("##at_tashtalk_path", hint: manualHint, text: devicePathBinding)

            if devices.isEmpty {
                Spacing()
                Caption("No USB serial devices detected. Connect a TashTalk USB adapter and click Refresh, or enter a device path manually.", wrapped: true)
            }
        }
    }

    // MARK: - Tab 2: Advanced

    @UIBuilder private func renderNetworkAdvancedTab(innerWidth: Float, labelColX: Float) -> Void {
        let labels = appState.mountLabels
        let fieldWidth = max(140, innerWidth - labelColX)

        if labels.supportsHelperDaemon {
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
            Separator()
            Spacing()
        }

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
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                .alignTextToFramePadding()
        }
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
}
