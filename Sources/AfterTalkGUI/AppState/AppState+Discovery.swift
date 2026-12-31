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
        let found = PlatformBridge.availableSerialDevices()
        availableSerialDevices = found
        if !useCustomTashTalkPath && tashTalkDevicePath.isEmpty, let first = found.first {
            tashTalkDevicePath = first.path
        }
        if !addressDraftUseCustomTashTalkPath && addressDraftTashTalkDevice.isEmpty, let first = found.first {
            addressDraftTashTalkDevice = first.path
        }
    }

    func refreshInterfaces() {
        refreshSerialDevices()
        let found = PlatformBridge.activeEthernetInterfaces()
        availableInterfaces = found
        interfaceItems = NetworkInterfaceDisplay.items(for: found)

        if selectedInterfaceName.isEmpty || !found.contains(selectedInterfaceName) {
            if let def = PlatformBridge.defaultEthernetInterface(), found.contains(def) {
                selectedInterfaceName = def
            } else {
                selectedInterfaceName = found.first ?? ""
            }
        }
        if addressDraftInterface.isEmpty || !found.contains(addressDraftInterface) {
            addressDraftInterface = selectedInterfaceName
        }

        // Sync default BSD interface name onto services only when unset or no longer available
        if fileSharingService.selectedInterface.isEmpty || !found.contains(fileSharingService.selectedInterface) {
            fileSharingService.selectedInterface = selectedInterfaceName
        }
        let validPrintIfaces = printSharingInterfaces
        if printSharingService.selectedInterface.isEmpty || !validPrintIfaces.contains(printSharingService.selectedInterface) {
            printSharingService.selectedInterface = !selectedInterfaceName.isEmpty
                ? selectedInterfaceName
                : (validPrintIfaces.first ?? "")
        }
        if macIPGatewayService.selectedInterface.isEmpty || !validPrintIfaces.contains(macIPGatewayService.selectedInterface) {
            macIPGatewayService.selectedInterface = !selectedInterfaceName.isEmpty
                ? selectedInterfaceName
                : (validPrintIfaces.first ?? "")
        }
        if timeServerService.selectedInterface.isEmpty || !validPrintIfaces.contains(timeServerService.selectedInterface) {
            timeServerService.selectedInterface = !selectedInterfaceName.isEmpty
                ? selectedInterfaceName
                : (validPrintIfaces.first ?? "")
        }
        if resolverService.selectedInterface.isEmpty || !found.contains(resolverService.selectedInterface) {
            resolverService.selectedInterface = selectedInterfaceName
        }
    }

    /// Interfaces available for Virtual LaserWriter (PAP) sharing:
    /// active Ethernet interfaces, LocalTalk over UDP (LToUDP), TashTalk, and configured AURP peers.
    var printSharingInterfaces: [String] {
        var list = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        if mountLabels.supportsLToUDP {
            list.append(LToUDPConstants.interfaceString())
        }
        let trimmedSerial = tashTalkDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if enableTashTalk && !trimmedSerial.isEmpty {
            list.append(TashTalkConstants.interfaceString(device: trimmedSerial))
        }
        for peer in aurpPeers {
            if let parsed = AURPConstants.parseSpec(peer) {
                list.append(AURPConstants.interfaceString(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                ))
            }
        }
        return list
    }

    var printSharingInterfaceItems: [NetworkInterfaceItem] {
        NetworkInterfaceDisplay.items(for: printSharingInterfaces)
    }

    /// Interfaces scanned by Chooser discovery for the current `browseScope`.
    var browseInterfaces: [String] {
        let valid = availableInterfaces.filter { !$0.isEmpty }
        var targets: [String]
        switch browseScope {
        case .automatic:
            targets = valid
        case .interfaces(let selected):
            targets = valid.filter { selected.contains($0) }
        }
        if enableLToUDP && mountLabels.supportsLToUDP {
            targets.append(LToUDPConstants.interfaceString())
        }
        let trimmedSerial = tashTalkDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if enableTashTalk && !trimmedSerial.isEmpty {
            targets.append(TashTalkConstants.interfaceString(device: trimmedSerial))
        }
        if !routerService.isRunning {
            for peer in aurpPeers {
                if let parsed = AURPConstants.parseSpec(peer) {
                    targets.append(AURPConstants.interfaceString(
                        peerHost: parsed.peerHost,
                        peerPort: parsed.peerPort,
                        localPort: parsed.localPort
                    ))
                }
            }
        }
        return targets
    }

    func setEnableLToUDP(_ enabled: Bool) {
        guard enableLToUDP != enabled else { return }
        enableLToUDP = enabled
        persistAppleTalkPreferences()
        if appleTalkBrowsingMode == 1 && isChooserBodyVisible {
            restartDiscovery()
        }
    }

    func setEnableTashTalk(_ enabled: Bool) {
        guard enableTashTalk != enabled else { return }
        enableTashTalk = enabled
        if enabled && tashTalkDevicePath.isEmpty {
            refreshSerialDevices()
        }
        persistAppleTalkPreferences()
        if appleTalkBrowsingMode == 1 && isChooserBodyVisible {
            restartDiscovery()
        }
    }

    func setTashTalkDevicePath(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tashTalkDevicePath != trimmed else { return }
        tashTalkDevicePath = trimmed
        persistAppleTalkPreferences()
        if enableTashTalk && appleTalkBrowsingMode == 1 && isChooserBodyVisible {
            restartDiscovery()
        }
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
        let iface = server.interface.isEmpty ? selectedInterfaceName : server.interface
        guard !iface.isEmpty else { return nil }
        return ServerSelection(
            name: server.displayName,
            transport: .etherTalk(interface: iface, address: addr)
        )
    }

    func setBrowseScope(_ scope: AppleTalkBrowseScope, persist: Bool = true) {
        guard browseScope != scope else { return }
        browseScope = scope
        if case .interfaces(let set) = scope, let first = availableInterfaces.first(where: { set.contains($0) }) ?? set.sorted().first {
            selectedInterfaceName = first
        }
        if persist {
            persistAppleTalkPreferences()
        }
        selectedChooserRowID = nil
        selectedChooserIndex = -1
        if appleTalkBrowsingMode == 1 && isChooserBodyVisible {
            restartDiscovery()
        }
    }

    func setAutomaticBrowseScope(_ automatic: Bool) {
        if automatic {
            setBrowseScope(.automatic)
        } else {
            let valid = Set(availableInterfaces.filter { !$0.isEmpty })
            setBrowseScope(.interfaces(valid))
        }
    }

    func setInterfaceEnabled(_ bsdName: String, enabled: Bool) {
        var current: Set<String>
        switch browseScope {
        case .automatic:
            current = Set(availableInterfaces.filter { !$0.isEmpty })
        case .interfaces(let existing):
            current = existing
        }
        if enabled {
            current.insert(bsdName)
        } else {
            current.remove(bsdName)
        }
        setBrowseScope(.interfaces(current))
    }

    func setSelectedInterface(_ bsdName: String) {
        setBrowseScope(.interface(bsdName))
    }

    func setAppleTalkBrowsingActive(_ active: Bool) {
        let newMode: Int32 = active ? 1 : 0
        guard appleTalkBrowsingMode != newMode else { return }
        appleTalkBrowsingMode = newMode
        persistAppleTalkPreferences()
        if active {
            startDiscovery()
        } else {
            stopAppleTalkDiscovery()
            nbpBrowser.clearResults()
            discoveredServers = []
            discoveredPrinters = []
            discoveryError = ""
            reconcileChooserSelection()
            reconcilePrinterSelection()
        }
        if isChooserBodyVisible && selectedChooserService == .remoteControl && !anaService.isDemoMode && !ppcService.isDemoMode {
            refreshRemoteControlHosts()
        }
    }

    func selectAppleTalkZone(_ zone: String) {
        selectedChooserRowID = nil
        selectedChooserIndex = -1
        selectedPrinterID = nil
        selectedPrinterIndex = -1
        selectedPrinterStatus = ""
        nbpBrowser.setSelectedZone(zone)
        discoveredServers = nbpBrowser.afpServers
        discoveredPrinters = nbpBrowser.laserWriters
        reconcileChooserSelection()
        reconcilePrinterSelection()
        if selectedChooserService == .remoteControl && !anaService.isDemoMode && !ppcService.isDemoMode {
            refreshRemoteControlHosts()
        }
    }

    func setNetworkAccessMode(_ mode: Int32) {
        guard networkAccessMode != mode else { return }
        networkAccessMode = mode
        persistAppleTalkPreferences()
        if appleTalkBrowsingMode == 1 && isChooserBodyVisible {
            restartDiscovery()
        }
    }

    func restartDiscovery() {
        guard !isInteractiveMockMode else { return }
        stopAppleTalkDiscovery()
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
        guard appleTalkBrowsingMode == 1, !isDiscovering else { return }
        guard !browseInterfaces.isEmpty else { return }
        startDiscovery()
    }

    func startBonjourDiscovery() {
        guard !isInteractiveMockMode else { return }
        bonjourBrowser.start()
        isBonjourDiscovering = bonjourBrowser.isBrowsing
        slpBrowser.start()
        isSLPDiscovering = slpBrowser.isBrowsing
    }

    func stopBonjourDiscovery() {
        bonjourBrowser.stop()
        isBonjourDiscovering = false
        slpBrowser.stop()
        isSLPDiscovering = false
    }

    func startDiscovery() {
        guard !isInteractiveMockMode else { return }
        guard appleTalkBrowsingMode == 1 else { return }
        let targets = browseInterfaces
        guard !targets.isEmpty else {
            discoveryError = "No Ethernet connection is available."
            nbpBrowser.clearResults()
            return
        }

        discoveryError = ""
        let mode = NetworkAccessMode(rawValue: networkAccessMode) ?? .automatic
        let helperWorking = fskitService.helperStatus.isWorking
        nbpBrowser.start(
            interfaces: targets,
            accessMode: mode,
            helperWorking: helperWorking
        )
        isDiscovering = nbpBrowser.isBrowsing
    }

    func stopAppleTalkDiscovery() {
        discoveryGeneration &+= 1
        discoveryTask?.cancel()
        discoveryTask = nil
        nbpBrowser.stop()
        isDiscovering = false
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
            stopAppleTalkDiscovery()
            #endif
        case .aurp:
            stopAppleTalkDiscovery()
        }
    }

    func stopDiscovery() {
        stopAppleTalkDiscovery()
        stopBonjourDiscovery()
    }

}
