// ProgramLinkingScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum Program Linking / Remote Apple Events window:
// - Discover Classic Macs advertising `PPCToolBox` over AppleTalk ADSP (or Mac OS 9 `eppc://` TCP 3031)
// - Browse running linkable applications (`IPCListPorts`) with Creator/Type & Auth requirement
// - Authenticate via Guest or Users & Groups credentials
// - Execute built-in remote actions (Restart, Shut Down, Sleep, Empty Trash, Open App, Quit App)
//   or custom 4CC Apple Events with live reply log
// - Inspect any application's live `GetAETE` (`'ascr'`/`'gdte'`) Scripting Dictionary in a
//   Classic Mac OS 9 multi-column Geneva list

import Foundation
import CImGui
import SwiftImGui
import AppleTalkCore
import PPCToolbox

@MainActor
struct ProgramLinkingScreen: Screen {
    let appState: AppState

    private var ppc: PPCService { appState.ppcService }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        Window("Program Linking\(AfterTalkWindowID.programLinking)",
               open: appState.$showProgramLinking,
               size: ImVec2(880, 600),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(760, 500),
               maxSize: ImVec2(1440, 1080),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .programLinking }

            let ifaceBinding = Binding<String>(
                get: {
                    if !ppc.selectedInterface.isEmpty && appState.availableInterfaces.contains(ppc.selectedInterface) {
                        return ppc.selectedInterface
                    }
                    return appState.selectedInterfaceName
                },
                set: { newBSD in
                    ppc.selectedInterface = newBSD
                }
            )
            let activeIface = ifaceBinding.value

            // Top bar: Transport selector + Interface/Host + Scan button
            renderTransportBar(ifaceBinding: ifaceBinding, activeIface: activeIface)

            Spacing()

            // Main 2-column Platinum split: Left (Hosts + Linkable Apps) | Right (Auth + Actions/Dictionary Tabs)
            ContentRegion { [self] avail in
                let footerHeight: Float = 26 + PlatinumForm.resizableBottomGutter
                let bodyHeight = max(280, avail.y - footerHeight)
                let leftWidth: Float = 252
                let rightWidth = max(440, avail.x - leftWidth - 10)

                Child("##ppc_left_col", size: ImVec2(leftWidth, bodyHeight)) { [self] in
                    renderLeftColumn(activeIface: activeIface, width: leftWidth, height: bodyHeight)
                }

                SameLine(spacing: 10)

                Child("##ppc_right_col", size: ImVec2(rightWidth, bodyHeight)) { [self] in
                    renderRightColumn(activeIface: activeIface, width: rightWidth, height: bodyHeight)
                }
            }

            // Bottom Classic Mac status placard
            Separator()
            Spacing()
            renderStatusFooter()
        }
    }

    // MARK: - Top Transport Bar

    @UIBuilder private func renderTransportBar(ifaceBinding: Binding<String>, activeIface: String) -> Void {
        let modes = PPCTransportMode.allCases.map(\.label)
        Text("Transport:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(120)
        Combo("##ppc_transport", currentItem: ppc.$transportMode, items: modes)
        SameLine(spacing: 10)

        switch ppc.activeTransportMode {
        case .etherTalk:
            Text("Interface:").alignTextToFramePadding()
            SameLine(spacing: 6)
            NetworkInterfacePicker(
                "##ppc_iface",
                items: appState.interfaceItems,
                selectedBSDName: ifaceBinding,
                width: 170
            )
            SameLine(spacing: 10)
            Text("Zone:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(100)
            InputText("##ppc_zone", text: ppc.$zone)
        case .ltoUDP:
            Text("Group:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(136)
            InputText("##ppc_ltoudp_group", text: ppc.$ltoUDPGroup)
            SameLine(spacing: 8)
            Text("Port:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(64)
            InputText("##ppc_ltoudp_port", text: ppc.$ltoUDPPort)
        case .aurp:
            Text("Peer:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(200)
            InputTextWithHint("##ppc_aurp_peer", hint: "host[:387]", text: ppc.$aurpPeer)
        case .eppcTCP:
            Text("Host:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(170)
            InputTextWithHint("##ppc_eppc_host", hint: "192.168.1.50", text: ppc.$eppcHost)
            SameLine(spacing: 8)
            Text("Port:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(62)
            InputText("##ppc_eppc_port", text: ppc.$eppcPort)
        }

        SameLine(spacing: 10)
        let busy = ppc.isScanningHosts || ppc.isListingPorts
        let buttonTitle = ppc.activeTransportMode == .eppcTCP
            ? (busy ? "Connecting..." : "List Apps")
            : (busy ? "Scanning..." : "Scan Hosts")
        BeginDisabled(busy) { [self] in
            Button(buttonTitle, size: ImVec2(96, 0)) { [self] in
                ppc.scanHosts(
                    interface: activeIface,
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: activeIface)
                )
            }
        }
    }

    // MARK: - Left Column: Hosts & Linkable Applications

    @UIBuilder private func renderLeftColumn(activeIface: String, width: Float, height: Float) -> Void {
        let icons = SystemIconTextures.shared
        let hostsListHeight: Float = max(120, (height - 86) * 0.44)
        let appsListHeight: Float = max(140, height - hostsListHeight - 86)

        // 1. Program Linking Hosts
        Text("Program Linking Hosts:")
        Spacing()
        Child(
            "##ppc_hosts_well",
            size: ImVec2(width, hostsListHeight),
            childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
        ) { [self] in
            if ppc.hosts.isEmpty {
                TextDisabled(ppc.activeTransportMode == .eppcTCP ? "Using direct TCP (eppc://)" : "No PPCToolBox hosts found")
            } else {
                let hostSelection = Binding<Int32>(
                    get: { ppc.selectedHostIndex },
                    set: { newIdx in
                        if newIdx != ppc.selectedHostIndex {
                            ppc.selectedHostIndex = newIdx
                            ppc.listPorts(
                                interface: activeIface,
                                availableInterfaces: appState.availableInterfaces,
                                useXPC: appState.shouldUseHelper(forInterface: activeIface)
                            )
                        }
                    }
                )
                ListFontScope { [self] in
                    SelectableList(count: ppc.hosts.count, selection: hostSelection) { i in
                        let host = ppc.hosts[i]
                        if icons.monitor16 != ImTextureID_Invalid {
                            Image(textureID: icons.monitor16, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                        }
                        Text("\(host.name) (\(host.addressString))")
                    }
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

        Spacing()

        // 2. Linkable Applications
        Text("Linkable Applications:").alignTextToFramePadding()
        SameLine(offsetFromStartX: max(160, width - 74))
        BeginDisabled(ppc.isListingPorts || (ppc.activeTransportMode != .eppcTCP && ppc.selectedHost == nil)) { [self] in
            Button("Refresh##ppc_apps", size: ImVec2(72, 0)) { [self] in
                ppc.listPorts(
                    interface: activeIface,
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: activeIface)
                )
            }
        }

        Spacing()
        Child(
            "##ppc_apps_well",
            size: ImVec2(width, appsListHeight),
            childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
        ) { [self] in
            if ppc.ports.isEmpty {
                TextDisabled("No linkable apps listed")
            } else {
                let portSelection = Binding<Int32>(
                    get: { ppc.selectedPortIndex },
                    set: { newIdx in
                        ppc.selectedPortIndex = newIdx
                        if newIdx >= 0, Int(newIdx) < ppc.ports.count,
                           ppc.ports[Int(newIdx)].authRequired, ppc.authMode == 0 {
                            ppc.authMode = 1
                        }
                    }
                )
                ListFontScope { [self] in
                    SelectableList(count: ppc.ports.count, selection: portSelection) { i in
                        let info = ppc.ports[i]
                        let icon = (info.port.kind.creatorCode == AEConstants.finderSignature || info.port.name.lowercased() == "finder")
                            ? icons.finder16
                            : icons.application16
                        if icon != ImTextureID_Invalid {
                            Image(textureID: icon, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                        }
                        let suffix = info.authRequired ? "  (Auth)" : ""
                        Text("\(info.port.name)\(suffix)")
                    }
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
    }

    // MARK: - Right Column: Authentication + Tabs (Remote Actions / Scripting Dictionary)

    @UIBuilder private func renderRightColumn(activeIface: String, width: Float, height: Float) -> Void {
        // Classic Platinum Authentication Group Box
        PlatinumGroupBox("Users & Groups Authentication", width: width) { [self] in
            RadioButtonInt("Guest", value: ppc.$authMode, buttonValue: 0)
            SameLine(spacing: 16)
            RadioButtonInt("Registered User", value: ppc.$authMode, buttonValue: 1)

            if ppc.authMode == 1 {
                Spacing()
                Text("Name:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(160)
                InputText("##ppc_user", text: ppc.$username)
                SameLine(spacing: 12)
                Text("Password:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(160)
                InputText("##ppc_pass", text: ppc.$password, flags: Int32(ImGuiInputTextFlags_Password.rawValue))
            }
        }

        Spacing()

        // CDEF 8 Tab Well: Remote Actions | Scripting Dictionary (GetAETE)
        PlatinumTabView(
            "##ppc_right_tabs",
            tabs: ["Remote Actions", "Scripting Dictionary (GetAETE)"],
            selection: ppc.$selectedTabIndex,
            width: 0,
            height: -2
        ) { [self] in
            if ppc.selectedTabIndex == 0 {
                renderRemoteActionsTab(activeIface: activeIface)
            } else {
                renderDictionaryTab(activeIface: activeIface)
            }
        }
    }

    // MARK: - Tab 1: Remote Actions & Custom Apple Event Sender

    @UIBuilder private func renderRemoteActionsTab(activeIface: String) -> Void {
        let canTargetHost = ppc.activeTransportMode == .eppcTCP
            ? !ppc.eppcHost.trimmingCharacters(in: .whitespaces).isEmpty
            : ppc.selectedHost != nil
        let busy = ppc.isSendingEvent || ppc.isFetchingDictionary

        // Built-in Finder System Controls
        PlatinumGroupBox("Finder System Actions", width: 0) { [self] in
            BeginDisabled(!canTargetHost || busy) { [self] in
                Button("Restart") { [self] in
                    ppc.runAction(.restart, interface: activeIface, availableInterfaces: appState.availableInterfaces, useXPC: appState.shouldUseHelper(forInterface: activeIface))
                }
                SameLine(spacing: 8)
                Button("Shut Down") { [self] in
                    ppc.runAction(.shutDown, interface: activeIface, availableInterfaces: appState.availableInterfaces, useXPC: appState.shouldUseHelper(forInterface: activeIface))
                }
                SameLine(spacing: 8)
                Button("Sleep") { [self] in
                    ppc.runAction(.sleep, interface: activeIface, availableInterfaces: appState.availableInterfaces, useXPC: appState.shouldUseHelper(forInterface: activeIface))
                }
                SameLine(spacing: 8)
                Button("Empty Trash") { [self] in
                    ppc.runAction(.emptyTrash, interface: activeIface, availableInterfaces: appState.availableInterfaces, useXPC: appState.shouldUseHelper(forInterface: activeIface))
                }
            }
        }

        Spacing()

        // Selected Application Actions
        let appLabel = ppc.selectedPort.map { "Application: \($0.port.name) (\($0.port.kind.summary))" } ?? "Selected Application"
        PlatinumGroupBox(appLabel, width: 0) { [self] in
            let hasApp = canTargetHost && ppc.selectedPort != nil
            BeginDisabled(!hasApp || busy) { [self] in
                Button("Open App") { [self] in
                    ppc.runAction(.openApplication, interface: activeIface, availableInterfaces: appState.availableInterfaces, useXPC: appState.shouldUseHelper(forInterface: activeIface))
                }
                SameLine(spacing: 8)
                Button("Quit App") { [self] in
                    ppc.runAction(.quit, interface: activeIface, availableInterfaces: appState.availableInterfaces, useXPC: appState.shouldUseHelper(forInterface: activeIface))
                }
                SameLine(spacing: 8)
                Button("Open Dictionary...") { [self] in
                    ppc.fetchDictionary(interface: activeIface, availableInterfaces: appState.availableInterfaces, useXPC: appState.shouldUseHelper(forInterface: activeIface))
                }
            }

            Spacing()
            Separator()
            Spacing()

            // Quick Raw Apple Event Sender
            Text("Class:").alignTextToFramePadding()
            SameLine(spacing: 4)
            SetNextItemWidth(52)
            InputText("##ppc_ev_class", text: ppc.$customEventClass)
            SameLine(spacing: 8)
            Text("ID:").alignTextToFramePadding()
            SameLine(spacing: 4)
            SetNextItemWidth(52)
            InputText("##ppc_ev_id", text: ppc.$customEventID)
            SameLine(spacing: 8)
            Text("Direct:").alignTextToFramePadding()
            SameLine(spacing: 4)
            SetNextItemWidth(130)
            InputTextWithHint("##ppc_ev_direct", hint: "optional TEXT", text: ppc.$customDirectText)
            SameLine(spacing: 8)
            BeginDisabled(!canTargetHost || busy) { [self] in
                Button("Send Event") { [self] in
                    ppc.sendCustomEvent(interface: activeIface, availableInterfaces: appState.availableInterfaces, useXPC: appState.shouldUseHelper(forInterface: activeIface))
                }
            }
        }

        Spacing()

        // Apple Event Reply Log
        Text("Apple Event Log:")
        Spacing()
        ContentRegion { [self] avail in
            let logHeight = max(80, avail.y - 2)
            Child(
                "##ppc_event_log",
                size: ImVec2(0, logHeight),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) { [self] in
                MonospaceScope { [self] in
                    if ppc.eventLog.isEmpty {
                        TextDisabled("No Apple Events sent yet.")
                    } else {
                        ForEachIndex(ppc.eventLog.indices) { i in
                            let entry = ppc.eventLog[i]
                            Text("[\(entry.timestamp)] \(entry.target) · \(entry.summary) -> \(entry.reply)").wrapped()
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
        }
    }

    // MARK: - Tab 2: Live GetAETE Scripting Dictionary Inspector

    @UIBuilder private func renderDictionaryTab(activeIface: String) -> Void {
        let canFetch = (ppc.activeTransportMode == .eppcTCP ? !ppc.eppcHost.isEmpty : ppc.selectedHost != nil)
            && ppc.selectedPort != nil
            && !ppc.isFetchingDictionary

        // Suite picker + Search + Fetch button
        Text("Suite:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(155)
        Combo("##ppc_suite", currentItem: ppc.$selectedSuiteIndex, items: ppc.suiteFilterItems)
        SameLine(spacing: 8)
        Text("Filter:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(120)
        InputTextWithHint("##ppc_dict_filter", hint: "name or code...", text: ppc.$dictionarySearchText)
        SameLine(spacing: 8)
        BeginDisabled(!canFetch) { [self] in
            Button(ppc.isFetchingDictionary ? "Fetching..." : "Fetch Dictionary") { [self] in
                ppc.fetchDictionary(
                    interface: activeIface,
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: activeIface)
                )
            }
        }

        Spacing()

        let rows = ppc.dictionaryRows
        ContentRegion { [self] avail in
            let detailHeight: Float = 86
            let tableHeight = max(130, avail.y - detailHeight - 10)

            ListFontScope { [self] in
                Table(
                    "##ppc_aete_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(0, tableHeight)
                ) { [self] in
                    TableSetupColumn(
                        "Kind",
                        flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                        initWidthOrWeight: 66
                    )
                    TableSetupColumn(
                        "Name",
                        flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                        initWidthOrWeight: 122
                    )
                    TableSetupColumn(
                        "Code",
                        flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                        initWidthOrWeight: 118
                    )
                    TableSetupColumn(
                        "Description",
                        flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue)
                    )
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<rows.count) { [self] i in
                        let row = rows[i]
                        let isSelected = Int(ppc.selectedDictionaryRowIndex) == i
                        let textCol = UI.platinumRowTextColor(selected: isSelected)

                        TableNextRow()
                        if isSelected {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }

                        TableNextColumn()
                        let selFlags = ImGuiSelectableFlags(
                            ImGuiSelectableFlags_SpanAllColumns.rawValue |
                            ImGuiSelectableFlags_AllowOverlap.rawValue
                        )
                        let selBinding = Binding<Bool>(
                            get: { isSelected },
                            set: { if $0 { ppc.selectedDictionaryRowIndex = Int32(i) } }
                        )
                        Selectable("\(row.kind)##aete_row_\(i)", selected: selBinding, flags: selFlags)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(row.name).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(row.code).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(row.description).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                    }
                }
            }

            Spacing()

            // Detail inspection well for selected Event / Class / Property / Enumeration
            Child(
                "##ppc_aete_detail",
                size: ImVec2(0, detailHeight),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) { [self] in
                GenevaScope { [self] in
                    if let selected = ppc.selectedDictionaryRow {
                        Text(selected.detailText).wrapped()
                    } else if ppc.dictionaries.isEmpty {
                        TextDisabled("Select an application on the left and click Fetch Dictionary to inspect its 'aete' scripting terminology.")
                    } else {
                        TextDisabled("Select a row above to inspect parameters, properties, and reply types.")
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
        }
    }

    // MARK: - Bottom Status Footer

    @UIBuilder private func renderStatusFooter() -> Void {
        let icons = SystemIconTextures.shared
        if !ppc.errorMessage.isEmpty {
            if icons.stop32 != ImTextureID_Invalid {
                Image(textureID: icons.stop32, size: ImVec2(14, 14))
                SameLine(spacing: 6)
            }
            Caption(ppc.errorMessage)
        } else {
            Caption(ppc.statusMessage)
        }
    }
}
