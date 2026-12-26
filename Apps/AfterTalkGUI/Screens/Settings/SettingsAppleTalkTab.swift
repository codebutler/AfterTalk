// SettingsAppleTalkTab.swift
// AfterTalkGUI
//
// Settings Tab 0: AppleTalk network interfaces, TashTalk, LToUDP/AURP, and Advanced routing.

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension SettingsScreen {
    // MARK: - Pane 0: AppleTalk

    @UIBuilder func renderAppleTalkHeader(width: Float) -> Void {
        let scopeText: String = {
            switch appState.browseScope {
            case .automatic:
                let count = appState.nbpBrowser.interfaceStatuses.count
                return count > 0
                    ? "Automatic (\(PlatinumForm.plural(count, "interface")))"
                    : "Automatic (All Active)"
            case .interface(let bsd):
                return NetworkInterfaceDisplay.label(for: bsd)
            }
        }()
        let routerPart = appState.routerService.isRunning ? " · Router On" : ""
        let p2pPart = appState.p2pService.snapshot.isRunning ? " · P2P On" : ""

        renderPaneHeader(
            id: "appletalk",
            icon: SystemIconTextures.shared.appleTalk32,
            title: "AppleTalk",
            subtitle: "\(scopeText)\(routerPart)\(p2pPart)",
            width: width,
            monitor: SettingsMonitorAction("Tools...", tooltip: "Open AppleTalk Tools") { [self] in
                appState.openAppleTalkToolsWindow()
            }
        )
    }

    @UIBuilder func renderAppleTalkBody(width: Float) -> Void {
        let labels = appState.mountLabels
        let boxInnerWidth: Float = width - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: labels.supportsHelperDaemon
                ? ["Connect via:", "Network Access:", "Local Node:"]
                : ["Connect via:", "Local Node:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)
        let isAutomaticScope = (appState.browseScope == .automatic)

        PlatinumGroupBox("Setup", width: width) { [self] in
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

            let ltoUDPBinding = Binding<Bool>(
                get: { appState.enableLToUDP },
                set: { appState.setEnableLToUDP($0) }
            )
            Spacing()
            Checkbox("Enable LocalTalk over UDP", value: ltoUDPBinding)
            Caption(labels.ltoUDPCaption, wrapped: true)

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
                        Text("\(ifaceLabel):")
                        SameLine(offsetFromStartX: statusColX)
                        if st.state == .needsHelper {
                            Text(detail).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.55, 0.25, 0.05, 1.0))
                        } else {
                            Text(detail)
                        }
                    }
                }

                // Inline Helper action directly where needed (macOS only)
                if labels.supportsHelperDaemon && statuses.contains(where: { $0.state == .needsHelper }) {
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

        let p2p = appState.p2pService
        let p2pSnap = p2p.snapshot
        PlatinumGroupBox("Peer-to-Peer", width: width) { [self] in
            let currentP2PEnabled = p2pSnap.isRunning || p2p.isEnabled
            let p2pEnableBinding = Binding<Bool>(
                get: { currentP2PEnabled },
                set: { on in
                    guard on != currentP2PEnabled else { return }
                    if on { p2p.start() } else { p2p.stop() }
                }
            )
            Checkbox("Enable Peer-to-Peer Networking", value: p2pEnableBinding)
            Caption("ID \(p2pSnap.fingerprint) · \(p2pSnap.visibility.displayLabel) · \(PlatinumForm.plural(p2pSnap.trustedPeers.count, "trusted peer"))", wrapped: true)

            Spacing()
            Button("Manage Peers...", size: ImVec2(128, 0)) { [self] in
                appState.openPeersWindow(tab: 0)
            }
            SameLine(spacing: 8)
            Button("Copy Peer Code", size: ImVec2(124, 0)) {
                p2p.copyMyPeerCode()
            }
            SameLine(spacing: 8)
            Button("Export ID...", size: ImVec2(92, 0)) {
                p2p.beginExportIdentity()
            }
            SameLine(spacing: 8)
            Button("Import ID...", size: ImVec2(92, 0)) {
                p2p.beginImportIdentity()
            }

            Spacing()
            let turnHostBinding = Binding<String>(
                get: { p2p.turnHost },
                set: { val in
                    guard val != p2p.turnHost else { return }
                    p2p.turnHost = val
                    p2p.applySettingsChanges()
                }
            )
            let relayOnlyBinding = Binding<Bool>(
                get: { p2p.turnRelayOnly },
                set: { val in
                    guard val != p2p.turnRelayOnly else { return }
                    p2p.turnRelayOnly = val
                    p2p.applySettingsChanges()
                }
            )
            Text("TURN Relay:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            SetNextItemWidth(max(120, fieldWidth - 110))
            InputTextWithHint("##p2p_turn_host", hint: "Optional TURN server host", text: turnHostBinding)
            SameLine(spacing: 8)
            Checkbox("Relay Only", value: relayOnlyBinding)
        }

        Spacing()

        let routerSvc = appState.routerService
        PlatinumGroupBox("AppleTalk Router", width: width) { [self] in
            if routerSvc.isRunning {
                let snap = routerSvc.snapshot
                Text("Status: Running")
                Caption("\(PlatinumForm.plural(snap.ports.count, "port")) · \(PlatinumForm.plural(snap.routes.count, "route")) · \(PlatinumForm.plural(snap.zones.count, "zone")) · Forwarded: \(snap.stats.totalForwarded)")
            } else if routerSvc.isStarting {
                Text("Status: Starting...")
                Caption("Opening configured router ports...")
            } else {
                Text("Status: Off")
                Caption("Bridge EtherTalk, LocalTalk over UDP, TashTalk, and AURP ports into one AppleTalk internet.", wrapped: true)
            }

            if !routerSvc.errorMessage.isEmpty {
                Spacing()
                TextWrapped(routerSvc.errorMessage)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            Spacing()
            let toggleW: Float = 84
            let cfgW: Float = 148
            if routerSvc.isRunning {
                Button("Stop", size: ImVec2(toggleW, 0)) {
                    routerSvc.stop()
                }
            } else if routerSvc.isStarting {
                Button("Cancel", size: ImVec2(toggleW, 0)) {
                    routerSvc.stop()
                }
            } else {
                Button("Start", size: ImVec2(toggleW, 0)) { [self] in
                    routerSvc.ensureDefaultPorts(defaultInterface: appState.selectedInterfaceName)
                    routerSvc.start()
                }
            }
            SameLine(spacing: 8)
            Button("Configure Router...", size: ImVec2(cfgW, 0)) { [self] in
                appState.openAppleTalkRouterWindow()
            }
        }

        Spacing()

        renderCollapsibleSection(
            id: "at_sec_tashtalk",
            title: "TashTalk (USB LocalTalk)",
            width: width,
            isOpen: appState.showAppleTalkTashTalkSection,
            onToggle: { appState.showAppleTalkTashTalkSection.toggle() }
        ) { [self] in
            renderTashTalkSectionContent(boxInnerWidth: boxInnerWidth, labelColX: labelColX)
        }

        Spacing()

        renderCollapsibleSection(
            id: "at_sec_aurp",
            title: "AURP Tunnels",
            width: width,
            isOpen: appState.showAppleTalkAURPSection,
            onToggle: { appState.showAppleTalkAURPSection.toggle() }
        ) { [self] in
            Caption("Connect to remote Apple Internet Router, jrouter, or GlobalTalk peers.", wrapped: true)
            ClassicSoftwareLinks(
                prefix: "Classic Mac software:",
                links: [
                    ExternalLinkItem(label: "Apple Internet Router 3", url: "https://macintoshgarden.org/apps/apple-internet-router"),
                ]
            )
            Spacing()
            Child("##aurp_peers_list", size: ImVec2(boxInnerWidth, 64),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                if appState.aurpPeers.isEmpty {
                    TextDisabled("No AURP peers configured.")
                } else {
                    ListFontScope { [self] in
                        SelectableList(count: appState.aurpPeers.count, selection: appState.$selectedAURPPeerIndex) { [self] i in
                            Text(appState.aurpPeers[i])
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

            Spacing()
            let addBtnW: Float = 64
            let remBtnW: Float = 72
            let inputW = max(120, boxInnerWidth - addBtnW - remBtnW - 16)
            SetNextItemWidth(inputW)
            InputTextWithHint("##aurp_peer_draft", hint: "host or IP[:387]", text: appState.$aurpPeerDraft)
                .onSubmit { [self] in
                    appState.addAURPPeer(appState.aurpPeerDraft)
                }
            SameLine(spacing: 8)
            let canAdd = !appState.aurpPeerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            BeginDisabled(!canAdd) { [self] in
                Button("Add", size: ImVec2(addBtnW, 0)) { [self] in
                    appState.addAURPPeer(appState.aurpPeerDraft)
                }
            }
            SameLine(spacing: 8)
            let canRemove = appState.selectedAURPPeerIndex >= 0 && Int(appState.selectedAURPPeerIndex) < appState.aurpPeers.count
            BeginDisabled(!canRemove) { [self] in
                Button("Remove", size: ImVec2(remBtnW, 0)) { [self] in
                    appState.removeSelectedAURPPeer()
                }
            }
        }

        Spacing()

        renderCollapsibleSection(
            id: "at_sec_advanced",
            title: "Advanced",
            width: width,
            isOpen: appState.showAppleTalkAdvancedSection,
            onToggle: { appState.showAppleTalkAdvancedSection.toggle() }
        ) { [self] in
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
    }

    /// Classic Mac OS 9 Remote Access–style collapsible disclosure section:
    /// Lavender disclosure triangle + Charcoal title, opening an etched Platinum frame cleanly underneath when expanded.
    @UIBuilder private func renderCollapsibleSection(
        id: String,
        title: String,
        width: Float,
        isOpen: Bool,
        onToggle: @escaping () -> Void,
        @UIBuilder content: @escaping () -> Void
    ) -> Void {
        DisclosureTriangle("\(id)_tri", isOpen: isOpen, size: 14, onToggle: onToggle)
        SameLine(spacing: 6)
        TapArea("##\(id)_lbl", size: ImVec2(width - 22, 16)) {
            Text(title)
        }
        .onTap(onToggle)

        if isOpen {
            PlatinumGroupBox("", width: width) {
                content()
            }
        }
    }

    @UIBuilder private func renderTashTalkSectionContent(boxInnerWidth: Float, labelColX: Float) -> Void {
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
            Caption("No USB serial devices detected. Connect a TashTalk USB adapter and click Refresh, or enter a device path manually.", wrapped: true)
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
