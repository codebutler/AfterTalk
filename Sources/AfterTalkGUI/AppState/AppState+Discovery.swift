// AppState+Discovery.swift
// AfterTalkGUI
//
// Network interface refresh, LToUDP/TashTalk/AURP config, and NBP/Bonjour/SLP discovery lifecycle.

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives
import PAPProtocol
import Shared

extension AppState {
    // MARK: - Interfaces & Discovery

    func refreshSerialDevices() {
        links.refreshSerialDevices()
        if !addressDraft.useCustomTashTalkPath && addressDraft.tashTalkDevice.isEmpty,
           let first = links.serialDevices.first {
            addressDraft.tashTalkDevice = first.path
        }
    }

    func refreshInterfaces() {
        refreshSerialDevices()
        links.refreshInterfaces()
        let found = links.interfaces
        let defaultInterface = links.defaultInterface
        if addressDraft.interface.isEmpty || !found.contains(addressDraft.interface) {
            addressDraft.interface = links.defaultInterface
        }

        // Replace a service's interface only when it is unset or gone.
        func update(_ interface: inout String, valid: [String], fallback: String) {
            if interface.isEmpty || !valid.contains(interface) { interface = fallback }
        }
        if !fileSharingService.isTCPOnly {
            update(&fileSharingService.selectedInterface, valid: found, fallback: defaultInterface)
        }
        update(&resolverService.selectedInterface, valid: found, fallback: defaultInterface)
        let shareable = printSharingInterfaces
        let shareableDefault = defaultInterface.isEmpty ? (shareable.first ?? "") : defaultInterface
        update(&printSharingService.selectedInterface, valid: shareable, fallback: shareableDefault)
        update(&macIPGatewayService.selectedInterface, valid: shareable, fallback: shareableDefault)
        update(&timeServerService.selectedInterface, valid: shareable, fallback: shareableDefault)
        update(&chatRoomService.selectedInterface, valid: shareable, fallback: shareableDefault)
    }

    /// The configured AURP peers as interface names.
    private var aurpInterfaces: [String] {
        aurpPeers.compactMap(AURPConstants.parseSpec).map {
            AURPConstants.interfaceString(peerHost: $0.peerHost, peerPort: $0.peerPort, localPort: $0.localPort)
        }
    }

    /// Interfaces available for Virtual LaserWriter (PAP) sharing:
    /// active Ethernet interfaces, LocalTalk over UDP (LToUDP), TashTalk, and configured AURP peers.
    var printSharingInterfaces: [String] {
        links.interfaces.filter { !$0.isEmpty && $0 != "(none)" }
            + (mountLabels.supportsLToUDP ? [LToUDPConstants.interfaceString()] : [])
            + (links.tashTalkInterface.map { [$0] } ?? [])
            + aurpInterfaces
    }

    var printSharingInterfaceItems: [NetworkInterfaceItem] {
        NetworkInterfaceDisplay.items(for: printSharingInterfaces)
    }

    /// Interfaces scanned by Chooser discovery for the current browse scope.
    var browseInterfaces: [String] {
        links.browsedEthernetInterfaces
            + (links.enableLToUDP && mountLabels.supportsLToUDP ? [LToUDPConstants.interfaceString()] : [])
            + (links.tashTalkInterface.map { [$0] } ?? [])
            + (routerService.isRunning ? [] : aurpInterfaces)
    }

    /// What the Chooser searches for AppleTalk servers: ``browseInterfaces``, and the links to peers while
    /// Peer Sharing runs.
    private var chooserInterfaces: [String] {
        #if os(WASI)
        browseInterfaces // The browser's own node passes lookups on to the peers.
        #else
        browseInterfaces + (PeerAppleTalkNode.host == nil ? [] : [PeerAppleTalkNode.interface])
        #endif
    }

    /// Peer Sharing started or stopped, or a peer connected or left.
    func reachablePeersDidChange() {
        #if !os(WASI)
        let browsesPeers = discovery.nbp.isBrowsing(PeerAppleTalkNode.interface)
        if browsesPeers, PeerAppleTalkNode.host != nil {
            discovery.nbp.lookUpPeersAgain()
        } else if browsesPeers || PeerAppleTalkNode.host != nil, discovery.nbp.isBrowsing || isChooserBodyVisible {
            restartDiscovery()
        }
        #endif
    }

    /// Build a `ServerSelection` for a Chooser NBP entity (EtherTalk, LToUDP, TashTalk, or AURP).
    func serverSelection(for server: DiscoveredServer) -> ServerSelection? {
        let addr = AppleTalkAddress(network: server.network, node: server.node, socket: server.socket)
        if TashTalkConstants.isTashTalkInterface(server.interface),
           let devPath = TashTalkConstants.parseSpec(server.interface) {
            return ServerSelection(
                name: server.displayName,
                transport: .tashTalk(device: devPath, address: addr)
            )
        }
        if server.interface.lowercased().hasPrefix(LToUDPConstants.interfacePrefix) {
            let parsed = LToUDPConstants.parseSpec(server.interface)
            return ServerSelection(
                name: server.displayName,
                transport: .ltoUDP(
                    group: parsed?.group ?? LToUDPConstants.defaultMulticastGroup,
                    port: parsed?.port ?? LToUDPConstants.defaultPort,
                    address: addr
                )
            )
        }
        if server.interface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(server.interface) {
            return ServerSelection(
                name: server.displayName,
                transport: .aurp(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort,
                    address: addr
                )
            )
        }
        let iface = server.interface.isEmpty ? links.defaultInterface : server.interface
        guard !iface.isEmpty else { return nil }
        return ServerSelection(
            name: server.displayName,
            transport: .etherTalk(interface: iface, address: addr)
        )
    }

    /// Restart discovery after its settings changed, if the user can see the results.
    func restartDiscoveryIfVisible() {
        if isChooserBodyVisible { restartDiscovery() }
    }

    func selectAppleTalkZone(_ zone: String) {
        chooserServers.clearSelection()
        chooserPrinters.clearSelection()
        discovery.nbp.setSelectedZone(zone)
        discoveryDidUpdate()
        if selectedChooserService == .remoteControl && !anaService.isDemoMode && !ppcService.isDemoMode {
            refreshRemoteControlHosts()
        }
    }

    func restartDiscovery() {
        guard !isInteractiveMockMode else { return }
        discovery.stopAppleTalk()
        startDiscovery()
        if isChooserBodyVisible && selectedChooserService == .remoteControl && !anaService.isDemoMode && !ppcService.isDemoMode {
            refreshRemoteControlHosts()
        }
    }

    func autoStartDiscoveryIfNeeded() {
        guard !isInteractiveMockMode else { return }
        guard !hasAutoStartedDiscovery else { return }
        hasAutoStartedDiscovery = true
        startBonjourDiscovery()
        guard !discovery.nbp.isBrowsing else { return }
        guard !chooserInterfaces.isEmpty else { return }
        startDiscovery()
    }

    func startBonjourDiscovery() {
        guard !isInteractiveMockMode else { return }
        discovery.startIP()
    }

    func startDiscovery() {
        guard !isInteractiveMockMode else { return }
        discovery.startAppleTalk(
            interfaces: chooserInterfaces,
            accessMode: links.accessMode,
            helperWorking: fskitService.helperStatus.isWorking
        )
    }

    func discoveryDidUpdate() {
        chooserPrinters.printers = discovery.nbp.laserWriters
        chooserServers.reconcileSelection()
        chooserPrinters.reconcileSelection()
    }

    /// Stop NBP browsing only when connecting to `selection` needs a link the browser holds exclusively.
    ///
    /// Browsing and AFP sessions coexist on EtherTalk, LToUDP, and TCP, so the Chooser and Network
    /// Map stay live while the user logs in. A native TashTalk serial port (`TIOCEXCL`) and the AURP
    /// UDP port (RFC 1504, port 387, bound without `SO_REUSEPORT`) admit only one owner.
    func pauseDiscoveryIfLinkIsExclusive(for selection: ServerSelection) {
        switch selection.transport {
        case .tcp, .etherTalk, .ltoUDP:
            break
        case .tashTalk:
            // The browser build logs in through the same WebSerial bridge the browse worker keeps
            // open, so stopping there would close the link instead of freeing it.
            #if !os(WASI)
            discovery.stopAppleTalk()
            #endif
        case .aurp:
            discovery.stopAppleTalk()
        }
    }
}
