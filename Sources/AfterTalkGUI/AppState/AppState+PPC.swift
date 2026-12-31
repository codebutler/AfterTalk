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
        if links.interfaces.isEmpty {
            refreshInterfaces()
        }
        showProgramLinking = true
        SetWindowFocus.now(AfterTalkWindowID.programLinking)
    }

    /// Open (or bring to front) the Classic Mac OS 9 Platinum Script Editor window.
    func openScriptEditorWindow() {
        if links.interfaces.isEmpty {
            refreshInterfaces()
        }
        // Sync any live fetched 'aete' dictionaries from Program Linking into the highlighter.
        if !ppcService.dictionaries.isEmpty {
            scriptEditorService.activeDictionaries = ppcService.dictionaries
            scriptEditorService.refreshFormattedResult()
        }
        showScriptEditor = true
        SetWindowFocus.now(AfterTalkWindowID.scriptEditor)
    }

    /// Open the Script Editor pre-targeted to the currently selected Program Linking host & app.
    func openScriptEditorFromProgramLinking() {
        if !ppcService.dictionaries.isEmpty {
            scriptEditorService.activeDictionaries = ppcService.dictionaries
            scriptEditorService.refreshFormattedResult()
        }
        let choices = scriptEditorService.targetChoices(from: ppcService)
        if ppcService.activeTransportMode == .eppcTCP {
            let trimmed = ppcService.eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let portVal = UInt16(ppcService.eppcPort) ?? PPCConstants.defaultEPPCPort
            if let idx = choices.firstIndex(where: {
                if case .eppcHost(let h, let p) = $0.kind { return h == trimmed && p == portVal }
                return false
            }) {
                scriptEditorService.selectedTargetIndex = Int32(idx)
            }
        } else if let selected = ppcService.selectedHost,
                  let idx = choices.firstIndex(where: {
                      if case .appleTalkHost(let h) = $0.kind { return h.id == selected.id }
                      return false
                  }) {
            scriptEditorService.selectedTargetIndex = Int32(idx)
        }
        showScriptEditor = true
        SetWindowFocus.now(AfterTalkWindowID.scriptEditor)
    }

    /// Open Program Linking switched directly to the live Scripting Dictionary (`GetAETE`) tab
    /// from the Script Editor's `Open Dictionary...` toolbar button.
    func openDictionaryFromScriptEditor() {
        ppcService.selectedTabIndex = 1
        openProgramLinkingWindow()
        if ppcService.dictionaries.isEmpty && ppcService.selectedPort != nil && !ppcService.isDemoMode {
            ppcService.fetchDictionary { [weak self] iface in
                self?.shouldUseHelper(forInterface: iface) ?? false
            }
        }
    }

    /// Open the Program Linking window pre-selected on a specific Chooser Remote Control host
    /// and immediately trigger `IPCListPorts` to populate its running linkable applications.
    func openProgramLinkingWindow(for endpoint: RemoteControlProgramLinkingEndpoint) {
        if links.interfaces.isEmpty {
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
    /// Uses `browseInterfaces` (respecting `links.browseScope` `.automatic` / `.interfaces(...)`
    /// plus enabled LToUDP, TashTalk, and AURP transports). Falls back to
    /// `[links.defaultInterface]` only when `browseInterfaces` is empty (and the user has
    /// not explicitly disabled all interfaces) and `links.defaultInterface` is non-empty.
    var programLinkingInterfaces: [String] {
        let configured = browseInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        if !configured.isEmpty {
            return configured
        }
        if case .interfaces(let selected) = links.browseScope, selected.isEmpty {
            return []
        }
        if !links.defaultInterface.isEmpty && links.defaultInterface != "(none)" {
            return [links.defaultInterface]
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
