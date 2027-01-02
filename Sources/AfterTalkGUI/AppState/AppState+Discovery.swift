// AppState+Discovery.swift
// AfterTalkGUI
//
// Network interface refresh, LToUDP/TashTalk/AURP config, and NBP/Bonjour/SLP discovery lifecycle.

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import AppleTalkRouter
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
        updateChosenInterfaces()
    }

    /// The Ethernet interfaces are others than before, whoever noticed it first.
    func interfacesDidChange() {
        guard !isInteractiveMockMode else { return }
        #if os(macOS)
        NetworkInterfaceDisplay.invalidateCache()
        #endif
        updateChosenInterfaces()
        if hasAutoStartedDiscovery || discovery.nbp.isBrowsing { restartDiscoveryIfVisible() }
        refreshServiceNetworks()
    }

    private func updateChosenInterfaces() {
        let found = links.interfaces
        let defaultInterface = links.defaultInterface
        if addressDraft.interface.isEmpty || !found.contains(addressDraft.interface) {
            addressDraft.interface = links.defaultInterface
        }

        // Replace a service's interface only when it is unset or gone.
        func update(_ interface: inout String, valid: [String], fallback: String) {
            if interface.isEmpty || !valid.contains(interface) { interface = fallback }
        }
        update(&resolverService.selectedInterface, valid: found, fallback: defaultInterface)
    }

    /// The configured AURP peers as interface names.
    var aurpInterfaces: [String] {
        aurpPeers
    }

    /// Interfaces scanned by Chooser discovery for the current browse scope.
    var browseInterfaces: [String] {
        links.browsedEthernetInterfaces
            + (links.enableLToUDP && mountLabels.supportsLToUDP ? [LToUDPConstants.interfaceString()] : [])
            + (links.tashTalkInterface.map { [$0] } ?? [])
            + (routerService.usesTunnels ? [] : aurpInterfaces)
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

    /// Build a `ServerSelection` for a server found in the Chooser.
    func serverSelection(for server: DiscoveredServer) -> ServerSelection? {
        serverSelection(
            name: server.displayName,
            interface: server.interface,
            address: AppleTalkAddress(network: server.network, node: server.node, socket: server.socket),
            zone: server.zone
        )
    }

    /// Build a `ServerSelection` for a server found on `interface`: Ethernet, LToUDP, TashTalk or an AURP tunnel.
    func serverSelection(
        name: String, interface: String, address: AppleTalkAddress, zone: String? = nil
    ) -> ServerSelection? {
        let lower = interface.lowercased()
        let transport: ServerSelection.Transport
        if TashTalkConstants.isTashTalkInterface(interface), let device = TashTalkConstants.parseSpec(interface) {
            transport = .tashTalk(device: device, address: address)
        } else if lower.hasPrefix(LToUDPConstants.interfacePrefix) {
            let link = LToUDPConstants.parseSpec(interface)
            transport = .ltoUDP(
                group: link?.group ?? LToUDPConstants.defaultMulticastGroup,
                port: link?.port ?? LToUDPConstants.defaultPort,
                address: address
            )
        } else if lower.hasPrefix(AURPConstants.interfacePrefix), let tunnel = AURPConstants.parseSpec(interface) {
            transport = .aurp(
                peerHost: tunnel.peerHost,
                peerPort: tunnel.peerPort,
                localPort: tunnel.localPort,
                address: address
            )
        } else {
            let ethernet = interface.isEmpty ? links.defaultInterface : interface
            guard !ethernet.isEmpty else { return nil }
            transport = .etherTalk(interface: ethernet, address: address)
        }
        return ServerSelection(name: name, transport: transport, zone: zone)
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
        updatePausedTunnels()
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

    /// The router has started or stopped: it takes the AURP tunnels, or leaves them to the search for servers.
    func tunnelsDidChangeHands() {
        updatePausedTunnels()
        guard !routerService.usesTunnels, !isQuitting else { return }
        discovery.nbp.forgetOtherZones()
        // A search that began while the router ran doesn't know the tunnels.
        if discovery.nbp.isBrowsing, !aurpInterfaces.allSatisfy(discovery.nbp.isBrowsing(_:)) { startDiscovery() }
    }

    /// The zones behind other routers and tunnels, and the keys of those that are open on the Network Map.
    /// Nil while it is not shown.
    var zonesToSearchForNetworkMap: (names: [String], open: Set<String>)? {
        guard isNetworkMapVisible, routerService.isRunning else { return nil }
        var seen = Set<String>()
        let names = routerService.snapshot.routes.filter { $0.hops > 0 }.flatMap(\.zones)
            .filter { !$0.isEmpty && $0 != "*" && seen.insert(NetworkMapSnapshot.zoneKey($0)).inserted }
        // "zone:<node above>:<zone>"
        let open = networkMapState.openNodes.filter { $0.value && $0.key.hasPrefix("zone:") }.keys
        return (names, Set(names.map(NetworkMapSnapshot.zoneKey).filter { name in open.contains { $0.hasSuffix(":\(name)") } }))
    }

    /// Leaves the AURP tunnel that AppleTalk Tools is set to, while its window is open, to the tools.
    func followToolsTunnel() {
        var tunnel: AURPTunnelID?
        // The field takes "host" and "host:port".
        if showAppleTalkTools, resolverService.activeTransportMode == .aurp,
           let peer = AURPConstants.parseSpec(resolverService.aurpPeerHost) {
            tunnel = AURPTunnelID(
                host: peer.peerHost.lowercased(),
                localPort: UInt16(resolverService.aurpLocalPort) ?? AURPConstants.defaultPort
            )
        }
        guard tunnel != toolsTunnel else { return }
        toolsTunnel = tunnel
        updatePausedTunnels()
    }

    /// Leaves an AURP tunnel to the connection that uses it, and searches it again afterwards.
    ///
    /// All other networks can be searched during a login. A tunnel has one session with its peer
    /// (RFC 1504, section 3.3), so the packets of a second one would never arrive. For the same reason
    /// all tunnels are left to the router while it starts and runs.
    func updatePausedTunnels() {
        if routerService.usesTunnels {
            discovery.nbp.pause(Set(aurpInterfaces))
            return
        }
        let transports = [pendingLogin?.transport].compactMap { $0 }
            + clientContexts.values.map(\.selection.transport)
            + fskitService.mountedTransports
        var used: [(host: String, localPort: UInt16)] = transports.compactMap {
            if case .aurp(let host, _, let localPort, _) = $0 { (host.lowercased(), localPort) } else { nil }
        }
        if let toolsTunnel { used.append((toolsTunnel.host, toolsTunnel.localPort)) }
        discovery.nbp.pause(Set(aurpInterfaces.filter { interface in
            guard let tunnel = AURPConstants.parseSpec(interface) else { return false }
            return used.contains { $0 == (tunnel.peerHost.lowercased(), tunnel.localPort) }
        }))
    }
}
