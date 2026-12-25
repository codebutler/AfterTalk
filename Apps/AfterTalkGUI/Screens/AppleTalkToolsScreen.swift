// AppleTalkToolsScreen.swift
// AfterTalkGUI
//
// Resizable AppleTalk diagnostics utility with authentic Mac OS 9 Platinum
// CDEF 8 tabs and multi-column Geneva tables:
// - NBP Lookup: NBP service lookup (`aft talk discover`)
// - Resolve Address: NBP name & AARP MAC lookup (`aft talk resolve`)
// - Packet Monitor: Live AppleTalk protocol dissector (`aft talk sniff`)

import Foundation
import CImGui
import SwiftImGui
import AppleTalkCore

@MainActor
struct AppleTalkToolsScreen: Screen {
    let appState: AppState

    private var resolver: AppleTalkResolverService { appState.resolverService }
    private var monitor: AppleTalkPacketMonitorService { appState.packetMonitor }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoDocking.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        Window("AppleTalk Tools\(AfterTalkWindowID.appleTalkTools)",
               open: appState.$showAppleTalkTools,
               size: ImVec2(800, 560),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(620, 440),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .appleTalkTools }

            let ifaceBinding = Binding<String>(
                get: {
                    if !resolver.selectedInterface.isEmpty && appState.availableInterfaces.contains(resolver.selectedInterface) {
                        return resolver.selectedInterface
                    }
                    return appState.selectedInterfaceName
                },
                set: { newBSD in
                    resolver.selectedInterface = newBSD
                }
            )
            let activeIface = ifaceBinding.value

            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                if resolver.selectedTabIndex == 0 {
                    if let entry = selectedLookupEntry, entry.type == "AFPServer" {
                        connectToLookupEntry(entry, ifaceName: activeIface)
                    } else if !resolver.isLookingUp {
                        startLookup(ifaceName: activeIface)
                    }
                } else if resolver.selectedTabIndex == 1 && !resolver.isResolving {
                    startResolve(ifaceName: activeIface)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                if resolver.selectedTabIndex == 0 {
                    if let entry = selectedLookupEntry, entry.type == "AFPServer" {
                        connectToLookupEntry(entry, ifaceName: activeIface)
                    } else if !resolver.isLookingUp {
                        startLookup(ifaceName: activeIface)
                    }
                } else if resolver.selectedTabIndex == 1 && !resolver.isResolving {
                    startResolve(ifaceName: activeIface)
                }
            }

            Text("Interface:").alignTextToFramePadding()
            SameLine(spacing: 8)
            NetworkInterfacePicker(
                "##at_tool_iface",
                items: appState.interfaceItems,
                selectedBSDName: ifaceBinding,
                width: 240
            )

            Spacing()

            PlatinumTabView(
                "##at_tools_tabs",
                tabs: ["NBP Lookup", "Resolve Address", "Packet Monitor"],
                selection: resolver.$selectedTabIndex,
                width: 0,
                height: -2
            ) { [self] in
                if resolver.selectedTabIndex == 0 {
                    renderFindServersTab(ifaceName: activeIface)
                } else if resolver.selectedTabIndex == 1 {
                    renderResolveTab(ifaceName: activeIface)
                } else {
                    renderPacketMonitorTab(ifaceName: activeIface)
                }
            }
        }
    }

    @UIBuilder private func renderFindServersTab(ifaceName: String) -> Void {
        Text("Object:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(72)
        InputText("##nbp_obj", text: resolver.$lookupObject)
            .onSubmit { [self] in if !resolver.isLookingUp { startLookup(ifaceName: ifaceName) } }
        SameLine(spacing: 10)
        Text("Type:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(96)
        InputText("##nbp_type", text: resolver.$lookupType)
            .onSubmit { [self] in if !resolver.isLookingUp { startLookup(ifaceName: ifaceName) } }
        SameLine(spacing: 10)
        Text("Zone:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(54)
        InputText("##nbp_zone", text: resolver.$lookupZone)
            .onSubmit { [self] in if !resolver.isLookingUp { startLookup(ifaceName: ifaceName) } }
        SameLine(spacing: 10)
        Checkbox("Watch", value: resolver.$lookupWatch)

        Spacing()

        if resolver.isLookingUp {
            Button("Stop", size: ImVec2(80, 0)) { [self] in
                resolver.stopLookup()
            }
        } else {
            Button("Search", size: ImVec2(80, 0)) { [self] in
                startLookup(ifaceName: ifaceName)
            }
        }
        if !resolver.lookupError.isEmpty {
            SameLine(spacing: 10)
            Text(resolver.lookupError)
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
                .alignTextToFramePadding()
        } else if !resolver.lookupStatus.isEmpty {
            SameLine(spacing: 10)
            Caption(resolver.lookupStatus).alignTextToFramePadding()
        }

        Spacing()

        if resolver.lookupResults.isEmpty {
            Child("##nbp_results_empty", size: ImVec2(-1, -34),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                TextDisabled("Click Search to query AppleTalk NBP services on the selected interface.")
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
        } else {
            ListFontScope { [self] in
                Table(
                    "##nbp_results_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(-1, -34)
                ) { [self] in
                    TableSetupColumn("Name", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                    TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.24)
                    TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                    TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<resolver.lookupResults.count) { [self] i in
                        let entry = resolver.lookupResults[i]
                        let isSelected = resolver.selectedLookupIndex == Int32(i)
                        let textCol = UI.platinumRowTextColor(selected: isSelected)

                        TableNextRow()
                        if isSelected {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }

                        TableNextColumn()
                        let icon = entry.type == "AFPServer"
                            ? SystemIconTextures.shared.appleShare16
                            : SystemIconTextures.shared.appleTalk16
                        Image(textureID: icon, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        let selFlags = ImGuiSelectableFlags(
                            ImGuiSelectableFlags_SpanAllColumns.rawValue |
                            ImGuiSelectableFlags_AllowOverlap.rawValue
                        )
                        let selBinding = Binding<Bool>(
                            get: { isSelected },
                            set: { if $0 { resolver.selectedLookupIndex = Int32(i) } }
                        )
                        Selectable("\(entry.object)##nbp_\(i)", selected: selBinding, flags: selFlags)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .onDoubleClicked { [self] in
                                if entry.type == "AFPServer" {
                                    connectToLookupEntry(entry, ifaceName: ifaceName)
                                }
                            }

                        TableNextColumn()
                        Text(entry.type).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(entry.zone).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(entry.addressString).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
            }
        }

        Spacing()

        let selected = selectedLookupEntry
        let canConnectEntry = selected != nil && selected?.type == "AFPServer"
        ContentRegion { avail in
            let originX = UI.cursorPos.x
            let copyW: Float = 112
            let connectW: Float = 92
            BeginDisabled(selected == nil) { [self] in
                Button("Copy Address", size: ImVec2(copyW, 0)) {
                    if let e = selected { resolver.copyToClipboard(e.addressString) }
                }
            }
            SameLine(spacing: 0)
            SetCursorPosX(max(originX + copyW + 12, originX + avail.x - connectW - 3))
            BeginDisabled(!canConnectEntry) { [self] in
                Button("Connect...", size: ImVec2(connectW, 0)) {
                    if let e = selected { connectToLookupEntry(e, ifaceName: ifaceName) }
                }
                .isDefault(canConnectEntry)
            }
        }
    }

    @UIBuilder private func renderResolveTab(ifaceName: String) -> Void {
        ContentRegion { avail in
            let resolveW: Float = 84
            let targetLabelW = UI.calcTextSize("Target:").x
            let fieldW = max(140, avail.x - targetLabelW - 6 - resolveW - 14)

            Text("Target:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(fieldW)
            InputTextWithHint("##at_target", hint: "Server name or 65280.128.250", text: resolver.$target)
                .onSubmit { [self] in
                    if !resolver.isResolving { startResolve(ifaceName: ifaceName) }
                }
            SameLine(spacing: 10)
            if resolver.isResolving {
                Button("Stop", size: ImVec2(resolveW, 0)) { [self] in resolver.cancel() }
            } else {
                Button("Resolve", size: ImVec2(resolveW, 0)) { [self] in
                    startResolve(ifaceName: ifaceName)
                }
                .isDefault(true)
            }
        }

        if !resolver.resolvedAddress.isEmpty || !resolver.errorMessage.isEmpty {
            Spacing()
            GenevaScope { [self] in
                if !resolver.resolvedAddress.isEmpty {
                    PlatinumKeyValueRow(label: "AppleTalk Address:", value: resolver.resolvedAddress, labelRightX: 118)
                    if !resolver.resolvedMAC.isEmpty {
                        PlatinumKeyValueRow(label: "Hardware MAC:", value: resolver.resolvedMAC, labelRightX: 118)
                    }
                } else if !resolver.errorMessage.isEmpty {
                    Text(resolver.errorMessage)
                        .wrapped()
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
                }
            }
        }

        Spacing()
        Child("##at_resolver_log", size: ImVec2(-1, -34),
              childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
            if resolver.outputLines.isEmpty {
                TextDisabled("Enter an NBP name or AppleTalk address (65280.128.250) and click Resolve.")
            } else {
                MonospaceScope { [self] in
                    ForEachIndex(resolver.outputLines.indices) { i in
                        Text(resolver.outputLines[i]).wrapped()
                    }
                }
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

        Spacing()
        BeginDisabled(resolver.resolvedAddress.isEmpty) { [self] in
            Button("Copy Result", size: ImVec2(104, 0)) { [self] in
                let summary = resolver.resolvedMAC.isEmpty
                    ? resolver.resolvedAddress
                    : "\(resolver.resolvedAddress) (\(resolver.resolvedMAC))"
                resolver.copyToClipboard(summary)
            }
        }
        SameLine(spacing: 8)
        Button("Clear Output", size: ImVec2(104, 0)) { [self] in
            resolver.clearOutput()
        }
    }

    @UIBuilder private func renderPacketMonitorTab(ifaceName: String) -> Void {
        let filtered = monitor.filteredPackets
        let total = monitor.packets.count
        let countText: String = {
            if filtered.count == total {
                return PlatinumForm.plural(total, "packet")
            }
            return "\(filtered.count) of \(PlatinumForm.plural(total, "packet"))"
        }()

        // Top controls row: Start/Stop, Clear, Auto-scroll, live count, search box
        ContentRegion { avail in
            let originX = UI.cursorPos.x
            if monitor.isCapturing {
                Button("Stop", size: ImVec2(72, 0)) { [self] in
                    monitor.stop()
                }
            } else {
                Button("Start", size: ImVec2(72, 0)) { [self] in
                    monitor.start(
                        interface: ifaceName,
                        availableInterfaces: appState.availableInterfaces,
                        useXPC: appState.shouldUseHelper(forInterface: ifaceName)
                    )
                }
            }
            SameLine(spacing: 8)
            Button("Clear", size: ImVec2(62, 0)) { [self] in
                monitor.clear()
            }
            SameLine(spacing: 10)
            Checkbox("Auto-scroll", value: monitor.$autoScroll)
            SameLine(spacing: 10)
            Caption(countText).alignTextToFramePadding()

            let searchW: Float = max(130, min(200, avail.x - 360))
            if avail.x >= 490 {
                SameLine(spacing: 0)
                SetCursorPosX(max(UI.cursorPos.x + 10, originX + avail.x - searchW))
            }
            SetNextItemWidth(searchW)
            InputTextWithHint("##pkt_search", hint: "Filter text...", text: monitor.$searchText)
        }

        // Compact protocol filter bar
        GenevaScope { [self] in
            Text("Protocols:").alignTextToFramePadding()
            SameLine(spacing: 8)
            Checkbox("AARP", value: monitor.$filterAARP)
            SameLine(spacing: 8)
            Checkbox("RTMP", value: monitor.$filterRTMP)
            SameLine(spacing: 8)
            Checkbox("ZIP", value: monitor.$filterZIP)
            SameLine(spacing: 8)
            Checkbox("NBP", value: monitor.$filterNBP)
            SameLine(spacing: 8)
            Checkbox("ASP", value: monitor.$filterASP)
            SameLine(spacing: 8)
            Checkbox("PAP", value: monitor.$filterPAP)
            SameLine(spacing: 8)
            Checkbox("AEP", value: monitor.$filterAEP)
        }

        if !monitor.errorMessage.isEmpty {
            Text(monitor.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
        }

        Spacing()

        // Main split area: top live packet table + bottom decoded details & hex dump inspector
        let selected = monitor.selectedPacket
        ContentRegion { avail in
            let bottomBarH: Float = 32
            let splitH = max(180, avail.y - bottomBarH)
            let tableH = max(108, floor(splitH * 0.50))
            let inspectorH = max(90, splitH - tableH - 6)

            if filtered.isEmpty {
                Child("##pkt_table_empty", size: ImVec2(-1, tableH),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                    if monitor.isCapturing {
                        TextDisabled("Listening for AppleTalk packets on \(NetworkInterfaceDisplay.shortLabel(for: ifaceName))...")
                    } else if monitor.packets.isEmpty {
                        TextDisabled("Click Start to capture live AppleTalk traffic on the selected interface.")
                    } else {
                        TextDisabled("No packets match the active protocol and text filters.")
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            } else {
                ListFontScope { [self] in
                    Table(
                        "##pkt_monitor_table",
                        columns: 7,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(-1, tableH)
                    ) { [self] in
                        TableSetupColumn("#", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 28)
                        TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                        TableSetupColumn("Proto", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 44)
                        TableSetupColumn("Source", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 86)
                        TableSetupColumn("Destination", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 96)
                        TableSetupColumn("Len", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 34)
                        TableSetupColumn("Summary", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<filtered.count) { [self] i in
                            let pkt = filtered[i]
                            let isSelected = monitor.selectedPacketID == pkt.id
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
                                set: { if $0 { monitor.selectedPacketID = pkt.id } }
                            )
                            Selectable("\(pkt.id)##pkt_\(pkt.id)", selected: selBinding, flags: selFlags)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(monitor.formatTimestamp(pkt.timestamp))
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(pkt.protocolKind.displayLabel)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(pkt.sourceAddress)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(pkt.destinationAddress)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text("\(pkt.length)")
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(pkt.summary)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }

                        if monitor.autoScroll && monitor.needsScrollToBottom {
                            ScrollHereY(1.0)
                            let _ = { monitor.needsScrollToBottom = false }()
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
                }
            }

            Spacing()

            // Side-by-side inspector panes: decoded fields (left) + hex/ASCII dump (right)
            let detailW = floor((avail.x - 6) * 0.46)
            let hexW = max(140, avail.x - detailW - 6)

            Child("##pkt_details", size: ImVec2(detailW, inspectorH),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                if let pkt = selected {
                    GenevaScope {
                        Text("#\(pkt.id) \(pkt.protocolKind.displayLabel) — \(pkt.summary)").wrapped()
                        Separator()
                        ForEachIndex(0..<pkt.details.count) { idx in
                            let item = pkt.details[idx]
                            Text("\(item.field): \(item.value)").wrapped()
                        }
                    }
                } else {
                    TextDisabled("Select a packet above to inspect its decoded protocol fields.")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

            SameLine(spacing: 6)

            Child("##pkt_hex", size: ImVec2(hexW, inspectorH),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
                  windowFlags: ImGuiWindowFlags(ImGuiWindowFlags_HorizontalScrollbar.rawValue)) { [self] in
                if let pkt = selected {
                    let bytesPerLine = hexW >= 500 ? 16 : 8
                    let lines = pkt.formattedHexDump(bytesPerLine: bytesPerLine)
                        .split(separator: "\n", omittingEmptySubsequences: false)
                    MonospaceScope {
                        ForEachIndex(0..<lines.count) { idx in
                            Text(String(lines[idx]))
                        }
                    }
                } else {
                    TextDisabled("Hex / ASCII payload dump appears here.")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
        }

        Spacing()

        // Bottom copy / export bar
        ContentRegion { _ in
            BeginDisabled(selected == nil) { [self] in
                Button("Copy Summary", size: ImVec2(114, 0)) { [self] in
                    if let pkt = selected {
                        monitor.copyToClipboard(monitor.summaryText(for: pkt))
                    }
                }
                SameLine(spacing: 8)
                Button("Copy Hex", size: ImVec2(88, 0)) { [self] in
                    if let pkt = selected {
                        monitor.copyToClipboard(pkt.formattedHexDump(bytesPerLine: 16))
                    }
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(filtered.isEmpty) { [self] in
                Button("Copy Log", size: ImVec2(84, 0)) { [self] in
                    monitor.copyToClipboard(monitor.exportText())
                }
            }
            if !monitor.statusMessage.isEmpty {
                SameLine(spacing: 12)
                Caption(monitor.statusMessage).alignTextToFramePadding()
            }
        }
    }

    private func startLookup(ifaceName: String) {
        resolver.startLookup(
            availableInterfaces: appState.availableInterfaces,
            useXPC: appState.shouldUseHelper(forInterface: ifaceName)
        )
    }

    private func startResolve(ifaceName: String) {
        resolver.resolve(
            availableInterfaces: appState.availableInterfaces,
            useXPC: appState.shouldUseHelper(forInterface: ifaceName),
            localNode: appState.parsedGlobalLocalNode
        )
    }

    private var selectedLookupEntry: NBPLookupEntry? {
        let idx = Int(resolver.selectedLookupIndex)
        guard idx >= 0 && idx < resolver.lookupResults.count else { return nil }
        return resolver.lookupResults[idx]
    }

    private func connectToLookupEntry(_ entry: NBPLookupEntry, ifaceName: String) {
        let addr = AppleTalkAddress(network: entry.network, node: entry.node, socket: entry.socket)
        let selection = ServerSelection(
            name: entry.object,
            transport: .etherTalk(interface: ifaceName, address: addr)
        )
        appState.beginLogin(for: selection)
    }
}
