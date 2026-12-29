// AppState+ANA.swift
// AfterTalkGUI
//
// Unified Chooser Remote Control (ANA/ARD + Program Linking) host merging, selection,
// navigation, and multi-interface discovery helpers on AppState.

import Foundation
import AfterTalkClient
import AppleNetworkAssistant
import SwiftImGui
import AppleTalkCore

extension AppState {
    /// Unified, deduplicated list of Remote Control hosts combining discovered/IP-added
    /// Apple Network Assistant / ARD machines and Program Linking (`PPCToolBox` / `eppc://`) hosts.
    var remoteControlHosts: [RemoteControlHost] {
        let anaEndpoints: [RemoteControlANAEndpoint] = anaService.machines.map { machine in
            let ep = machine.endpoint
            let network: UInt16?
            let node: UInt8?
            let socket: UInt8?
            let ipAddress: String?
            let port: UInt16?
            let isUDP: Bool

            switch ep.transportAddress {
            case .appleTalk(let addr):
                network = addr.network
                node = addr.node
                socket = addr.socket
                let invIP = machine.inventory?.ipAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                ipAddress = (invIP?.isEmpty == false) ? invIP : nil
                port = nil
                isUDP = false
            case .udp(let host, let udpPort):
                network = nil
                node = nil
                socket = nil
                ipAddress = host
                port = udpPort
                isUDP = true
            }

            let productLabel = RemoteControlHost.shortANAProductLabel(
                fromVersion: machine.inventory?.networkAssistantVersion,
                isUDP: isUDP
            )
            return RemoteControlANAEndpoint(
                id: machine.id,
                name: ep.name,
                zone: ep.zone,
                network: network,
                node: node,
                socket: socket,
                ipAddress: ipAddress,
                port: port,
                interface: ep.interface,
                addressString: ep.addressString,
                isUDP: isUDP,
                productLabel: productLabel,
                statusText: machine.statusText,
                isScreenLocked: machine.isScreenLocked,
                osVersion: machine.inventory?.osVersion,
                osAndModelSummary: machine.osAndModelSummary
            )
        }

        let ppcAppleTalkEndpoints: [RemoteControlProgramLinkingEndpoint] = ppcService.hosts.map { entry in
            RemoteControlProgramLinkingEndpoint(
                id: entry.id,
                name: entry.name,
                zone: entry.zone,
                network: entry.address.network,
                node: entry.address.node,
                socket: entry.address.socket,
                interface: entry.interface,
                addressString: entry.addressString,
                isEPPCTCP: false
            )
        }

        let tbEndpoints: [RemoteControlTimbuktuEndpoint] = timbuktuService.hosts.map {
            $0.asRemoteControlEndpoint()
        }

        return RemoteControlHost.merged(
            ana: anaEndpoints,
            timbuktu: tbEndpoints,
            programLinking: ppcAppleTalkEndpoints + ppcService.manualEPPCHosts
        )
    }

    /// True while ANA/ARD, Timbuktu, or Program Linking discovery is actively scanning.
    var isDiscoveringRemoteControl: Bool {
        anaService.isDiscovering || timbuktuService.isDiscovering || ppcService.isScanningHosts
    }

    /// Currently selected unified Remote Control host in Chooser.
    var selectedRemoteControlHost: RemoteControlHost? {
        let hosts = remoteControlHosts
        if let id = selectedRemoteControlHostID,
           let match = hosts.first(where: { $0.id == id }) {
            return match
        }
        if let anaID = anaService.selectedMachineID,
           let match = hosts.first(where: { $0.anaEndpoint?.id == anaID }) {
            return match
        }
        return hosts.first
    }

    /// Update the selected Remote Control host and keep `anaService.selectedMachineID` in sync.
    func selectRemoteControlHost(_ host: RemoteControlHost?) {
        selectedRemoteControlHostID = host?.id
        anaService.selectedMachineID = host?.anaEndpoint?.id
    }

    /// Resolve the live `ANALabMachine` backing a unified Remote Control host, if it supports ANA/ARD.
    func anaMachine(for host: RemoteControlHost?) -> ANALabMachine? {
        guard let anaID = host?.anaEndpoint?.id else { return nil }
        return anaService.machines.first(where: { $0.id == anaID })
    }

    /// Resolve the live `TimbuktuHostEntry` backing a unified Remote Control host, if it supports Timbuktu.
    func timbuktuHost(for host: RemoteControlHost?) -> TimbuktuHostEntry? {
        guard let tbID = host?.timbuktuEndpoint?.id else { return nil }
        return timbuktuService.hosts.first(where: { $0.id == tbID })
    }

    /// Open (or focus) the Chooser switched directly to the Remote Control service
    /// and trigger multi-interface ANA/ARD + Timbuktu + Program Linking discovery if empty.
    func openRemoteControlWindow() {
        openChooserWindow()
        selectChooserService(.remoteControl)
        if remoteControlHosts.isEmpty && !isDiscoveringRemoteControl && !anaService.isDemoMode && !timbuktuService.isDemoMode && !ppcService.isDemoMode {
            refreshRemoteControlHosts()
        }
    }

    /// Backwards-compatible alias for MCP and legacy callers targeting Network Assistant.
    func openNetworkAssistantWindow() {
        openRemoteControlWindow()
    }

    /// Trigger multi-interface discovery for both ANA / ARD (`"MLS 2.0"` + UDP 3283) and
    /// Program Linking (`"PPCToolBox"`) across all Settings-selected interfaces.
    func refreshRemoteControlHosts() {
        guard !ScreenshotCapture.isInteractiveMockMode else { return }
        if availableInterfaces.isEmpty {
            refreshInterfaces()
        }
        let activeZone = (nbpBrowser.availableZones.count > 1) ? nbpBrowser.selectedZone : "*"
        let targets = browseInterfaces
        if !anaService.isDemoMode {
            anaService.discover(
                interfaces: targets,
                zone: activeZone,
                appleTalkActive: appleTalkBrowsingMode == 1,
                useHelperForInterface: { [weak self] iface in
                    self?.shouldUseHelper(forInterface: iface) ?? false
                }
            )
        }
        if appleTalkBrowsingMode == 1 && !timbuktuService.isDemoMode {
            timbuktuService.discover(
                interfaces: targets,
                zone: activeZone,
                appleTalkActive: appleTalkBrowsingMode == 1
            )
        }
        if appleTalkBrowsingMode == 1 && !ppcService.isDemoMode {
            ppcService.scanHostsForChooser(
                targets: programLinkingInterfaceTargets,
                zone: activeZone
            )
        }
    }

    /// Backwards-compatible alias for refreshing Remote Control hosts.
    func refreshNetworkAssistantClients() {
        refreshRemoteControlHosts()
    }

    /// Add a direct TCP/IP Timbuktu host (UDP 407 + dynamic TCP) from Chooser → Remote Control → Add IP...
    func addRemoteControlTimbuktuHost(host: String, port: UInt16) {
        let entry = timbuktuService.addManualIPHost(host: host, port: port)
        if let unified = remoteControlHosts.first(where: { $0.timbuktuEndpoint?.id == entry.id }) {
            selectRemoteControlHost(unified)
        }
    }

    /// Add a direct Mac OS 9 `eppc://` TCP host from Chooser → Remote Control → Add IP...
    /// and select its unified row.
    func addRemoteControlEPPCHost(host: String, port: UInt16) {
        let entry = ppcService.addManualEPPCHost(host: host, port: port)
        if let unified = remoteControlHosts.first(where: { $0.programLinkingEndpoint?.id == entry.id }) {
            selectRemoteControlHost(unified)
        }
    }
}
