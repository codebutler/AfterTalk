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

            // Top bar: Transport selector + Zone/Host + Scan button
            // AppleTalk discovery uses the interface(s) configured in Settings -> Network.
            renderTransportBar()

            Spacing()

            // Main 2-column Platinum split: Left (Hosts + Linkable Apps) | Right (Auth + Actions/Dictionary Tabs)
            // (`avail.y` already excludes the 15pt Platinum grow gutter via `DecoOuterSizeY2`).
            ContentRegion { [self] avail in
                let itemGap = UI.itemSpacing.y
                let statusRowH = ceil(UI.calcTextSize("Ag", font: AppFonts.geneva).y) + 2
                // Exact height below ContentRegion: ItemSpacing.y + Spacing() + Separator(1 + ItemSpacing.y) + Spacing() + statusRowH
                let footerHeight = (itemGap * 4 + 1 + statusRowH).rounded(.up)
                let bodyHeight = max(280, avail.y - footerHeight)
                let leftWidth: Float = 276
                let rightWidth = max(440, avail.x - leftWidth - 10)

                Child("##ppc_left_col", size: ImVec2(leftWidth, bodyHeight)) { [self] in
                    renderLeftColumn(width: leftWidth, height: bodyHeight)
                }

                SameLine(spacing: 10)

                Child("##ppc_right_col", size: ImVec2(rightWidth, bodyHeight)) { [self] in
                    renderRightColumn(width: rightWidth, height: bodyHeight)
                }
            }

            // Bottom Classic Mac status placard
            Spacing()
            Separator()
            Spacing()
            renderStatusFooter()
        }
    }

    // MARK: - Top Transport Bar

    @UIBuilder private func renderTransportBar() -> Void {
        let modes = PPCTransportMode.allCases.map(\.label)
        let settingsTargets = appState.programLinkingInterfaceTargets

        Text("Transport:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(156)
        Combo("##ppc_transport", currentItem: ppc.$transportMode, items: modes)
        SameLine(spacing: 10)

        switch ppc.activeTransportMode {
        case .appleTalk:
            Text("Zone:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(120)
            InputText("##ppc_zone", text: ppc.$zone)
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
        let noAppleTalkInterfaces = (ppc.activeTransportMode == .appleTalk && settingsTargets.isEmpty)
        let buttonTitle = ppc.activeTransportMode == .eppcTCP
            ? (busy ? "Connecting..." : "List Apps")
            : (busy ? "Scanning..." : "Scan Hosts")
        let scanTooltip: String = {
            guard ppc.activeTransportMode == .appleTalk else {
                return "Connect via TCP/IP (eppc://) and list linkable applications."
            }
            if settingsTargets.isEmpty {
                return "No interfaces enabled in Settings -> Network."
            }
            let labels = settingsTargets.map { NetworkInterfaceDisplay.label(for: $0.interface) }
            return "Scans interfaces configured in Settings: \(labels.joined(separator: ", "))"
        }()

        BeginDisabled(busy || noAppleTalkInterfaces) { [self] in
            Button(buttonTitle, size: ImVec2(96, 0)) { [self] in
                ppc.scanHosts(targets: settingsTargets)
            }
            .tooltip(scanTooltip)
        }

        if noAppleTalkInterfaces {
            SameLine(spacing: 10)
            GenevaScope {
                Text("No interfaces enabled in Settings")
                    .alignTextToFramePadding()
                    .tooltip("Enable one or more interfaces in Settings -> Network to scan over AppleTalk.")
            }
        }
    }

    // MARK: - Left Column: Hosts & Linkable Applications

    @UIBuilder private func renderLeftColumn(width: Float, height: Float) -> Void {
        let icons = SystemIconTextures.shared
        let itemGap = UI.itemSpacing.y
        let hostsLabelH = ceil(UI.calcTextSize("Ag").y) + itemGap
        let appsHeaderH = UI.frameHeight + itemGap
        // Match the right column's `PlatinumTabView(height: -2)` bottom edge exactly.
        let tablesTotalH = max(200, height - hostsLabelH - itemGap * 2 - appsHeaderH - 2)
        let hostsTableH: Float = max(108, floor(tablesTotalH * 0.44))
        let appsTableH: Float = max(120, tablesTotalH - hostsTableH)

        // 1. Program Linking Hosts (standard Platinum recessed framed multi-column table)
        Text("Program Linking Hosts:")
        ListFontScope { [self] in
            Table(
                "##ppc_hosts_table",
                columns: 2,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(width, hostsTableH)
            ) { [self] in
                TableSetupColumn(
                    "Host",
                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue),
                    initWidthOrWeight: 0.62
                )
                TableSetupColumn(
                    "Address",
                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                    initWidthOrWeight: 94
                )
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if ppc.hosts.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled(
                        ppc.activeTransportMode == .eppcTCP
                            ? "Using direct TCP (eppc://)"
                            : "No PPCToolBox hosts found"
                    )
                    TableNextColumn()
                    TextDisabled("—")
                } else {
                    ForEachIndex(0..<ppc.hosts.count) { [self] i in
                        let host = ppc.hosts[i]
                        let isSelected = Int(ppc.selectedHostIndex) == i
                        let textCol = UI.platinumRowTextColor(selected: isSelected)
                        let tip = "\(host.name)\nZone: \(host.zone)\nAddress: \(host.addressString)\nInterface: \(NetworkInterfaceDisplay.label(for: host.interface))"

                        TableNextRow()
                        if isSelected {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }

                        TableNextColumn()
                        if icons.monitor16 != ImTextureID_Invalid {
                            Image(textureID: icons.monitor16, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                        }
                        let selFlags = ImGuiSelectableFlags(
                            ImGuiSelectableFlags_SpanAllColumns.rawValue |
                            ImGuiSelectableFlags_AllowOverlap.rawValue
                        )
                        let selBinding = Binding<Bool>(
                            get: { isSelected },
                            set: { selected in
                                if selected && Int(ppc.selectedHostIndex) != i {
                                    ppc.selectedHostIndex = Int32(i)
                                    ppc.listPorts { appState.shouldUseHelper(forInterface: $0) }
                                }
                            }
                        )
                        Selectable("\(host.name)##ppc_host_row_\(i)", selected: selBinding, flags: selFlags)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .tooltip(tip)

                        TableNextColumn()
                        Text(host.addressString)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .tooltip(tip)
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }

        Spacing()

        // 2. Linkable Applications (standard Platinum recessed framed multi-column table)
        let originX = UI.cursorPos.x
        let refreshW: Float = 72
        Text("Linkable Applications:").alignTextToFramePadding()
        SameLine(spacing: 0)
        SetCursorPosX(max(UI.cursorPos.x + 8, originX + width - refreshW))
        BeginDisabled(ppc.isListingPorts || (ppc.activeTransportMode != .eppcTCP && ppc.selectedHost == nil)) { [self] in
            Button("Refresh##ppc_apps", size: ImVec2(refreshW, 0)) { [self] in
                ppc.listPorts { appState.shouldUseHelper(forInterface: $0) }
            }
        }

        ListFontScope { [self] in
            Table(
                "##ppc_apps_table",
                columns: 2,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(width, appsTableH)
            ) { [self] in
                TableSetupColumn(
                    "Application",
                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue),
                    initWidthOrWeight: 0.72
                )
                TableSetupColumn(
                    "Access",
                    flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue),
                    initWidthOrWeight: 62
                )
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if ppc.ports.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled("No linkable apps listed")
                    TableNextColumn()
                    TextDisabled("—")
                } else {
                    ForEachIndex(0..<ppc.ports.count) { [self] i in
                        let info = ppc.ports[i]
                        let isSelected = Int(ppc.selectedPortIndex) == i
                        let textCol = UI.platinumRowTextColor(selected: isSelected)
                        let icon = (info.port.kind.creatorCode == AEConstants.finderSignature || info.port.name.lowercased() == "finder")
                            ? icons.finder16
                            : icons.application16
                        let accessLabel = info.authRequired ? "Auth" : "Guest"
                        let tip = "\(info.port.name) (\(info.port.kind.summary))\nAccess: \(info.authRequired ? "Authentication required" : "Guest allowed")"

                        TableNextRow()
                        if isSelected {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }

                        TableNextColumn()
                        if icon != ImTextureID_Invalid {
                            Image(textureID: icon, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                        }
                        let selFlags = ImGuiSelectableFlags(
                            ImGuiSelectableFlags_SpanAllColumns.rawValue |
                            ImGuiSelectableFlags_AllowOverlap.rawValue
                        )
                        let selBinding = Binding<Bool>(
                            get: { isSelected },
                            set: { selected in
                                if selected {
                                    ppc.selectedPortIndex = Int32(i)
                                    if info.authRequired && ppc.authMode == 0 {
                                        ppc.authMode = 1
                                    }
                                }
                            }
                        )
                        Selectable("\(info.port.name)##ppc_app_row_\(i)", selected: selBinding, flags: selFlags)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .tooltip(tip)

                        TableNextColumn()
                        Text(accessLabel)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .tooltip(tip)
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    // MARK: - Right Column: Authentication + Tabs (Remote Actions / Scripting Dictionary)

    @UIBuilder private func renderRightColumn(width: Float, height: Float) -> Void {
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
                renderRemoteActionsTab()
            } else {
                renderDictionaryTab()
            }
        }
    }

    // MARK: - Tab 1: Remote Actions & Custom Apple Event Sender

    @UIBuilder private func renderRemoteActionsTab() -> Void {
        let canTargetHost = ppc.activeTransportMode == .eppcTCP
            ? !ppc.eppcHost.trimmingCharacters(in: .whitespaces).isEmpty
            : ppc.selectedHost != nil
        let busy = ppc.isSendingEvent || ppc.isFetchingDictionary

        // Built-in Finder System Controls
        PlatinumGroupBox("Finder System Actions", width: 0) { [self] in
            BeginDisabled(!canTargetHost || busy) { [self] in
                Button("Restart") { [self] in
                    ppc.runAction(.restart) { appState.shouldUseHelper(forInterface: $0) }
                }
                SameLine(spacing: 8)
                Button("Shut Down") { [self] in
                    ppc.runAction(.shutDown) { appState.shouldUseHelper(forInterface: $0) }
                }
                SameLine(spacing: 8)
                Button("Sleep") { [self] in
                    ppc.runAction(.sleep) { appState.shouldUseHelper(forInterface: $0) }
                }
                SameLine(spacing: 8)
                Button("Empty Trash") { [self] in
                    ppc.runAction(.emptyTrash) { appState.shouldUseHelper(forInterface: $0) }
                }
            }
        }

        Spacing()

        // Bidirectional Clipboard Sync (Standard Additions 'Jons'/'gClp' & 'pClp')
        PlatinumGroupBox("Clipboard Sync", width: 0) { [self] in
            BeginDisabled(!canTargetHost || busy || ppc.isSyncingClipboard) { [self] in
                Button("Pull Clipboard") { [self] in
                    ppc.pullClipboard { appState.shouldUseHelper(forInterface: $0) }
                }
                SameLine(spacing: 8)
                Button("Push Clipboard") { [self] in
                    ppc.pushClipboard { appState.shouldUseHelper(forInterface: $0) }
                }
            }
            SameLine(spacing: 12)
            GenevaScope {
                TextDisabled(ppc.clipboardStatusText).alignTextToFramePadding()
            }
        }

        Spacing()

        // Selected Application Actions
        let appLabel = ppc.selectedPort.map { "Application: \($0.port.name) (\($0.port.kind.summary))" } ?? "Selected Application"
        PlatinumGroupBox(appLabel, width: 0) { [self] in
            let hasApp = canTargetHost && ppc.selectedPort != nil
            BeginDisabled(!hasApp || busy) { [self] in
                Button("Open App") { [self] in
                    ppc.runAction(.openApplication) { appState.shouldUseHelper(forInterface: $0) }
                }
                SameLine(spacing: 8)
                Button("Quit App") { [self] in
                    ppc.runAction(.quit) { appState.shouldUseHelper(forInterface: $0) }
                }
                SameLine(spacing: 8)
                Button("Open Dictionary...") { [self] in
                    ppc.fetchDictionary { appState.shouldUseHelper(forInterface: $0) }
                }
            }
            SameLine(spacing: 8)
            Button("Script Editor...") { [self] in
                appState.openScriptEditorFromProgramLinking()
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
                    ppc.sendCustomEvent { appState.shouldUseHelper(forInterface: $0) }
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
                            Text("[\(entry.timestamp)] \(entry.target), \(entry.summary) -> \(entry.reply)").wrapped()
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        }
    }

    // MARK: - Tab 2: Live GetAETE Scripting Dictionary Inspector

    @UIBuilder private func renderDictionaryTab() -> Void {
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
                ppc.fetchDictionary { appState.shouldUseHelper(forInterface: $0) }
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
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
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
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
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
