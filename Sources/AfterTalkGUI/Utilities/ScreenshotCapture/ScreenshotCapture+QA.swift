// ScreenshotCapture+QA.swift
// AfterTalkGUI
//
// Multi-window Wayland demo setup and default full visual QA screenshot capture sequence.

import Foundation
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
import PPCToolbox
import RetroProxy
import ClassicMacArchives
import ClassicMacFormats
import Utilities

extension ScreenshotCapture {
    /// Populates a live multi-window demo desktop (Finder/Chooser resizable + Get Info/Toolbar fixed-size
    /// + overflowing Toolbar dropdown menu) without exiting, for interactive or Sway/Wayland QA.
    static func setupMultiWindowDemo(appState: AppState) async {
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        appState.discovery.stop()
        appState.discovery.bonjour.clearResults()
        appState.discovery.slp.clearResults()
        appState.discovery.errorMessage = ""

        appState.links.offInterfaces = []
        appState.discovery.nbp.seedDemo(
            entries: [
                DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 200, node: 42, socket: 250, interface: "eth0"),
                DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "Engineering", network: 200, node: 88, socket: 254, interface: "eth0"),
                DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "Engineering", network: 200, node: 142, socket: 254, interface: "eth0"),
            ],
            statuses: [InterfaceBrowseStatus(interface: "eth0", state: .browsing)],
            zones: ["Accounting", "Engineering", "Media Lab", "Twilight"],
            selectedZone: "Engineering"
        )
        if let q800Idx = appState.chooserServers.rows.firstIndex(where: { $0.liveDisplayName == "Quadra 800" }) {
            appState.chooserServers.selectedIndex = Int32(q800Idx)
        }

        let baseDate = Date(timeIntervalSince1970: 943_920_000)
        let demoItems: [AFPFileInfo] = [
            makeDemoItem(nodeID: 10, parentID: 2, name: "Applications", isDir: true, label: 5, loc: (24, 18), offspring: 12, modDate: baseDate),
            makeDemoItem(nodeID: 11, parentID: 2, name: "Documents", isDir: true, label: 7, loc: (128, 18), offspring: 3, modDate: baseDate),
            makeDemoItem(nodeID: 12, parentID: 2, name: "Utilities", isDir: true, label: 2, loc: (232, 18), offspring: 8, modDate: baseDate),
            makeDemoItem(nodeID: 13, parentID: 2, name: "Mac OS 9 Extras", isDir: true, label: 0, loc: (336, 18), offspring: 5, modDate: baseDate),
            makeDemoItem(nodeID: 14, parentID: 2, name: "Read Me First", isDir: false, type: "TEXT", creator: "ttxt", label: 0, loc: (24, 108), dataLen: 1120, modDate: baseDate),
            makeDemoItem(nodeID: 15, parentID: 2, name: "SimpleText", isDir: false, type: "APPL", creator: "ttxt", label: 0, loc: (128, 108), dataLen: 4096, rsrcLen: 1837, modDate: baseDate),
            makeDemoItem(nodeID: 16, parentID: 2, name: "AppleShare Icon.png", isDir: false, type: "PNGf", creator: "ogle", label: 6, loc: (232, 108), dataLen: 2450, modDate: baseDate),
            makeDemoItem(nodeID: 17, parentID: 2, name: "MacTCP 2.0.6.sit", isDir: false, type: "SITD", creator: "SIT!", label: 0, loc: (336, 108), dataLen: 18432, modDate: baseDate),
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
        volInfo.totalBytes = 4_294_967_296
        volInfo.freeBytes = 2_899_102_924
        session.volumeInfo = volInfo
        var dirFI = FinderInfo(isDirectory: true)
        dirFI.windowRect = (top: 60, left: 60, bottom: 420, right: 640)
        session.directoryFinderInfo = dirFI
        session.items = demoItems
        session.rebuildListRows()
        session.viewMode = .icon
        session.selectedNodeIDs = [15]

        appState.browserSessions = [session]
        appState.setMainWindowCompact(false, persist: false)
        appState.showMainWindow = true
        if let simpleText = demoItems.first(where: { $0.nodeID == 15 }) {
            appState.openGetInfo(item: simpleText, session: session)
        }

        if ProcessInfo.processInfo.environment["AFTERTALK_WAYLAND_DEMO_POPUP"] == "1" {
            await waitFrames(800)
            SetWindowFocus.now(AfterTalkWindowID.main)
            await waitFrames(300)
            appState.demoOpenToolbarPopupID = "##bevel_menu_tb_finder"
        }
    }

    static func runCaptureSequence(appState: AppState, outputDir: URL) async {
        // Ensure Lavender scheme initially
        appState.appearance.selectScheme(10, persist: false)
        appState.discovery.stop()
        appState.discovery.bonjour.clearResults()
        appState.discovery.slp.clearResults()
        appState.discovery.errorMessage = ""
        appState.setMainWindowCompact(false, persist: false)

        await captureChooserWindows(appState: appState, outputDir: outputDir)

        // Build rich demo BrowserSession (falling back to built-in fixtures if /tmp/aft-demo is absent)
        let demoRoot = "/tmp/aft-demo"
        let rsrcData: Data = {
            if let existing = readXattr("\(demoRoot)/SimpleText", name: "com.apple.ResourceFork"), !existing.isEmpty {
                return existing
            }
            return buildDemoResourceFork()
        }()
        let readmeData: Data = {
            if let existing = try? Data(contentsOf: URL(fileURLWithPath: "\(demoRoot)/Read Me First")), !existing.isEmpty {
                return existing
            }
            return MacRomanCodec.encodeWithReplacement(demoReadmeText)
        }()

        let session = makeQASession(resourceFork: rsrcData, readme: readmeData)

        appState.showMainWindow = false
        appState.browserSessions = [session]

        await captureFinderWindows(
            session: session, resourceFork: rsrcData, readme: readmeData, appState: appState, outputDir: outputDir
        )

        // Extra visual audit shots when AFTERTALK_AUDIT_ALL=1
        if ProcessInfo.processInfo.environment["AFTERTALK_AUDIT_ALL"] == "1" {
            appState.appearance.selectScheme(10, persist: false) // Lavender

            await captureLoginDialogs(client: session.client, appState: appState, outputDir: outputDir)

            await captureTransferAlerts(session: session, appState: appState, outputDir: outputDir)

            await captureServerAddressDialog(appState: appState, outputDir: outputDir)

            // 12. Settings — Network tab (with LToUDP enabled + sample AURP tunnels in Router)
            let savedRouterPorts = appState.routerService.ports
            let savedAURPIndex = appState.routerService.selectedAURPIndex
            let savedLToUDP = appState.links.enableLToUDP
            appState.links.enableLToUDP = true
            appState.routerService.addAURPTunnel(peer: "air.globaltalk.example")
            appState.routerService.addAURPTunnel(peer: "192.168.1.50:387")
            appState.routerService.selectedAURPIndex = 0
            appState.selectedSettingsPane = .appleTalk
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(300)
            await snap("12-appletalk-settings.png", in: outputDir, focusedOnly: true)

            // 12c. Settings — WindowShade collapsed titlebar
            SetWindowCollapsed.now("Settings\(AfterTalkWindowID.settings)", collapsed: true)
            await waitFrames(300)
            await snap("12c-settings-collapsed.png", in: outputDir, focusedOnly: true)
            SetWindowCollapsed.now("Settings\(AfterTalkWindowID.settings)", collapsed: false)
            await waitFrames(150)
            appState.showSettings = false

            await captureAppleShare(appState: appState, outputDir: outputDir)

            await capturePrinting(appState: appState, outputDir: outputDir)
            appState.routerService.ports = savedRouterPorts
            appState.routerService.selectedAURPIndex = savedAURPIndex
            appState.links.enableLToUDP = savedLToUDP

            await captureGatewayProxyAndDialInSettings(appState: appState, outputDir: outputDir)

            await captureFinderNetBootAndAppearanceSettings(appState: appState, outputDir: outputDir)

            await captureMountsToolsAndRouter(appState: appState, outputDir: outputDir)

            await captureHelperMonitorAndToolbar(appState: appState, outputDir: outputDir)
        }

        // Restore Lavender scheme before exiting
        appState.appearance.selectScheme(10, persist: false)
        await waitFrames(150)
        Application.quit()
    }

    /// A Finder window on a made-up volume, with the folder Documents already loaded.
    private static func makeQASession(resourceFork rsrcData: Data, readme readmeData: Data) -> BrowserSession {
        let baseDate = Date(timeIntervalSince1970: 943_920_000) // Nov 30, 1999 (Mac OS 9 era!)
        let demoItems: [AFPFileInfo] = [
            makeDemoItem(nodeID: 10, parentID: 2, name: "Applications", isDir: true, label: 4, loc: (24, 14), offspring: 12, modDate: baseDate),
            makeDemoItem(nodeID: 11, parentID: 2, name: "Documents", isDir: true, label: 7, loc: (126, 14), offspring: 3, modDate: baseDate.addingTimeInterval(3600)),
            makeDemoItem(nodeID: 12, parentID: 2, name: "Utilities", isDir: true, label: 2, loc: (228, 14), offspring: 8, modDate: baseDate.addingTimeInterval(-7200)),
            makeDemoItem(nodeID: 13, parentID: 2, name: "Mac OS 9 Extras", isDir: true, label: 0, loc: (330, 14), offspring: 5, modDate: baseDate.addingTimeInterval(-86400)),
            makeDemoItem(nodeID: 20, parentID: 2, name: "Read Me First", isDir: false, type: "TEXT", creator: "ttxt", label: 0, loc: (24, 96), dataLen: Int64(readmeData.count), rsrcLen: 384, modDate: baseDate.addingTimeInterval(7200)),
            makeDemoItem(nodeID: 21, parentID: 2, name: "SimpleText", isDir: false, type: "APPL", creator: "ttxt", label: 5, loc: (126, 96), dataLen: 4096, rsrcLen: Int64(rsrcData.count), modDate: baseDate),
            makeDemoItem(nodeID: 22, parentID: 2, name: "AppleShare Icon.png", isDir: false, type: "PNGf", creator: "ogle", label: 6, loc: (228, 96), dataLen: 2458, rsrcLen: 0, modDate: baseDate.addingTimeInterval(-3600)),
            makeDemoItem(nodeID: 23, parentID: 2, name: "MacTCP 2.0.6.sit", isDir: false, type: "SITD", creator: "SIT!", label: 0, loc: (330, 96), dataLen: 18436, rsrcLen: 0, modDate: baseDate.addingTimeInterval(-43200)),
        ]

        let docChildren: [AFPFileInfo] = [
            makeDemoItem(nodeID: 101, parentID: 11, name: "AppleTalk Notes.txt", isDir: false, type: "TEXT", creator: "ttxt", label: 4, dataLen: 1420, rsrcLen: 0, modDate: baseDate.addingTimeInterval(1800)),
            makeDemoItem(nodeID: 102, parentID: 11, name: "Quarterly Report.txt", isDir: false, type: "TEXT", creator: "ttxt", label: 6, dataLen: 4812, rsrcLen: 0, modDate: baseDate.addingTimeInterval(5400)),
            makeDemoItem(nodeID: 103, parentID: 11, name: "Release Checklist.txt", isDir: false, type: "TEXT", creator: "ttxt", label: 2, dataLen: 960, rsrcLen: 0, modDate: baseDate.addingTimeInterval(900)),
        ]

        let client = AFPClient(transport: DemoNoOpAFPTransport())
        let session = BrowserSession(
            client: client,
            volumeID: 1,
            volumeName: "Macintosh HD",
            serverName: "PowerMac G4",
            ownsVolume: false
        )
        var volInfo = AFPVolumeInfo()
        volInfo.volumeID = 1
        volInfo.name = "Macintosh HD"
        volInfo.totalBytes = 4_294_967_296
        volInfo.freeBytes = 2_847_391_744
        session.volumeInfo = volInfo

        var dirFI = FinderInfo(isDirectory: true)
        dirFI.windowRect = (top: 80, left: 80, bottom: 410, right: 680)
        session.directoryFinderInfo = dirFI
        session.items = demoItems
        session.expandedChildren[11] = docChildren
        session.rebuildListRows()
        return session
    }

    /// Finder windows, Get Info, the resource browser and the text viewer.
    private static func captureFinderWindows(
        session: BrowserSession, resourceFork rsrcData: Data, readme readmeData: Data, appState: AppState, outputDir: URL
    ) async {
        // 2. Finder Icon View (white canvas, Finder Label pills, selected icon, CDEF 21 status bar)
        session.viewMode = .icon
        session.selectedNodeIDs = [21] // SimpleText selected
        SetWindowFocus.now("###browser_\(session.id)")
        await waitFrames(350)
        await snap("02-finder-icons.png", in: outputDir)

        // 3. Classic Mac OS 9 Expandable List View (Documents expanded inline via CDEF 4 DisclosureTriangle!)
        session.viewMode = .list
        session.expandedFolders = [11]
        session.rebuildListRows()
        session.selectedNodeIDs = [102] // Quarterly Report.txt selected inside Documents
        SetWindowFocus.now("###browser_\(session.id)")
        await waitFrames(350)
        await snap("03-finder-list.png", in: outputDir)

        // 4. Classic Mac OS 9 Get Info window
        session.viewMode = .icon
        session.selectedNodeIDs = [21]
        if let appItem = session.items.first(where: { $0.nodeID == 21 }) {
            appState.openGetInfo(item: appItem, session: session)
            await waitFrames(350)
            await snap("04-get-info.png", in: outputDir, focusedOnly: true)
            for e in appState.getInfoWindows { e.isOpen = false }
            await waitFrames(150)
        }

        // 5. ResEdit-style Resource Browser (showing live decoded icl8 Classic Mac icon preview!)
        session.setResourceViewer(data: rsrcData, fileName: "SimpleText")
        if let icl8Idx = session.resourceViewerTypes.firstIndex(where: { $0.type == "icl8" }) {
            session.resourceViewerSelectedTypeIndex = Int32(icl8Idx)
            session.resourceViewerSelectedResIndex = 0
            session.updateSelectedResourcePreview()
        }
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(350)
        await snap("05-resource-browser.png", in: outputDir, focusedOnly: true)
        session.closeResourceViewer()

        // 6. Quick Look Text Viewer + Bondi Platinum Appearance Scheme!
        appState.appearance.selectScheme(3, persist: false) // Bondi
        session.setContentViewerPlainText(readmeData, fileName: "Read Me First", encoding: 1)
        SetWindowFocus.now("###textviewer_\(session.id)")
        await waitFrames(350)
        await snap("06-text-viewer-bondi.png", in: outputDir, focusedOnly: true)
        session.closeContentViewer()
    }

    /// AppleShare settings and the AppleShare Activity window.
    private static func captureAppleShare(appState: AppState, outputDir: URL) async {
        // 13. Settings — AppleShare tab (Setup, with TCP/IP port 548 + Bonjour + SLP enabled)
        let savedEnableTCP = appState.fileSharingService.enableTCP
        let savedEnableBonjour = appState.fileSharingService.enableBonjour
        let savedEnableSLP = appState.fileSharingService.enableSLP
        appState.fileSharingService.enableTCP = true
        appState.fileSharingService.enableBonjour = true
        appState.fileSharingService.enableSLP = true
        appState.fileSharingService.tcpPort = "548"
        appState.fileSharingService.volumes = [
            SharedVolumeConfig(name: "Macintosh Files", path: "/Users/eric/Shared/Macintosh Files"),
            SharedVolumeConfig(name: "Classic Software", path: "/Users/eric/Shared/Classic Software")
        ]
        appState.fileSharingService.selectedVolumeIndex = 0
        appState.selectedSettingsPane = .appleShare
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("13-file-sharing.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false

        // 13b. AppleShare Activity window (AppleShare IP 6 Connected Users + Server Info)
        appState.fileSharingService.isRunning = true
        appState.fileSharingService.networks = Self.sharingNetworks
        appState.fileSharingService.boundTCPAddress = "192.168.1.42:548"
        appState.fileSharingService.slpActive = true
        appState.fileSharingService.statusMessage = "Sharing 'Eric's Mac' on Virtual Network (vmenet0) (65280.1:250) + TCP 192.168.1.42:548"
        appState.fileSharingService.startedAt = Date().addingTimeInterval(-5400)
        appState.fileSharingService.connectedSessions = [
            AFPServerSessionInfo(
                id: 1, aspSessionID: 1,
                client: AppleTalkAddress(network: 65280, node: 226, socket: 251),
                userName: "Akira", isLoggedIn: true, isGuest: false, openForks: 2,
                openVolumes: ["Macintosh Files"],
                connectedSince: Date().addingTimeInterval(-4920)
            ),
            AFPServerSessionInfo(
                id: 2, aspSessionID: 2,
                client: AppleTalkAddress(network: 65280, node: 142, socket: 254),
                userName: "", isLoggedIn: true, isGuest: true, openForks: 0,
                openVolumes: ["Classic Software"],
                connectedSince: Date().addingTimeInterval(-1260)
            ),
        ]
        appState.fileSharingService.connectedClients = 2
        appState.fileSharingService.selectedSessionIndex = 0
        appState.fileSharingService.showServerInfo = true
        appState.fileSharingService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.fileSharingService.activityWindow.id)
        await waitFrames(300)
        await snap("13b-file-sharing-activity.png", in: outputDir, focusedOnly: true)
        appState.fileSharingService.isRunning = false
        appState.fileSharingService.networks = []
        appState.fileSharingService.boundTCPAddress = ""
        appState.fileSharingService.slpActive = false
        appState.fileSharingService.enableTCP = savedEnableTCP
        appState.fileSharingService.enableBonjour = savedEnableBonjour
        appState.fileSharingService.enableSLP = savedEnableSLP
        appState.fileSharingService.connectedSessions = []
        appState.fileSharingService.connectedClients = 0
        appState.fileSharingService.activityWindow.isOpen = false
    }

    /// Printing settings and the Printers window.
    private static func capturePrinting(appState: AppState, outputDir: URL) async {
        // 14. Settings — Printing tab (Virtual LaserWriter with LToUDP + LPR enabled & Recent Print Jobs)
        let savedEnableLPR = appState.printSharingService.enableLPR
        let savedLPRPort = appState.printSharingService.lprPort
        let savedPrintJobs = appState.printSharingService.receivedJobs
        let savedJobIndex = appState.printSharingService.selectedJobIndex
        appState.printSharingService.enableLPR = true
        appState.printSharingService.lprPort = "515"
        appState.printSharingService.receivedJobs = [
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Quarterly Report",
                fromAddress: "192.168.1.42",
                byteCount: 18_432,
                receivedAt: Date().addingTimeInterval(-120),
                format: "PDF",
                detail: "Saved Quarterly Report.pdf",
                outputPath: nil,
                transport: .lpr,
                userHost: "eric@mac9",
                queue: "laserwriter"
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "SimpleText Note",
                fromAddress: "65280.42",
                byteCount: 4_096,
                receivedAt: Date().addingTimeInterval(-600),
                format: "PDF",
                detail: "Saved SimpleText Note.pdf",
                outputPath: nil,
                transport: .pap
            ),
        ]
        appState.printSharingService.selectedJobIndex = 0
        appState.selectedSettingsPane = .printing
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("14-printing-settings.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false

        // 14a. Dedicated Printers monitor window
        appState.printSharingService.isRunning = true
        appState.printSharingService.networks = Self.printingNetworks
        appState.printSharingService.boundLPRAddress = "192.168.1.42:515"
        appState.printSharingService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.printSharingService.activityWindow.id)
        await waitFrames(300)
        await snap("14a-printers.png", in: outputDir, focusedOnly: true)
        appState.printSharingService.activityWindow.isOpen = false
        appState.printSharingService.isRunning = false
        appState.printSharingService.networks = []
        appState.printSharingService.boundLPRAddress = ""

        appState.printSharingService.enableLPR = savedEnableLPR
        appState.printSharingService.lprPort = savedLPRPort
        appState.printSharingService.receivedJobs = savedPrintJobs
        appState.printSharingService.selectedJobIndex = savedJobIndex
    }

    /// The Chooser with one network, with zones and with Remote Control.
    private static func captureChooserWindows(appState: AppState, outputDir: URL) async {
        // 1. Classic Mac OS 9 Chooser (AppleShare with On Network + Saved Servers sections)
        appState.savedServerStore.seedDemo([
            SavedServer(
                name: "PowerBook 1400",
                transportType: "tcp",
                host: "192.168.1.42",
                port: 548,
                interface: nil,
                isGuest: false,
                username: "alex",
                lastVolume: "Macintosh HD"
            ),
            SavedServer(
                name: "Macintosh IIci",
                transportType: "ethertalk",
                host: "65280.12.254",
                port: 548,
                interface: "en0",
                isGuest: true,
                username: "",
                lastVolume: "System 7"
            ),
        ])
        appState.links.offInterfaces = []
        let demoNBPEntries: [DiscoveredServer] = [
            DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "*", network: 65280, node: 142, socket: 254, interface: "vmenet0"),
            DiscoveredServer(object: "PowerMac G4", type: "Workstation", zone: "*", network: 65280, node: 142, socket: 4, interface: "vmenet0"),
            DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "*", network: 65280, node: 88, socket: 254, interface: "vmenet0"),
            DiscoveredServer(object: "Quadra 840AV", type: "AFPServer", zone: "*", network: 65280, node: 201, socket: 254, interface: "en0"),
        ]
        appState.discovery.nbp.seedDemo(
            entries: demoNBPEntries,
            statuses: [
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing),
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ]
        )
        appState.discovery.bonjour.seedDemo(servers: [
            BonjourAFPServer(
                serviceName: "Synology NAS",
                resolvedHost: "192.168.1.50",
                port: 548,
                serverName: "Synology NAS",
                supportedUAMs: ["DHX2", "DHCAST128"],
                supportedAFPVersions: ["AFP3.4", "AFP2.2"],
                hasCompatibleUAM: true
            ),
        ])
        appState.discovery.slp.seedDemo(servers: [
            SLPAFPServer(
                serviceName: "AppleShare IP 6.3",
                host: "192.168.1.60",
                port: 548,
                slpVersion: .v2,
                serverName: "AppleShare IP 6.3",
                supportedUAMs: ["2-Way Randnum exchange", "No User Authent"],
                supportedAFPVersions: ["AFP2.2", "AFPVersion 2.1"],
                hasCompatibleUAM: true
            ),
        ])
        if let firstSelectable = appState.chooserServers.rows.firstIndex(where: \.isSelectable) {
            appState.chooserServers.selectedIndex = Int32(firstSelectable)
        } else {
            appState.chooserServers.selectedIndex = -1
        }
        appState.setMainWindowViewMode(.chooser, persist: false)
        appState.showMainWindow = true
        await waitFrames(350)
        await snap("01-chooser.png", in: outputDir)

        // 1b. Classic Mac OS 9 Chooser with routed AppleTalk Zones
        appState.discovery.nbp.seedDemo(
            entries: [
                DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "Engineering", network: 200, node: 88, socket: 254, interface: "en0"),
                DiscoveredServer(object: "Quadra 840AV", type: "AFPServer", zone: "Engineering", network: 200, node: 201, socket: 254, interface: "en0"),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ],
            zones: ["Accounting", "Engineering", "Media Lab", "Twilight"],
            selectedZone: "Engineering"
        )
        if let firstSelectable = appState.chooserServers.rows.firstIndex(where: \.isSelectable) {
            appState.chooserServers.selectedIndex = Int32(firstSelectable)
        }
        await waitFrames(300)
        await snap("01b-chooser-zones.png", in: outputDir)

        // 1c. Classic Mac OS 9 Chooser with Remote Control selected (unified ANA/ARD + Program Linking)
        appState.anaService.seedDemoLab()
        appState.ppcService.isDemoMode = true
        appState.ppcService.hosts = [
            PPCHostEntry(
                host: PPCHost(name: "Lab PowerMac G3", zone: "Computer Lab", address: AppleTalkAddress(network: 100, node: 21, socket: 249)),
                interface: "en0"
            ),
            PPCHostEntry(
                host: PPCHost(name: "Quadra 800", zone: "Computer Lab", address: AppleTalkAddress(network: 100, node: 61, socket: 251)),
                interface: "vmenet0"
            ),
        ]
        appState.selectChooserService(.remoteControl)
        await waitFrames(300)
        await snap("01c-chooser-remote-control.png", in: outputDir)
        appState.selectChooserService(.appleShare)
        appState.anaService.stopAll()
        appState.anaService.machines = []
        appState.anaService.isDemoMode = false
        appState.ppcService.hosts = []
        appState.ppcService.isDemoMode = false

        // Restore zoneless demo state for subsequent captures
        appState.discovery.nbp.seedDemo(
            entries: demoNBPEntries,
            statuses: [
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing),
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ]
        )

        // Reset demo Bonjour & SLP lists for subsequent screenshots
        appState.discovery.bonjour.clearResults()
        appState.discovery.slp.clearResults()
    }

    /// Login, password and volume dialogs.
    private static func captureLoginDialogs(client: AFPClient, appState: AppState, outputDir: URL) async {
        // 7. Login dialog (with Change Password... button enabled when server advertises SupportsChgPwd)
        appState.login.mode = 1
        appState.login.username = "eric"
        appState.login.password = "secret123"
        appState.login.savePassword = true
        appState.login.supportsChangePassword = true
        appState.login.server = ServerSelection(name: "PowerMac G4", transport: .tcp(host: "192.168.1.42", port: 548))
        SetWindowFocus.now("###login_dialog")
        await waitFrames(300)
        await snap("07-login.png", in: outputDir, focusedOnly: true)

        // 7b. Classic Mac OS 9 Change Password modal (FPChangePassword 0x24)
        appState.login.changePassword.oldPassword = "secret123"
        appState.login.changePassword.newPassword = "NewMacOS9Pass!"
        appState.login.changePassword.verifyPassword = "NewMacOS9Pass!"
        appState.login.changePassword.errorMessage = ""
        appState.login.changePassword.promptNote = ""
        appState.login.changePassword.isOpen = true
        SetWindowFocus.now(AfterTalkWindowID.changePassword)
        await waitFrames(300)
        await snap("07b-change-password.png", in: outputDir, focusedOnly: true)
        appState.login.changePassword.isOpen = false
        appState.login.supportsChangePassword = false
        appState.login.server = nil

        // 8. Volume Select dialog
        appState.volumeSelectState = VolumeSelectState(
            client: client,
            serverName: "PowerMac G4",
            machineType: "Macintosh",
            selection: ServerSelection(name: "PowerMac G4", transport: .tcp(host: "192.168.1.42", port: 548)),
            volumes: [("Macintosh HD", false), ("Classic Archive", false), ("Private Drop Box", true)],
            selectedVolumeIndex: 0,
            volumePassword: ""
        )
        SetWindowFocus.now("###volume_select")
        await waitFrames(300)
        await snap("08-volume-select.png", in: outputDir, focusedOnly: true)
        appState.volumeSelectState = nil
    }

    /// The progress window and the alerts for errors, passwords, transfers and quitting.
    private static func captureTransferAlerts(session: BrowserSession, appState: AppState, outputDir: URL) async {
        // 9. Progress dialog (CDEF 5 progress bar in Bondi scheme)
        appState.appearance.selectScheme(3, persist: false) // Bondi
        session.isTransferring = true
        session.transferStatusLabel = "Downloading..."
        session.transferFileName = "Mac OS 9.2.2 Universal.img"
        session.transferProgress = 0.64
        session.transferBytesDone = 412_876_800
        session.transferBytesTotal = 645_120_000
        session.transferRateBytesPerSec = 8_420_000
        SetWindowFocus.now("###progress_\(session.id)")
        await waitFrames(300)
        await snap("09-progress.png", in: outputDir, focusedOnly: true)
        session.isTransferring = false

        // 10. Error Alert dialog (Stop sign + default OK button ring)
        appState.appearance.selectScheme(10, persist: false) // Lavender
        appState.showError(
            title: "The connection could not be made.",
            message: "The AFP server \"Quadra 840AV\" did not respond on EtherTalk interface en0."
        )
        SetWindowFocus.now("###error_alert")
        await waitFrames(300)
        await snap("10-error-alert.png", in: outputDir, focusedOnly: true)
        appState.showErrorAlert = false

        // 10b. Caution alert before a password is sent unencrypted
        let login = Task { await appState.login.confirmCleartextPassword(serverName: "PowerMac G4") }
        await waitFrames(300)
        await snap("10b-cleartext-password-alert.png", in: outputDir, focusedOnly: true)
        appState.login.answerCleartextPasswordPrompt(false)
        _ = await login.value

        // 10c. Caution alert when closing a window would stop its transfer
        session.isTransferring = true
        session.transferFileName = "Mac OS 9.2.2 Universal.img"
        appState.requestClose([session])
        await waitFrames(300)
        await snap("10c-close-during-transfer-alert.png", in: outputDir, focusedOnly: true)
        appState.answerCloseDuringTransferPrompt(false)

        // 10d. The same alert when quitting
        _ = appState.confirmQuit()
        await waitFrames(300)
        await snap("10d-quit-during-transfer-alert.png", in: outputDir, focusedOnly: true)
        appState.answerCloseDuringTransferPrompt(false)
        session.isTransferring = false

        // 10e. The alert when quitting would stop services
        appState.closeDuringTransferPrompt = CloseDuringTransferPrompt(
            quittingWith: [], services: ["AppleShare", "Virtual Printers", "Retro Proxy"]
        )
        await waitFrames(300)
        await snap("10e-quit-with-services-alert.png", in: outputDir, focusedOnly: true)
        appState.answerCloseDuringTransferPrompt(false)

        // 10f. The alert when quitting would stop a backup
        appState.closeDuringTransferPrompt = CloseDuringTransferPrompt(
            quittingWith: [], services: [], backups: ["Quadra 800"]
        )
        await waitFrames(300)
        await snap("10f-quit-during-backup-alert.png", in: outputDir, focusedOnly: true)
        appState.answerCloseDuringTransferPrompt(false)
    }

    /// The Server Address dialog for each transport.
    private static func captureServerAddressDialog(appState: AppState, outputDir: URL) async {
        // 11. Server Address standalone dialog (TCP/IP, LToUDP, and AURP modes)
        appState.browserSessions = []
        appState.showMainWindow = false
        appState.addressDraft.transport = ServerAddressTransport.tcp.rawValue
        appState.addressDraft.host = "192.168.1.42"
        appState.addressDraft.port = "548"
        appState.openServerAddressModal()
        await waitFrames(350)
        await snap("11-server-address.png", in: outputDir, focusedOnly: true)

        appState.addressDraft.transport = ServerAddressTransport.ltoUDP.rawValue
        appState.addressDraft.ltoUDPGroup = LToUDPConstants.defaultMulticastGroup
        appState.addressDraft.ltoUDPPort = "\(LToUDPConstants.defaultPort)"
        appState.addressDraft.ltoUDPTarget = "0.226.251"
        await waitFrames(250)
        await snap("11b-server-address-ltoudp.png", in: outputDir, focusedOnly: true)

        appState.addressDraft.transport = ServerAddressTransport.aurp.rawValue
        appState.addressDraft.aurpPeer = "air.globaltalk.example"
        appState.addressDraft.aurpTarget = "200.42.251"
        await waitFrames(250)
        await snap("11c-server-address-aurp.png", in: outputDir, focusedOnly: true)
        appState.addressDraft.isOpen = false
    }

    /// MacIP, time, proxy and dial-in, with their log windows.
    private static func captureGatewayProxyAndDialInSettings(appState: AppState, outputDir: URL) async {
        // 14b. Settings — MacIP Gateway tab (populated with active Classic Mac leases)
        let savedMacIPSubnet = appState.macIPGatewayService.subnetCIDR
        let savedMacIPDNS = appState.macIPGatewayService.dnsServer
        appState.macIPGatewayService.seedDemo(interfaces: ["en0", LToUDPConstants.interfaceString()])
        appState.selectedSettingsPane = .macIP
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("14b-macip-settings.png", in: outputDir, focusedOnly: true)
        appState.macIPGatewayService.clearDemo()
        appState.macIPGatewayService.subnetCIDR = savedMacIPSubnet
        appState.macIPGatewayService.dnsServer = savedMacIPDNS

        // 14c. Settings — Network Time Server tab (TimeLord ATP + SNTP/NTP)
        let savedTimePort = appState.timeServerService.sntpPortText
        appState.timeServerService.seedDemo(interfaces: ["en0", LToUDPConstants.interfaceString()])
        appState.selectedSettingsPane = .time
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("14c-time-settings.png", in: outputDir, focusedOnly: true)
        appState.timeServerService.clearDemo()
        appState.timeServerService.sntpPortText = savedTimePort

        // 14d. Settings — Retro Proxy & TLS Bridge tab + dedicated Retro Proxy Log window
        appState.retroProxyService.seedDemo(mode: .retro)
        appState.selectedSettingsPane = .proxy
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("14d-proxy-settings.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false

        appState.retroProxyService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.retroProxyService.activityWindow.id)
        await waitFrames(300)
        await snap("14e-proxy-log.png", in: outputDir, focusedOnly: true)
        appState.retroProxyService.activityWindow.isOpen = false
        appState.retroProxyService.clearDemo()
        appState.showSettings = true

        // 14f. Settings — Dial-In (ARAP) tab + dedicated Dial-In Activity monitor window
        appState.arapService.seedDemo(active: true)
        appState.selectedSettingsPane = .dialIn
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("14f-arap-settings.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false

        appState.arapService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.arapService.activityWindow.id)
        await waitFrames(300)
        await snap("14g-arap-activity.png", in: outputDir, focusedOnly: true)
        appState.arapService.activityWindow.isOpen = false
        appState.arapService.clearDemo()
        appState.showSettings = true
    }

    /// Finder, NetBoot and appearance settings.
    private static func captureFinderNetBootAndAppearanceSettings(appState: AppState, outputDir: URL) async {
        // 15. Settings — Finder tab
        appState.selectedSettingsPane = .finder
        await waitFrames(300)
        await snap("15-finder-integration.png", in: outputDir, focusedOnly: true)

        // 15a. Settings — NetBoot tab + dedicated NetBoot Activity monitor window
        appState.netBootService.seedDemo(withNetBoot1: false)
        appState.selectedSettingsPane = .netBoot
        await waitFrames(300)
        await snap("15a-settings-netboot.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false

        appState.netBootService.seedDemo(withNetBoot1: true)
        appState.netBootService.activityFilterIndex = 0
        appState.netBootService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.netBootService.activityWindow.id)
        await waitFrames(300)
        await snap("15aa-netboot-activity.png", in: outputDir, focusedOnly: true)
        appState.netBootService.activityWindow.isOpen = false
        appState.netBootService.clearDemo()
        appState.showSettings = true

        // 15b. Settings — Application -> Appearance tab (with color swatches!)
        appState.selectedSettingsPane = .appearance
        appState.selectedApplicationSettingsTab = 1
        await waitFrames(300)
        await snap("15b-settings-appearance.png", in: outputDir, focusedOnly: true)
        appState.selectedApplicationSettingsTab = 0
        appState.showSettings = false
    }

    /// Mounted volumes, AppleTalk Tools and the router window.
    private static func captureMountsToolsAndRouter(appState: AppState, outputDir: URL) async {
        // 16. Mounted Volumes (with sample mounted volumes to show 4-column Geneva table)
        appState.fskitService.mountedVolumes = [
            MountedVolumeEntry(
                id: "1", name: "Macintosh HD", sourceURL: "aft://eric@192.168.1.42:548/Macintosh%20HD",
                serverHost: "192.168.1.42", mountPoint: URL(fileURLWithPath: "/tmp/afp1"),
                isReadOnly: false, totalBytes: 4_294_967_296, freeBytes: 2_847_391_744
            ),
            MountedVolumeEntry(
                id: "2", name: "Classic Archive", sourceURL: "aft+at://vmenet0/65280.226.251/Classic%20Archive",
                serverHost: "65280.226.251", mountPoint: URL(fileURLWithPath: "/tmp/afp2"),
                isReadOnly: true, totalBytes: 1_073_741_824, freeBytes: 412_316_860
            ),
        ]
        appState.fskitService.selectedMountID = "1"
        appState.showMountedVolumes = true
        SetWindowFocus.now(AfterTalkWindowID.mountedVolumes)
        await waitFrames(300)
        await snap("16-mounted-volumes.png", in: outputDir, focusedOnly: true)
        appState.fskitService.mountedVolumes = []
        appState.fskitService.selectedMountID = nil
        appState.showMountedVolumes = false

        // 17. AppleTalk Tools — InterPoll Zones & NBP Inspector + Live AEP Echo Test
        let inspectorIface = appState.links.defaultInterface.isEmpty ? "vmenet0" : appState.links.defaultInterface
        appState.resolverService.selectedInterface = inspectorIface
        appState.networkInspector.seedDemo(interface: inspectorIface)
        appState.resolverService.selectedTabIndex = 0
        appState.showAppleTalkTools = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkTools)
        await waitFrames(300)
        await snap("17-appletalk-tools.png", in: outputDir, focusedOnly: true)

        // 17c. AppleTalk Tools — Ping (AEP)
        appState.pingService.seedDemo()
        appState.resolverService.selectedTabIndex = 4
        await waitFrames(300)
        await snap("17c-appletalk-ping.png", in: outputDir, focusedOnly: true)
        appState.pingService.clear()

        // 17d. AppleTalk Tools — Packet Monitor
        appState.packetMonitor.seedDemo(interface: inspectorIface)
        appState.resolverService.selectedTabIndex = 5
        await waitFrames(300)
        await snap("17d-packet-monitor.png", in: outputDir, focusedOnly: true)
        appState.packetMonitor.clear()
        appState.networkInspector.clearDemo()
        appState.resolverService.selectedTabIndex = 0
        appState.showAppleTalkTools = false

        // 17c. Router Activity (Ports, Routing Table, Zones, Log)
        let routerIface = appState.links.defaultInterface.isEmpty ? "en0" : appState.links.defaultInterface
        appState.routerService.seedDemo(primaryInterface: routerIface)
        appState.routerService.selectedTabIndex = 0
        appState.routerService.activityWindow.isOpen = true
        SetWindowFocus.now(appState.routerService.activityWindow.id)
        await waitFrames(300)
        await snap("17c-router-ports.png", in: outputDir, focusedOnly: true)
        appState.routerService.selectedTabIndex = 1
        await waitFrames(250)
        await snap("17d-router-routes.png", in: outputDir, focusedOnly: true)
        appState.routerService.selectedTabIndex = 2
        await waitFrames(250)
        await snap("17e-router-zones.png", in: outputDir, focusedOnly: true)
        appState.routerService.selectedTabIndex = 3
        await waitFrames(250)
        await snap("17f-router-log.png", in: outputDir, focusedOnly: true)
        appState.routerService.selectedTabIndex = 4
        await waitFrames(250)
        await snap("17g-router-firewall.png", in: outputDir, focusedOnly: true)
        appState.routerService.clearDemo()
        appState.routerService.activityWindow.isOpen = false
    }

    /// The helper monitor and the compact toolbar.
    private static func captureHelperMonitorAndToolbar(appState: AppState, outputDir: URL) async {
        // 18. Helper Monitor (with sample active AFP TCP / AppleTalk sessions)
        appState.helperMonitor.isConnected = true
        appState.helperMonitor.connectionCount = 2
        appState.helperMonitor.activeConnections = [
            HelperConnectionRow(id: "dsi-01", transportType: "dsi", serverAddress: "192.168.1.42:548", connectedAt: Date().addingTimeInterval(-310), isSessionOpen: true),
            HelperConnectionRow(id: "ddp-02", transportType: "ddp", serverAddress: "vmenet0 (65280.226.251)", connectedAt: Date().addingTimeInterval(-95), isSessionOpen: true),
        ]
        appState.showHelperMonitor = true
        SetWindowFocus.now(AfterTalkWindowID.helperMonitor)
        await waitFrames(300)
        await snap("18-helper-monitor.png", in: outputDir, focusedOnly: true)
        appState.helperMonitor.isConnected = false
        appState.helperMonitor.activeConnections = []
        appState.showHelperMonitor = false

        // 19. Zoom-Collapsed AfterTalk Compact Toolbar Mode
        appState.setMainWindowCompact(true, persist: false)
        appState.showMainWindow = true
        SetWindowFocus.now(AfterTalkWindowID.main)
        await waitFrames(300)
        await snap("19-toolbar.png", in: outputDir, focusedOnly: true)

        // 19b. Compact Toolbar with open Finder Platinum MDEF 0 dropdown menu
        appState.demoOpenToolbarPopupID = "##bevel_menu_tb_finder"
        await waitFrames(350)
        await snap("19b-toolbar-menu.png", in: outputDir, focusedOnly: false)
        appState.showMainWindow = false
    }

    /// Focused capture sequence for the Classic Mac OS 9 AppleShare "Change Password..."
    /// flow in `LoginScreen` and `ChangePasswordDialog` (`FPChangePassword`, `0x24`, #91).
    static func runChangePasswordCaptureSequence(appState: AppState, outputDir: URL) async {
        await waitFrames(400)
        appState.appearance.selectScheme(10, persist: false) // Lavender Platinum
        appState.showMainWindow = false

        let demoServer = ServerSelection(
            name: "PowerMac G4",
            transport: .tcp(host: "192.168.1.42", port: 548)
        )

        // 1. LoginScreen with "Change Password..." enabled on the left of the button bar
        appState.login.mode = 1
        appState.login.username = "eric"
        appState.login.password = "secret123"
        appState.login.savePassword = true
        appState.login.supportsChangePassword = true
        appState.login.statusNote = ""
        appState.login.server = demoServer
        appState.login.changePassword.isOpen = false
        SetWindowFocus.now(AfterTalkWindowID.login)
        await waitFrames(350)
        await snap("01-login-change-password-button.png", in: outputDir, focusedOnly: true)

        // 2. Period-authentic Mac OS 9 Platinum "Change Password" modal dialog
        appState.login.changePassword.oldPassword = "secret123"
        appState.login.changePassword.newPassword = "NewMacOS9Pass!"
        appState.login.changePassword.verifyPassword = "NewMacOS9Pass!"
        appState.login.changePassword.errorMessage = ""
        appState.login.changePassword.promptNote = ""
        appState.login.changePassword.isOpen = true
        SetWindowFocus.now(AfterTalkWindowID.changePassword)
        await waitFrames(350)
        await snap("02-change-password-modal.png", in: outputDir, focusedOnly: true)

        appState.login.changePassword.isOpen = false
        appState.login.supportsChangePassword = false
        appState.login.server = nil
        await waitFrames(150)
        Application.quit()
    }

}
