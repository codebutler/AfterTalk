// ScreenshotCapture+Hero.swift
// AfterTalkGUI
//
// README hero composite and live end-to-end PAP printing capture sequences.

import Foundation
#if canImport(AppKit)
import AppKit
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPProtocol
import AFPServer
import AppleTalkCore
import AppleTalkRouter
import AppleNetworkAssistant
import RetroProxy
import ClassicMacArchives
import Utilities

extension ScreenshotCapture {
    /// Live end-to-end two-way PAP printing QA & screenshot capture:
    /// Direction A: Chooser (LaserWriter) discovers live external PAP server, queries PAP status, sends a real print job.
    /// Direction B: Settings -> Printing starts GUI Virtual LaserWriter, receives live jobs from external CLI, captures UI.
    static func runLivePAPCaptureSequence(appState: AppState, outputDir: URL) async {
        let env = ProcessInfo.processInfo.environment
        let iface = env["AFTERTALK_PAP_IFACE"] ?? "vmenet0"
        let targetPrinter = env["AFTERTALK_PAP_TARGET_PRINTER"] ?? "LaserWriter 16/600 PS"
        let sendFile = env["AFTERTALK_PAP_SEND_FILE"] ?? ""
        let serverName = env["AFTERTALK_PAP_SERVER_NAME"] ?? "AfterTalk Virtual LW"
        let serverOutDir = env["AFTERTALK_PAP_SERVER_OUT_DIR"] ?? outputDir.appendingPathComponent("received").path
        let expectedJobs = Int(env["AFTERTALK_PAP_EXPECTED_JOBS"] ?? "2") ?? 2

        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.setMainWindowCompact(false, persist: false)
        appState.showMainWindow = true
        appState.appleTalkBrowsingMode = 1
        appState.setBrowseScope(.interface(iface))
        appState.selectChooserService(.printers)
        appState.startDiscovery()
        SetWindowFocus.now(AfterTalkWindowID.main)

        // Direction A.1: Wait for live NBP discovery of the external LaserWriter
        var discovered: DiscoveredServer? = nil
        for _ in 0..<60 {
            await waitFrames(200)
            if let hit = appState.discoveredPrinters.first(where: { $0.object == targetPrinter }) {
                discovered = hit
                break
            }
        }

        guard let printer = discovered,
              let idx = appState.discoveredPrinters.firstIndex(where: { $0.id == printer.id }) else {
            print("[PAP-E2E] Failed to discover LaserWriter '\(targetPrinter)' on \(iface)")
            fflush(nil)
            PlatformBridge.exitProcess(1)
        }
        print("[PAP-E2E] Direction A: Discovered '\(printer.object)' at \(printer.addressString) on \(printer.interface)")
        fflush(nil)

        // Select printer -> triggers live PAP SendStatus query
        appState.selectPrinter(at: Int32(idx))
        for _ in 0..<40 {
            await waitFrames(150)
            if !appState.isQueryingPrinterStatus && !appState.selectedPrinterStatus.isEmpty {
                break
            }
        }
        print("[PAP-E2E] Direction A: Live PAP status = '\(appState.selectedPrinterStatus)'")
        fflush(nil)
        await waitFrames(300)
        await snap("01-chooser-laserwriter-live.png", in: outputDir, focusedOnly: true)

        // Direction A.2: Send a real file over PAP from GUI -> external LaserWriter
        if !sendFile.isEmpty {
            appState.printFile(URL(fileURLWithPath: sendFile), to: printer)
            for _ in 0..<80 {
                await waitFrames(150)
                if !appState.isSendingPrintJob { break }
            }
            print("[PAP-E2E] Direction A: Print finished, status = '\(appState.selectedPrinterStatus)'")
            fflush(nil)
            await waitFrames(300)
            await snap("02-chooser-printed-live.png", in: outputDir, focusedOnly: true)
        }

        // Stop Chooser discovery before starting GUI Virtual LaserWriter
        appState.stopDiscovery()
        appState.showMainWindow = false
        await waitFrames(250)

        // Direction B: Start GUI Virtual LaserWriter in Settings -> Printing tab
        appState.printSharingService.printerName = serverName
        appState.printSharingService.selectedInterface = iface
        appState.printSharingService.destinationKind = PrintDestinationKind.savePDF.rawValue
        appState.printSharingService.outputDirectory = serverOutDir
        appState.printSharingService.clearJobHistory()
        appState.openPrintingSettingsWindow()
        await waitFrames(250)
        SetWindowCollapsed.now("Settings\(AfterTalkWindowID.settings)", collapsed: false)
        await waitFrames(150)

        appState.printSharingService.start(availableInterfaces: [iface], useXPC: false)
        for _ in 0..<50 {
            await waitFrames(150)
            if appState.printSharingService.isRunning { break }
        }
        guard appState.printSharingService.isRunning else {
            print("[PAP-E2E] Direction B: Failed to start Virtual LaserWriter: \(appState.printSharingService.errorMessage)")
            fflush(nil)
            PlatformBridge.exitProcess(1)
        }
        print("[PAP-E2E] Direction B: Virtual LaserWriter '\(serverName)' running at \(appState.printSharingService.boundAddress)")
        fflush(nil)

        // Signal external CLI test driver to send jobs into AfterTalkGUI
        let readyFile = outputDir.appendingPathComponent("gui-server-ready.txt")
        try? "\(appState.printSharingService.boundAddress)\n".write(to: readyFile, atomically: true, encoding: .utf8)

        // Wait up to 35s for expected live print jobs to arrive from CLI
        for _ in 0..<175 {
            await waitFrames(200)
            if appState.printSharingService.receivedJobs.count >= expectedJobs {
                break
            }
        }
        print("[PAP-E2E] Direction B: Received \(appState.printSharingService.receivedJobs.count) live job(s)")
        for job in appState.printSharingService.receivedJobs {
            print("[PAP-E2E]   job: '\(job.title)' (\(job.byteCount) bytes) from \(job.fromAddress) -> \(job.detail)")
        }
        fflush(nil)

        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(400)
        await snap("03-settings-printing-live.png", in: outputDir, focusedOnly: true)

        // Also capture the Compact Toolbar with the AppleShare & Printing menu!
        appState.showSettings = false
        appState.setMainWindowCompact(true, persist: false)
        appState.showMainWindow = true
        SetWindowFocus.now(AfterTalkWindowID.main)
        await waitFrames(300)
        await snap("04-toolbar-printing-active.png", in: outputDir, focusedOnly: true)

        appState.printSharingService.stop()
        await waitFrames(300)
        PlatformBridge.exitProcess(0)
    }

    /// Capture the exact window set used for the README hero composite matching QEMU Mac OS 8.1 (Quadra 800).
    static func runLiveHeroCaptureSequence(appState: AppState, outputDir: URL) async {
        let env = ProcessInfo.processInfo.environment
        let targetName = env["AFTERTALK_LIVE_SERVER"] ?? "Quadra 800"
        let user = env["AFTERTALK_LIVE_USER"] ?? "eric"
        let pass = env["AFTERTALK_LIVE_PASSWORD"] ?? "test1234"
        let volumeName = env["AFTERTALK_LIVE_VOLUME"] ?? "Macintosh HD"

        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.setMainWindowCompact(false, persist: false)
        appState.showMainWindow = true
        appState.appleTalkBrowsingMode = 1
        if let liveIface = env["AFTERTALK_LIVE_INTERFACE"], !liveIface.isEmpty {
            appState.enableLToUDP = false
            appState.networkAccessMode = NetworkAccessMode.direct.rawValue
            if !appState.availableInterfaces.contains(liveIface) {
                appState.availableInterfaces.insert(liveIface, at: 0)
            }
            appState.selectedInterfaceName = liveIface
            appState.browseScope = .interface(liveIface)
        }
        appState.startDiscovery()
        SetWindowFocus.now(AfterTalkWindowID.main)

        // Wait up to 12 seconds for live NBP discovery of target server
        var discovered: DiscoveredServer? = nil
        for _ in 0..<60 {
            await waitFrames(200)
            if let hit = appState.discoveredServers.first(where: {
                $0.object == targetName || $0.object.localizedCaseInsensitiveContains(targetName)
            }) {
                discovered = hit
                break
            }
        }

        if let hit = discovered {
            print("[LIVE] Discovered \(hit.object) at \(hit.addressString) on \(hit.interface)")
            fflush(nil)
            if let idx = appState.chooserRows.firstIndex(where: { $0.liveDisplayName == hit.object }) {
                appState.selectedChooserIndex = Int32(idx)
                appState.syncChooserSelectionIDFromIndex()
            }
        } else if let liveIface = env["AFTERTALK_LIVE_INTERFACE"],
                  let liveAddrStr = env["AFTERTALK_LIVE_ADDRESS"],
                  let liveAddr = try? AddressParser.parseAddress(liveAddrStr) {
            print("[LIVE] Using direct live server \(targetName) at \(liveAddrStr) on \(liveIface) (nbp statuses=\(appState.nbpBrowser.interfaceStatuses))")
            fflush(nil)
            let direct = DiscoveredServer(
                object: targetName,
                type: "AFPServer",
                zone: "*",
                network: liveAddr.network,
                node: liveAddr.node,
                socket: liveAddr.socket,
                interface: liveIface
            )
            discovered = direct
            appState.discoveredServers = [direct]
            appState.selectedChooserIndex = 0
            appState.syncChooserSelectionIDFromIndex()
        } else {
            print("[LIVE] Failed to discover \(targetName); seen=\(appState.discoveredServers.map(\.object)) statuses=\(appState.nbpBrowser.interfaceStatuses)")
            fflush(nil)
            PlatformBridge.exitProcess(1)
        }
        await waitFrames(300)
        await snap("live-chooser.png", in: outputDir, focusedOnly: true)

        guard let server = discovered else { PlatformBridge.exitProcess(1) }
        let selection = ServerSelection(
            name: server.object,
            transport: .etherTalk(
                interface: server.interface,
                address: AppleTalkAddress(network: server.network, node: server.node, socket: server.socket)
            )
        )
        appState.loginMode = 1
        appState.username = user
        appState.password = pass
        appState.savePassword = false
        appState.connectToServer(selection)

        // Wait up to 15s for volume list
        for _ in 0..<75 {
            await waitFrames(200)
            if appState.volumeSelectState != nil { break }
            if appState.showErrorAlert {
                print("[LIVE] Connect error: \(appState.errorAlertTitle) - \(appState.connectionError)")
                PlatformBridge.exitProcess(1)
            }
        }
        guard let vs = appState.volumeSelectState else {
            print("[LIVE] Timed out waiting for Volume Select")
            PlatformBridge.exitProcess(1)
        }
        if let vIdx = vs.volumes.firstIndex(where: { $0.name == volumeName }) {
            vs.selectedVolumeIndex = Int32(vIdx)
        }
        vs.openDestination = 0
        appState.openVolume(keepDialogOpen: false)

        // Wait up to 15s for BrowserSession to load directory
        var activeSession: BrowserSession? = nil
        for _ in 0..<75 {
            await waitFrames(200)
            if let s = appState.browserSessions.first, !s.isLoading, !s.items.isEmpty {
                activeSession = s
                break
            }
        }
        guard let session = activeSession else {
            print("[LIVE] Timed out waiting for directory items")
            PlatformBridge.exitProcess(1)
        }

        // Wait extra time for live icon textures (Icon\r + Desktop DB) to finish fetching over EtherTalk
        await waitFrames(3000)

        print("[LIVE] Directory loaded: \(session.items.count) items (windowRect=\(String(describing: session.directoryFinderInfo?.windowRect)))")
        for item in session.items {
            let loc = item.finderInfo?.location ?? (v: 0, h: 0)
            let flags = item.finderInfo?.finderFlags.rawValue ?? 0
            let typeStr = item.finderInfo?.fileType.stringValue ?? ""
            let creatorStr = item.finderInfo?.creator.stringValue ?? ""
            let hasCached = session.iconCache.getIcon(for: item) != nil
            print("[LIVE]   \(item.isDirectory ? "DIR " : "FILE") '\(item.name)' id=\(item.nodeID) loc=(\(loc.h),\(loc.v)) flags=0x\(String(flags, radix: 16)) type='\(typeStr)' creator='\(creatorStr)' cachedIcon=\(hasCached)")
        }

        // Select controllab_floppies.sit (with real live Desktop DB StuffIt icon!) if present
        let targetInfoItem = session.items.first(where: { $0.name == "controllab_floppies.sit" })
            ?? session.items.first(where: { $0.name == "stuffit_expander_5.5.img" })
        if let targetInfoItem {
            session.selectedNodeIDs = [targetInfoItem.nodeID]
        }

        if env["AFTERTALK_LIVE_DESKTOP"] == "1" {
            // Keep all live Platinum windows visible simultaneously on the real desktop!
            appState.setMainWindowCompact(false, persist: false)
            appState.showMainWindow = true
            if let targetInfoItem {
                appState.openGetInfo(item: targetInfoItem, session: session)
            }
            await waitFrames(800)

            // Arrange balanced non-overlapping layout alongside QEMU (left at x=52..852, y=132..756)
            SetWindowPosition.now("###browser_\(session.id)", x: 898, y: 132)
            SetWindowPosition.now(AfterTalkWindowID.main, x: 898, y: 516)
            if let entry = appState.getInfoWindows.first {
                SetWindowPosition.now("###getinfo_\(entry.windowID)", x: 1492, y: 312)
            }
            SetWindowFocus.now("###browser_\(session.id)")
            await waitFrames(800)

            let readyURL = outputDir.appendingPathComponent("live-ready.txt")
            try? "READY\n".write(to: readyURL, atomically: true, encoding: .utf8)
            print("[LIVE] Desktop ready — keeping windows open for scrot capture")
            while true {
                await waitFrames(1000)
            }
        }

        SetWindowFocus.now("###browser_\(session.id)")
        await waitFrames(500)
        await snap("live-finder.png", in: outputDir, focusedOnly: true)

        // Open real Get Info for the selected item
        if let targetInfoItem {
            appState.openGetInfo(item: targetInfoItem, session: session)
            await waitFrames(600)
            await snap("live-getinfo.png", in: outputDir, focusedOnly: true)
            for e in appState.getInfoWindows { e.isOpen = false }
            await waitFrames(150)
        }

        // Capture Compact Toolbar
        for s in appState.browserSessions { s.isOpen = false }
        appState.browserSessions = []
        appState.setMainWindowCompact(true, persist: false)
        appState.showMainWindow = true
        SetWindowFocus.now(AfterTalkWindowID.main)
        await waitFrames(300)
        await snap("live-toolbar.png", in: outputDir, focusedOnly: true)

        PlatformBridge.exitProcess(0)
    }

    static func runHeroCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.showSetupWizard = false
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.slpBrowser.clearResults()
        appState.discoveryError = ""
        appState.showMainWindow = false

        // 1. Chooser with Quadra 800 selected + AppleTalk Zones
        appState.appleTalkBrowsingMode = 1
        appState.browseScope = .automatic
        appState.nbpBrowser.seedDemo(
            entries: [
                DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 200, node: 42, socket: 250, interface: "vmenet0"),
                DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "Engineering", network: 200, node: 88, socket: 254, interface: "vmenet0"),
                DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "Engineering", network: 200, node: 142, socket: 254, interface: "en0"),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing),
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ],
            zones: ["Accounting", "Engineering", "Media Lab", "Twilight"],
            selectedZone: "Engineering"
        )
        if let q800Idx = appState.chooserRows.firstIndex(where: { $0.liveDisplayName == "Quadra 800" }) {
            appState.selectedChooserIndex = Int32(q800Idx)
        }
        appState.syncChooserSelectionIDFromIndex()
        appState.setMainWindowCompact(false, persist: false)
        appState.showMainWindow = true
        SetWindowFocus.now(AfterTalkWindowID.main)
        await waitFrames(350)
        await snap("hero-chooser.png", in: outputDir, focusedOnly: true)
        appState.showMainWindow = false

        // 2. Platinum Finder Icon View matching live QEMU Mac OS 8.1's real `Macintosh HD` volume
        // Exact measured icon positions from live QEMU Mac OS 8.1 (`12 items, 1.8 GB available`):
        let realDate = Date(timeIntervalSince1970: 1_641_595_020) // Fri, Jan 7, 2022, 5:37 PM EST
        let folderDate = Date(timeIntervalSince1970: 1_728_246_480) // Sun, Oct 6, 2024, 4:28 PM
        let qemuItems: [AFPFileInfo] = [
            makeDemoItem(nodeID: 10, parentID: 2, name: "Assistants", isDir: true, label: 0, loc: (16, 14), offspring: 5, modDate: folderDate),
            makeDemoItem(nodeID: 11, parentID: 2, name: "Internet", isDir: true, label: 0, loc: (144, 14), offspring: 6, modDate: folderDate),
            makeDemoItem(nodeID: 12, parentID: 2, name: "System Folder", isDir: true, label: 0, loc: (270, 14), offspring: 24, modDate: folderDate),
            makeDemoItem(nodeID: 13, parentID: 2, name: "controllab_floppies Folder", isDir: true, label: 0, loc: (397, 14), offspring: 6, modDate: folderDate),
            makeDemoItem(nodeID: 14, parentID: 2, name: "Apple Extras", isDir: true, label: 0, loc: (17, 78), offspring: 12, modDate: folderDate),
            makeDemoItem(nodeID: 15, parentID: 2, name: "Applications", isDir: true, label: 0, loc: (144, 78), offspring: 8, modDate: folderDate),
            makeDemoItem(nodeID: 16, parentID: 2, name: "Mac OS Read Me Files", isDir: true, label: 0, loc: (269, 78), offspring: 9, modDate: folderDate),
            makeDemoItem(nodeID: 17, parentID: 2, name: "Stationery", isDir: true, label: 0, loc: (15, 143), offspring: 2, modDate: folderDate),
            makeDemoItem(nodeID: 18, parentID: 2, name: "Utilities", isDir: true, label: 0, loc: (144, 143), offspring: 9, modDate: folderDate),
            makeDemoItem(nodeID: 19, parentID: 2, name: "Web Pages", isDir: true, label: 0, loc: (271, 143), offspring: 3, modDate: folderDate),
            makeDemoItem(nodeID: 20, parentID: 2, name: "stuffit_expander_5.5.img", isDir: false, type: "dImg", creator: "ddsk", label: 0, loc: (142, 206), dataLen: 1_474_560, rsrcLen: 0, modDate: realDate),
            makeDemoItem(nodeID: 21, parentID: 2, name: "controllab_floppies.sit", isDir: false, type: "SITD", creator: "SIT!", label: 0, loc: (383, 193), dataLen: 842_240, rsrcLen: 4_096, modDate: realDate),
        ]
        let client = AFPClient(transport: DemoNoOpAFPTransport())
        let session = BrowserSession(
            client: client,
            volumeID: 1,
            volumeName: "Macintosh HD",
            serverName: "Quadra 800",
            ownsVolume: false
        )
        var volInfo = AFPVolumeInfo()
        volInfo.volumeID = 1
        volInfo.name = "Macintosh HD"
        volInfo.totalBytes = 2_147_483_648
        volInfo.freeBytes = 1_932_735_283 // 1.8 GB available
        session.volumeInfo = volInfo

        var dirFI = FinderInfo(isDirectory: true)
        dirFI.windowRect = (top: 80, left: 80, bottom: 432, right: 646)
        session.directoryFinderInfo = dirFI
        session.items = qemuItems
        session.rebuildListRows()
        session.viewMode = .icon
        session.selectedNodeIDs = [20] // stuffit_expander_5.5.img selected in AfterTalk
        appState.browserSessions = [session]
        SetWindowFocus.now("###browser_\(session.id)")
        await waitFrames(350)
        await snap("hero-finder.png", in: outputDir, focusedOnly: true)

        // 3. Get Info window for stuffit_expander_5.5.img
        if let imgItem = qemuItems.first(where: { $0.nodeID == 20 }) {
            appState.openGetInfo(item: imgItem, session: session)
            await waitFrames(350)
            await snap("hero-getinfo.png", in: outputDir, focusedOnly: true)
            for e in appState.getInfoWindows { e.isOpen = false }
            await waitFrames(120)
        }
        appState.browserSessions = []

        // 4. Compact AfterTalk Platinum Toolbar
        appState.setMainWindowCompact(true, persist: false)
        appState.showMainWindow = true
        SetWindowFocus.now(AfterTalkWindowID.main)
        await waitFrames(300)
        await snap("hero-toolbar.png", in: outputDir, focusedOnly: true)
        appState.showMainWindow = false

        PlatformBridge.exitProcess(0)
    }

    /// Configures the deterministic 3-window AfterTalk hero state shared by BOTH macOS
    /// (`aftertalk-action*.png`) and Linux Wayland (`aftertalk-linux*.png`) hero captures:
    ///   1. Unified `AfterTalk` (toolbar + Chooser, `Engineering` selected, `PowerMac G4` highlighted)
    ///   2. `Peers Activity` (deterministic Peer ID `A7F2-91C4`, 2 peers online, 3 relays connected)
    ///   3. `PowerMac G4 — Control` (current Remote Control toolbar + genuine Mac OS 9.2.2 screen)
    ///
    /// The top-right `Macintosh HD` slot is intentionally left to the real native OS file
    /// manager (macOS Finder on macOS, GNOME Files / Nautilus on Linux) — no Platinum
    /// `Macintosh HD` browser window and no Get Info dialog are opened here.
    static func configureAlignedHeroState(appState: AppState) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.showSetupWizard = false
        appState.stopDiscovery()
        appState.bonjourBrowser.seedDemo(servers: [])
        appState.slpBrowser.seedDemo(servers: [])
        appState.savedServerStore.seedDemo([])
        appState.discoveryError = ""
        appState.browserSessions = []
        appState.getInfoWindows = []

        // 1. Unified AfterTalk window: Chooser (AppleShare, 4 zones, Engineering selected,
        //    PowerMac G4 highlighted) + active File Sharing, Print Server, and Peers [2] toolbar badges.
        appState.appleTalkBrowsingMode = 1
        appState.browseScope = .automatic
        appState.selectedChooserService = .appleShare
        appState.nbpBrowser.seedDemo(
            entries: [
                DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "Engineering", network: 200, node: 88, socket: 254, interface: "eth0"),
                DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "Engineering", network: 200, node: 142, socket: 254, interface: "eth0"),
                DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 200, node: 42, socket: 250, interface: "eth0"),
            ],
            statuses: [InterfaceBrowseStatus(interface: "eth0", state: .browsing)],
            zones: ["Accounting", "Engineering", "Media Lab", "Twilight"],
            selectedZone: "Engineering"
        )
        if let g4Idx = appState.chooserRows.firstIndex(where: { $0.liveDisplayName == "PowerMac G4" }) {
            appState.selectedChooserIndex = Int32(g4Idx)
        }
        appState.syncChooserSelectionIDFromIndex()

        appState.fileSharingService.serverName = "AfterTalk"
        appState.fileSharingService.volumes = [
            SharedVolumeConfig(name: "Shared Files", path: "/srv/Shared Files"),
        ]
        appState.fileSharingService.isRunning = true
        appState.printSharingService.printerName = "AfterTalk"
        appState.printSharingService.isRunning = true

        // 2. Peers Activity window (deterministic Peer ID, 2 peers online, 3 relays connected)
        appState.p2pService.seedDemo()
        appState.showP2PActivity = true

        // 3. PowerMac G4 — Control window with genuine Mac OS 9.2.2 framebuffer
        let ana = appState.anaService
        ana.stopAll()
        ana.remoteWindows.removeAll()
        ana.isDemoMode = true
        let g4Endpoint = ANAClientEndpoint(
            name: "PowerMac G4",
            nbpType: ANAConstants.primaryNBPType,
            zone: "Engineering",
            address: AppleTalkAddress(network: 200, node: 142, socket: ANAConstants.ddpSocket),
            interface: "eth0"
        )
        let g4Inv = ANAInventoryReport(
            computerName: "PowerMac G4",
            machineModel: "Power Mac G4",
            cpuDescription: "PowerPC G4 @ 400 MHz",
            ramMegabytes: 256,
            osVersion: "Mac OS 9.2.2",
            networkAssistantVersion: "Network Assistant Client 4.0.3",
            appleTalkAddress: "200.142.39",
            ipAddress: "192.168.1.42",
            macAddress: "00:0A:95:20:01:42",
            screenWidth: 1024,
            screenHeight: 768,
            colorDepthBits: 32,
            frontmostApplication: "Finder",
            runningApplications: ["Finder", "SimpleText"],
            mountedVolumes: ["Macintosh HD"],
            uptimeSeconds: 18_420,
            isScreenLocked: false,
            curtainMessage: ""
        )
        let g4Machine = ANALabMachine(
            endpoint: g4Endpoint,
            inventory: g4Inv,
            statusText: "Controlling",
            isScreenLocked: false,
            curtainMessage: "",
            desktopTheme: 0
        )
        ana.machines = [g4Machine]
        ana.openRemoteScreen(for: g4Machine, controlMode: true, useHelper: false)
        if let anaWin = ana.remoteWindows.last,
           let decoded = TimbuktuService.loadRealCapturePNG(
               envKey: "AFTERTALK_ANA_CAPTURE_PNG",
               fallbackRelativePath: "website/public/classic/file-sharing.png"
           ) ?? TimbuktuService.loadRealCapturePNG(
               envKey: "AFTERTALK_ANA_CAPTURE_PNG",
               fallbackRelativePath: "docs/test-matrix/artifacts/20261226-wave5b/ana003-after-udp-ana4-fullscreen.png"
           ),
           var fb = try? ANAFramebuffer(width: decoded.width, height: decoded.height) {
            try? fb.replaceRGBA(decoded.rgba, width: decoded.width, height: decoded.height)
            anaWin.uploadFramebuffer(fb)
            anaWin.frameCount = 1
        }

        appState.mainWindowExpandedSize = ImVec2(644, 444)
        appState.pendingMainWindowSizeRestore = true
        appState.setMainWindowCompact(false, persist: false)
        appState.showMainWindow = true
        appState.showSetupWizard = false
        await waitFrames(300)
        SetWindowFocus.now(AfterTalkWindowID.main)
    }

    /// Populates the 3 AfterTalk hero windows (unified AfterTalk Chooser, Peers Activity,
    /// and PowerMac G4 — Control) without exiting, for native Linux Wayland (Sway + grim)
    /// Light & Dark captures alongside real GNOME Files (Nautilus) showing `Macintosh HD`.
    static func setupWaylandHeroDemo(appState: AppState) async {
        await configureAlignedHeroState(appState: appState)
    }

    /// Captures the exact same 3 AfterTalk hero windows as Retina Metal PNGs on macOS
    /// (`aligned-aftertalk.png`, `aligned-peers.png`, `aligned-remote.png`) sized to the
    /// exact logical pixel dimensions used on Linux Wayland (`644x444`, `644x360`, and
    /// `PowerMac G4 — Control`'s natural `673`-wide frame), ready for compositing with a
    /// real captured macOS Finder `Macintosh HD` window.
    static func runAlignedHeroCaptureSequence(appState: AppState, outputDir: URL) async {
        await configureAlignedHeroState(appState: appState)

        #if canImport(AppKit)
        // Lock native NSWindow sizes to match the exact Linux Sway logical pixel dimensions.
        for win in NSApp.windows {
            if win.title == "AfterTalk" {
                win.setContentSize(NSSize(width: 644, height: 444))
            } else if win.title == "Peers Activity" {
                win.setContentSize(NSSize(width: 644, height: 360))
            }
        }
        #endif
        await waitFrames(400)
        // Guard against any late async Bonjour/SLP callbacks from the host LAN.
        appState.stopDiscovery()
        appState.bonjourBrowser.seedDemo(servers: [])
        appState.slpBrowser.seedDemo(servers: [])
        appState.savedServerStore.seedDemo([])
        if let g4Idx = appState.chooserRows.firstIndex(where: { $0.liveDisplayName == "PowerMac G4" }) {
            appState.selectedChooserIndex = Int32(g4Idx)
        }
        appState.syncChooserSelectionIDFromIndex()

        SetWindowFocus.now(AfterTalkWindowID.main)
        await waitFrames(300)
        await snap("aligned-aftertalk.png", in: outputDir, focusedOnly: true)

        SetWindowFocus.now(AfterTalkWindowID.p2pActivity)
        await waitFrames(300)
        await snap("aligned-peers.png", in: outputDir, focusedOnly: true)

        if let anaWin = appState.anaService.remoteWindows.last {
            SetWindowFocus.now(anaWin.windowID)
            await waitFrames(300)
            await snap("aligned-remote.png", in: outputDir, focusedOnly: true)
        }

        PlatformBridge.exitProcess(0)
    }

}
