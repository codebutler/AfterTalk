// SettingsScreen.swift
// AfterTalkGUI
//
// Single unified AfterTalk Settings window (Cmd+,) with 4 authentic Mac OS 9 Platinum CDEF 8 tabs:
// - AppleTalk:  automatic multi-interface discovery, live interface status with inline Helper setup,
//               and Advanced options (Network Access routing, Local Node with validation).
// - Finder:     AfterTalk File System (FSKit) extension and AfterTalk Helper status.
// - AppleShare: AFP 2.x local folder sharing setup (Network Identity, Shared Folders, Access).
// - Appearance: Classic Mac OS 9 Platinum color variation picker with live color swatches.

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

@MainActor
struct SettingsScreen: Screen {
    let appState: AppState

    private var fskit: FSKitMountService { appState.fskitService }
    private var sharing: FileSharingService { appState.fileSharingService }
    private var printing: PrintSharingService { appState.printSharingService }
    private var macip: MacIPGatewayService { appState.macIPGatewayService }
    private var timeServer: TimeServerService { appState.timeServerService }
    private var proxy: RetroProxyService { appState.retroProxyService }

    // Outer 664pt -> usable content width = 664 - 29 = 635pt (fits all 8 top tabs cleanly on one row)
    private let panelWidth: Float = 664
    private let contentWidth: Float = 635
    // Inside PlatinumTabView (panePadX = 12 each side): 635 - 24 = 611pt
    private let tabInnerWidth: Float = 611

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        Window("Settings\(AfterTalkWindowID.settings)",
               open: appState.$showSettings,
               size: ImVec2(panelWidth, 0),
               sizeCondition: .always,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .settings }

            let tabBinding = Binding<Int32>(
                get: { appState.selectedSettingsTab },
                set: { newValue in
                    appState.selectedSettingsTab = newValue
                    if (newValue == 0 || newValue == 2 || newValue == 3 || newValue == 4 || newValue == 5) && appState.availableInterfaces.isEmpty {
                        appState.refreshInterfaces()
                    } else if newValue == 0 {
                        appState.refreshSerialDevices()
                    } else if newValue == 1 {
                        appState.fskitService.refreshAll()
                    }
                    if newValue == 3 {
                        appState.printSharingService.refreshCUPSPrinters()
                    }
                }
            )

            let labels = appState.mountLabels
            PlatinumTabView(
                "##aftertalk_settings_tabs",
                tabs: ["AppleTalk", labels.settingsTabTitle, "AppleShare", "Printing", "MacIP", "Time", "Proxy", "Appearance"],
                selection: tabBinding,
                width: contentWidth
            ) { [self] in
                switch appState.selectedSettingsTab {
                case 0:
                    renderAppleTalkTab()
                case 1:
                    if appState.mountUIPlatform == .linux {
                        renderLinuxFuseTab()
                    } else {
                        renderFinderTab()
                    }
                case 2:
                    renderAppleShareTab()
                case 3:
                    renderPrintingTab()
                case 4:
                    renderMacIPTab()
                case 5:
                    renderTimeTab()
                case 6:
                    renderProxyTab()
                default:
                    renderAppearanceTab()
                }
            }
            Spacing()
        }
    }

    // MARK: - Tab 0: AppleTalk

    @UIBuilder private func renderAppleTalkTab() -> Void {
        let labels = appState.mountLabels
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: labels.supportsHelperDaemon
                ? ["Connect via:", "Network Access:", "Local Node:"]
                : ["Connect via:", "Local Node:"],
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
        PlatinumGroupBox("Peer-to-Peer", width: tabInnerWidth) { [self] in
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
        PlatinumGroupBox("AppleTalk Router", width: tabInnerWidth) { [self] in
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
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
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
            isOpen: appState.showAppleTalkTashTalkSection,
            onToggle: { appState.showAppleTalkTashTalkSection.toggle() }
        ) { [self] in
            renderTashTalkSectionContent(boxInnerWidth: boxInnerWidth, labelColX: labelColX)
        }

        Spacing()

        renderCollapsibleSection(
            id: "at_sec_aurp",
            title: "AURP Tunnels",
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
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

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
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
                    .alignTextToFramePadding()
            }
        }
    }

    /// Classic Mac OS 9 Remote Access–style collapsible disclosure section:
    /// Lavender disclosure triangle + Charcoal title, opening an etched Platinum frame cleanly underneath when expanded.
    @UIBuilder private func renderCollapsibleSection(
        id: String,
        title: String,
        isOpen: Bool,
        onToggle: @escaping () -> Void,
        @UIBuilder content: @escaping () -> Void
    ) -> Void {
        DisclosureTriangle("\(id)_tri", isOpen: isOpen, size: 14, onToggle: onToggle)
        SameLine(spacing: 6)
        TapArea("##\(id)_lbl", size: ImVec2(tabInnerWidth - 22, 16)) {
            Text(title)
        }
        .onTap(onToggle)

        if isOpen {
            PlatinumGroupBox("", width: tabInnerWidth) {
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

        Spacing()

        PlatinumGroupBox("Classic Mac Archives", width: tabInnerWidth) { [self] in
            let autoDecodeBinding = Binding<Bool>(
                get: { appState.autoDecodeArchivesOnUpload },
                set: { appState.setAutoDecodeArchivesOnUpload($0) }
            )
            Checkbox("Auto-decode MacBinary (.bin) and BinHex (.hqx) on upload", value: autoDecodeBinding)
            Caption(
                "Writes data fork, resource fork, and Classic Mac Type/Creator metadata directly to the AFP server.",
                wrapped: true
            )
        }
    }

    // MARK: - Tab 1 (Linux): FUSE Mounts

    @UIBuilder private func renderLinuxFuseTab() -> Void {
        let boxInnerWidth = tabInnerWidth - 20
        let fuseStatus = fskit.linuxFuseStatus
        let statusColX = PlatinumForm.labelColumnX(
            labels: ["/dev/fuse:", "fusermount:", "Mount Folder:"],
            startX: 0,
            gap: 10
        )

        PlatinumGroupBox("Linux FUSE Status", width: tabInnerWidth) { [self] in
            Image(textureID: SystemIconTextures.shared.volume32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Status: \(fuseStatus.overallStatusText)")
                Caption("Mounts Classic Mac AFP volumes directly into the Linux filesystem via FUSE 3.", wrapped: true)
            }

            let refreshW: Float = 76
            SameLine(offsetFromStartX: boxInnerWidth - refreshW)
            Button("Refresh##fuse_env_refresh", size: ImVec2(refreshW, 0)) { [self] in
                fskit.refreshAll()
            }

            Spacing()

            GenevaScope {
                Text("/dev/fuse:")
                SameLine(offsetFromStartX: statusColX)
                Text(fuseStatus.fuseDeviceStatusText)

                Text("fusermount:")
                SameLine(offsetFromStartX: statusColX)
                Text(fuseStatus.fusermountStatusText)
            }

            if let hint = fuseStatus.guidanceText {
                Spacing()
                Caption(hint, wrapped: true)
            }
        }

        Spacing()

        PlatinumGroupBox("Default Mount Folder", width: tabInnerWidth) { [self] in
            let chooseW: Float = 84
            let inputW = max(120, boxInnerWidth - statusColX - chooseW - 8)
            let mountBaseBinding = Binding<String>(
                get: { fskit.linuxMountBaseDirectory },
                set: { fskit.setLinuxMountBaseDirectory($0) }
            )
            Text("Mount Folder:").alignTextToFramePadding()
            SameLine(offsetFromStartX: statusColX)
            SetNextItemWidth(inputW)
            InputText("##fuse_mount_base_dir", text: mountBaseBinding)
            SameLine(spacing: 8)
            Button("Choose...", size: ImVec2(chooseW, 0)) { [self] in
                let urls = PlatformBridge.chooseOpenURLs(
                    title: "Choose Default Mount Folder",
                    prompt: "Select Folder",
                    canChooseFiles: false,
                    canChooseDirectories: true,
                    allowsMultipleSelection: false
                )
                if let url = urls.first {
                    fskit.setLinuxMountBaseDirectory(url.path)
                }
            }
            Spacing()
            Caption("New FUSE mounts are created inside this directory (default: ~/AfterTalk).", wrapped: true)
        }

        Spacing()

        PlatinumGroupBox("Active FUSE Mounts", width: tabInnerWidth) { [self] in
            if fskit.mountedVolumes.isEmpty {
                Child("##fuse_active_mounts_empty", size: ImVec2(boxInnerWidth, 92),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                    TextDisabled("No active fuse.aftertalk volumes mounted.")
                    TextDisabled("Connect to a server in Chooser and select File Manager (FUSE) to mount.")
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            } else {
                ListFontScope { [self] in
                    Table(
                        "##fuse_active_mounts_table",
                        columns: 3,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(boxInnerWidth, 110)
                    ) { [self] in
                        TableSetupColumn("Volume", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                        TableSetupColumn("Mount Point", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.54)
                        TableSetupColumn("Mode", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 72)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<fskit.mountedVolumes.count) { [self] i in
                            let vol = fskit.mountedVolumes[i]
                            let isSelected = (fskit.selectedMountID == vol.id)
                            let textCol = UI.platinumRowTextColor(selected: isSelected)

                            TableNextRow()
                            if isSelected {
                                TableSetBgColor(
                                    target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                    color: UI.platinumRowHighlightU32()
                                )
                            }

                            TableNextColumn()
                            Image(textureID: SystemIconTextures.shared.volume16, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                            let selFlags = ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue
                            )
                            let selBinding = Binding<Bool>(
                                get: { isSelected },
                                set: { if $0 { fskit.selectedMountID = vol.id } }
                            )
                            Selectable("\(vol.name)##fuse_mnt_\(i)", selected: selBinding, flags: selFlags)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                .onDoubleClicked { [self] in
                                    fskit.revealInFinder(vol)
                                }
                                .contextMenu { [self] in
                                    let _ = { fskit.selectedMountID = vol.id }()
                                    MenuItem("Open in File Manager") {
                                        fskit.revealInFinder(vol)
                                    }
                                    Separator()
                                    MenuItem("Unmount") {
                                        fskit.unmountVolume(vol)
                                    }
                                }

                            TableNextColumn()
                            Text(vol.mountPoint.path)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                .tooltip(vol.sourceURL)

                            TableNextColumn()
                            Text(vol.isReadOnly ? "Read-Only" : "Read/Write")
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
                }
            }

            Spacing()

            let selected = fskit.selectedMountEntry
            BeginDisabled(selected == nil) { [self] in
                Button("Open", size: ImVec2(76, 0)) {
                    if let entry = selected { fskit.revealInFinder(entry) }
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(selected == nil) { [self] in
                Button("Unmount", size: ImVec2(84, 0)) {
                    if let entry = selected { fskit.unmountVolume(entry) }
                }
            }
            let listRefreshW: Float = 76
            SameLine(offsetFromStartX: boxInnerWidth - listRefreshW)
            Button("Refresh##fuse_mounts_refresh", size: ImVec2(listRefreshW, 0)) { [self] in
                fskit.refreshMountedVolumes()
            }

            if !fskit.errorMessage.isEmpty {
                Spacing()
                Text(fskit.errorMessage)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            } else if !fskit.statusMessage.isEmpty {
                Spacing()
                Caption(fskit.statusMessage, wrapped: true)
            }
        }

        Spacing()

        PlatinumGroupBox("Classic Mac Archives", width: tabInnerWidth) { [self] in
            let autoDecodeBinding = Binding<Bool>(
                get: { appState.autoDecodeArchivesOnUpload },
                set: { appState.setAutoDecodeArchivesOnUpload($0) }
            )
            Checkbox("Auto-decode MacBinary (.bin) and BinHex (.hqx) on upload", value: autoDecodeBinding)
            Caption(
                "Writes data fork, resource fork, and Classic Mac Type/Creator metadata directly to the AFP server.",
                wrapped: true
            )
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
            let canStart = !sharing.isStarting && !sharing.volumes.isEmpty && (!appState.availableInterfaces.isEmpty || sharing.enableTCP)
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

                Spacing()
                let tcpBinding = Binding<Bool>(
                    get: { sharing.enableTCP },
                    set: { sharing.enableTCP = $0; sharing.persistConfig() }
                )
                let tcpPortBinding = Binding<String>(
                    get: { sharing.tcpPort },
                    set: { sharing.tcpPort = String($0.filter(\.isNumber).prefix(5)); sharing.persistConfig() }
                )
                Checkbox("Enable TCP/IP", value: tcpBinding)
                if sharing.enableTCP {
                    SameLine(spacing: 14)
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(64)
                    InputText("##fs_tcp_port", text: tcpPortBinding)

                    let bonjourBinding = Binding<Bool>(
                        get: { sharing.enableBonjour },
                        set: { sharing.enableBonjour = $0; sharing.persistConfig() }
                    )
                    let slpBinding = Binding<Bool>(
                        get: { sharing.enableSLP },
                        set: { sharing.enableSLP = $0; sharing.persistConfig() }
                    )
                    Checkbox("Advertise via Bonjour", value: bonjourBinding)
                    SameLine(spacing: 18)
                    Checkbox("Advertise via SLP", value: slpBinding)
                    Caption("Bonjour for Mac OS X 10.2+; SLP for Mac OS 8.5–9 Network Browser.", wrapped: true)
                }
            }
            if sharing.isRunning && !sharing.boundTCPAddress.isEmpty {
                Caption("TCP/IP active at afp://\(sharing.boundTCPAddress)")
            }
            ClassicSoftwareLinks(
                prefix: "Classic Mac TCP/IP client:",
                links: [
                    ExternalLinkItem(label: "AppleShare Client 3.x", url: "https://macintoshgarden.org/apps/appleshare-client-372"),
                ]
            )
        }

        Spacing()

        PlatinumGroupBox("Shared Folders", width: tabInnerWidth) { [self] in
            ListFontScope { [self] in
                Table(
                    "##shared_folders_table",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, 108)
                ) { [self] in
                    TableSetupColumn("Folder", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
                    TableSetupColumn("Path", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.40)
                    TableSetupColumn("P2P Access", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    if sharing.volumes.isEmpty {
                        TableNextRow()
                        TableNextColumn()
                        TextDisabled("No folders added. Click Add... to share a folder.")
                        TableNextColumn()
                        TableNextColumn()
                    } else {
                        ForEachIndex(0..<sharing.volumes.count) { i in
                            let v = sharing.volumes[i]
                            let isSel = (sharing.selectedVolumeIndex == Int32(i))
                            let textCol = UI.platinumRowTextColor(selected: isSel)
                            let overrideCount = appState.p2pService.snapshot.trustedPeers.filter { $0.shareOverrides[v.name] != nil }.count
                            let shortAudience: String = {
                                switch v.p2pAudience {
                                case .localLANOnly: return "LAN Only"
                                case .trustedReadOnly: return "Read-Only"
                                case .trustedReadWrite: return "Read & Write"
                                case .publicReadOnly: return "Public"
                                }
                            }()
                            let p2pSummary = overrideCount > 0
                                ? "\(shortAudience) · +\(overrideCount)"
                                : shortAudience

                            TableNextRow()
                            if isSel {
                                TableSetBgColor(
                                    target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                    color: UI.platinumRowHighlightU32()
                                )
                            }
                            TableNextColumn()
                            Image(textureID: SystemIconTextures.shared.folder16, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                            Selectable(
                                "\(v.name)##share_vol_\(i)",
                                selected: .constant(isSel),
                                flags: ImGuiSelectableFlags(
                                    ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                    ImGuiSelectableFlags_AllowOverlap.rawValue |
                                    ImGuiSelectableFlags_AllowDoubleClick.rawValue
                                )
                            ) {
                                sharing.selectedVolumeIndex = Int32(i)
                            }
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .onDoubleClicked {
                                sharing.selectedVolumeIndex = Int32(i)
                                appState.p2pService.showFolderEditModal = true
                            }

                            TableNextColumn()
                            Text(v.path)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(p2pSummary)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
            }

            Spacing()

            BeginDisabled(sharing.isRunning || sharing.isStarting) { [self] in
                Button("Add...", size: ImVec2(76, 0)) { [self] in
                    let urls = PlatformBridge.chooseOpenURLs(
                        title: "Share Folder",
                        prompt: "Share Folder",
                        canChooseFiles: false,
                        canChooseDirectories: true,
                        allowsMultipleSelection: true
                    )
                    for url in urls {
                        sharing.addVolume(url: url)
                    }
                }
                SameLine(spacing: 8)
                BeginDisabled(!hasSelectedVolume) { [self] in
                    Button("Remove", size: ImVec2(76, 0)) { [self] in
                        sharing.removeSelectedVolume()
                    }
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(!hasSelectedVolume) { [self] in
                Button("Edit...", size: ImVec2(76, 0)) { [self] in
                    appState.p2pService.showFolderEditModal = true
                }
            }

            renderFolderEditModal()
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

    // MARK: - Tab 3: Printing (Virtual LaserWriter)

    @UIBuilder private func renderPrintingTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Printer Name:", "Share on:", "Destination:", "Output Folder:", "CUPS Printer:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)

        // Header with LaserWriter icon, status, and Start/Stop button
        Image(textureID: SystemIconTextures.shared.laserWriter32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            if printing.isRunning {
                Text("Virtual LaserWriter is on.")
                let displayName = printing.printerName.trimmingCharacters(in: .whitespacesAndNewlines)
                let namePart = displayName.isEmpty ? "AfterTalk LaserWriter" : "\"\(displayName)\""
                Caption("Advertising \(namePart) · \(PlatinumForm.plural(printing.receivedJobs.count, "print job")).")
            } else if printing.isStarting {
                Text("Starting Virtual LaserWriter...")
                Caption("Registering LaserWriter on AppleTalk...")
            } else {
                Text("Virtual LaserWriter is off.")
                if !printing.statusMessage.isEmpty && printing.statusMessage != "Virtual LaserWriter is off." {
                    Caption(printing.statusMessage)
                } else {
                    Caption("Accepts PostScript print jobs from Classic Macs over PAP or LPR.")
                }
            }
        }

        let printInterfaces = appState.printSharingInterfaces
        let printInterfaceItems = appState.printSharingInterfaceItems
        let effectivePrintInterface: String = {
            if !printing.selectedInterface.isEmpty && printInterfaces.contains(printing.selectedInterface) {
                return printing.selectedInterface
            }
            if !appState.selectedInterfaceName.isEmpty && printInterfaces.contains(appState.selectedInterfaceName) {
                return appState.selectedInterfaceName
            }
            return printInterfaces.first ?? ""
        }()

        let startBtnW: Float = 84
        SameLine(offsetFromStartX: tabInnerWidth - startBtnW)
        if printing.isRunning {
            Button("Stop", size: ImVec2(startBtnW, 0)) { [self] in
                printing.stop()
            }
        } else if printing.isStarting {
            Button("Cancel", size: ImVec2(startBtnW, 0)) { [self] in
                printing.stop()
            }
        } else {
            let canStart = (!printInterfaces.isEmpty || printing.enableLPR) && printing.currentOutputMode != nil
            BeginDisabled(!canStart) { [self] in
                Button("Start", size: ImVec2(startBtnW, 0)) { [self] in
                    printing.start(
                        availableInterfaces: printInterfaces,
                        useXPC: appState.shouldUseHelper(forInterface: effectivePrintInterface)
                    )
                }
            }
        }

        Spacing()

        let ifaceBinding = Binding<String>(
            get: { effectivePrintInterface },
            set: { newBSD in
                printing.selectedInterface = newBSD
                printing.persistConfig()
            }
        )

        PlatinumGroupBox("Printer Identity", width: tabInnerWidth) { [self] in
            BeginDisabled(printing.isRunning || printing.isStarting) { [self] in
                let nameBinding = Binding<String>(
                    get: { printing.printerName },
                    set: { printing.printerName = $0; printing.persistConfig() }
                )
                Text("Printer Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldWidth)
                InputText("##pap_printer_name", text: nameBinding)

                Text("Share on:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                NetworkInterfacePicker(
                    "##pap_iface",
                    items: printInterfaceItems,
                    selectedBSDName: ifaceBinding,
                    width: fieldWidth
                )

                Spacing()
                let lprBinding = Binding<Bool>(
                    get: { printing.enableLPR },
                    set: { printing.enableLPR = $0; printing.persistConfig() }
                )
                let lprPortBinding = Binding<String>(
                    get: { printing.lprPort },
                    set: { printing.lprPort = String($0.filter(\.isNumber).prefix(5)); printing.persistConfig() }
                )
                Checkbox("Enable LPR (TCP/IP)", value: lprBinding)
                if printing.enableLPR {
                    SameLine(spacing: 14)
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(64)
                    InputText("##pap_lpr_port", text: lprPortBinding)
                }
            }
            if printing.isRunning && !printing.boundLPRAddress.isEmpty {
                Caption("LPR active at \(printing.boundLPRAddress) (Mac OS 8.1–9 Desktop Printer Utility)")
            } else if printing.enableLPR {
                if let port = printing.parsedLPRPort, port < 1024 {
                    Caption("Port \(port) requires elevated privileges; use e.g. 1515 without root.", wrapped: true)
                } else {
                    Caption("Accepts RFC 1179 LPR jobs from Mac OS 8.1–9 Desktop Printer Utility.", wrapped: true)
                }
            }
        }

        Spacing()

        let destKind = PrintDestinationKind(rawValue: printing.destinationKind) ?? .savePDF
        let destBinding = Binding<Int32>(
            get: { printing.destinationKind },
            set: { newValue in
                printing.destinationKind = newValue
                printing.persistConfig()
                if newValue == PrintDestinationKind.cupsPrinter.rawValue {
                    printing.refreshCUPSPrinters()
                }
            }
        )

        PlatinumGroupBox("Output Destination", width: tabInnerWidth) { [self] in
            BeginDisabled(printing.isRunning || printing.isStarting) { [self] in
                Text("Destination:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                Combo(
                    "##pap_dest",
                    currentItem: destBinding,
                    items: PrintDestinationKind.allCases.map(\.label)
                )
                .itemWidth(fieldWidth)

                if destKind == .cupsPrinter {
                    let refreshW: Float = 74
                    let comboW = max(100, fieldWidth - refreshW - 8)
                    let printers = printing.availableCUPSPrinters
                    let preview = printing.cupsPrinterName.isEmpty
                        ? (printers.isEmpty ? "(No CUPS printers found)" : printers[0])
                        : printing.cupsPrinterName

                    Text("CUPS Printer:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(comboW)
                    Combo("##pap_cups_printer", previewValue: preview) { [self] in
                        if printers.isEmpty {
                            TextDisabled("No local CUPS printers detected")
                        } else {
                            ForEachIndex(printers.indices) { i in
                                let name = printers[i]
                                let selected = (printing.cupsPrinterName == name)
                                Selectable(name, selected: .constant(selected)) {
                                    printing.cupsPrinterName = name
                                    printing.persistConfig()
                                }
                            }
                        }
                    }
                    SameLine(spacing: 8)
                    Button("Refresh", size: ImVec2(refreshW, 0)) { [self] in
                        printing.refreshCUPSPrinters()
                    }
                } else {
                    let chooseW: Float = 80
                    let pathW = max(100, fieldWidth - chooseW - 8)
                    let dirBinding = Binding<String>(
                        get: { printing.outputDirectory },
                        set: { printing.outputDirectory = $0; printing.persistConfig() }
                    )
                    Text("Output Folder:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(pathW)
                    InputText("##pap_out_dir", text: dirBinding)
                    SameLine(spacing: 8)
                    Button("Choose...", size: ImVec2(chooseW, 0)) { [self] in
                        let urls = PlatformBridge.chooseOpenURLs(
                            title: "Choose Print Output Folder",
                            prompt: "Select Folder",
                            canChooseFiles: false,
                            canChooseDirectories: true,
                            allowsMultipleSelection: false
                        )
                        if let url = urls.first {
                            printing.outputDirectory = url.path
                            printing.persistConfig()
                        }
                    }
                }
            }
        }

        Spacing()

        PlatinumGroupBox("Recent Print Jobs", width: tabInnerWidth) { [self] in
            Child("##pap_recent_jobs", size: ImVec2(boxInnerWidth, 96),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                if printing.receivedJobs.isEmpty {
                    TextDisabled("No print jobs received yet.")
                } else {
                    ListFontScope { [self] in
                        SelectableList(count: printing.receivedJobs.count, selection: printing.$selectedJobIndex) { [self] i in
                            let job = printing.receivedJobs[i]
                            Image(textureID: SystemIconTextures.shared.document16, size: ImVec2(16, 16))
                            SameLine(spacing: 6)
                            if job.transport == .lpr {
                                let source = job.userHost ?? job.fromAddress
                                let queueName = (job.queue?.isEmpty == false) ? job.queue! : "lp"
                                Text("\(job.title)  —  \(job.format) · LPR (\(source), \(queueName))")
                                    .tooltip("Transport: LPR · Queue: \(queueName) · From: \(source)\n\(job.detail)")
                            } else {
                                Text("\(job.title)  —  \(job.format) · PAP (\(job.fromAddress))")
                                    .tooltip("Transport: PAP · From: \(job.fromAddress)\n\(job.detail)")
                            }
                        }
                        .onDoubleClick { [self] i in
                            guard i >= 0, i < printing.receivedJobs.count else { return }
                            printing.selectedJobIndex = Int32(i)
                            printing.openSelectedJob()
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

            Spacing()

            let canOpenJob = (printing.selectedJob?.outputPath != nil)
            BeginDisabled(!canOpenJob) { [self] in
                Button("Open File", size: ImVec2(88, 0)) { [self] in
                    printing.openSelectedJob()
                }
            }
            if destKind != .cupsPrinter {
                SameLine(spacing: 8)
                Button("Open Folder", size: ImVec2(96, 0)) { [self] in
                    printing.openOutputFolder()
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(printing.receivedJobs.isEmpty) { [self] in
                Button("Clear", size: ImVec2(68, 0)) { [self] in
                    printing.clearJobHistory()
                }
            }
        }

        Spacing()
        ClassicSoftwareLinks(
            prefix: "Classic Mac driver:",
            links: [
                ExternalLinkItem(label: "LaserWriter 8", url: "https://macintoshgarden.org/apps/laserwriter-driverssofts"),
            ]
        )

        if !printing.errorMessage.isEmpty {
            Spacing()
            Text(printing.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
        }
    }

    // MARK: - Tab 4: MacIP Gateway

    @UIBuilder private func renderMacIPTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Gateway Name:", "Interface:", "Subnet:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)

        // Header with AppleTalk icon, status summary, and Start/Stop button
        Image(textureID: SystemIconTextures.shared.appleTalk32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            if macip.isRunning {
                Text("MacIP Gateway is on.")
                Caption(
                    "Gateway \(macip.gatewayIPDisplay) · \(PlatinumForm.plural(macip.leases.count, "lease")) · \(PlatinumForm.plural(macip.activeConnections, "connection"))"
                )
            } else if macip.isStarting {
                Text("Starting MacIP Gateway...")
                Caption("Registering IPGATEWAY on AppleTalk...")
            } else {
                Text("MacIP Gateway is off.")
                if !macip.statusMessage.isEmpty && macip.statusMessage != "MacIP Gateway is off." {
                    Caption(macip.statusMessage)
                } else {
                    Caption("Provides TCP/IP access to Classic Macs over AppleTalk.")
                }
            }
        }

        let macipInterfaces = appState.printSharingInterfaces
        let macipInterfaceItems = appState.printSharingInterfaceItems
        let effectiveMacIPInterface: String = {
            if !macip.selectedInterface.isEmpty && macipInterfaces.contains(macip.selectedInterface) {
                return macip.selectedInterface
            }
            if !appState.selectedInterfaceName.isEmpty && macipInterfaces.contains(appState.selectedInterfaceName) {
                return appState.selectedInterfaceName
            }
            return macipInterfaces.first ?? ""
        }()

        let startBtnW: Float = 84
        SameLine(offsetFromStartX: tabInnerWidth - startBtnW)
        if macip.isRunning {
            Button("Stop", size: ImVec2(startBtnW, 0)) { [self] in
                macip.stop()
            }
        } else if macip.isStarting {
            Button("Cancel", size: ImVec2(startBtnW, 0)) { [self] in
                macip.stop()
            }
        } else {
            let canStart = !macipInterfaces.isEmpty && macip.parsedSubnet != nil && macip.parsedDNS != nil
            BeginDisabled(!canStart) { [self] in
                Button("Start", size: ImVec2(startBtnW, 0)) { [self] in
                    macip.start(
                        availableInterfaces: macipInterfaces,
                        useXPC: appState.shouldUseHelper(forInterface: effectiveMacIPInterface)
                    )
                }
            }
        }

        Spacing()

        let ifaceBinding = Binding<String>(
            get: { effectiveMacIPInterface },
            set: { newBSD in
                macip.selectedInterface = newBSD
                macip.persistConfig()
            }
        )

        PlatinumGroupBox("Gateway Configuration", width: tabInnerWidth) { [self] in
            BeginDisabled(macip.isRunning || macip.isStarting) { [self] in
                let nameBinding = Binding<String>(
                    get: { macip.gatewayName },
                    set: { macip.gatewayName = $0; macip.persistConfig() }
                )
                Text("Gateway Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldWidth)
                InputText("##macip_name", text: nameBinding)

                Text("Interface:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                NetworkInterfacePicker(
                    "##macip_iface",
                    items: macipInterfaceItems,
                    selectedBSDName: ifaceBinding,
                    width: fieldWidth
                )

                let dnsLabelW = UI.calcTextSize("DNS:").x
                let gap: Float = 12
                let avail = max(140, fieldWidth - gap - dnsLabelW - 6)
                let subnetW = (avail * 0.56).rounded(.down)
                let dnsW = max(80, avail - subnetW)

                let subnetBinding = Binding<String>(
                    get: { macip.subnetCIDR },
                    set: { macip.subnetCIDR = $0; macip.persistConfig() }
                )
                let dnsBinding = Binding<String>(
                    get: { macip.dnsServer },
                    set: { macip.dnsServer = $0; macip.persistConfig() }
                )

                Text("Subnet:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(subnetW)
                InputText("##macip_subnet", text: subnetBinding)
                SameLine(spacing: gap)
                Text("DNS:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(dnsW)
                InputText("##macip_dns", text: dnsBinding)
            }
        }

        Spacing()

        PlatinumGroupBox("Active Leases", width: tabInnerWidth) { [self] in
            ListFontScope { [self] in
                Table(
                    "##macip_active_leases",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, 128)
                ) { [self] in
                    TableSetupColumn("Client IP", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.32)
                    TableSetupColumn("AppleTalk", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                    TableSetupColumn("Status / Traffic", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.40)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    let leases = macip.leases
                    ForEachIndex(0..<leases.count) { i in
                        let lease = leases[i]
                        TableNextRow()

                        TableNextColumn()
                        Image(textureID: SystemIconTextures.shared.finder16, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Text(lease.ipAddress.description)

                        TableNextColumn()
                        Text(lease.appleTalkAddressString)

                        TableNextColumn()
                        let totalBytes = Int64(min(lease.bytesRx &+ lease.bytesTx, UInt64(Int64.max)))
                        let trafficText = totalBytes > 0
                            ? "\(lease.kind.displayLabel) · \(Formatters.formatSize(totalBytes))"
                            : lease.kind.displayLabel
                        Text(trafficText)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
            }

            Spacing()
            if macip.isRunning {
                let totalBytes = Int64(min(macip.totalBytesRx &+ macip.totalBytesTx, UInt64(Int64.max)))
                Caption(
                    "Active NAT: \(macip.activeTCPConnections) TCP, \(macip.activeUDPFlows) UDP · Traffic: \(Formatters.formatSize(totalBytes))"
                )
            } else {
                Caption("No active leases. Start the gateway to assign addresses to Classic Macs.")
            }
        }

        Spacing()
        ClassicSoftwareLinks(
            prefix: "Classic Mac software:",
            links: [
                ExternalLinkItem(label: "MacTCP", url: "https://macintoshgarden.org/apps/mactcp-206"),
                ExternalLinkItem(label: "Open Transport", url: "https://macintoshgarden.org/apps/open-transport"),
            ]
        )

        if !macip.errorMessage.isEmpty {
            Spacing()
            Text(macip.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
        }
    }

    // MARK: - Tab 5: Time Server

    @UIBuilder private func renderTimeTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Server Name:", "Interface:", "Time Zone:", "UDP Port:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)

        // Header with icon, live summary, and Start/Stop button
        Image(textureID: SystemIconTextures.shared.appleTalk32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            if timeServer.isRunning {
                Text("Network Time Server is on.")
                Caption("\(timeServer.statusMessage) · \(PlatinumForm.plural(Int(min(timeServer.totalRequests, UInt64(Int.max))), "sync"))")
            } else if timeServer.isStarting {
                Text("Starting Network Time Server...")
                Caption("Binding TimeLord ATP and/or SNTP UDP...")
            } else {
                Text("Network Time Server is off.")
                Caption("Syncs Classic Mac clocks over TimeLord (ATP) and SNTP/NTP (UDP).")
            }
        }

        let timeInterfaces = appState.printSharingInterfaces
        let timeInterfaceItems = appState.printSharingInterfaceItems
        let effectiveTimeInterface: String = {
            if !timeServer.selectedInterface.isEmpty && timeInterfaces.contains(timeServer.selectedInterface) {
                return timeServer.selectedInterface
            }
            if !appState.selectedInterfaceName.isEmpty && timeInterfaces.contains(appState.selectedInterfaceName) {
                return appState.selectedInterfaceName
            }
            return timeInterfaces.first ?? ""
        }()

        let startBtnW: Float = 84
        SameLine(offsetFromStartX: tabInnerWidth - startBtnW)
        if timeServer.isRunning {
            Button("Stop", size: ImVec2(startBtnW, 0)) { [self] in
                timeServer.stop()
            }
        } else if timeServer.isStarting {
            Button("Cancel", size: ImVec2(startBtnW, 0)) { [self] in
                timeServer.stop()
            }
        } else {
            let validTimeLord = !timeServer.enableTimeLord || !timeInterfaces.isEmpty
            let validSNTP = !timeServer.enableSNTP || timeServer.parsedSNTPPort != nil
            let canStart = (timeServer.enableTimeLord || timeServer.enableSNTP) && validTimeLord && validSNTP
            BeginDisabled(!canStart) { [self] in
                Button("Start", size: ImVec2(startBtnW, 0)) { [self] in
                    timeServer.start(
                        availableInterfaces: timeInterfaces,
                        useXPC: appState.shouldUseHelper(forInterface: effectiveTimeInterface)
                    )
                }
            }
        }

        Spacing()

        let locked = timeServer.isRunning || timeServer.isStarting

        // Group 1: TimeLord over AppleTalk ATP
        PlatinumGroupBox("TimeLord (AppleTalk ATP — System 6–8.1 / Apple IIgs)", width: tabInnerWidth) { [self] in
            BeginDisabled(locked) { [self] in
                let enableTLBinding = Binding<Bool>(
                    get: { timeServer.enableTimeLord },
                    set: { timeServer.enableTimeLord = $0; timeServer.persistConfig() }
                )
                Checkbox("Enable TimeLord over AppleTalk", value: enableTLBinding)

                BeginDisabled(!timeServer.enableTimeLord) { [self] in
                    let nameBinding = Binding<String>(
                        get: { timeServer.serverName },
                        set: { timeServer.serverName = $0; timeServer.persistConfig() }
                    )
                    Text("Server Name:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(fieldWidth)
                    InputText("##time_tl_name", text: nameBinding)

                    let ifaceBinding = Binding<String>(
                        get: { effectiveTimeInterface },
                        set: { newBSD in
                            timeServer.selectedInterface = newBSD
                            timeServer.persistConfig()
                        }
                    )
                    Text("Interface:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    NetworkInterfacePicker(
                        "##time_tl_iface",
                        items: timeInterfaceItems,
                        selectedBSDName: ifaceBinding,
                        width: fieldWidth
                    )

                    let tzBinding = Binding<Int32>(
                        get: { timeServer.timeZoneModeIndex },
                        set: { timeServer.timeZoneModeIndex = $0; timeServer.persistConfig() }
                    )
                    Text("Time Zone:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    Combo(
                        "##time_tl_tz",
                        currentItem: tzBinding,
                        items: ["GMT / UTC (Netatalk default)", "Local Time (System 6 / Classic)"]
                    )
                    .itemWidth(fieldWidth)
                }
            }

            if timeServer.timeLordRunning {
                Caption("Advertising \(timeServer.serverName):TimeLord@* at \(timeServer.timeLordAddress)")
            } else if !timeServer.timeLordWarning.isEmpty {
                Text(timeServer.timeLordWarning)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            }
        }

        Spacing()

        // Group 2: Local SNTP / NTP responder (UDP 123)
        PlatinumGroupBox("SNTP / NTP Server (UDP — Mac OS 8.5–9 Date & Time)", width: tabInnerWidth) { [self] in
            BeginDisabled(locked) { [self] in
                let enableSNTPBinding = Binding<Bool>(
                    get: { timeServer.enableSNTP },
                    set: { timeServer.enableSNTP = $0; timeServer.persistConfig() }
                )
                Checkbox("Enable Local SNTP / NTP Responder", value: enableSNTPBinding)

                BeginDisabled(!timeServer.enableSNTP) { [self] in
                    let portBinding = Binding<String>(
                        get: { timeServer.sntpPortText },
                        set: { timeServer.sntpPortText = $0; timeServer.persistConfig() }
                    )
                    Text("UDP Port:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(76)
                    InputText("##time_sntp_port", text: portBinding)
                    SameLine(spacing: 10)
                    Caption("Standard NTP port is 123 (use e.g. 1123 without root)")
                }
            }

            if timeServer.sntpRunning, let boundPort = timeServer.sntpBoundPort {
                Caption("Listening on UDP port \(boundPort) (RFC 4330 SNTPv3/v4, Stratum 1 LOCL)")
            } else if !timeServer.sntpWarning.isEmpty {
                Text(timeServer.sntpWarning)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            }
        }

        Spacing()

        // Group 3: Recent syncs table
        PlatinumGroupBox("Recent Syncs", width: tabInnerWidth) { [self] in
            ListFontScope { [self] in
                Table(
                    "##time_recent_syncs",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, 104)
                ) { [self] in
                    TableSetupColumn("Protocol", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.20)
                    TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.48)
                    TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.32)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    let rows = timeServer.recentSyncs
                    ForEachIndex(0..<rows.count) { i in
                        let row = rows[i]
                        TableNextRow()

                        TableNextColumn()
                        Text(row.protocolLabel)

                        TableNextColumn()
                        Text(row.clientLabel)

                        TableNextColumn()
                        Text(row.detailLabel)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
            }

            Spacing()
            if timeServer.isRunning {
                Caption("TimeLord: \(PlatinumForm.plural(Int(min(timeServer.timeLordRequests, UInt64(Int.max))), "request")) · SNTP: \(PlatinumForm.plural(Int(min(timeServer.sntpRequests, UInt64(Int.max))), "request"))")
            } else {
                Caption("Start the server to answer Tardis / TimeLord and Mac OS 8.5–9 Date & Time requests.")
            }
        }

        Spacing()
        ClassicSoftwareLinks(
            prefix: "Classic Mac software:",
            links: [
                ExternalLinkItem(label: "Tardis (System 6–8.1)", url: "https://macintoshgarden.org/apps/tardis"),
            ]
        )

        if !timeServer.errorMessage.isEmpty {
            Spacing()
            Text(timeServer.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
        }
    }

    // MARK: - Tab 6: Retro Proxy & TLS Bridge

    @UIBuilder private func renderProxyTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Listen:", "Mode:", "Date Pin:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)
        let btnW: Float = 84

        // Group 1: Retro HTTP Proxy
        PlatinumGroupBox("Retro HTTP Proxy", width: tabInnerWidth) { [self] in
            Group {
                if proxy.isHTTPRunning {
                    Text("HTTP Proxy is on (:\(proxy.httpBoundPort)).")
                    let totalBytes = Int64(min(proxy.httpTotalBytes, UInt64(Int64.max)))
                    Caption(
                        "\(proxy.currentTransformMode.shortLabel) · \(PlatinumForm.plural(Int(proxy.httpTotalRequests), "request")) · \(Formatters.formatSize(totalBytes))"
                    )
                } else if proxy.isHTTPStarting {
                    Text("Starting HTTP Proxy...")
                    Caption(proxy.httpStatusMessage)
                } else {
                    Text("HTTP Proxy is off.")
                    Caption("Terminates TLS 1.2/1.3 upstream and serves plain HTTP to Classic Mac browsers.")
                }
            }

            SameLine(offsetFromStartX: boxInnerWidth - btnW)
            if proxy.isHTTPRunning {
                Button("Stop##http_proxy_stop", size: ImVec2(btnW, 0)) { [self] in
                    proxy.stopHTTPProxy()
                }
            } else if proxy.isHTTPStarting {
                Button("Cancel##http_proxy_cancel", size: ImVec2(btnW, 0)) { [self] in
                    proxy.stopHTTPProxy()
                }
            } else {
                let canStartHTTP = proxy.parsedHTTPPort != nil &&
                    (proxy.currentTransformMode != .wayback || proxy.isWaybackDateValid)
                BeginDisabled(!canStartHTTP) { [self] in
                    Button("Start##http_proxy_start", size: ImVec2(btnW, 0)) { [self] in
                        proxy.startHTTPProxy()
                    }
                }
            }

            Spacing()

            BeginDisabled(proxy.isHTTPRunning || proxy.isHTTPStarting) { [self] in
                let hostBinding = Binding<String>(
                    get: { proxy.httpBindHost },
                    set: { proxy.httpBindHost = $0; proxy.persistConfig() }
                )
                let portBinding = Binding<String>(
                    get: { proxy.httpPort },
                    set: { proxy.httpPort = String($0.filter(\.isNumber).prefix(5)); proxy.persistConfig() }
                )
                let portLabelW = UI.calcTextSize("Port:").x
                let hostW = max(120, fieldWidth - portLabelW - 86)

                Text("Listen:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(hostW)
                InputText("##proxy_bind_host", text: hostBinding)
                SameLine(spacing: 12)
                Text("Port:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(68)
                InputText("##proxy_http_port", text: portBinding)
            }

            let modeBinding = Binding<Int32>(
                get: { proxy.transformModeIndex },
                set: { proxy.transformModeIndex = $0; proxy.persistConfig() }
            )
            Text("Mode:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            Combo(
                "##proxy_mode",
                currentItem: modeBinding,
                items: RetroTransformMode.allCases.map(\.displayLabel)
            )
            .itemWidth(fieldWidth)

            if proxy.currentTransformMode == .wayback {
                let dateBinding = Binding<String>(
                    get: { proxy.waybackDate },
                    set: { proxy.waybackDate = String($0.filter(\.isNumber).prefix(14)); proxy.persistConfig() }
                )
                Text("Date Pin:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(110)
                InputTextWithHint("##proxy_wayback_date", hint: "YYYYMMDD", text: dateBinding)
                SameLine(spacing: 8)
                if proxy.isWaybackDateValid {
                    Caption("Routes via web.archive.org (id_ raw archive)").alignTextToFramePadding()
                } else {
                    Text("Enter YYYYMMDD (e.g. 19991231)")
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
                        .alignTextToFramePadding()
                }
            } else {
                let upgradeBinding = Binding<Bool>(
                    get: { proxy.upgradeHTTPToHTTPS },
                    set: { proxy.upgradeHTTPToHTTPS = $0; proxy.persistConfig() }
                )
                Checkbox("Upgrade HTTP to HTTPS upstream", value: upgradeBinding)
                if proxy.currentTransformMode == .retro {
                    let transcodeBinding = Binding<Bool>(
                        get: { proxy.transcodeModernImages },
                        set: { proxy.transcodeModernImages = $0; proxy.persistConfig() }
                    )
                    SameLine(spacing: 18)
                    Checkbox("Transcode WebP/AVIF/PNG", value: transcodeBinding)
                }
            }

            if !proxy.httpErrorMessage.isEmpty {
                Text(proxy.httpErrorMessage)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            }
        }

        Spacing()

        // Group 2: Retro TLS Bridge (Mini stunnel)
        PlatinumGroupBox("Retro TLS Bridge", width: tabInnerWidth) { [self] in
            Group {
                if proxy.isTLSRunning {
                    Text("TLS Bridge is on.")
                    let totalBytes = Int64(min(proxy.tlsTotalBytes, UInt64(Int64.max)))
                    Caption(
                        "\(PlatinumForm.plural(proxy.tlsActiveListeners, "port")) · \(PlatinumForm.plural(proxy.tlsActiveSessions, "active session")) · \(Formatters.formatSize(totalBytes))"
                    )
                } else if proxy.isTLSStarting {
                    Text("Starting TLS Bridge...")
                    Caption(proxy.tlsStatusMessage)
                } else {
                    Text("TLS Bridge is off.")
                    Caption("Forwards classic IRC, POP3, IMAP, SMTP, and Usenet clients to TLS servers.")
                }
            }

            SameLine(offsetFromStartX: boxInnerWidth - btnW)
            if proxy.isTLSRunning {
                Button("Stop##tls_bridge_stop", size: ImVec2(btnW, 0)) { [self] in
                    proxy.stopTLSBridge()
                }
            } else if proxy.isTLSStarting {
                Button("Cancel##tls_bridge_cancel", size: ImVec2(btnW, 0)) { [self] in
                    proxy.stopTLSBridge()
                }
            } else {
                BeginDisabled(proxy.enabledTLSRuleCount == 0) { [self] in
                    Button("Start##tls_bridge_start", size: ImVec2(btnW, 0)) { [self] in
                        proxy.startTLSBridge()
                    }
                }
            }

            Spacing()

            ListFontScope { [self] in
                Table(
                    "##proxy_tls_rules",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, 92)
                ) { [self] in
                    TableSetupColumn("On", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 30)
                    TableSetupColumn("Local", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 56)
                    TableSetupColumn("Remote Endpoint", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                    TableSetupColumn("Mode", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<proxy.tlsRules.count) { i in
                        let rule = proxy.tlsRules[i]
                        let isSelected = (proxy.selectedRuleIndex == Int32(i))
                        TableNextRow()

                        TableNextColumn()
                        BeginDisabled(proxy.isTLSRunning || proxy.isTLSStarting) { [self] in
                            let onBinding = Binding<Bool>(
                                get: { i < proxy.tlsRules.count ? proxy.tlsRules[i].enabled : false },
                                set: { proxy.toggleRuleEnabled(at: i, enabled: $0) }
                            )
                            Checkbox("##rule_on_\(i)", value: onBinding)
                        }

                        TableNextColumn()
                        Selectable(":\(rule.localPort)##rule_row_\(i)", selected: .constant(isSelected),
                                   flags: ImGuiSelectableFlags(ImGuiSelectableFlags_SpanAllColumns.rawValue)) {
                            proxy.selectedRuleIndex = Int32(i)
                        }

                        TableNextColumn()
                        if isSelected {
                            Text(rule.remoteEndpoint)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else {
                            Text(rule.remoteEndpoint)
                        }

                        TableNextColumn()
                        if isSelected {
                            Text(rule.startTLS.shortLabel)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else {
                            Text(rule.startTLS.shortLabel)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
            }

            Spacing()

            BeginDisabled(proxy.isTLSRunning || proxy.isTLSStarting) { [self] in
                let draftPortBinding = Binding<String>(
                    get: { proxy.draftLocalPort },
                    set: { proxy.draftLocalPort = String($0.filter(\.isNumber).prefix(5)) }
                )
                let addW: Float = 50
                let remW: Float = 66
                let presetW: Float = 84
                let modeW: Float = 94
                let portW: Float = 56
                let remoteW = max(90, boxInnerWidth - portW - modeW - addW - remW - presetW - 30)

                SetNextItemWidth(portW)
                InputTextWithHint("##tls_draft_port", hint: "Port", text: draftPortBinding)
                SameLine(spacing: 6)
                SetNextItemWidth(remoteW)
                InputTextWithHint("##tls_draft_remote", hint: "host:port", text: proxy.$draftRemoteEndpoint)
                SameLine(spacing: 6)
                Combo(
                    "##tls_draft_mode",
                    currentItem: proxy.$draftStartTLSIndex,
                    items: STARTTLSProtocol.allCases.map(\.shortLabel)
                )
                .itemWidth(modeW)
                SameLine(spacing: 6)
                BeginDisabled(!proxy.canAddDraftRule) { [self] in
                    Button("Add##tls_add", size: ImVec2(addW, 0)) { [self] in
                        proxy.addDraftRule()
                    }
                }
                SameLine(spacing: 6)
                let canRemove = proxy.selectedRuleIndex >= 0 && Int(proxy.selectedRuleIndex) < proxy.tlsRules.count
                BeginDisabled(!canRemove) { [self] in
                    Button("Remove##tls_rm", size: ImVec2(remW, 0)) { [self] in
                        proxy.removeSelectedRule()
                    }
                }
                SameLine(spacing: 6)
                SetNextItemWidth(presetW)
                Combo("##tls_presets", previewValue: "Presets") { [self] in
                    ForEachIndex(TLSBridgePreset.allCases.indices) { i in
                        let preset = TLSBridgePreset.allCases[i]
                        Selectable(preset.displayName, selected: .constant(false)) {
                            proxy.addPreset(preset)
                        }
                    }
                }
            }

            if !proxy.tlsErrorMessage.isEmpty {
                Text(proxy.tlsErrorMessage)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            }
        }

        Spacing()

        // Footer row: Classic Mac software links on left, dedicated Connection Log window button on right
        ClassicSoftwareLinks(
            prefix: "Classic Mac internet apps:",
            links: [
                ExternalLinkItem(label: "Netscape 4", url: "https://macintoshgarden.org/apps/netscape-communicator-4x"),
                ExternalLinkItem(label: "Classilla", url: "https://macintoshgarden.org/apps/classilla"),
                ExternalLinkItem(label: "Eudora", url: "https://macintoshgarden.org/apps/eudora-pro-4"),
                ExternalLinkItem(label: "Ircle", url: "https://macintoshgarden.org/apps/ircle-3"),
            ]
        )

        let logBtnW: Float = 132
        SameLine(offsetFromStartX: tabInnerWidth - logBtnW)
        Button("Connection Log...", size: ImVec2(logBtnW, 0)) { [self] in
            appState.openRetroProxyLogWindow()
        }
    }

    // MARK: - Tab 7: Appearance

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
                                borderCol, 0.0, Float(1.0), ImDrawFlags(0)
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

    @UIBuilder private func renderFolderEditModal() -> Void {
        let p2p = appState.p2pService
        OpenPopupTrigger("Shared Folder###fs_folder_edit_modal", trigger: p2p.$showFolderEditModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Shared Folder###fs_folder_edit_modal", flags: modalFlags) { [self] in
            if hasSelectedVolume {
                let idx = Int(sharing.selectedVolumeIndex)
                let vol = sharing.volumes[idx]
                let modalW: Float = 420
                let lblX = PlatinumForm.labelColumnX(
                    labels: ["Volume Name:", "Path:", "P2P Access:"],
                    startX: PlatinumForm.windowPadX,
                    gap: 10
                )
                let fldW = max(180, PlatinumForm.windowPadX + modalW - lblX)

                let volNameBinding = Binding<String>(
                    get: { sharing.volumes[idx].name },
                    set: { val in
                        guard val != sharing.volumes[idx].name else { return }
                        sharing.volumes[idx].name = val
                        sharing.persistConfig()
                    }
                )
                let audienceBinding = Binding<Int32>(
                    get: { Int32(AFPP2PAudience.allCases.firstIndex(of: sharing.volumes[idx].p2pAudience) ?? 0) },
                    set: { newVal in
                        let all = AFPP2PAudience.allCases
                        guard newVal >= 0 && Int(newVal) < all.count,
                              all[Int(newVal)] != sharing.volumes[idx].p2pAudience else { return }
                        sharing.volumes[idx].p2pAudience = all[Int(newVal)]
                        sharing.persistConfig()
                    }
                )

                BeginDisabled(sharing.isRunning || sharing.isStarting) { [self] in
                    Text("Volume Name:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: lblX)
                    SetNextItemWidth(fldW)
                    InputText("##fs_modal_vol_name", text: volNameBinding)
                }

                Text("Path:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                Text(vol.path).alignTextToFramePadding()

                Text("P2P Access:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                Combo(
                    "##fs_modal_p2p_audience",
                    currentItem: audienceBinding,
                    items: AFPP2PAudience.allCases.map(\.displayLabel)
                )
                .itemWidth(fldW)

                Spacing()
                let peers = p2p.snapshot.trustedPeers
                PlatinumGroupBox("Peer Overrides", width: modalW) {
                    if peers.isEmpty {
                        TextDisabled("No trusted peers yet. Add peers in the Peers window.")
                    } else {
                        let innerW = modalW - 20
                        let comboW: Float = 144
                        let comboX = innerW - comboW
                        ForEachIndex(0..<peers.count) { pi in
                            let peer = peers[pi]
                            let current = peer.shareOverrides[vol.name]
                            let preview = current?.displayLabel ?? "Default"
                            let peerIcon = SystemIconTextures.shared.peer16
                            Canvas(width: 14, height: 22) { dl, rect in
                                dl.pointee.AddImage(
                                    ImTextureRef(peerIcon),
                                    ImVec2(rect.minX, rect.minY + 4),
                                    ImVec2(rect.minX + 14, rect.minY + 18),
                                    ImVec2(0, 0),
                                    ImVec2(1, 1),
                                    0xFFFFFFFF
                                )
                            }
                            SameLine(spacing: 6)
                            Text(peer.displayName).alignTextToFramePadding()
                            SameLine(offsetFromStartX: comboX)
                            SetNextItemWidth(comboW)
                            Combo("##fs_peer_ov_\(pi)", previewValue: preview) {
                                Selectable("Default", selected: .constant(current == nil)) {
                                    p2p.setShareOverride(peerID: peer.peerID, shareName: vol.name, level: nil)
                                }
                                Separator()
                                ForEachIndex(AFPShareAccessLevel.allCases.indices) { li in
                                    let lvl = AFPShareAccessLevel.allCases[li]
                                    Selectable(lvl.displayLabel, selected: .constant(current == lvl)) {
                                        p2p.setShareOverride(peerID: peer.peerID, shareName: vol.name, level: lvl)
                                    }
                                }
                            }
                        }
                    }
                }

                Spacing()
                DialogButtonBar(
                    trailing: [
                        DialogButton("Done", minWidth: 84, isDefault: true) {
                            p2p.showFolderEditModal = false
                            CloseCurrentPopup.now()
                        },
                    ],
                    width: modalW
                )
            } else {
                TextDisabled("Select a shared folder first.")
                Spacing()
                Button("Done", size: ImVec2(84, 0)) {
                    p2p.showFolderEditModal = false
                    CloseCurrentPopup.now()
                }
                .isDefault(true)
            }
        }
    }

    private var hasSelectedVolume: Bool {
        sharing.selectedVolumeIndex >= 0 && sharing.selectedVolumeIndex < Int32(sharing.volumes.count)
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
