// AppState+HostInspector.swift
// AfterTalkGUI
//
// Remote Computer Get Info window: opened from the Network Map and the Chooser.

import Foundation
import SwiftImGui
import AfterTalkClient
import AppleTalkCore
import AppleNetworkAssistant
import PAPProtocol
import PPCToolbox
import TimbuktuProtocol

extension AppState {
    // MARK: - Unified Platinum Get Info Inspector Modal

    /// Opens the Platinum Remote Computer Get Info (`Cmd+I`) floating window for a Network Map
    /// or Chooser node and starts concurrent progressive multi-protocol probing.
    func openNetworkMapInspector(for node: NetworkMapNode, standalone: Bool = false) {
        if networkMapState.inspectorNodeID != node.id {
            networkMapState.clipboardStatusText = ""
        }
        networkMapState.selectedNodeID = node.id
        networkMapState.inspectorNodeID = node.id
        networkMapState.isInspectorOpen = true

        let target = buildRemoteHostProbeTarget(for: node)
        let iface = target.interfaceName ?? ""
        let useXPC = (!iface.isEmpty && iface != "udp") ? shouldUseHelper(forInterface: iface) : false
        let skipLive = isInteractiveMockMode
            || node.kind == .hub
            || node.kind.isGateway
            || (anaService.isDemoMode && ppcService.isDemoMode)
        networkMapState.remoteHostInspector.inspect(
            target: target,
            standaloneNode: standalone ? node : nil,
            useXPC: useXPC,
            skipLiveProbe: skipLive
        )
        SetWindowFocus.now(AfterTalkWindowID.networkMapInspector)
    }

    /// Re-runs progressive passive probing for the currently open Get Info window.
    func refreshRemoteHostInspector() {
        let snap = buildNetworkMapSnapshot()
        guard let node = activeInspectorNode(in: snap) else { return }
        let isStandalone = snap.node(withID: node.id) == nil
        let target = buildRemoteHostProbeTarget(for: node)
        let iface = target.interfaceName ?? ""
        let useXPC = (!iface.isEmpty && iface != "udp") ? shouldUseHelper(forInterface: iface) : false
        let skipLive = isInteractiveMockMode || node.kind == .hub || node.kind.isGateway
        networkMapState.remoteHostInspector.inspect(
            target: target,
            standaloneNode: isStandalone ? node : nil,
            useXPC: useXPC,
            skipLiveProbe: skipLive
        )
    }

    /// Runs an on-demand authenticated Deep Probe (ANA `0x16` + Program Linking Finder AE)
    /// for the currently open Get Info window.
    func runDeepProbeForInspector(credentials: RemoteHostDeepProbeCredentials) {
        let iface = networkMapState.remoteHostInspector.target?.interfaceName ?? ""
        let useXPC = (!iface.isEmpty && iface != "udp") ? shouldUseHelper(forInterface: iface) : false
        networkMapState.remoteHostInspector.runDeepProbe(credentials: credentials, useXPC: useXPC)
    }

    /// Opens the Deep Probe credential modal pre-filled with any known session username/password,
    /// or runs immediately if cached ANA credentials or Guest PPC are already available.
    func promptOrRunDeepProbeForInspector(for node: NetworkMapNode) {
        let ctrl = networkMapState.remoteHostInspector
        let host = remoteControlHost(for: node)
        let machine = host.flatMap { self.anaMachine(for: $0) }
        if ctrl.deepUsername.isEmpty {
            if let user = machine?.sessionUsername, !user.isEmpty {
                ctrl.deepUsername = user
            } else if !ppcService.username.isEmpty {
                ctrl.deepUsername = ppcService.username
            }
        }
        if ctrl.deepPassword.isEmpty {
            if !ppcService.password.isEmpty {
                ctrl.deepPassword = ppcService.password
            }
        }
        if ctrl.deepANAPassword.isEmpty {
            if let pass = machine?.sessionPassword, !pass.isEmpty {
                ctrl.deepANAPassword = pass
            }
        }
        ctrl.deepError = ""
        ctrl.showDeepProbeModal = true
    }

    /// Returns the currently inspected `NetworkMapNode` from either the live Network Map snapshot
    /// or the Chooser standalone fallback.
    func activeInspectorNode(in snapshot: NetworkMapSnapshot) -> NetworkMapNode? {
        if let id = networkMapState.inspectorNodeID, let live = snapshot.node(withID: id) {
            return live
        }
        return networkMapState.remoteHostInspector.standaloneNode
    }

    /// Builds a `RemoteHostProbeTarget` aggregating all known NBP entities, TCP endpoints,
    /// MacIP leases, and cached ANA/Timbuktu/PPC metadata for `node`.
    func buildRemoteHostProbeTarget(for node: NetworkMapNode) -> RemoteHostProbeTarget {
        var knownEntities: [RemoteHostNBPEntity] = []
        var afpSock: UInt8?
        var anaSock: UInt8?
        var anaUDPPort: UInt16?
        var tbSock: UInt8?
        var tbUDPPort: UInt16?
        var ppcSock: UInt8?
        var eppcPort: UInt16?
        var papSock: UInt8?
        var papType: String?

        func ingestEntity(
            object: String,
            type: String,
            zone: String,
            network: UInt16,
            node nd: UInt8,
            socket: UInt8
        ) {
            let matchesAddr = (node.appleTalkNetwork == network && node.appleTalkNode == nd)
            let matchesName = (node.appleTalkNetwork == nil && object.caseInsensitiveCompare(node.title) == .orderedSame)
            guard matchesAddr || matchesName else { return }
            let ent = RemoteHostNBPEntity(
                object: object,
                type: type,
                zone: zone,
                network: network,
                node: nd,
                socket: socket
            )
            if !knownEntities.contains(where: {
                $0.type.caseInsensitiveCompare(ent.type) == .orderedSame && $0.socket == ent.socket
            }) {
                knownEntities.append(ent)
            }
            let lower = type.lowercased()
            if lower == "afpserver" && afpSock == nil { afpSock = socket }
            else if (lower == "mls 2.0" || lower == "mls 1.0") && anaSock == nil { anaSock = socket }
            else if lower.hasPrefix("timbuktu") && tbSock == nil { tbSock = socket }
            else if lower == "ppctoolbox" && ppcSock == nil { ppcSock = socket }
            else if ClassicPrinterType.from(nbpType: type) != nil && papSock == nil {
                papSock = socket
                papType = type
            }
        }

        for s in discoveredServers {
            ingestEntity(object: s.object, type: s.type, zone: s.zone, network: s.network, node: s.node, socket: s.socket)
        }
        for p in discoveredPrinters {
            ingestEntity(object: p.object, type: p.type, zone: p.zone, network: p.network, node: p.node, socket: p.socket)
        }
        for e in nbpBrowser.allEntries {
            ingestEntity(object: e.object, type: e.type, zone: e.zone, network: e.network, node: e.node, socket: e.socket)
        }
        for e in networkInspector.inspection.entities {
            ingestEntity(object: e.object, type: e.type, zone: e.zone, network: e.network, node: e.node, socket: e.socket)
        }

        let rcHost = remoteControlHost(for: node)
        var seedANA: RemoteHostANAStatusInfo?
        var resolvedTCPHost = node.tcpHost
        if let rcHost {
            if let anaEP = rcHost.anaEndpoint {
                if anaEP.isUDP {
                    anaUDPPort = anaEP.port ?? ANAConstants.udpPort
                    if resolvedTCPHost == nil { resolvedTCPHost = anaEP.ipAddress }
                } else if anaSock == nil {
                    anaSock = anaEP.socket ?? ANAConstants.ddpSocket
                }
                if let machine = anaMachine(for: rcHost), let inv = machine.inventory {
                    seedANA = RemoteHostANAStatusInfo(inventory: inv)
                }
            }
            if let tbEP = rcHost.timbuktuEndpoint {
                if tbEP.isIP {
                    tbUDPPort = tbEP.port ?? TimbuktuConstants.defaultUDPPort
                    if resolvedTCPHost == nil { resolvedTCPHost = tbEP.ipAddress }
                } else if tbSock == nil {
                    tbSock = tbEP.socket ?? 141
                }
            }
            if let ppcEP = rcHost.programLinkingEndpoint {
                if ppcEP.isEPPCTCP {
                    eppcPort = ppcEP.port ?? PPCConstants.defaultEPPCPort
                    if resolvedTCPHost == nil { resolvedTCPHost = ppcEP.ipAddress }
                } else if ppcSock == nil {
                    ppcSock = ppcEP.socket ?? 70
                }
            }
        }

        if node.services.contains(.ana) && anaSock == nil && anaUDPPort == nil && node.appleTalkNetwork != nil {
            anaSock = ANAConstants.ddpSocket
        }

        return RemoteHostProbeTarget(
            id: node.id,
            title: node.title,
            zone: node.zone,
            fabricLabel: node.fabric.displayName,
            interfaceName: node.interfaceName,
            appleTalkNetwork: node.appleTalkNetwork,
            appleTalkNode: node.appleTalkNode,
            tcpHost: resolvedTCPHost,
            tcpPort: node.tcpPort,
            macIPAddress: node.macIPAddress,
            hopCount: node.hopCount,
            peerLatencyMs: node.latencyMs,
            isRelayed: node.isRelayed,
            isDedicatedPrinter: node.isDedicatedPrinter,
            knownNBPEntities: knownEntities,
            afpSocket: afpSock,
            anaSocket: anaSock,
            anaUDPPort: anaUDPPort,
            timbuktuSocket: tbSock,
            timbuktuUDPPort: tbUDPPort,
            ppcSocket: ppcSock,
            eppcPort: eppcPort,
            papSocket: papSock,
            papNBPType: papType,
            seedMachineType: node.machineType,
            seedOSVersion: node.osVersion,
            seedAFPVersions: node.afpVersions,
            seedSupportedUAMs: node.supportedUAMs,
            seedANAInfo: seedANA
        )
    }

    /// Closes the Remote Computer Get Info inspector window cleanly.
    func closeNetworkMapInspector() {
        networkMapState.isInspectorOpen = false
        networkMapState.pendingOpenIconPicker = false
        networkMapState.inspectorNodeID = nil
        networkMapState.clipboardStatusText = ""
        networkMapState.remoteHostInspector.reset()
        if case .networkMapInspector = _focusedWindow {
            _focusedWindow = nil
        }
    }

    // MARK: - Chooser Get Info (`Cmd+I` & Context Menu) Entry Points

    /// Returns `true` when the Chooser view is visible and has a selectable server, printer, or computer.
    func hasSelectedChooserItemForGetInfo() -> Bool {
        guard isChooserBodyVisible else { return false }
        switch selectedChooserService {
        case .appleShare:
            let rows = chooserRows
            let idx = Int(selectedChooserIndex)
            return idx >= 0 && idx < rows.count && rows[idx].isSelectable
        case .printers:
            return selectedPrinter != nil
        case .remoteControl:
            return selectedRemoteControlHost != nil
        }
    }

    /// Opens the unified Remote Computer Get Info (`Cmd+I`) window for the currently selected Chooser item.
    func openGetInfoForSelectedChooserItem() {
        switch selectedChooserService {
        case .appleShare:
            let rows = chooserRows
            let idx = Int(selectedChooserIndex)
            guard idx >= 0, idx < rows.count, rows[idx].isSelectable else { return }
            openGetInfoForChooserServerRow(rows[idx])
        case .printers:
            guard let printer = selectedPrinter else { return }
            openGetInfoForChooserPrinter(printer)
        case .remoteControl:
            guard let host = selectedRemoteControlHost else { return }
            openGetInfoForChooserRemoteControlHost(host)
        }
    }

    /// Opens Remote Computer Get Info for a specific AppleShare row in the Chooser.
    func openGetInfoForChooserServerRow(_ row: ChooserServerRow) {
        let snapshot = buildNetworkMapSnapshot()
        switch row {
        case .discovered(let srv):
            if let matched = snapshot.nodes.first(where: {
                $0.afpServerID == srv.id
                    || ($0.appleTalkNetwork == srv.network && $0.appleTalkNode == srv.node)
            }) {
                openNetworkMapInspector(for: matched)
                return
            }
            let node = NetworkMapNode(
                id: "chooser:nbp:\(srv.id)",
                kind: .localDevice,
                fabric: NetworkMapSnapshot.fabric(forInterface: srv.interface),
                icon: .fileServer,
                title: srv.displayName,
                subtitle: "\(srv.network).\(srv.node)",
                zone: srv.zone,
                appleTalkAddress: "\(srv.network).\(srv.node)",
                appleTalkNetwork: srv.network,
                appleTalkNode: srv.node,
                interfaceName: srv.interface.isEmpty ? selectedInterfaceName : srv.interface,
                services: [.afp],
                afpServerID: srv.id
            )
            openNetworkMapInspector(for: node, standalone: true)

        case .bonjour(let srv):
            if let matched = snapshot.nodes.first(where: {
                $0.afpServerID == srv.id
                    || ($0.tcpHost?.caseInsensitiveCompare(srv.resolvedHost ?? "") == .orderedSame && $0.tcpPort == srv.port)
            }) {
                openNetworkMapInspector(for: matched)
                return
            }
            let node = NetworkMapNode(
                id: "chooser:bonjour:\(srv.id)",
                kind: .localDevice,
                fabric: .tcpIP,
                icon: .fileServer,
                title: srv.displayName,
                subtitle: srv.resolvedHost ?? srv.serviceName,
                tcpHost: srv.resolvedHost ?? srv.serviceName,
                tcpPort: srv.port,
                afpVersions: srv.supportedAFPVersions,
                supportedUAMs: srv.supportedUAMs,
                services: [.afp],
                afpServerID: srv.id,
                afpTransportKind: "bonjour"
            )
            openNetworkMapInspector(for: node, standalone: true)

        case .slp(let srv):
            if let matched = snapshot.nodes.first(where: {
                $0.afpServerID == srv.id
                    || ($0.tcpHost?.caseInsensitiveCompare(srv.host) == .orderedSame && $0.tcpPort == srv.port)
            }) {
                openNetworkMapInspector(for: matched)
                return
            }
            let node = NetworkMapNode(
                id: "chooser:slp:\(srv.id)",
                kind: .localDevice,
                fabric: .tcpIP,
                icon: .fileServer,
                title: srv.displayName,
                subtitle: srv.host,
                tcpHost: srv.host,
                tcpPort: srv.port,
                afpVersions: srv.supportedAFPVersions,
                supportedUAMs: srv.supportedUAMs,
                services: [.afp],
                afpServerID: srv.id,
                afpTransportKind: "slp"
            )
            openNetworkMapInspector(for: node, standalone: true)

        case .saved(let saved):
            let isTCP = saved.transportType.lowercased() == "tcp"
            var net: UInt16?
            var nd: UInt8?
            if !isTCP, let parsed = try? AddressParser.parseAddress(saved.host) {
                net = parsed.network
                nd = parsed.node
            }
            if let matched = snapshot.nodes.first(where: {
                $0.title.caseInsensitiveCompare(saved.name) == .orderedSame
                    || (net != nil && $0.appleTalkNetwork == net && $0.appleTalkNode == nd)
                    || (isTCP && $0.tcpHost?.caseInsensitiveCompare(saved.host) == .orderedSame)
            }) {
                openNetworkMapInspector(for: matched)
                return
            }
            let fabric: NetworkMapFabric = isTCP ? .tcpIP : NetworkMapSnapshot.fabric(forInterface: saved.interface ?? selectedInterfaceName)
            let node = NetworkMapNode(
                id: "chooser:saved:\(saved.key)",
                kind: .localDevice,
                fabric: fabric,
                icon: .fileServer,
                title: saved.name,
                subtitle: saved.host,
                appleTalkAddress: (net != nil && nd != nil) ? "\(net!).\(nd!)" : nil,
                appleTalkNetwork: net,
                appleTalkNode: nd,
                interfaceName: isTCP ? nil : (saved.interface ?? selectedInterfaceName),
                tcpHost: isTCP ? saved.host : nil,
                tcpPort: isTCP ? saved.port : nil,
                services: [.afp]
            )
            openNetworkMapInspector(for: node, standalone: true)

        case .sectionHeader:
            break
        }
    }

    /// Opens Remote Computer Get Info for a specific AppleTalk printer in the Chooser.
    func openGetInfoForChooserPrinter(_ printer: DiscoveredServer) {
        let snapshot = buildNetworkMapSnapshot()
        if let matched = snapshot.nodes.first(where: {
            $0.printerID == printer.id
                || ($0.appleTalkNetwork == printer.network && $0.appleTalkNode == printer.node)
        }) {
            openNetworkMapInspector(for: matched)
            return
        }
        let isIW = printer.type.caseInsensitiveCompare("ImageWriter") == .orderedSame
            || printer.type.caseInsensitiveCompare("LQ") == .orderedSame
        let node = NetworkMapNode(
            id: "chooser:printer:\(printer.id)",
            kind: .localDevice,
            fabric: NetworkMapSnapshot.fabric(forInterface: printer.interface),
            icon: isIW ? .imageWriter : .printer,
            title: printer.displayName,
            subtitle: "\(printer.network).\(printer.node)",
            zone: printer.zone,
            appleTalkAddress: "\(printer.network).\(printer.node)",
            appleTalkNetwork: printer.network,
            appleTalkNode: printer.node,
            interfaceName: printer.interface.isEmpty ? selectedInterfaceName : printer.interface,
            services: [.pap],
            printerID: printer.id
        )
        openNetworkMapInspector(for: node, standalone: true)
    }

    /// Opens Remote Computer Get Info for a specific Remote Control host in the Chooser.
    func openGetInfoForChooserRemoteControlHost(_ host: RemoteControlHost) {
        let snapshot = buildNetworkMapSnapshot()
        let net = host.anaEndpoint?.network ?? host.timbuktuEndpoint?.network ?? host.programLinkingEndpoint?.network
        let nd = host.anaEndpoint?.node ?? host.timbuktuEndpoint?.node ?? host.programLinkingEndpoint?.node
        if let matched = snapshot.nodes.first(where: {
            $0.remoteControlHostID == host.id
                || (net != nil && nd != nil && $0.appleTalkNetwork == net && $0.appleTalkNode == nd)
                || $0.title.caseInsensitiveCompare(host.name) == .orderedSame
        }) {
            openNetworkMapInspector(for: matched)
            return
        }
        var services: [NetworkMapServiceCapability] = []
        if host.anaEndpoint != nil { services.append(.ana) }
        if host.timbuktuEndpoint != nil { services.append(.timbuktu) }
        if host.programLinkingEndpoint != nil { services.append(.ppc) }
        let ip = host.anaEndpoint?.ipAddress ?? host.timbuktuEndpoint?.ipAddress ?? host.programLinkingEndpoint?.ipAddress
        let port = host.anaEndpoint?.port ?? host.timbuktuEndpoint?.port ?? host.programLinkingEndpoint?.port
        let iface = host.primaryInterface
        let fabric: NetworkMapFabric = host.isIPOnly ? .tcpIP : NetworkMapSnapshot.fabric(forInterface: iface)
        let node = NetworkMapNode(
            id: "chooser:rc:\(host.id)",
            kind: .localDevice,
            fabric: fabric,
            icon: .remoteControl,
            title: host.name,
            subtitle: host.addressDisplayString,
            zone: host.zone,
            appleTalkAddress: (net != nil && nd != nil) ? "\(net!).\(nd!)" : nil,
            appleTalkNetwork: net,
            appleTalkNode: nd,
            interfaceName: host.isIPOnly ? nil : (iface.isEmpty ? selectedInterfaceName : iface),
            tcpHost: ip,
            tcpPort: port,
            osVersion: host.anaEndpoint?.osVersion,
            services: services,
            remoteControlHostID: host.id
        )
        openNetworkMapInspector(for: node, standalone: true)
    }
}
