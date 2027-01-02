// AppState+NetworkMapActions.swift
// AfterTalkGUI
//
// What the context menu, Get Info window and double-click do to a Network Map node.

import Foundation
import SwiftImGui
import AfterTalkClient
import AppleTalkCore
import PAPProtocol
import PPCToolbox
import TimbuktuProtocol
import AppleNetworkAssistant

/// Capability flags controlling which `#348` Classic Mac clipboard actions appear
/// in the Network Map right-click context menu and Get Info inspector modal.
struct NetworkMapClipboardCapabilities: Equatable {
    let canPull: Bool
    let canPush: Bool
    let canTypeKeystrokes: Bool

    var hasAny: Bool { canPull || canPush || canTypeKeystrokes }
}

extension AppState {
    /// AppleTalk file servers on the map: those in the Chooser, and those in the zones that it doesn't show.
    private var networkMapServers: [DiscoveredServer] {
        discovery.nbpServers + discovery.nbp.entriesInOtherZones.filter { $0.type == "AFPServer" }
    }

    /// The printer that `node` stands for, if AfterTalk has a driver for it, also in a zone that the Chooser
    /// doesn't show.
    func networkMapPrinter(for node: NetworkMapNode) -> DiscoveredServer? {
        let printers = chooserPrinters.printers
            + discovery.nbp.entriesInOtherZones.filter { PrinterDrivers.driver(forNBPType: $0.type) != nil }
        if let id = node.printerID, let printer = printers.first(where: { $0.id == id }) { return printer }
        guard let network = node.appleTalkNetwork, let number = node.appleTalkNode else { return nil }
        return printers.first { $0.network == network && $0.node == number }
    }

    // MARK: - Network Map Capability-Aware Actions (#349 Context Menu + Get Info Parity)

    /// Opens LaserWriter Utility pre-selected to the matching printer node (when applicable).
    func openLaserWriterUtilityForNetworkMapNode(_ node: NetworkMapNode) {
        if let printer = networkMapPrinter(for: node) {
            openLaserWriterUtilityWindow(for: printer)
            return
        }
        openLaserWriterUtilityWindow()
    }

    /// Connects to an AFP server card from the Network Map (opening Login / File Browser).
    func connectNetworkMapNodeAFP(_ node: NetworkMapNode) {
        if node.afpTransportKind == "bonjour",
           let id = node.afpServerID,
           let bonjour = discovery.bonjourServers.first(where: { $0.id == id }) {
            connectBonjourServer(bonjour)
            return
        }
        if node.afpTransportKind == "slp",
           let id = node.afpServerID,
           let slp = discovery.slpServers.first(where: { $0.id == id }) {
            connectSLPServer(slp)
            return
        }
        if let id = node.afpServerID,
           let disc = networkMapServers.first(where: { $0.id == id }),
           let selection = serverSelection(for: disc) {
            login.begin(for: selection)
            return
        }
        if let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
            if let disc = networkMapServers.first(where: { $0.network == net && $0.node == nd }),
               let selection = serverSelection(for: disc) {
                login.begin(for: selection)
                return
            }
            let fallbackDisc = DiscoveredServer(
                object: node.title,
                type: "AFPServer",
                zone: node.zone,
                network: net,
                node: nd,
                socket: 250,
                interface: node.interfaceName ?? links.defaultInterface
            )
            if let selection = serverSelection(for: fallbackDisc) {
                login.begin(for: selection)
                return
            }
        }
        if let host = node.tcpHost, !host.isEmpty {
            login.begin(for: ServerSelection(
                name: node.title,
                transport: .tcp(host: host, port: node.tcpPort ?? 548)
            ))
            return
        }
        openServerAddressModal()
    }

    /// Triggers PAP printing for a printer node selected in the Network Map.
    func printToNetworkMapNode(_ node: NetworkMapNode) {
        if let printer = networkMapPrinter(for: node) {
            if let index = chooserPrinters.printers.firstIndex(where: { $0.id == printer.id }) {
                chooserPrinters.select(at: Int32(index))
            }
            chooserPrinters.chooseAndPrintFile(to: printer)
            return
        }
        if let type = printerType(of: node) {
            do {
                _ = try PrinterDrivers.driver(for: type)
            } catch {
                showError(title: "Cannot Print", message: "\(error)")
                return
            }
        }
        openActivityWindow(of: printSharingService)
    }

    /// The type of the printer that a Network Map node stands for, also when the Chooser doesn't list it.
    private func printerType(of node: NetworkMapNode) -> ClassicPrinterType? {
        let entry = (discovery.nbp.allEntries + discovery.nbp.entriesInOtherZones).first { $0.id == node.printerID }
        return ([entry?.type].compactMap(\.self) + node.rawServiceNames).lazy
            .compactMap(ClassicPrinterType.from(nbpType:)).first
    }

    /// Resolves the live unified `RemoteControlHost` matching a Network Map device node.
    func remoteControlHost(for node: NetworkMapNode) -> RemoteControlHost? {
        if let id = node.remoteControlHostID,
           let direct = remoteControlHosts.first(where: { $0.id == id }) {
            return direct
        }
        // By address, never by name: every computer chooses its own name, also one that another already has.
        if let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
            return remoteControlHosts.first { host in
                let hNet = host.anaEndpoint?.network ?? host.timbuktuEndpoint?.network ?? host.programLinkingEndpoint?.network
                let hNode = host.anaEndpoint?.node ?? host.timbuktuEndpoint?.node ?? host.programLinkingEndpoint?.node
                return hNet == net && hNode == nd && (node.interfaceName == nil || host.primaryInterface == node.interfaceName)
            }
        }
        // A router can forward one IP address to several Macs, so the name has to fit as well.
        guard let ip = node.tcpHost, !ip.isEmpty else { return nil }
        return remoteControlHosts.first { host in
            host.name.caseInsensitiveCompare(node.title) == .orderedSame
                && [host.anaEndpoint?.ipAddress, host.timbuktuEndpoint?.ipAddress, host.programLinkingEndpoint?.ipAddress].contains(ip)
        }
    }

    /// Resolves a Program Linking clipboard target (AppleTalk ADSP or `eppc://` TCP) for a Network Map node.
    private func resolvedPPCClipboardTarget(
        for node: NetworkMapNode,
        host: RemoteControlHost?
    ) -> RemoteClipboardTarget? {
        if let ppcEP = host?.programLinkingEndpoint {
            if ppcEP.isEPPCTCP, let ip = ppcEP.ipAddress, !ip.isEmpty {
                return .ppcEPPC(
                    host: ip,
                    port: ppcEP.port ?? PPCConstants.defaultEPPCPort,
                    auth: ppcService.currentAuth
                )
            }
            if let existing = ppcService.hosts.first(where: { $0.id == ppcEP.id }) {
                return .ppcAppleTalk(host: existing, auth: ppcService.currentAuth)
            }
            if let net = ppcEP.network, let nd = ppcEP.node, let sock = ppcEP.socket {
                let entry = PPCHostEntry(
                    host: PPCHost(
                        name: ppcEP.name,
                        zone: ppcEP.zone.isEmpty ? "*" : ppcEP.zone,
                        address: AppleTalkAddress(network: net, node: nd, socket: sock)
                    ),
                    interface: ppcEP.interface.isEmpty ? links.defaultInterface : ppcEP.interface
                )
                return .ppcAppleTalk(host: entry, auth: ppcService.currentAuth)
            }
        }
        if node.services.contains(.ppc), let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
            if let byAddr = ppcService.hosts.first(where: {
                $0.address.network == net && $0.address.node == nd && (node.interfaceName == nil || $0.interface == node.interfaceName)
            }) {
                return .ppcAppleTalk(host: byAddr, auth: ppcService.currentAuth)
            }
            let entry = PPCHostEntry(
                host: PPCHost(
                    name: node.title,
                    zone: node.zone.isEmpty ? "*" : node.zone,
                    address: AppleTalkAddress(network: net, node: nd, socket: 251)
                ),
                interface: node.interfaceName ?? links.defaultInterface
            )
            return .ppcAppleTalk(host: entry, auth: ppcService.currentAuth)
        }
        return nil
    }

    /// Returns which `#348` Classic Mac clipboard actions apply to a Network Map node
    /// based on its live PPC / Timbuktu / ANA capabilities (shared by context menu & Get Info).
    func networkMapClipboardCapabilities(for node: NetworkMapNode) -> NetworkMapClipboardCapabilities {
        guard node.kind.isDevice && !node.isDedicatedPrinter else {
            return NetworkMapClipboardCapabilities(canPull: false, canPush: false, canTypeKeystrokes: false)
        }
        let host = remoteControlHost(for: node)
        let hasTimbuktu = (host.flatMap { timbuktuHost(for: $0) } != nil) || node.services.contains(.timbuktu)
        let hasPPC = (resolvedPPCClipboardTarget(for: node, host: host) != nil) || node.services.contains(.ppc)
        let hasANA = (host.flatMap { anaMachine(for: $0) } != nil) || node.services.contains(.ana)
        let canPullPush = hasTimbuktu || hasPPC
        let canType = hasANA || hasTimbuktu
        return NetworkMapClipboardCapabilities(
            canPull: canPullPush,
            canPush: canPullPush,
            canTypeKeystrokes: canType
        )
    }

    /// Pulls the Classic Mac clipboard from a Network Map node into the host clipboard
    /// via Timbuktu Service 4 or Program Linking (`AppState+Clipboard.swift`).
    func pullClipboardFromNetworkMapNode(_ node: NetworkMapNode) {
        let host = remoteControlHost(for: node)
        if let tbEntry = host.flatMap({ timbuktuHost(for: $0) }) {
            pullClipboard(from: .timbuktu(entry: tbEntry)) { [weak self] status in
                self?.networkMapState.clipboardStatusText = status
            }
            return
        }
        if let ppcTarget = resolvedPPCClipboardTarget(for: node, host: host) {
            pullClipboard(from: ppcTarget) { [weak self] status in
                self?.networkMapState.clipboardStatusText = status
            }
            return
        }
        networkMapState.clipboardStatusText = "Pull requires Program Linking or Timbuktu"
    }

    /// Pushes the host clipboard to a Network Map node via Timbuktu Service 4 or
    /// Program Linking (`AppState+Clipboard.swift`).
    func pushClipboardToNetworkMapNode(_ node: NetworkMapNode) {
        let host = remoteControlHost(for: node)
        if let tbEntry = host.flatMap({ timbuktuHost(for: $0) }) {
            pushClipboard(to: .timbuktu(entry: tbEntry)) { [weak self] status in
                self?.networkMapState.clipboardStatusText = status
            }
            return
        }
        if let ppcTarget = resolvedPPCClipboardTarget(for: node, host: host) {
            pushClipboard(to: ppcTarget) { [weak self] status in
                self?.networkMapState.clipboardStatusText = status
            }
            return
        }
        networkMapState.clipboardStatusText = "Push requires Program Linking or Timbuktu"
    }

    /// Types the host text clipboard as ADB keystrokes into a Network Map node's
    /// active ANA or Timbuktu Control session (opening Control mode if needed).
    func typeClipboardToNetworkMapNode(_ node: NetworkMapNode) {
        let host = remoteControlHost(for: node)

        // Prefer an already-open ANA Control/Observe window, or open ANA Control mode
        if let machine = host.flatMap({ anaMachine(for: $0) }) {
            let iface = machine.endpoint.interface
            let useXPC = (!iface.isEmpty && iface != "udp") ? shouldUseHelper(forInterface: iface) : false
            anaService.openRemoteScreenTypingClipboard(for: machine, useHelper: useXPC)
            let window = anaService.remoteWindows.first { $0.machineID == machine.id && $0.isOpen }
            networkMapState.clipboardStatusText = window?.clipboardStatusText
                ?? "Opening Control session to type clipboard..."
            return
        }

        // Fallback to Timbuktu Pro Remote Control keystroke typing
        if let tbEntry = host.flatMap({ timbuktuHost(for: $0) }) {
            if let existing = timbuktuService.remoteWindows.first(where: { $0.hostID == tbEntry.id && $0.isOpen }) {
                SetWindowFocus.now(existing.windowID)
                timbuktuService.typeClipboard(to: existing)
                networkMapState.clipboardStatusText = existing.clipboardStatusText
                return
            }
            timbuktuService.promptAndOpenRemoteScreen(for: tbEntry, controlMode: true, typingClipboard: true)
            networkMapState.clipboardStatusText = "Opening Timbuktu Control session..."
            return
        }

        networkMapState.clipboardStatusText = "Type keystrokes requires ANA or Timbuktu"
    }

    /// Opens Remote Control (ANA Observe / Timbuktu) directly for a workstation card in the Network Map
    /// without ever switching the main window into the Chooser.
    func openRemoteControlForNetworkMapNode(_ node: NetworkMapNode) {
        let host = remoteControlHost(for: node)

        if let host {
            selectRemoteControlHost(host)
            if let machine = anaMachine(for: host) {
                let iface = machine.endpoint.interface
                let useXPC = (!iface.isEmpty && iface != "udp") ? shouldUseHelper(forInterface: iface) : false
                anaService.openRemoteScreen(for: machine, controlMode: false, useHelper: useXPC)
                return
            }
            if let tbHost = timbuktuHost(for: host) {
                timbuktuService.promptAndOpenRemoteScreen(for: tbHost, controlMode: false)
                return
            }
            if let ppcEP = host.programLinkingEndpoint {
                openProgramLinkingWindow(for: ppcEP)
                return
            }
        }

        // Direct Timbuktu fallback when a node advertises `Timbuktu Host` via NBP/TCP
        if node.services.contains(.timbuktu) {
            if let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
                let ep = TimbuktuEndpoint(
                    name: node.title,
                    nbpType: "Timbuktu Host",
                    zone: node.zone.isEmpty ? "*" : node.zone,
                    address: .appleTalk(AppleTalkAddress(network: net, node: nd, socket: 141)),
                    interface: node.interfaceName ?? links.defaultInterface
                )
                let entry = TimbuktuHostEntry(endpoint: ep)
                timbuktuService.promptAndOpenRemoteScreen(for: entry, controlMode: false)
                return
            }
            if let ip = node.tcpHost, !ip.isEmpty {
                let ep = TimbuktuEndpoint(
                    name: node.title,
                    nbpType: "Timbuktu Host",
                    zone: node.zone.isEmpty ? "*" : node.zone,
                    address: .ip(host: ip, udpPort: TimbuktuConstants.defaultUDPPort),
                    interface: ""
                )
                let entry = TimbuktuHostEntry(endpoint: ep)
                timbuktuService.promptAndOpenRemoteScreen(for: entry, controlMode: false)
                return
            }
        }

        // Never jump to the Chooser from a Network Map icon click — open Get Info instead.
        openNetworkMapInspector(for: node)
    }

    /// Opens the standalone Program Linking window directly for a Network Map node supporting PPC.
    func openProgramLinkingForNetworkMapNode(_ node: NetworkMapNode) {
        if let host = remoteControlHost(for: node), let ppcEP = host.programLinkingEndpoint {
            openProgramLinkingWindow(for: ppcEP)
            return
        }
        if let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
            let ep = RemoteControlProgramLinkingEndpoint(
                id: "ppc:\(node.id)",
                name: node.title,
                zone: node.zone.isEmpty ? "*" : node.zone,
                network: net,
                node: nd,
                socket: 70,
                ipAddress: nil,
                port: nil,
                interface: node.interfaceName ?? links.defaultInterface,
                addressString: "\(net).\(nd)"
            )
            openProgramLinkingWindow(for: ep)
            return
        }
        openProgramLinkingWindow()
    }

    /// Whether AppleTalk Tools can use the network that leads to `node`.
    func appleTalkToolsReach(_ node: NetworkMapNode) -> Bool {
        guard let interface = node.interfaceName, !interface.isEmpty, !isInteractiveMockMode else { return true }
        guard case .etherTalk = AppleTalkToolTransportSpec(interface: interface, useXPC: false) else { return true }
        return links.interfaces.contains(interface)
    }

    /// Whether the Packet Monitor sees the packets of `node`. It can't listen on the links to peers.
    func packetMonitorReaches(_ node: NetworkMapNode) -> Bool {
        #if !os(WASI)
        if let interface = node.interfaceName, PeerAppleTalkNode.isPeerInterface(interface) { return false }
        #endif
        return appleTalkToolsReach(node)
    }

    /// Opens AppleTalk Tools -> Ping pre-filled with the selected Network Map node's address.
    func pingNetworkMapNode(_ node: NetworkMapNode) {
        if let addr = node.appleTalkAddress, !addr.isEmpty {
            pingService.target = addr
        } else {
            pingService.target = node.title
        }
        if let iface = node.interfaceName, !iface.isEmpty { resolverService.selectNetwork(of: iface) }
        openAppleTalkToolsWindow(tab: 4)
    }

    /// Opens AppleTalk Tools -> Packet Monitor filtered to the selected device or listening on the selected interface.
    func showNetworkMapNodeInPacketMonitor(_ node: NetworkMapNode) {
        if node.kind.isGateway {
            packetMonitor.searchText = ""
        } else if let addr = node.appleTalkAddress, !addr.isEmpty {
            packetMonitor.searchText = addr
        } else if let host = node.tcpHost, !host.isEmpty {
            packetMonitor.searchText = host
        } else {
            packetMonitor.searchText = node.title
        }
        if let iface = node.interfaceName, !iface.isEmpty { resolverService.selectNetwork(of: iface) }
        openPacketMonitorWindow()
    }

    /// Opens the matching Settings pane for a Level-2 gateway (Interface, Router, Dial-In, or P2P).
    func openSettingsForNetworkMapGateway(_ node: NetworkMapNode) {
        switch node.kind {
        case .p2pPeer:
            openP2PSettingsWindow()
        case .routerGateway, .tunnelGroup:
            openSettingsWindow(.router)
        case .arapGateway, .arapClient:
            openSettingsWindow(.dialIn)
        case .localPort:
            openSettingsWindow(.appleTalk)
        default:
            openSettingsWindow()
        }
    }

    /// Rescans remote NBP zones reachable behind a connected P2P peer.
    func rescanP2PPeerZonesFromNetworkMap(_ node: NetworkMapNode) {
        refreshNetworkMapDiscovery()
        if let peerName = node.title.isEmpty ? nil : node.title {
            p2pService.statusFeedback = "Rescanning remote zones behind \(peerName)..."
        }
    }

    /// Pings a connected P2P peer (opens Ping pre-filled with a remote address when known, or Peers Activity).
    func pingP2PPeerFromNetworkMap(_ node: NetworkMapNode) {
        let snapshot = buildNetworkMapSnapshot()
        if let childWithAddr = snapshot.nodes.first(where: {
            $0.parentID == node.id && $0.supportsPing && appleTalkToolsReach($0)
        }) {
            pingNetworkMapNode(childWithAddr)
        } else {
            openActivityWindow(of: p2pService)
        }
    }

    /// Disconnects a live P2P peer session from the Network Map context menu or Get Info modal.
    func disconnectP2PPeerFromNetworkMap(_ node: NetworkMapNode) {
        guard let peerID = node.p2pPeerID, !peerID.isEmpty else { return }
        p2pService.disconnectPeer(peerID: peerID, displayName: node.title)
        if networkMapState.inspectorNodeID == node.id {
            closeNetworkMapInspector()
        }
        if networkMapState.selectedNodeID == node.id {
            networkMapState.selectedNodeID = nil
        }
    }

    /// Opens Settings -> Peers and launches the Create Invite Link modal so the user can
    /// invite a friend to join an active AppleTalk LAN game over P2P.
    func invitePeerFromNetworkMap() {
        openP2PSettingsWindow()
        p2pService.openCreateInviteModal()
    }

    /// Copies a structured plain-text summary of a Network Map / Get Info node to the system clipboard.
    func copyNetworkMapNodeInfo(_ node: NetworkMapNode) {
        let isComputer = node.kind != .tunnelGroup && node.kind != .zone
        if isComputer, let liveInfo = networkMapState.remoteHostInspector.info, liveInfo.id == node.id {
            PlatformBridge.copyToClipboard(liveInfo.formattedPlainTextSummary())
            networkMapState.remoteHostInspector.markCopied()
            return
        }
        var lines: [String] = ["\(node.title) (\(node.fabric.displayName))"]
        if !isComputer, !node.subtitle.isEmpty {
            lines.append("Contents: \(node.subtitle)")
        }
        if !node.tunnelNames.isEmpty {
            lines.append("Tunnels: \(node.tunnelNames.joined(separator: ", "))")
        }
        if let addr = node.appleTalkAddress, !addr.isEmpty {
            lines.append("AppleTalk: \(addr)")
        }
        if let host = node.tcpHost, !host.isEmpty {
            let portSuffix = (node.tcpPort != nil && node.tcpPort != 548) ? ":\(node.tcpPort!)" : ""
            lines.append("TCP/IP: \(host)\(portSuffix)")
        }
        if !node.zone.isEmpty && node.zone != "*" {
            lines.append("Zone: \(node.zone)")
        }
        if let iface = node.interfaceName, !iface.isEmpty {
            lines.append("Interface: \(iface)")
        }
        if let ip = node.macIPAddress, !ip.isEmpty {
            lines.append("MacIP Lease: \(ip)")
        }
        if let ms = node.latencyMs {
            lines.append("Latency: \(ms) ms (\(node.isRelayed ? "Relayed" : "Direct"))")
        }
        if let gl = node.gameLatency {
            let risk = gl.isLockstepStallRisk ? " (Lockstep stall risk)" : ""
            lines.append("AEP Game Latency: \(gl.compactSummary)\(risk)")
        }
        if !node.gameLobbies.isEmpty {
            let names = node.gameLobbies.map(\.tooltipLine).joined(separator: "; ")
            lines.append("Game Lobbies: \(names)")
        }
        if !node.services.isEmpty {
            lines.append("Services: \(node.services.map(\.displayName).joined(separator: ", "))")
        }
        PlatformBridge.copyToClipboard(lines.joined(separator: "\n"))
        networkMapState.remoteHostInspector.markCopied()
    }

    /// Triggers the primary action when pressing `Enter` on a selected node card in the Network Map.
    func triggerPrimaryActionForNetworkMapNode(_ node: NetworkMapNode) {
        switch node.kind {
        case .hub:
            openActivityWindow(of: fileSharingService)
        case .localPort:
            openAppleTalkToolsWindow(tab: 0)
        case .p2pPeer:
            openActivityWindow(of: p2pService)
        case .routerGateway:
            openActivityWindow(of: routerService)
        case .tunnelGroup, .zone:
            if let isOpen = node.isOpen { setNetworkMapNode(node.id, open: !isOpen) }
        case .arapGateway, .arapClient:
            openActivityWindow(of: arapService)
        case .localDevice, .remoteDevice:
            if node.supportsAFP {
                connectNetworkMapNodeAFP(node)
            } else if node.supportsPrinting {
                printToNetworkMapNode(node)
            } else if node.supportsRemoteControl {
                openRemoteControlForNetworkMapNode(node)
            } else if node.supportsPing, appleTalkToolsReach(node) {
                pingNetworkMapNode(node)
            } else if node.p2pPeerID != nil {
                openActivityWindow(of: p2pService)
            } else if node.routerPortID != nil {
                openActivityWindow(of: routerService)
            } else {
                openNetworkMapInspector(for: node)
            }
        }
    }

    /// Triggers a live refresh across AppleTalk NBP, Bonjour, SLP, and Remote Control discovery.
    func refreshNetworkMapDiscovery() {
        guard !isInteractiveMockMode else { return }
        refreshInterfaces()
        startBonjourDiscovery()
        restartDiscovery()
        if !isDiscoveringRemoteControl && !anaService.isDemoMode && !ppcService.isDemoMode {
            refreshRemoteControlHosts()
        }
    }
}
