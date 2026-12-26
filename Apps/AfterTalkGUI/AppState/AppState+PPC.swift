// AppState+PPC.swift
// AfterTalkGUI
//
// Program Linking / PPC Toolbox window opener and AppState integration.

import Foundation
import AfterTalkClient
import AppleTalkCore
import PPCToolbox
import SwiftImGui

extension AppState {
    /// Open (or bring to front) the Classic Mac OS 9 Program Linking / Remote Control window.
    func openProgramLinkingWindow() {
        if availableInterfaces.isEmpty {
            refreshInterfaces()
        }
        showProgramLinking = true
        SetWindowFocus.now(AfterTalkWindowID.programLinking)
    }

    /// Open the Program Linking window pre-selected on a specific Chooser Remote Control host
    /// and immediately trigger `IPCListPorts` to populate its running linkable applications.
    func openProgramLinkingWindow(for endpoint: RemoteControlProgramLinkingEndpoint) {
        if availableInterfaces.isEmpty {
            refreshInterfaces()
        }

        if endpoint.isEPPCTCP {
            ppcService.transportMode = PPCTransportMode.eppcTCP.rawValue
            ppcService.eppcHost = endpoint.ipAddress ?? endpoint.name
            ppcService.eppcPort = "\(endpoint.port ?? PPCConstants.defaultEPPCPort)"
        } else {
            ppcService.transportMode = PPCTransportMode.appleTalk.rawValue
            if !endpoint.zone.isEmpty {
                ppcService.zone = endpoint.zone
            }
            if let idx = ppcService.hosts.firstIndex(where: { $0.id == endpoint.id }) {
                ppcService.selectedHostIndex = Int32(idx)
            } else if let net = endpoint.network, let node = endpoint.node, let sock = endpoint.socket {
                let entry = PPCHostEntry(
                    host: PPCHost(
                        name: endpoint.name,
                        zone: endpoint.zone.isEmpty ? "*" : endpoint.zone,
                        address: AppleTalkAddress(network: net, node: node, socket: sock)
                    ),
                    interface: endpoint.interface
                )
                ppcService.hosts.append(entry)
                ppcService.selectedHostIndex = Int32(ppcService.hosts.count - 1)
            }
        }

        showProgramLinking = true
        SetWindowFocus.now(AfterTalkWindowID.programLinking)

        if !ppcService.isDemoMode {
            ppcService.listPorts { [weak self] iface in
                self?.shouldUseHelper(forInterface: iface) ?? false
            }
        }
    }

    /// AppleTalk interface(s) currently selected in Settings -> Network for Program Linking.
    ///
    /// Uses `browseInterfaces` (respecting `browseScope` `.automatic` / `.interfaces(...)`
    /// plus enabled LToUDP, TashTalk, and AURP transports). Falls back to
    /// `[selectedInterfaceName]` only when `browseInterfaces` is empty (and the user has
    /// not explicitly disabled all interfaces) and `selectedInterfaceName` is non-empty.
    var programLinkingInterfaces: [String] {
        let configured = browseInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        if !configured.isEmpty {
            return configured
        }
        if case .interfaces(let selected) = browseScope, selected.isEmpty {
            return []
        }
        if !selectedInterfaceName.isEmpty && selectedInterfaceName != "(none)" {
            return [selectedInterfaceName]
        }
        return []
    }

    /// Settings-configured Program Linking interface targets paired with per-interface Helper routing.
    var programLinkingInterfaceTargets: [PPCInterfaceTarget] {
        programLinkingInterfaces.map { iface in
            PPCInterfaceTarget(interface: iface, useXPC: shouldUseHelper(forInterface: iface))
        }
    }
}
