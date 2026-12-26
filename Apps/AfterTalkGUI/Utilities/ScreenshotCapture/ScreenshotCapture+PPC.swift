// ScreenshotCapture+PPC.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture for the Program Linking / PPC Toolbox window
// (`AFTERTALK_PPC_CAPTURE=1`): captures both the Remote Actions tab and the live GetAETE
// Scripting Dictionary tab with realistic Classic Mac OS 9 data.

import Foundation
import SwiftImGui
import AppleTalkCore
import PPCToolbox

extension ScreenshotCapture {
    /// Capture Platinum visual QA screenshots of the Program Linking window
    /// (Remote Actions tab + GetAETE Scripting Dictionary tab).
    static func runPPCCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.discoveryError = ""
        appState.showToolbar = false
        appState.showChooser = false

        let ppc = appState.ppcService
        ppc.transportMode = PPCTransportMode.appleTalk.rawValue
        ppc.zone = "Studio"
        ppc.hosts = [
            PPCHostEntry(
                host: PPCHost(name: "Power Mac G4", zone: "Studio", address: AppleTalkAddress(network: 65280, node: 142, socket: 249)),
                interface: "en0"
            ),
            PPCHostEntry(
                host: PPCHost(name: "Quadra 800", zone: "Studio", address: AppleTalkAddress(network: 65280, node: 88, socket: 251)),
                interface: "en0"
            ),
            PPCHostEntry(
                host: PPCHost(name: "PowerBook G3", zone: "Studio", address: AppleTalkAddress(network: 65280, node: 203, socket: 248)),
                interface: "vmenet0"
            ),
        ]
        ppc.selectedHostIndex = 0

        ppc.ports = [
            PortInfoRec(authRequired: true, port: PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))),
            PortInfoRec(authRequired: false, port: PPCPortRec(name: "SimpleText", kind: .creatorAndType(creator: "ttxt", type: "ep01"))),
            PortInfoRec(authRequired: true, port: PPCPortRec(name: "Script Editor", kind: .creatorAndType(creator: "ToyS", type: "ep01"))),
            PortInfoRec(authRequired: false, port: PPCPortRec(name: "FileMaker Pro", kind: .creatorAndType(creator: "FMP3", type: "ep01"))),
        ]
        ppc.selectedPortIndex = 0
        ppc.authMode = 1
        ppc.username = "eric"
        ppc.password = "classic9"
        ppc.customEventClass = "core"
        ppc.customEventID = "getd"
        ppc.customDirectText = ""
        ppc.errorMessage = ""
        ppc.statusMessage = "Connected to Power Mac G4 (65280.142.249) · 4 linkable applications."
        ppc.eventLog = [
            PPCEventLogEntry(timestamp: "20:14:22", target: "Finder @ Power Mac G4", summary: "getd ('core'/'getd')", reply: "OK — \"Mac OS 9.2.2\""),
            PPCEventLogEntry(timestamp: "20:13:51", target: "Finder @ Power Mac G4", summary: "empty-trash ('fndr'/'empt')", reply: "OK ('aevt'/'ansr')"),
            PPCEventLogEntry(timestamp: "20:12:18", target: "SimpleText @ Power Mac G4", summary: "oapp ('aevt'/'oapp')", reply: "OK ('aevt'/'ansr')"),
        ]
        ppc.dictionaries = [PPCBuiltinDictionaries.finder]
        ppc.selectedSuiteIndex = 0
        ppc.selectedDictionaryRowIndex = 0

        // 1. Remote Actions tab
        ppc.selectedTabIndex = 0
        appState.openProgramLinkingWindow()
        await waitFrames(400)
        await snap("01-program-linking-actions.png", in: outputDir, focusedOnly: true)

        // 2. Scripting Dictionary (GetAETE) tab
        ppc.selectedTabIndex = 1
        ppc.selectedDictionaryRowIndex = 1
        await waitFrames(350)
        await snap("02-program-linking-dictionary.png", in: outputDir, focusedOnly: true)

        PlatformBridge.exitProcess(0)
    }
}
