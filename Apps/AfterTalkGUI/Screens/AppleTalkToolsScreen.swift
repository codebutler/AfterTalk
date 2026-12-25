// AppleTalkToolsScreen.swift
// AfterTalkGUI
//
// Resizable AppleTalk diagnostics utility with authentic Mac OS 9 Platinum
// CDEF 8 tabs and multi-column Geneva tables:
// - NBP Lookup: NBP service lookup (`aft talk discover`)
// - Resolve Address: NBP name & AARP MAC lookup (`aft talk resolve`)

import CImGui
import SwiftImGui
import AppleTalkCore

@MainActor
struct AppleTalkToolsScreen: Screen {
    let appState: AppState

    private var resolver: AppleTalkResolverService { appState.resolverService }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoDocking.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        Window("AppleTalk Tools\(AfterTalkWindowID.appleTalkTools)",
               open: appState.$showAppleTalkTools,
               size: ImVec2(560, 390),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(500, 320),
               maxSize: ImVec2(1200, 900),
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
                } else if !resolver.isResolving {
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
                } else if !resolver.isResolving {
                    startResolve(ifaceName: activeIface)
                }
            }

            Text("Interface:").alignTextToFramePadding()
            SameLine(spacing: 8)
            NetworkInterfacePicker(
                "##at_tool_iface",
                items: appState.interfaceItems,
                selectedBSDName: ifaceBinding,
                width: 220
            )

            Spacing()

            PlatinumTabView(
                "##at_tools_tabs",
                tabs: ["NBP Lookup", "Resolve Address"],
                selection: resolver.$selectedTabIndex,
                width: 0,
                height: -2
            ) { [self] in
                if resolver.selectedTabIndex == 0 {
                    renderFindServersTab(ifaceName: activeIface)
                } else {
                    renderResolveTab(ifaceName: activeIface)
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
