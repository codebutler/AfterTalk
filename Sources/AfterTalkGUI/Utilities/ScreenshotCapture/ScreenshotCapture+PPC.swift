// ScreenshotCapture+PPC.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture for the Program Linking / PPC Toolbox window
// (`AFTERTALK_PPC_CAPTURE=1`): captures both the Remote Actions tab and the live GetAETE
// Scripting Dictionary tab with realistic Classic Mac OS 9 data.

import Foundation
import SwiftImGui
import AppleTalkCore
import AppleScriptEngine
import PPCToolbox

extension ScreenshotCapture {
    /// Capture Platinum visual QA screenshots of the Program Linking window
    /// (Remote Actions tab + GetAETE Scripting Dictionary tab).
    static func runPPCCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.discoveryError = ""
        appState.showMainWindow = false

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

    /// Capture Platinum visual QA screenshots of the Classic Mac OS Script Editor window
    /// in both Result and Event Log views (Light or Dark Platinum controlled via `--light`/`--dark`).
    static func runScriptEditorCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.discoveryError = ""
        appState.showMainWindow = false

        let ppc = appState.ppcService
        ppc.isDemoMode = true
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
        ]
        ppc.selectedHostIndex = 0
        ppc.authMode = 1
        ppc.username = "eric"
        ppc.password = "classic9"
        ppc.dictionaries = [PPCBuiltinDictionaries.finder]

        let editor = appState.scriptEditorService
        editor.activeDictionaries = [PPCBuiltinDictionaries.finder]
        editor.selectedTargetIndex = 1 // Power Mac G4
        editor.scriptText = """
        -- Classic Mac OS Program Linking Automation
        (* Queries Finder via live GetAETE ('ascr'/'gdte') terminology *)
        tell application "Finder" of machine "Power Mac G4" of zone "Studio"
            set osVersion to version
            set diskNames to name of every disk
            set readmeFiles to name of files of startup disk whose name contains "Read"
            log "Finder " & osVersion & " · " & (count of diskNames) & " volume(s)"

            repeat with idx from 1 to count of diskNames
                set volName to item idx of diskNames
                if volName ≠ "Backup" then
                    log "  Mounted: " & volName
                end if
            end repeat

            return {version:osVersion, startup:name of startup disk, disks:diskNames, docs:readmeFiles}
        end tell
        """
        editor.errorMessage = ""
        editor.errorLine = nil
        editor.resultText = "{version:\"9.2.2\", startup:\"Macintosh HD\", disks:{\"Macintosh HD\", \"Backup\"}, docs:{\"Read Me\", \"ReadFirst\"}}"
        editor.eventLog = [
            AppleScriptEventLogEntry(timestamp: "20:15:01", kind: .tell, target: "Finder @ Power Mac G4 (Studio)", summary: "tell application \"Finder\" of machine \"Power Mac G4\"", detail: ""),
            AppleScriptEventLogEntry(timestamp: "20:15:01", kind: .dictionaryLoaded, target: "Finder @ Power Mac G4 (Studio)", summary: "Loaded live 'aete' dictionary (2 suites, 8 events)", detail: "Standard Suite, Finder Suite"),
            AppleScriptEventLogEntry(timestamp: "20:15:01", kind: .appleEventSent, target: "Finder @ Power Mac G4 (Studio)", summary: "send 'core'/'getd'", detail: "'----': obj(want: 'prop', form: 'prop', seld: 'vers', from: null)"),
            AppleScriptEventLogEntry(timestamp: "20:15:01", kind: .appleEventReply, target: "Finder @ Power Mac G4 (Studio)", summary: "reply -> \"9.2.2\"", detail: "\"9.2.2\""),
            AppleScriptEventLogEntry(timestamp: "20:15:01", kind: .appleEventSent, target: "Finder @ Power Mac G4 (Studio)", summary: "send 'core'/'getd'", detail: "'----': obj(want: 'prop', form: 'prop', seld: 'pnam', from: obj(want: 'cdis', form: 'indx', seld: 'abso'(4 bytes), from: null))"),
            AppleScriptEventLogEntry(timestamp: "20:15:01", kind: .appleEventReply, target: "Finder @ Power Mac G4 (Studio)", summary: "reply -> {\"Macintosh HD\", \"Backup\"}", detail: "[\"Macintosh HD\", \"Backup\"]"),
            AppleScriptEventLogEntry(timestamp: "20:15:01", kind: .log, target: "Finder @ Power Mac G4 (Studio)", summary: "(* Finder 9.2.2 · 2 volume(s) *)", detail: "\"Finder 9.2.2 · 2 volume(s)\""),
            AppleScriptEventLogEntry(timestamp: "20:15:01", kind: .log, target: "Finder @ Power Mac G4 (Studio)", summary: "(*   Mounted: Macintosh HD *)", detail: "\"  Mounted: Macintosh HD\""),
        ]
        editor.statusMessage = "Finished (8 events)."
        editor.cursorLine = 6
        editor.cursorColumn = 48

        let suffix = appState.appearanceOverride == .dark ? "-dark" : ""

        // 1. Script Editor — Result tab
        editor.selectedBottomTab = 0
        appState.openScriptEditorWindow()
        await waitFrames(450)
        await snap("script-editor-result\(suffix).png", in: outputDir, focusedOnly: true)

        // 2. Script Editor — Event Log tab
        editor.selectedBottomTab = 1
        await waitFrames(350)
        await snap("script-editor-event-log\(suffix).png", in: outputDir, focusedOnly: true)

        PlatformBridge.exitProcess(0)
    }
}
