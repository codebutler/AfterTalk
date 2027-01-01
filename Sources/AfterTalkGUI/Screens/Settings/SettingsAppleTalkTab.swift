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
        let count = appState.links.enabledNetworks.count
        renderPaneHeader(
            id: "network",
            icon: SystemIconTextures.shared.appleTalk32,
            title: "Network",
            subtitle: count == 0 ? "All networks are off." : "AfterTalk uses \(PlatinumForm.plural(count, "network")).",
            width: width,
            monitor: SettingsMonitorAction("Tools...", tooltip: "Open AppleTalk Tools") { [self] in
                appState.openAppleTalkToolsWindow()
            }
        )
    }

    @UIBuilder func renderAppleTalkBody(width: Float) -> Void {
        let tabInnerWidth = max(320, width - 24)
        let labels = appState.mountLabels
        let supportsHelper = labels.supportsHelperDaemon && PlatformBridge.supportsPrivilegedHelper
        let labelColX = PlatinumForm.labelColumnX(
            labels: supportsHelper
                ? ["Connect via:", "Network Access:", "Local Node:", "USB Device:", "Device Path:"]
                : ["Connect via:", "Local Node:", "USB Device:", "Device Path:"],
            startX: 0,
            gap: 10
        )

        PlatinumTabView(
            "##settings_network_tabs",
            tabs: ["Networks", "TashTalk", "Advanced"],
            selection: appState.$selectedNetworkSettingsTab,
            width: width,
            height: -2
        ) { [self] in
            switch appState.selectedNetworkSettingsTab {
            case 0:
                renderNetworksTab(innerWidth: tabInnerWidth)
            case 1:
                renderNetworkTashTalkTab(innerWidth: tabInnerWidth, labelColX: labelColX)
            default:
                renderNetworkAdvancedTab(innerWidth: tabInnerWidth, labelColX: labelColX)
            }
        }
    }

    // MARK: - Tab 0: Networks

    @UIBuilder private func renderNetworksTab(innerWidth: Float) -> Void {
        let labels = appState.mountLabels
        let statuses = appState.discovery.nbp.interfaceStatuses
        let statusByInterface: [String: InterfaceBrowseStatus] = Dictionary(
            uniqueKeysWithValues: statuses.map { ($0.interface, $0) }
        )
        let needsHelperRow = labels.supportsHelperDaemon
            && PlatformBridge.supportsPrivilegedHelper
            && statuses.contains(where: { $0.state == .needsHelper })

        let topOriginX = UI.cursorPos.x
        Text("Computer Name:").alignTextToFramePadding()
        SameLine(spacing: 8)
        SetNextItemWidth(topOriginX + innerWidth - UI.cursorPos.x)
        InputText(
            "##computer_name",
            text: Binding(
                get: { [self] in appState.computerName.name },
                set: { [self] in appState.computerName.choose($0) }
            )
        )
        Caption(
            "Other computers see this name for everything you share and in chat rooms. So do strangers, if you use the Lobby or are listed in the directory of peers, so leave out your own name if they should not know it. A service that is on takes a new name the next time it starts.",
            wrapped: true
        )
        Spacing()

        // What the list does + Refresh button
        let refreshW: Float = 74
        Text("AfterTalk uses these networks:").alignTextToFramePadding()
        SameLine(spacing: 0)
        SetCursorPosX(max(UI.cursorPos.x + 8, topOriginX + innerWidth - refreshW))
        Button("Refresh##net_ifaces_refresh", size: ImVec2(refreshW, 0)) { [self] in
            appState.refreshInterfaces()
        }

        Spacing()

        // Full-height multi-select interface table with live per-interface status
        ContentRegion { [self] rem in
            let helperErrorText: String? = (needsHelperRow && fskit.helperErrorMessage?.isEmpty == false)
                ? fskit.helperErrorMessage
                : nil
            let helperReserve: Float = (needsHelperRow ? 32 : 0) + (helperErrorText != nil ? 28 : 0)
            let tableH = max(120, rem.y - helperReserve)
            let items = appState.links.interfaceItems
                + (labels.supportsLToUDP ? NetworkInterfaceDisplay.items(for: [LToUDPConstants.interfaceString()]) : [])

            ListTable(
                "##network_interfaces_table",
                columns: 3,
                size: ImVec2(innerWidth, tableH)
            ) { [self] in
                TableSetupColumn("On", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 32)
                TableSetupColumn("Network", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.44)
                TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.56)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if items.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TableNextColumn()
                    TextDisabled("This computer is not on a network.")
                    TableNextColumn()
                } else {
                    ForEachIndex(items.indices) { i in
                        let item = items[i]
                        let isChecked = appState.links.isOn(item.bsdName)
                        let checkBinding = Binding<Bool>(
                            get: { isChecked },
                            set: { newVal in
                                guard newVal != isChecked else { return }
                                appState.links.setOn(item.bsdName, newVal)
                            }
                        )
                        let st = statusByInterface[item.bsdName]

                        TableNextRow()

                        TableNextColumn()
                        BeginDisabled(!appState.links.canTurnOff(item.bsdName)) {
                            Checkbox("##iface_chk_\(i)", value: checkBinding)
                        }

                        TableNextColumn()
                        if item.bsdName == LToUDPConstants.interfaceString() {
                            Text(item.label).alignTextToFramePadding().tooltip(labels.ltoUDPCaption)
                        } else {
                            Text(item.label).alignTextToFramePadding()
                        }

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
                                    if let router = appState.discovery.nbp.routerInfo(for: st.interface) {
                                        if let zone = router.defaultZone, !zone.isEmpty {
                                            return "\(base), Zone: \(zone)"
                                        }
                                        return "\(base), Net \(router.networkRange.start)–\(router.networkRange.end)"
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

            // Inline Helper action directly where needed (macOS only)
            if needsHelperRow {
                Spacing()
                let helperOriginX = UI.cursorPos.x
                let canEnableHelper: Bool = {
                    switch fskit.helperStatus {
                    case .notRegistered, .error:
                        return true
                    case .checking, .enabled, .requiresApproval, .notFound:
                        return false
                    }
                }()
                if canEnableHelper {
                    let btnW: Float = 164
                    Dummy(size: ImVec2(0, 0))
                    SameLine(offsetFromStartX: max(0, helperOriginX + innerWidth - btnW))
                    BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) { [self] in
                        Button("Enable Helper", size: ImVec2(btnW, 0)) { [self] in
                            fskit.registerHelperDaemon()
                        }
                    }
                } else if fskit.helperStatus == .requiresApproval {
                    let btnLabel = "Open System Settings..."
                    let btnW = max(164, ceil(UI.calcTextSize(btnLabel).x + 24))
                    Dummy(size: ImVec2(0, 0))
                    SameLine(offsetFromStartX: max(0, helperOriginX + innerWidth - btnW))
                    BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) { [self] in
                        Button(btnLabel, size: ImVec2(btnW, 0)) { [self] in
                            fskit.openSystemExtensionSettings()
                        }
                    }
                }
                if let helperErrorText {
                    Spacing()
                    ErrorText(helperErrorText)
                }
            }
        }
    }

    // MARK: - Tab 1: TashTalk (USB LocalTalk)

    @UIBuilder private func renderNetworkTashTalkTab(innerWidth: Float, labelColX: Float) -> Void {
        let boxInnerWidth = max(240, innerWidth - 20)

        PlatinumGroupBox("TashTalk (USB LocalTalk)", width: innerWidth) { [self] in
            let tashTalkBinding = Binding<Bool>(
                get: { appState.links.enableTashTalk },
                set: { appState.links.setEnableTashTalk($0) }
            )
            Checkbox("Enable TashTalk USB LocalTalk", value: tashTalkBinding)
            Caption("1,000,000 baud, 8N1, RTS/CTS hardware flow control (direct USB serial, no Helper required).", wrapped: true)

            Spacing()

            let devices = appState.links.serialDevices
            let devicePathBinding = Binding<String>(
                get: { appState.links.tashTalkDevice },
                set: { appState.links.setTashTalkDevice($0) }
            )
            SerialDevicePicker(
                id: "at_tashtalk",
                fieldLabel: "USB Device:",
                emptyPlaceholder: "No USB serial devices detected",
                unselectedPlaceholder: "Select USB serial device...",
                devices: devices,
                devicePath: devicePathBinding,
                useCustomPath: appState.links.$useCustomTashTalkPath,
                labelColX: labelColX,
                fieldWidth: max(120, boxInnerWidth - labelColX),
                refreshWidth: 72,
                onRefresh: { [self] in
                    appState.refreshSerialDevices()
                    return appState.links.serialDevices
                }
            )
        }
    }

    // MARK: - Tab 2: Advanced

    @UIBuilder private func renderNetworkAdvancedTab(innerWidth: Float, labelColX: Float) -> Void {
        let labels = appState.mountLabels
        let fieldWidth = max(140, innerWidth - labelColX)

        if labels.supportsHelperDaemon && PlatformBridge.supportsPrivilegedHelper {
            let accessBinding = Binding<Int32>(
                get: { appState.links.accessMode.rawValue },
                set: { appState.links.setAccessMode(NetworkAccessMode(rawValue: $0) ?? .automatic) }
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
            get: { appState.links.localNode },
            set: { appState.links.setLocalNode($0) }
        )
        Text("Local Node:").alignTextToFramePadding()
        SameLine(offsetFromStartX: labelColX)
        SetNextItemWidth(72)
        InputText("##at_panel_node", text: localNodeBinding)
        SameLine(spacing: 8)
        if appState.links.isLocalNodeValid {
            Caption("1–254 (default 1)").alignTextToFramePadding()
        } else {
            SetCursorPosY(UI.cursorPos.y + (UI.frameHeight - 16) / 2)
            ErrorText("Enter 1–254", wrapped: false)
        }
    }

    private var accessModeDescription: String {
        switch appState.links.accessMode {
        case .automatic:
            return "Automatically routes physical Ethernet through AfterTalk Helper and virtual interfaces directly."
        case .direct:
            return "Connects directly without routing through AfterTalk Helper."
        case .helper:
            return "Routes all AppleTalk and TCP/IP traffic through AfterTalk Helper."
        }
    }
}
