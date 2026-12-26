// ScreenshotCapture.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture driver for documentation and visual QA.
// Only active when the AFTERTALK_CAPTURE_DIR environment variable is set.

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
import RetroProxy
import ClassicMacArchives
import Utilities

private actor DemoNoOpAFPTransport: AFPTransport {
    func connect() async throws {}
    func disconnect() async {}
    func getServerStatus() async throws -> Data { Data() }
    func openSession() async throws {}
    func sendAFPCommand(_ commandData: Data) async throws -> Data { Data() }
    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data { Data() }
}

@MainActor
enum ScreenshotCapture {
    static func startIfRequested(appState: AppState) {
        if ProcessInfo.processInfo.environment["AFTERTALK_WAYLAND_DEMO"] == "1" {
            appState.hasAutoStartedDiscovery = true
            Task { @MainActor in
                await setupMultiWindowDemo(appState: appState)
            }
            return
        }
        guard let dirPath = ProcessInfo.processInfo.environment["AFTERTALK_CAPTURE_DIR"],
              !dirPath.isEmpty else {
            return
        }
        appState.hasAutoStartedDiscovery = true
        let outputDir = URL(fileURLWithPath: dirPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        Task { @MainActor in
            if ProcessInfo.processInfo.environment["AFTERTALK_P2P_CAPTURE"] == "1" {
                await runP2PCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_SERVER_MESSAGES_CAPTURE"] == "1" {
                await runServerMessagesCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_VIEWERS_CAPTURE"] == "1" {
                await runRichViewersCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_ARCHIVES_CAPTURE"] == "1" {
                await runArchivesCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_FUSE_CAPTURE"] == "1" {
                await runFuseSettingsCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_ROUTER_CAPTURE"] == "1" {
                await runRouterCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_PROXY_CAPTURE"] == "1" {
                await runProxyCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_INSPECTOR_CAPTURE"] == "1" {
                await runInspectorCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_TASHTALK_CAPTURE"] == "1" {
                await runTashTalkCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_MACIP_CAPTURE"] == "1" {
                await runMacIPCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_TIME_CAPTURE"] == "1" {
                await runTimeCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_PACKET_MONITOR_CAPTURE"] == "1" {
                await runPacketMonitorCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_PING_CAPTURE"] == "1" {
                await runPingCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_LPR_CAPTURE"] == "1" {
                await runLPRPrintingCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_LIVE_PAP_CAPTURE"] == "1" {
                await runLivePAPCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_LIVE_HERO"] == "1" {
                await runLiveHeroCaptureSequence(appState: appState, outputDir: outputDir)
            } else if ProcessInfo.processInfo.environment["AFTERTALK_HERO_CAPTURE"] == "1" {
                await runHeroCaptureSequence(appState: appState, outputDir: outputDir)
            } else {
                await runCaptureSequence(appState: appState, outputDir: outputDir)
            }
        }
    }

    /// Capture visual QA screenshots of non-intrusive inline Platinum AFP server
    /// message banners, shutdown countdown warning banner, and Connection & Volume Info history.
    private static func runServerMessagesCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.discoveryError = ""
        appState.showToolbar = false
        appState.showChooser = false

        let baseDate = Date(timeIntervalSince1970: 1_728_246_480)
        let demoItems: [AFPFileInfo] = [
            makeDemoItem(nodeID: 10, parentID: 2, name: "Applications", isDir: true, label: 5, loc: (24, 18), offspring: 12, modDate: baseDate),
            makeDemoItem(nodeID: 11, parentID: 2, name: "Documents", isDir: true, label: 7, loc: (132, 18), offspring: 4, modDate: baseDate),
            makeDemoItem(nodeID: 12, parentID: 2, name: "System Folder", isDir: true, label: 0, loc: (240, 18), offspring: 24, modDate: baseDate),
            makeDemoItem(nodeID: 13, parentID: 2, name: "Utilities", isDir: true, label: 2, loc: (348, 18), offspring: 8, modDate: baseDate),
            makeDemoItem(nodeID: 14, parentID: 2, name: "Read Me First", isDir: false, type: "TEXT", creator: "ttxt", label: 0, loc: (24, 102), dataLen: 1120, modDate: baseDate),
            makeDemoItem(nodeID: 15, parentID: 2, name: "SimpleText", isDir: false, type: "APPL", creator: "ttxt", label: 0, loc: (132, 102), dataLen: 4096, rsrcLen: 1837, modDate: baseDate),
            makeDemoItem(nodeID: 16, parentID: 2, name: "Backup Archive.sit", isDir: false, type: "SITD", creator: "SIT!", label: 6, loc: (240, 102), dataLen: 842_240, modDate: baseDate),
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
        volInfo.freeBytes = 1_610_612_736
        session.volumeInfo = volInfo

        var dirFI = FinderInfo(isDirectory: true)
        dirFI.windowRect = (top: 80, left: 80, bottom: 440, right: 660)
        session.directoryFinderInfo = dirFI
        session.items = demoItems
        session.rebuildListRows()
        session.viewMode = .icon
        session.selectedNodeIDs = [15]

        let notices = appState.noticeState(for: client, serverName: "Quadra 800")
        notices.machineType = "Macintosh Quadra 800"
        notices.afpVersionString = "AFP 2.2"

        appState.browserSessions = [session]
        SetWindowFocus.now("###browser_\(session.id)")

        // 1. Login greeting / info banner
        notices.record(AFPServerNotice(
            kind: .loginMessage("Welcome to Quadra 800 AppleShare! Nightly backups run at 11:00 PM."),
            receivedAt: Date().addingTimeInterval(-180)
        ))
        await waitFrames(350)
        await snap("01-finder-login-greeting-banner.png", in: outputDir, focusedOnly: true)

        // 2. Shutdown warning banner (dismiss info banner first to show standalone shutdown banner)
        notices.dismissInfoBanner()
        notices.record(AFPServerNotice(
            kind: .shutdownWarning(
                minutes: 5,
                isUserDisconnect: false,
                message: "Scheduled SCSI disk maintenance. Please save open documents."
            ),
            receivedAt: Date(),
            attentionCode: AFPAttentionCode(rawValue: 0xA005)
        ))
        await waitFrames(350)
        await snap("02-finder-shutdown-banner.png", in: outputDir, focusedOnly: true)

        // 3. Both shutdown warning + live broadcast message stacked cleanly in List View
        session.viewMode = .list
        notices.record(AFPServerNotice(
            kind: .serverMessage("Please copy any urgent files to PowerMac G4 before shutdown."),
            receivedAt: Date().addingTimeInterval(5),
            attentionCode: AFPAttentionCode(rawValue: 0x2000)
        ))
        await waitFrames(350)
        await snap("03-finder-stacked-banners-list.png", in: outputDir, focusedOnly: true)

        // 4. Connection & Volume Info window showing full Server Messages history (including dismissed greeting)
        appState.openConnectionInfo(for: session)
        await waitFrames(350)
        await snap("04-connection-info-message-history.png", in: outputDir, focusedOnly: true)

        PlatformBridge.exitProcess(0)
    }

    /// Populates a live multi-window demo desktop (Finder resizable + Chooser/Get Info/Toolbar fixed-size
    /// + overflowing Toolbar dropdown menu) without exiting, for interactive or Sway/Wayland QA.
    private static func setupMultiWindowDemo(appState: AppState) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.slpBrowser.clearResults()
        appState.discoveryError = ""

        appState.appleTalkBrowsingMode = 1
        appState.browseScope = .automatic
        appState.nbpBrowser.seedDemo(
            entries: [
                DiscoveredServer(object: "Quadra 800", type: "AFPServer", zone: "Engineering", network: 200, node: 42, socket: 250, interface: "eth0"),
                DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "Engineering", network: 200, node: 88, socket: 254, interface: "eth0"),
                DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "Engineering", network: 200, node: 142, socket: 254, interface: "eth0"),
            ],
            statuses: [InterfaceBrowseStatus(interface: "eth0", state: .browsing)],
            zones: ["Accounting", "Engineering", "Media Lab", "Twilight"],
            selectedZone: "Engineering"
        )
        if let q800Idx = appState.chooserRows.firstIndex(where: { $0.liveDisplayName == "Quadra 800" }) {
            appState.selectedChooserIndex = Int32(q800Idx)
        }
        appState.syncChooserSelectionIDFromIndex()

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
        appState.showChooser = true
        appState.showToolbar = true
        if let simpleText = demoItems.first(where: { $0.nodeID == 15 }) {
            appState.openGetInfo(item: simpleText, session: session)
        }

        if ProcessInfo.processInfo.environment["AFTERTALK_WAYLAND_DEMO_POPUP"] == "1" {
            await waitFrames(800)
            SetWindowFocus.now(AfterTalkWindowID.toolbar)
            await waitFrames(300)
            appState.demoOpenToolbarPopupID = "##bevel_menu_tb_chooser"
        }
    }

    private static func waitFrames(_ milliseconds: Int = 250) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    private static func snap(_ name: String, in dir: URL, focusedOnly: Bool = false) async {
        let url = dir.appendingPathComponent(name)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Application.requestSnapshot(to: url, focusedOnly: focusedOnly) {
                cont.resume()
            }
        }
    }

    private static func readXattr(_ path: String, name: String) -> Data? {
        PlatformBridge.readXattr(path, name: name)
    }

    /// Build a valid Classic Mac OS Resource Fork binary blob with icl8, ICN#, STR#, and vers
    /// so visual QA screenshots always show a populated ResEdit browser even without /tmp/aft-demo.
    private static func buildDemoResourceFork() -> Data {
        func appendBE16(_ d: inout Data, _ v: UInt16) {
            d.append(UInt8((v >> 8) & 0xFF))
            d.append(UInt8(v & 0xFF))
        }
        func appendBE32(_ d: inout Data, _ v: UInt32) {
            d.append(UInt8((v >> 24) & 0xFF))
            d.append(UInt8((v >> 16) & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF))
            d.append(UInt8(v & 0xFF))
        }

        // 32x32 8-bit Classic Mac palette document icon (icl8)
        var icl8 = Data(count: 1024)
        for y in 0..<32 {
            for x in 0..<32 {
                let inPage = x >= 5 && x <= 26 && y >= 2 && y <= 29
                let inFold = x >= 20 && y <= 8 && (x - 20) > (y - 2)
                var idx: UInt8 = 0 // white
                if inPage && !inFold {
                    let onBorder = (x == 5 || x == 26 || y == 2 || y == 29)
                        || (x >= 20 && y == 8) || (x == 20 && y <= 8)
                    if onBorder {
                        idx = 255 // black
                    } else if y >= 11 && y <= 24 && (y % 3 == 0) && x >= 9 && x <= 22 {
                        idx = 247 // dark gray text lines
                    } else if x >= 21 && y <= 7 {
                        idx = 245 // light gray fold shadow
                    } else {
                        idx = 0 // crisp white page
                    }
                }
                icl8[y * 32 + x] = idx
            }
        }

        // 32x32 1-bit icon + mask (ICN# = 128 + 128 bytes)
        var icnSharp = Data(count: 256)
        for y in 0..<32 {
            for x in 0..<32 {
                let inPage = x >= 5 && x <= 26 && y >= 2 && y <= 29
                let inFold = x >= 20 && y <= 8 && (x - 20) > (y - 2)
                if inPage && !inFold {
                    let byteIdx = y * 4 + (x / 8)
                    let bit: UInt8 = 0x80 >> (x % 8)
                    icnSharp[128 + byteIdx] |= bit // mask
                    if x == 5 || x == 26 || y == 2 || y == 29 {
                        icnSharp[byteIdx] |= bit // outline
                    }
                }
            }
        }

        // STR# resource: 3 Pascal strings
        var strList = Data()
        appendBE16(&strList, 3)
        for s in ["SimpleText Document", "Mac OS 9.2.2", "AfterTalk Resource Browser"] {
            let bytes = Array(s.utf8)
            strList.append(UInt8(bytes.count))
            strList.append(contentsOf: bytes)
        }

        // vers resource (major=1, minor=4, stage=0x80 final, nonRel=0, region=0)
        var vers = Data([0x01, 0x40, 0x80, 0x00, 0x00, 0x00])
        for s in ["1.4", "SimpleText 1.4, Copyright 1999 Apple Computer, Inc."] {
            let bytes = Array(s.utf8)
            vers.append(UInt8(bytes.count))
            vers.append(contentsOf: bytes)
        }

        let demoSnd = buildDemoSoundResource()
        let demoPICT = buildDemoPICTResource()
        let (demoStylText, demoStyl) = buildDemoSimpleTextPair()

        struct Entry { let type: String; let id: Int16; let name: String; let data: Data }
        let entries: [Entry] = [
            Entry(type: "ICN#", id: 128, name: "Application Icon", data: icnSharp),
            Entry(type: "icl8", id: 128, name: "Color Icon", data: icl8),
            Entry(type: "PICT", id: 128, name: "Platinum Banner", data: demoPICT),
            Entry(type: "snd ", id: 128, name: "Sosumi Chime", data: demoSnd),
            Entry(type: "STR#", id: 128, name: "Dialog Strings", data: strList),
            Entry(type: "styl", id: 128, name: "Read Me Styles", data: demoStyl),
            Entry(type: "TEXT", id: 128, name: "Read Me", data: demoStylText),
            Entry(type: "vers", id: 1, name: "Version", data: vers),
        ]

        var dataSec = Data()
        var dataOffsets: [UInt32] = []
        for e in entries {
            dataOffsets.append(UInt32(dataSec.count))
            appendBE32(&dataSec, UInt32(e.data.count))
            dataSec.append(e.data)
        }

        var nameSec = Data()
        var nameOffsets: [Int16] = []
        for e in entries {
            nameOffsets.append(Int16(nameSec.count))
            let bytes = Array(e.name.utf8)
            nameSec.append(UInt8(bytes.count))
            nameSec.append(contentsOf: bytes)
        }

        // Group by type (all 4 types are distinct here, count = 1 each)
        var typeList = Data()
        appendBE16(&typeList, UInt16(entries.count - 1))
        let typeListLen = 2 + entries.count * 8
        var refList = Data()
        for (i, e) in entries.enumerated() {
            typeList.append(contentsOf: Array(e.type.utf8.prefix(4)))
            appendBE16(&typeList, 0) // 1 resource of this type
            appendBE16(&typeList, UInt16(typeListLen + i * 12))

            appendBE16(&refList, UInt16(bitPattern: e.id))
            appendBE16(&refList, UInt16(bitPattern: nameOffsets[i]))
            let off = dataOffsets[i]
            refList.append(0x00) // attrs
            refList.append(UInt8((off >> 16) & 0xFF))
            refList.append(UInt8((off >> 8) & 0xFF))
            refList.append(UInt8(off & 0xFF))
            appendBE32(&refList, 0)
        }

        let dataOffset: UInt32 = 256
        let dataLen = UInt32(dataSec.count)
        let mapOffset = dataOffset + dataLen
        let mapHeaderLen = 28
        let nameListOffset = UInt16(mapHeaderLen + typeList.count + refList.count)
        let mapLen = UInt32(Int(nameListOffset) + nameSec.count)

        var header = Data()
        appendBE32(&header, dataOffset)
        appendBE32(&header, mapOffset)
        appendBE32(&header, dataLen)
        appendBE32(&header, mapLen)

        var file = header
        file.append(Data(count: 256 - header.count))
        file.append(dataSec)

        // Resource map
        file.append(header)
        file.append(Data(count: 8)) // reserved handle + refNum + attrs
        appendBE16(&file, UInt16(mapHeaderLen))
        appendBE16(&file, nameListOffset)
        file.append(typeList)
        file.append(refList)
        file.append(nameSec)
        return file
    }

    private static let demoReadmeText = """
    AfterTalk — AppleTalk & AFP for Modern macOS
    ============================================

    Welcome to AfterTalk!

    AfterTalk lets you connect directly to Classic Macintosh file servers
    running System 7, Mac OS 8, and Mac OS 9 over native EtherTalk (AppleTalk)
    or AFP over TCP/IP.

    Highlights:
      • Browse classic AppleShare volumes in authentic Platinum Icon & List views
      • Inspect Classic Mac Type/Creator codes, Finder labels, and resource forks
      • Mount AFP volumes directly into macOS Finder using Finder Integration
      • Share local folders back to Classic Macs with built-in File Sharing

    Keyboard Shortcuts:
      Cmd+K   Open Chooser
      Cmd+,   Open Settings
      Cmd+I   Get Info on selected item
      Cmd+R   Refresh folder contents
    """

    private static func makeDemoItem(
        nodeID: UInt32,
        parentID: UInt32,
        name: String,
        isDir: Bool,
        type: String = "",
        creator: String = "",
        label: Int = 0,
        loc: (h: Int16, v: Int16) = (0, 0),
        dataLen: Int64 = 0,
        rsrcLen: Int64 = 0,
        offspring: UInt16 = 0,
        modDate: Date
    ) -> AFPFileInfo {
        var fi = FinderInfo(isDirectory: isDir)
        if !isDir {
            fi.fileType = Utilities.FourCharCode(type)
            fi.creator = Utilities.FourCharCode(creator)
        }
        fi.finderFlags.setLabelColor(label)
        fi.location = (v: loc.v, h: loc.h)

        var info = AFPFileInfo()
        info.nodeID = nodeID
        info.parentDirectoryID = parentID
        info.isDirectory = isDir
        info.name = name
        info.dataForkLength = dataLen
        info.resourceForkLength = rsrcLen
        info.offspringCount = offspring
        info.creationDate = modDate.addingTimeInterval(-86400 * 14)
        info.modificationDate = modDate
        info.finderInfo = fi
        return info
    }

    /// Live end-to-end two-way PAP printing QA & screenshot capture:
    /// Direction A: Chooser (LaserWriter) discovers live external PAP server, queries PAP status, sends a real print job.
    /// Direction B: Settings -> Printing starts GUI Virtual LaserWriter, receives live jobs from external CLI, captures UI.
    private static func runLivePAPCaptureSequence(appState: AppState, outputDir: URL) async {
        let env = ProcessInfo.processInfo.environment
        let iface = env["AFTERTALK_PAP_IFACE"] ?? "vmenet0"
        let targetPrinter = env["AFTERTALK_PAP_TARGET_PRINTER"] ?? "LaserWriter 16/600 PS"
        let sendFile = env["AFTERTALK_PAP_SEND_FILE"] ?? ""
        let serverName = env["AFTERTALK_PAP_SERVER_NAME"] ?? "AfterTalk Virtual LW"
        let serverOutDir = env["AFTERTALK_PAP_SERVER_OUT_DIR"] ?? outputDir.appendingPathComponent("received").path
        let expectedJobs = Int(env["AFTERTALK_PAP_EXPECTED_JOBS"] ?? "2") ?? 2

        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.showToolbar = false
        appState.showChooser = true
        appState.appleTalkBrowsingMode = 1
        appState.setBrowseScope(.interface(iface))
        appState.selectChooserService(.laserWriter)
        appState.startDiscovery()
        SetWindowFocus.now(AfterTalkWindowID.chooser)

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
        appState.showChooser = false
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

        // Also capture the Toolbar with the AppleShare & Printing menu open!
        appState.showSettings = false
        appState.showToolbar = true
        SetWindowFocus.now(AfterTalkWindowID.toolbar)
        await waitFrames(300)
        await snap("04-toolbar-printing-active.png", in: outputDir, focusedOnly: true)

        appState.printSharingService.stop()
        await waitFrames(300)
        PlatformBridge.exitProcess(0)
    }

    /// Capture the exact window set used for the README hero composite matching QEMU Mac OS 8.1 (Quadra 800).
    private static func runLiveHeroCaptureSequence(appState: AppState, outputDir: URL) async {
        let env = ProcessInfo.processInfo.environment
        let targetName = env["AFTERTALK_LIVE_SERVER"] ?? "Quadra 800"
        let user = env["AFTERTALK_LIVE_USER"] ?? "eric"
        let pass = env["AFTERTALK_LIVE_PASSWORD"] ?? "test1234"
        let volumeName = env["AFTERTALK_LIVE_VOLUME"] ?? "Macintosh HD"

        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.showToolbar = false
        appState.showChooser = true
        appState.appleTalkBrowsingMode = 1
        appState.startDiscovery()
        SetWindowFocus.now(AfterTalkWindowID.chooser)

        // Wait up to 12 seconds for live NBP discovery of target server
        var discovered: DiscoveredServer? = nil
        for _ in 0..<60 {
            await waitFrames(200)
            if let hit = appState.discoveredServers.first(where: { $0.object == targetName }) {
                discovered = hit
                break
            }
        }

        if let hit = discovered {
            print("[LIVE] Discovered \(hit.object) at \(hit.addressString) on \(hit.interface)")
            if let idx = appState.chooserRows.firstIndex(where: { $0.liveDisplayName == hit.object }) {
                appState.selectedChooserIndex = Int32(idx)
                appState.syncChooserSelectionIDFromIndex()
            }
        } else {
            print("[LIVE] Failed to discover \(targetName)")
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
            // Keep all 4 live Platinum windows visible simultaneously on the real desktop!
            appState.showChooser = true
            appState.showToolbar = true
            if let targetInfoItem {
                appState.openGetInfo(item: targetInfoItem, session: session)
            }
            await waitFrames(800)

            // Arrange balanced non-overlapping layout alongside QEMU (left at x=52..852, y=132..756)
            SetWindowPosition.now("###browser_\(session.id)", x: 898, y: 132)
            SetWindowPosition.now(AfterTalkWindowID.toolbar, x: 52, y: 792)
            SetWindowPosition.now(AfterTalkWindowID.chooser, x: 898, y: 516)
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

        // Capture Toolbar
        for s in appState.browserSessions { s.isOpen = false }
        appState.browserSessions = []
        appState.showToolbar = true
        SetWindowFocus.now(AfterTalkWindowID.toolbar)
        await waitFrames(300)
        await snap("live-toolbar.png", in: outputDir, focusedOnly: true)

        PlatformBridge.exitProcess(0)
    }

    private static func runHeroCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.slpBrowser.clearResults()
        appState.discoveryError = ""
        appState.showToolbar = false
        appState.showChooser = false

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
        appState.showChooser = true
        SetWindowFocus.now(AfterTalkWindowID.chooser)
        await waitFrames(350)
        await snap("hero-chooser.png", in: outputDir, focusedOnly: true)
        appState.showChooser = false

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

        // 4. Floating AfterTalk Platinum Toolbar Palette
        appState.showToolbar = true
        SetWindowFocus.now(AfterTalkWindowID.toolbar)
        await waitFrames(300)
        await snap("hero-toolbar.png", in: outputDir, focusedOnly: true)
        appState.showToolbar = false

        PlatformBridge.exitProcess(0)
    }

    private static func runCaptureSequence(appState: AppState, outputDir: URL) async {
        // Ensure Lavender scheme initially
        appState.selectScheme(10)
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.slpBrowser.clearResults()
        appState.discoveryError = ""
        appState.showToolbar = false

        // 1. Classic Mac OS 9 Chooser (AppleShare with On Network + Saved Servers sections)
        appState.appleTalkBrowsingMode = 1
        appState.browseScope = .automatic
        let demoNBPEntries: [DiscoveredServer] = [
            DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "*", network: 65280, node: 142, socket: 254, interface: "vmenet0"),
            DiscoveredServer(object: "PowerMac G4", type: "Workstation", zone: "*", network: 65280, node: 142, socket: 4, interface: "vmenet0"),
            DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "*", network: 65280, node: 88, socket: 254, interface: "vmenet0"),
            DiscoveredServer(object: "Quadra 840AV", type: "AFPServer", zone: "*", network: 65280, node: 201, socket: 254, interface: "en0"),
        ]
        appState.nbpBrowser.seedDemo(
            entries: demoNBPEntries,
            statuses: [
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing),
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ]
        )
        appState.bonjourBrowser.seedDemo(servers: [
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
        appState.slpBrowser.seedDemo(servers: [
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
        if let firstSelectable = appState.chooserRows.firstIndex(where: \.isSelectable) {
            appState.selectedChooserIndex = Int32(firstSelectable)
        } else {
            appState.selectedChooserIndex = -1
        }
        appState.syncChooserSelectionIDFromIndex()
        appState.showChooser = true
        await waitFrames(350)
        await snap("01-chooser.png", in: outputDir)

        // 1b. Classic Mac OS 9 Chooser with routed AppleTalk Zones
        appState.nbpBrowser.seedDemo(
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
        if let firstSelectable = appState.chooserRows.firstIndex(where: \.isSelectable) {
            appState.selectedChooserIndex = Int32(firstSelectable)
        }
        appState.syncChooserSelectionIDFromIndex()
        await waitFrames(300)
        await snap("01b-chooser-zones.png", in: outputDir)
        // Restore zoneless demo state for subsequent captures
        appState.nbpBrowser.seedDemo(
            entries: demoNBPEntries,
            statuses: [
                InterfaceBrowseStatus(interface: "vmenet0", state: .browsing),
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ]
        )

        // Reset demo Bonjour & SLP lists for subsequent screenshots
        appState.bonjourBrowser.clearResults()
        appState.slpBrowser.clearResults()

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
            return demoReadmeText.data(using: .macOSRoman) ?? Data(demoReadmeText.utf8)
        }()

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

        appState.showChooser = false
        appState.browserSessions = [session]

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
        if let appItem = demoItems.first(where: { $0.nodeID == 21 }) {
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

        // 6. Text Viewer + Bondi Platinum Appearance Scheme!
        appState.selectScheme(3) // Bondi
        session.textViewerFileName = "Read Me First"
        session.textViewerRawData = readmeData
        session.textViewerTotalSize = Int64(readmeData.count)
        session.textViewerEncoding = 1 // MacRoman
        session.decodeTextViewerContent()
        session.showTextViewer = true
        SetWindowFocus.now("###textviewer_\(session.id)")
        await waitFrames(350)
        await snap("06-text-viewer-bondi.png", in: outputDir, focusedOnly: true)
        session.closeContentViewer()

        // Extra visual audit shots when AFTERTALK_AUDIT_ALL=1
        if ProcessInfo.processInfo.environment["AFTERTALK_AUDIT_ALL"] == "1" {
            appState.selectScheme(10) // Lavender

            // 7. Login dialog
            appState.loginMode = 1
            appState.username = "eric"
            appState.password = "secret123"
            appState.savePassword = true
            appState.loginServer = ServerSelection(name: "PowerMac G4", transport: .tcp(host: "192.168.1.42", port: 548))
            SetWindowFocus.now("###login_dialog")
            await waitFrames(300)
            await snap("07-login.png", in: outputDir, focusedOnly: true)
            appState.loginServer = nil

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

            // 9. Progress dialog (CDEF 5 progress bar in Bondi scheme)
            appState.selectScheme(3) // Bondi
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
            appState.selectScheme(10) // Lavender
            appState.showError(
                title: "The connection could not be made.",
                message: "The AFP server \"Quadra 840AV\" did not respond on EtherTalk interface en0."
            )
            SetWindowFocus.now("###error_alert")
            await waitFrames(300)
            await snap("10-error-alert.png", in: outputDir, focusedOnly: true)
            appState.showErrorAlert = false

            // 11. Server Address standalone dialog (TCP/IP, LToUDP, and AURP modes)
            appState.browserSessions = []
            appState.showChooser = false
            appState.addressDraftTransport = ServerAddressTransport.tcp.rawValue
            appState.addressDraftHost = "192.168.1.42"
            appState.addressDraftPort = "548"
            appState.openServerAddressModal()
            await waitFrames(350)
            await snap("11-server-address.png", in: outputDir, focusedOnly: true)

            appState.addressDraftTransport = ServerAddressTransport.ltoUDP.rawValue
            appState.addressDraftLToUDPGroup = LToUDPConstants.defaultMulticastGroup
            appState.addressDraftLToUDPPort = "\(LToUDPConstants.defaultPort)"
            appState.addressDraftLToUDPTarget = "0.226.251"
            await waitFrames(250)
            await snap("11b-server-address-ltoudp.png", in: outputDir, focusedOnly: true)

            appState.addressDraftTransport = ServerAddressTransport.aurp.rawValue
            appState.addressDraftAURPPeer = "air.globaltalk.example"
            appState.addressDraftAURPTarget = "200.42.251"
            await waitFrames(250)
            await snap("11c-server-address-aurp.png", in: outputDir, focusedOnly: true)
            appState.showServerAddressModal = false

            // 12. Settings — AppleTalk tab (with LToUDP enabled + sample AURP peers)
            let savedAURPPeers = appState.aurpPeers
            let savedAURPIndex = appState.selectedAURPPeerIndex
            let savedLToUDP = appState.enableLToUDP
            appState.enableLToUDP = true
            appState.aurpPeers = ["air.globaltalk.example", "192.168.1.50:387"]
            appState.selectedAURPPeerIndex = 0
            appState.selectedSettingsTab = 0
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

            // 13. Settings — AppleShare tab (Setup, with TCP/IP port 548 + Bonjour + SLP enabled)
            let savedEnableTCP = appState.fileSharingService.enableTCP
            let savedEnableBonjour = appState.fileSharingService.enableBonjour
            let savedEnableSLP = appState.fileSharingService.enableSLP
            appState.fileSharingService.serverName = "Eric's Mac"
            appState.fileSharingService.enableTCP = true
            appState.fileSharingService.enableBonjour = true
            appState.fileSharingService.enableSLP = true
            appState.fileSharingService.tcpPort = "548"
            appState.fileSharingService.volumes = [
                SharedVolumeConfig(name: "Macintosh Files", path: "/Users/eric/Shared/Macintosh Files"),
                SharedVolumeConfig(name: "Classic Software", path: "/Users/eric/Shared/Classic Software")
            ]
            appState.fileSharingService.selectedVolumeIndex = 0
            appState.selectedSettingsTab = 2
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(300)
            await snap("13-file-sharing.png", in: outputDir, focusedOnly: true)
            appState.showSettings = false

            // 13b. AppleShare Activity window (AppleShare IP 6 Connected Users + Server Info)
            appState.fileSharingService.isRunning = true
            appState.fileSharingService.boundInterface = "vmenet0"
            appState.fileSharingService.boundAddress = "65280.1:250"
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
            appState.showAppleShareActivity = true
            SetWindowFocus.now(AfterTalkWindowID.appleShareActivity)
            await waitFrames(300)
            await snap("13b-file-sharing-activity.png", in: outputDir, focusedOnly: true)
            appState.fileSharingService.isRunning = false
            appState.fileSharingService.boundInterface = ""
            appState.fileSharingService.boundAddress = ""
            appState.fileSharingService.boundTCPAddress = ""
            appState.fileSharingService.slpActive = false
            appState.fileSharingService.enableTCP = savedEnableTCP
            appState.fileSharingService.enableBonjour = savedEnableBonjour
            appState.fileSharingService.enableSLP = savedEnableSLP
            appState.fileSharingService.connectedSessions = []
            appState.fileSharingService.connectedClients = 0
            appState.showAppleShareActivity = false

            // 14. Settings — Printing tab (Virtual LaserWriter with LToUDP + LPR enabled & Recent Print Jobs)
            let savedPrintIface = appState.printSharingService.selectedInterface
            let savedEnableLPR = appState.printSharingService.enableLPR
            let savedLPRPort = appState.printSharingService.lprPort
            let savedPrintJobs = appState.printSharingService.receivedJobs
            let savedJobIndex = appState.printSharingService.selectedJobIndex
            appState.printSharingService.selectedInterface = LToUDPConstants.interfaceString()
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
            appState.selectedSettingsTab = 3
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(300)
            await snap("14-printing-settings.png", in: outputDir, focusedOnly: true)
            appState.printSharingService.selectedInterface = savedPrintIface
            appState.printSharingService.enableLPR = savedEnableLPR
            appState.printSharingService.lprPort = savedLPRPort
            appState.printSharingService.receivedJobs = savedPrintJobs
            appState.printSharingService.selectedJobIndex = savedJobIndex
            appState.aurpPeers = savedAURPPeers
            appState.selectedAURPPeerIndex = savedAURPIndex
            appState.enableLToUDP = savedLToUDP

            // 14b. Settings — MacIP Gateway tab (populated with active Classic Mac leases)
            let savedMacIPName = appState.macIPGatewayService.gatewayName
            let savedMacIPIface = appState.macIPGatewayService.selectedInterface
            let savedMacIPSubnet = appState.macIPGatewayService.subnetCIDR
            let savedMacIPDNS = appState.macIPGatewayService.dnsServer
            appState.macIPGatewayService.seedDemo(interface: LToUDPConstants.interfaceString())
            appState.selectedSettingsTab = 4
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(300)
            await snap("14b-macip-settings.png", in: outputDir, focusedOnly: true)
            appState.macIPGatewayService.clearDemo()
            appState.macIPGatewayService.gatewayName = savedMacIPName
            appState.macIPGatewayService.selectedInterface = savedMacIPIface
            appState.macIPGatewayService.subnetCIDR = savedMacIPSubnet
            appState.macIPGatewayService.dnsServer = savedMacIPDNS

            // 14c. Settings — Network Time Server tab (TimeLord ATP + SNTP/NTP)
            let savedTimeName = appState.timeServerService.serverName
            let savedTimeIface = appState.timeServerService.selectedInterface
            let savedTimePort = appState.timeServerService.sntpPortText
            appState.timeServerService.seedDemo(interface: LToUDPConstants.interfaceString())
            appState.selectedSettingsTab = 5
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(300)
            await snap("14c-time-settings.png", in: outputDir, focusedOnly: true)
            appState.timeServerService.clearDemo()
            appState.timeServerService.serverName = savedTimeName
            appState.timeServerService.selectedInterface = savedTimeIface
            appState.timeServerService.sntpPortText = savedTimePort

            // 14d. Settings — Retro Proxy & TLS Bridge tab + dedicated Retro Proxy Log window
            appState.retroProxyService.seedDemo(mode: .retro)
            appState.selectedSettingsTab = 6
            appState.showSettings = true
            SetWindowFocus.now(AfterTalkWindowID.settings)
            await waitFrames(300)
            await snap("14d-proxy-settings.png", in: outputDir, focusedOnly: true)
            appState.showSettings = false

            appState.showRetroProxyLog = true
            SetWindowFocus.now(AfterTalkWindowID.retroProxyLog)
            await waitFrames(300)
            await snap("14e-proxy-log.png", in: outputDir, focusedOnly: true)
            appState.showRetroProxyLog = false
            appState.retroProxyService.clearDemo()
            appState.showSettings = true

            // 15. Settings — Finder tab
            appState.selectedSettingsTab = 1
            await waitFrames(300)
            await snap("15-finder-integration.png", in: outputDir, focusedOnly: true)

            // 15b. Settings — Appearance tab (with color swatches!)
            appState.selectedSettingsTab = 7
            await waitFrames(300)
            await snap("15b-settings-appearance.png", in: outputDir, focusedOnly: true)
            appState.showSettings = false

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
            let inspectorIface = appState.selectedInterfaceName.isEmpty ? "vmenet0" : appState.selectedInterfaceName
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

            // 17c. AppleTalk Router (Ports, Routing Table, Zones)
            let routerIface = appState.selectedInterfaceName.isEmpty ? "en0" : appState.selectedInterfaceName
            appState.routerService.seedDemo(primaryInterface: routerIface)
            appState.routerService.selectedTabIndex = 0
            appState.showAppleTalkRouter = true
            SetWindowFocus.now(AfterTalkWindowID.appleTalkRouter)
            await waitFrames(300)
            await snap("17c-router-ports.png", in: outputDir, focusedOnly: true)
            appState.routerService.selectedTabIndex = 1
            await waitFrames(250)
            await snap("17d-router-routes.png", in: outputDir, focusedOnly: true)
            appState.routerService.selectedTabIndex = 2
            await waitFrames(250)
            await snap("17e-router-zones.png", in: outputDir, focusedOnly: true)
            appState.routerService.clearDemo()
            appState.showAppleTalkRouter = false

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

            // 19. Floating AfterTalk Platinum Toolbar Palette
            appState.showChooser = false
            appState.showToolbar = true
            SetWindowFocus.now(AfterTalkWindowID.toolbar)
            await waitFrames(300)
            await snap("19-toolbar.png", in: outputDir, focusedOnly: true)

            // 19b. Toolbar with open Chooser Platinum MDEF 0 dropdown menu
            appState.demoOpenToolbarPopupID = "##bevel_menu_tb_chooser"
            await waitFrames(350)
            await snap("19b-toolbar-menu.png", in: outputDir, focusedOnly: false)
            appState.showToolbar = false
        }

        // Restore Lavender scheme before exiting
        appState.selectScheme(10)
        await waitFrames(150)
        Application.quit()
    }

    private static func runLPRPrintingCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        await waitFrames(250)

        let printing = appState.printSharingService
        let savedName = printing.printerName
        let savedIface = printing.selectedInterface
        let savedDest = printing.destinationKind
        let savedOutDir = printing.outputDirectory
        let savedEnableLPR = printing.enableLPR
        let savedLPRPort = printing.lprPort
        let savedRunning = printing.isRunning
        let savedBoundLPR = printing.boundLPRAddress
        let savedJobs = printing.receivedJobs
        let savedIdx = printing.selectedJobIndex

        // 1. Settings -> Printing (Off, LPR enabled on port 515 with privilege hint)
        printing.printerName = "AfterTalk LaserWriter"
        printing.selectedInterface = LToUDPConstants.interfaceString()
        printing.destinationKind = PrintDestinationKind.savePDF.rawValue
        printing.outputDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads")
            .appendingPathComponent("AfterTalk Prints")
            .path
        printing.enableLPR = true
        printing.lprPort = "515"
        printing.isRunning = false
        printing.boundLPRAddress = ""
        printing.receivedJobs = []
        printing.selectedJobIndex = -1
        appState.selectedSettingsTab = 3
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("printing-lpr-settings-off.png", in: outputDir, focusedOnly: true)

        // 2. Settings -> Printing (Running on LPR + PAP with Recent Print Jobs showing LPR & PAP)
        printing.lprPort = "1515"
        printing.isRunning = true
        printing.boundLPRAddress = "192.168.1.42:1515"
        printing.receivedJobs = [
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "Quarterly Report",
                fromAddress: "192.168.1.88",
                byteCount: 24_576,
                receivedAt: Date().addingTimeInterval(-90),
                format: "PDF",
                detail: "Saved Quarterly Report-20261225-152000.pdf",
                outputPath: nil,
                transport: .lpr,
                userHost: "eric@mac9",
                queue: "laserwriter"
            ),
            ReceivedPrintJobRecord(
                id: UUID(),
                title: "SimpleText Note",
                fromAddress: "65280.42",
                byteCount: 6_144,
                receivedAt: Date().addingTimeInterval(-420),
                format: "PDF",
                detail: "Saved SimpleText Note-20261225-151430.pdf",
                outputPath: nil,
                transport: .pap
            ),
        ]
        printing.selectedJobIndex = 0
        await waitFrames(300)
        await snap("printing-lpr-settings-active.png", in: outputDir, focusedOnly: true)

        printing.printerName = savedName
        printing.selectedInterface = savedIface
        printing.destinationKind = savedDest
        printing.outputDirectory = savedOutDir
        printing.enableLPR = savedEnableLPR
        printing.lprPort = savedLPRPort
        printing.isRunning = savedRunning
        printing.boundLPRAddress = savedBoundLPR
        printing.receivedJobs = savedJobs
        printing.selectedJobIndex = savedIdx
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }

    private static func runProxyCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        await waitFrames(250)

        // 1. Active Retro/Readability HTTP Proxy + TLS Bridge
        appState.retroProxyService.seedDemo(mode: .retro)
        appState.selectedSettingsTab = 6
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("proxy-settings-active.png", in: outputDir, focusedOnly: true)

        // 2. Wayback Machine Date-Pinning mode
        appState.retroProxyService.seedDemo(mode: .wayback)
        await waitFrames(300)
        await snap("proxy-settings-wayback.png", in: outputDir, focusedOnly: true)

        // 3. Dedicated Retro Proxy Log window
        appState.showSettings = false
        appState.retroProxyService.seedDemo(mode: .retro)
        appState.retroProxyService.logFilterIndex = 0
        appState.showRetroProxyLog = true
        SetWindowFocus.now(AfterTalkWindowID.retroProxyLog)
        await waitFrames(400)
        await snap("proxy-connection-log.png", in: outputDir, focusedOnly: true)
        appState.showRetroProxyLog = false

        // 4. Stopped / Idle state
        appState.retroProxyService.clearDemo()
        appState.retroProxyService.transformModeIndex = 0
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(300)
        await snap("proxy-settings-off.png", in: outputDir, focusedOnly: true)

        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }
    private static func runMacIPCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        await waitFrames(250)

        let savedName = appState.macIPGatewayService.gatewayName
        let savedIface = appState.macIPGatewayService.selectedInterface
        let savedSubnet = appState.macIPGatewayService.subnetCIDR
        let savedDNS = appState.macIPGatewayService.dnsServer

        appState.macIPGatewayService.seedDemo(interface: LToUDPConstants.interfaceString())
        appState.selectedSettingsTab = 4
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("macip-settings-active.png", in: outputDir, focusedOnly: true)

        appState.macIPGatewayService.clearDemo()
        appState.macIPGatewayService.gatewayName = "AfterTalk MacIP"
        appState.macIPGatewayService.selectedInterface = LToUDPConstants.interfaceString()
        appState.macIPGatewayService.subnetCIDR = "192.168.199.0/24"
        appState.macIPGatewayService.dnsServer = "1.1.1.1"
        await waitFrames(300)
        await snap("macip-settings-off.png", in: outputDir, focusedOnly: true)

        appState.macIPGatewayService.gatewayName = savedName
        appState.macIPGatewayService.selectedInterface = savedIface
        appState.macIPGatewayService.subnetCIDR = savedSubnet
        appState.macIPGatewayService.dnsServer = savedDNS
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }

    private static func runTimeCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        await waitFrames(250)

        let savedName = appState.timeServerService.serverName
        let savedIface = appState.timeServerService.selectedInterface
        let savedPort = appState.timeServerService.sntpPortText
        let savedTZ = appState.timeServerService.timeZoneModeIndex
        let savedTL = appState.timeServerService.enableTimeLord
        let savedSNTP = appState.timeServerService.enableSNTP

        appState.timeServerService.seedDemo(interface: LToUDPConstants.interfaceString())
        appState.selectedSettingsTab = 5
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("time-settings-active.png", in: outputDir, focusedOnly: true)

        appState.timeServerService.clearDemo()
        appState.timeServerService.serverName = "AfterTalk"
        appState.timeServerService.selectedInterface = LToUDPConstants.interfaceString()
        appState.timeServerService.sntpPortText = "123"
        appState.timeServerService.timeZoneModeIndex = 0
        appState.timeServerService.enableTimeLord = true
        appState.timeServerService.enableSNTP = true
        await waitFrames(300)
        await snap("time-settings-off.png", in: outputDir, focusedOnly: true)

        appState.timeServerService.serverName = savedName
        appState.timeServerService.selectedInterface = savedIface
        appState.timeServerService.sntpPortText = savedPort
        appState.timeServerService.timeZoneModeIndex = savedTZ
        appState.timeServerService.enableTimeLord = savedTL
        appState.timeServerService.enableSNTP = savedSNTP
        appState.showSettings = false
        await waitFrames(150)
        Application.quit()
    }

    private static func runRouterCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        await waitFrames(250)

        let iface = appState.selectedInterfaceName.isEmpty ? "en0" : appState.selectedInterfaceName
        appState.routerService.seedDemo(primaryInterface: iface)

        // 1. Router — Ports tab
        appState.routerService.selectedTabIndex = 0
        appState.showAppleTalkRouter = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkRouter)
        await waitFrames(450)
        await snap("router-ports.png", in: outputDir, focusedOnly: true)

        // 2. Router — Routing Table tab
        appState.routerService.selectedTabIndex = 1
        await waitFrames(300)
        await snap("router-routes.png", in: outputDir, focusedOnly: true)

        // 3. Router — Zones tab
        appState.routerService.selectedTabIndex = 2
        await waitFrames(300)
        await snap("router-zones.png", in: outputDir, focusedOnly: true)
        appState.showAppleTalkRouter = false

        // 4. Settings — AppleTalk tab showing live Router status card
        appState.selectedSettingsTab = 0
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("settings-appletalk-router.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false

        appState.routerService.clearDemo()
        await waitFrames(150)
        Application.quit()
    }

    private static func runInspectorCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        await waitFrames(250)

        let iface = appState.selectedInterfaceName.isEmpty ? "vmenet0" : appState.selectedInterfaceName
        appState.resolverService.selectedInterface = iface
        appState.networkInspector.seedDemo(interface: iface)
        appState.routerService.seedDemo(primaryInterface: iface)
        appState.macIPGatewayService.seedDemo(interface: iface)

        // 1. Zones & NBP tab (All Zones + live AEP Echo Test)
        appState.resolverService.selectedTabIndex = 0
        appState.showAppleTalkTools = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkTools)
        await waitFrames(450)
        await snap("inspector-zones-nbp.png", in: outputDir, focusedOnly: true)

        // 2. Routing Table tab (Active RTMP Routes + ZIP Zone Table)
        appState.resolverService.selectedTabIndex = 1
        await waitFrames(300)
        await snap("inspector-routing-table.png", in: outputDir, focusedOnly: true)

        // 3. MacIP Leases tab (Active MacIP Gateway leases)
        appState.resolverService.selectedTabIndex = 2
        await waitFrames(300)
        await snap("inspector-macip-leases.png", in: outputDir, focusedOnly: true)

        // 4. MacIP Leases tab empty state (when gateway is off)
        appState.macIPGatewayService.clearDemo()
        await waitFrames(250)
        await snap("inspector-macip-empty.png", in: outputDir, focusedOnly: true)

        appState.routerService.clearDemo()
        appState.networkInspector.clearDemo()
        appState.resolverService.selectedTabIndex = 0
        appState.showAppleTalkTools = false
        await waitFrames(150)
        Application.quit()
    }

    private static func runTashTalkCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        await waitFrames(250)

        let savedEnableTT = appState.enableTashTalk
        let savedPath = appState.tashTalkDevicePath
        let savedDevices = appState.availableSerialDevices
        let savedShowTT = appState.showAppleTalkTashTalkSection
        let savedShowAURP = appState.showAppleTalkAURPSection
        let savedShowAdv = appState.showAppleTalkAdvancedSection

        // 1. Settings -> AppleTalk with detected USB serial adapter enabled
        let demoDevices = [
            SerialPortDevice(path: "/dev/cu.usbserial-FT8A1B2C", name: "cu.usbserial-FT8A1B2C", kind: .usbSerial),
            SerialPortDevice(path: "/dev/cu.usbmodem14101", name: "cu.usbmodem14101", kind: .usbModem),
        ]
        appState.availableSerialDevices = demoDevices
        appState.tashTalkDevicePath = demoDevices[0].path
        appState.enableTashTalk = true
        appState.showAppleTalkTashTalkSection = true
        appState.showAppleTalkAURPSection = false
        appState.showAppleTalkAdvancedSection = false
        appState.nbpBrowser.seedDemo(
            entries: [
                DiscoveredServer(object: "Macintosh SE", type: "AFPServer", zone: "LocalTalk", network: 300, node: 42, socket: 254, interface: TashTalkConstants.interfaceString(device: demoDevices[0].path)),
            ],
            statuses: [
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
                InterfaceBrowseStatus(interface: TashTalkConstants.interfaceString(device: demoDevices[0].path), state: .browsing),
            ]
        )
        appState.selectedSettingsTab = 0
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(450)
        await snap("tashtalk-settings-detected.png", in: outputDir, focusedOnly: true)

        // 2. Settings -> AppleTalk with graceful "No USB serial devices detected" state
        appState.availableSerialDevices = []
        appState.tashTalkDevicePath = ""
        appState.enableTashTalk = false
        appState.nbpBrowser.seedDemo(
            entries: [],
            statuses: [
                InterfaceBrowseStatus(interface: "en0", state: .browsing),
            ]
        )
        await waitFrames(350)
        await snap("tashtalk-settings-empty.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false
        await waitFrames(150)

        // 3. AppleTalk Router with TashTalk LocalTalk port selected in Port Settings editor
        appState.availableSerialDevices = demoDevices
        let iface = appState.selectedInterfaceName.isEmpty ? "en0" : appState.selectedInterfaceName
        appState.routerService.seedDemo(primaryInterface: iface)
        // Add a TashTalk port and select it in the editable stopped state so the full Port Settings editor is visible
        appState.routerService.isRunning = false
        appState.routerService.ports.append(
            RouterPortDraft(
                kind: .tashTalk,
                interface: demoDevices[0].path,
                seedMode: .seed,
                rangeStart: "300",
                rangeEnd: "300",
                zones: "PhoneNET"
            )
        )
        appState.routerService.selectedPortIndex = Int32(appState.routerService.ports.count - 1)
        appState.routerService.selectedTabIndex = 0
        appState.showAppleTalkRouter = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkRouter)
        await waitFrames(450)
        await snap("tashtalk-router-port.png", in: outputDir, focusedOnly: true)
        appState.showAppleTalkRouter = false

        // Restore persisted state
        appState.routerService.clearDemo()
        appState.availableSerialDevices = savedDevices
        appState.tashTalkDevicePath = savedPath
        appState.enableTashTalk = savedEnableTT
        appState.showAppleTalkTashTalkSection = savedShowTT
        appState.showAppleTalkAURPSection = savedShowAURP
        appState.showAppleTalkAdvancedSection = savedShowAdv
        await waitFrames(150)
        Application.quit()
    }
    private static func runPacketMonitorCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        await waitFrames(250)

        let iface = appState.selectedInterfaceName.isEmpty ? "vmenet0" : appState.selectedInterfaceName
        appState.resolverService.selectedInterface = iface
        appState.packetMonitor.seedDemo(interface: iface)
        appState.resolverService.selectedTabIndex = 5
        appState.showAppleTalkTools = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkTools)
        await waitFrames(450)
        await snap("packet-monitor.png", in: outputDir, focusedOnly: true)
        appState.packetMonitor.clear()
        appState.showAppleTalkTools = false
        await waitFrames(150)
        Application.quit()
    }

    private static func runP2PCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10) // Lavender Platinum
        await waitFrames(250)

        let savedVolumes = appState.fileSharingService.volumes
        appState.fileSharingService.volumes = [
            SharedVolumeConfig(name: "Software Archive", path: "/Users/Shared/Software Archive", p2pAudience: .trustedReadOnly),
            SharedVolumeConfig(name: "Drop Box", path: "/Users/Shared/Drop Box", p2pAudience: .trustedReadWrite),
            SharedVolumeConfig(name: "Private Backups", path: "/Users/Shared/Private Backups", p2pAudience: .localLANOnly),
        ]
        appState.fileSharingService.selectedVolumeIndex = 0
        appState.p2pService.seedDemo()

        // 1. Floating Toolbar with 5th Peers button + live red pending badge ("2")
        appState.showToolbar = true
        SetWindowFocus.now(AfterTalkWindowID.toolbar)
        await waitFrames(400)
        await snap("01-toolbar-peers-badge.png", in: outputDir, focusedOnly: true)
        appState.demoOpenToolbarPopupID = "##bevel_menu_tb_peers"
        await waitFrames(350)
        await snap("01b-toolbar-peers-menu.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllPopups()
        appState.showToolbar = false

        // 2. Peers — Trusted tab (clean list only) + Trusted Peer detail modal
        appState.p2pService.selectedPeersTab = 0
        appState.p2pService.selectedTrustedIndex = 0
        appState.showPeers = true
        SetWindowFocus.now(AfterTalkWindowID.peers)
        await waitFrames(450)
        await snap("02-peers-trusted.png", in: outputDir, focusedOnly: true)

        if let firstTrusted = appState.p2pService.snapshot.trustedPeers.first {
            appState.p2pService.detailTrustedPeerID = firstTrusted.peerID
            appState.p2pService.showTrustedDetailModal = true
            await waitFrames(350)
            await snap("02b-peers-trusted-dialog.png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllModals()
            appState.p2pService.showTrustedDetailModal = false
            await waitFrames(250)
        }

        // 3. Peers — Requests (2) tab (clean list only) + Trust Request detail modal (full fingerprint!)
        appState.p2pService.selectedPeersTab = 1
        appState.p2pService.selectedRequestIndex = 0
        await waitFrames(350)
        await snap("03-peers-requests.png", in: outputDir, focusedOnly: true)

        if let firstReq = appState.p2pService.snapshot.incomingRequests.first {
            appState.p2pService.detailRequestPeerID = firstReq.peerID
            appState.p2pService.detailRequestDirection = .incoming
            appState.p2pService.showRequestDetailModal = true
            await waitFrames(350)
            await snap("03b-peers-request-dialog.png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllModals()
            appState.p2pService.showRequestDetailModal = false
            await waitFrames(250)
        }

        // 4. Peers — Directory (4) tab (clean list, no embedded buttons) + Directory Peer detail modal
        appState.p2pService.selectedPeersTab = 2
        appState.p2pService.selectedDirectoryIndex = 1
        await waitFrames(350)
        await snap("04-peers-directory.png", in: outputDir, focusedOnly: true)

        if appState.p2pService.snapshot.directoryPeers.count > 1 {
            appState.p2pService.detailDirectoryPeerID = appState.p2pService.snapshot.directoryPeers[1].peerID
            appState.p2pService.directoryRequestNoteDraft = "Hey Kira! Love your IIci setup."
            appState.p2pService.showDirectoryDetailModal = true
            await waitFrames(350)
            await snap("04b-peers-directory-dialog.png", in: outputDir, focusedOnly: false)
            NativeWindowManager.shared.dismissAllModals()
            appState.p2pService.showDirectoryDetailModal = false
            await waitFrames(250)
        }

        // 4c. Create Invite Link modal
        appState.p2pService.openCreateInviteModal()
        await waitFrames(350)
        await snap("04c-peers-create-invite-dialog.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.p2pService.showCreateInviteModal = false
        await waitFrames(250)

        // 4d. Add Peer modal
        appState.p2pService.addPeerCodeDraft = "aft1qpzry9x8gf2tvdw0s3jn54khce6mua7l..."
        appState.p2pService.addPeerNoteDraft = "Hey! Met on 68kMLA — want to share fonts?"
        appState.p2pService.showAddPeerModal = true
        await waitFrames(350)
        await snap("04d-peers-add-peer-dialog.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.p2pService.showAddPeerModal = false
        appState.p2pService.addPeerCodeDraft = ""
        appState.p2pService.addPeerNoteDraft = ""
        await waitFrames(250)
        appState.showPeers = false

        // 5. Settings — AppleTalk tab (Setup + Peer-to-Peer + Router visible; AURP & Advanced collapsed)
        appState.showAppleTalkAURPSection = false
        appState.showAppleTalkAdvancedSection = false
        appState.selectedSettingsTab = 0
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("05-settings-appletalk-p2p.png", in: outputDir, focusedOnly: true)

        appState.showAppleTalkAURPSection = true
        await waitFrames(300)
        await snap("05b-settings-appletalk-expanded.png", in: outputDir, focusedOnly: true)
        appState.showAppleTalkAURPSection = false

        // 6. Settings — AppleShare tab (multi-column Shared Folders list) + Shared Folder edit modal
        appState.selectedSettingsTab = 2
        appState.fileSharingService.selectedVolumeIndex = 0
        await waitFrames(350)
        await snap("06-settings-appleshare-p2p.png", in: outputDir, focusedOnly: true)

        appState.p2pService.showFolderEditModal = true
        await waitFrames(350)
        await snap("06b-settings-appleshare-folder-dialog.png", in: outputDir, focusedOnly: false)
        NativeWindowManager.shared.dismissAllModals()
        appState.p2pService.showFolderEditModal = false
        await waitFrames(250)
        appState.showSettings = false

        // 7. AppleShare Activity with a live P2P peer session (single-face icon + display name)
        let savedRunning = appState.fileSharingService.isRunning
        let savedStartedAt = appState.fileSharingService.startedAt
        let savedSessions = appState.fileSharingService.connectedSessions
        appState.fileSharingService.isRunning = true
        appState.fileSharingService.startedAt = Date().addingTimeInterval(-3840)
        appState.fileSharingService.connectedSessions = [
            AFPServerSessionInfo(
                id: 1,
                aspSessionID: 1,
                client: nil,
                clientDescription: "p2p:alice",
                peerID: "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2",
                peerDisplayName: "Alice's Mac",
                userName: "Guest",
                isLoggedIn: true,
                isGuest: true,
                openForks: 1,
                openVolumes: ["Software Archive"],
                connectedSince: Date().addingTimeInterval(-740)
            ),
            AFPServerSessionInfo(
                id: 2,
                aspSessionID: 2,
                client: AppleTalkAddress(network: 200, node: 42, socket: 251),
                clientDescription: "200.42.251",
                userName: "eric",
                isLoggedIn: true,
                isGuest: false,
                openForks: 0,
                openVolumes: ["Private Backups"],
                connectedSince: Date().addingTimeInterval(-2100)
            ),
        ]
        appState.showAppleShareActivity = true
        SetWindowFocus.now(AfterTalkWindowID.appleShareActivity)
        await waitFrames(400)
        await snap("07-appleshare-activity-p2p.png", in: outputDir, focusedOnly: true)
        appState.showAppleShareActivity = false
        appState.fileSharingService.isRunning = savedRunning
        appState.fileSharingService.startedAt = savedStartedAt
        appState.fileSharingService.connectedSessions = savedSessions

        // 8. AppleTalk Router showing dynamic Peer-to-Peer port
        let iface = appState.selectedInterfaceName.isEmpty ? "en0" : appState.selectedInterfaceName
        appState.routerService.seedDemo(primaryInterface: iface)
        appState.routerService.ports.append(
            RouterPortDraft(
                kind: .p2p,
                interface: "p2p:alice",
                seedMode: .nonSeed,
                rangeStart: "",
                rangeEnd: "",
                zones: "Alice's Studio"
            )
        )
        let oldSnap = appState.routerService.snapshot
        appState.routerService.snapshot = RouterSnapshot(
            isRunning: oldSnap.isRunning,
            startedAt: oldSnap.startedAt,
            ports: oldSnap.ports + [
                RouterPortSnapshot(
                    id: "p2p:alice",
                    kind: .p2p,
                    interface: "p2p:alice",
                    seedMode: .nonSeed,
                    isExtended: true,
                    isActive: true,
                    isSeeded: false,
                    address: AppleTalkAddress(network: 65001, node: 1, socket: 0),
                    networkRange: AppleTalkNetworkRange(start: 65001, end: 65001),
                    zones: ["Alice's Studio"],
                    defaultZone: "Alice's Studio",
                    rxPackets: 612,
                    txPackets: 648,
                    forwardedPackets: 390,
                    droppedPackets: 0,
                    localDeliveredPackets: 222
                ),
            ],
            routes: oldSnap.routes,
            zones: oldSnap.zones,
            stats: oldSnap.stats
        )
        appState.routerService.selectedPortIndex = Int32(appState.routerService.ports.count - 1)
        appState.routerService.selectedTabIndex = 0
        appState.showAppleTalkRouter = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkRouter)
        await waitFrames(400)
        await snap("08-appletalk-router-p2p.png", in: outputDir, focusedOnly: true)
        appState.showAppleTalkRouter = false
        appState.routerService.clearDemo()

        appState.fileSharingService.volumes = savedVolumes
        await waitFrames(150)
        Application.quit()
    }

    private static func runPingCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10)
        await waitFrames(250)

        let iface = appState.selectedInterfaceName.isEmpty ? "vmenet0" : appState.selectedInterfaceName
        appState.resolverService.selectedInterface = iface
        appState.resolverService.lookupResults = [
            NBPLookupEntry(id: "1", object: "Mac7", type: "AFPServer", zone: "*", network: 65280, node: 226, socket: 251),
            NBPLookupEntry(id: "2", object: "Mac9", type: "AFPServer", zone: "*", network: 65280, node: 142, socket: 254),
        ]
        appState.resolverService.selectedLookupIndex = 0
        appState.resolverService.lookupStatus = "Found 2 services."
        appState.resolverService.selectedTabIndex = 0
        appState.showAppleTalkTools = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkTools)
        await waitFrames(350)
        await snap("appletalk-tools-nbp.png", in: outputDir, focusedOnly: true)

        appState.resolverService.seedZonesDemo()
        appState.resolverService.selectedTabIndex = 1
        await waitFrames(350)
        await snap("appletalk-tools-zones.png", in: outputDir, focusedOnly: true)
        appState.resolverService.clearZones()

        appState.pingService.seedDemo()
        appState.resolverService.transportMode = AppleTalkToolTransportMode.ltoUDP.rawValue
        appState.resolverService.selectedTabIndex = 4
        await waitFrames(350)
        await snap("appletalk-tools-ping.png", in: outputDir, focusedOnly: true)

        appState.resolverService.transportMode = AppleTalkToolTransportMode.etherTalk.rawValue
        appState.pingService.clear()
        appState.packetMonitor.seedDemo(interface: iface)
        appState.resolverService.selectedTabIndex = 5
        await waitFrames(350)
        await snap("appletalk-tools-packet-monitor.png", in: outputDir, focusedOnly: true)

        appState.packetMonitor.clear()
        appState.showAppleTalkTools = false
        await waitFrames(150)
        Application.quit()
    }

    // MARK: - Rich Classic Mac Viewers Fixtures & Capture (Issue #58)

    /// Builds a Format 1 stdSH 22,255 Hz 8-bit unsigned PCM 'snd ' resource with a damped major chord chime.
    private static func buildDemoSoundResource() -> Data {
        let sampleRate = 22254.545454545456
        let sampleRateFixed: UInt32 = 0x56EE8BA3
        let count = Int(sampleRate * 0.85) // 0.85s chime
        var samples = [UInt8](repeating: 0x80, count: count)
        let freqs = [523.25, 659.25, 783.99, 1046.50] // C5 major chord
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let attack = min(1.0, t / 0.015)
            let decay = exp(-t * 3.8)
            var v = 0.0
            for (idx, f) in freqs.enumerated() {
                let weight = idx == 0 ? 0.35 : (idx == 3 ? 0.15 : 0.25)
                v += sin(2.0 * .pi * f * t) * weight
            }
            // Add a gentle second chime pulse at 0.35s for a richer waveform silhouette
            if t >= 0.35 {
                let t2 = t - 0.35
                let env2 = min(1.0, t2 / 0.012) * exp(-t2 * 5.0) * 0.72
                v += (sin(2.0 * .pi * 783.99 * t2) * 0.55 + sin(2.0 * .pi * 1174.66 * t2) * 0.45) * env2
            }
            let scaled = max(-1.0, min(1.0, v * attack * decay))
            let u = Int((scaled * 120.0).rounded()) + 128
            samples[i] = UInt8(max(0, min(255, u)))
        }

        var d = Data()
        d.appendUInt16BE(1)       // Format 1
        d.appendUInt16BE(1)       // 1 synth
        d.appendUInt16BE(5)       // sampledSynth
        d.appendUInt32BE(0x0080)  // mono
        d.appendUInt16BE(1)       // 1 command
        d.appendUInt16BE(0x8051)  // dataOffsetFlag | bufferCmd
        d.appendUInt16BE(0)
        d.appendUInt32BE(20)      // SoundHeader offset
        // stdSH (22 bytes)
        d.appendUInt32BE(0)
        d.appendUInt32BE(UInt32(samples.count))
        d.appendUInt32BE(sampleRateFixed)
        d.appendUInt32BE(0)
        d.appendUInt32BE(0)
        d.append(0x00)            // stdSH
        d.append(60)
        d.append(contentsOf: samples)
        return d
    }

    /// Builds a rich QuickDraw PICT v2 resource (DirectBitsRect 32-bit gradient + rainbow stripes + vector shapes + LongText).
    private static func buildDemoPICTResource() -> Data {
        let w = 320
        let h = 200
        func appendRect(_ d: inout Data, top: Int16, left: Int16, bottom: Int16, right: Int16) {
            d.appendUInt16BE(UInt16(bitPattern: top))
            d.appendUInt16BE(UInt16(bitPattern: left))
            d.appendUInt16BE(UInt16(bitPattern: bottom))
            d.appendUInt16BE(UInt16(bitPattern: right))
        }

        var d = Data()
        d.appendUInt16BE(0)
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        d.appendUInt16BE(0x0011)
        d.appendUInt16BE(0x02FF)
        d.appendUInt16BE(0x0C00)
        d.appendUInt16BE(0xFFFE)
        d.append(Data(count: 22))

        // DirectBitsRect (0x009A): 32-bit RGB uncompressed background gradient + classic six-color Apple stripes
        d.appendUInt16BE(0x009A)
        d.appendUInt32BE(0x000000FF)
        d.appendUInt16BE(UInt16(0x8000 | (w * 4)))
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        d.appendUInt16BE(0)          // pmVersion
        d.appendUInt16BE(1)          // packType = 1 (uncompressed)
        d.appendUInt32BE(0)
        d.appendUInt32BE(0x00480000)
        d.appendUInt32BE(0x00480000)
        d.appendUInt16BE(16)         // RGBDirect
        d.appendUInt16BE(32)         // 32-bit
        d.appendUInt16BE(3)
        d.appendUInt16BE(8)
        d.appendUInt32BE(0)
        d.appendUInt32BE(0)
        d.appendUInt32BE(0)
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        d.appendUInt16BE(0)

        let rainbow: [(UInt8, UInt8, UInt8)] = [
            (97, 187, 70),   // Green
            (253, 184, 39),  // Yellow
            (245, 130, 31),  // Orange
            (224, 58, 62),   // Red
            (150, 61, 151),  // Purple
            (0, 157, 220),   // Blue
        ]
        var pixels = Data(capacity: w * h * 4)
        for y in 0..<h {
            let fy = Double(y) / Double(h - 1)
            for x in 0..<w {
                let fx = Double(x) / Double(w - 1)
                var r = UInt8(max(0, min(255, Int(228 - fy * 62 + fx * 18))))
                var g = UInt8(max(0, min(255, Int(232 - fy * 52))))
                var b = UInt8(max(0, min(255, Int(248 - fy * 18))))
                // Six-color classic Macintosh stripe band across the center
                if y >= 54 && y < 126 && x >= 24 && x < w - 24 {
                    let stripeIdx = min(5, (y - 54) / 12)
                    (r, g, b) = rainbow[stripeIdx]
                }
                pixels.append(0xFF) // pad/A
                pixels.append(r)
                pixels.append(g)
                pixels.append(b)
            }
        }
        d.append(pixels)

        // QuickDraw vector frame border + inner Platinum bevel + label
        d.appendUInt16BE(0x001A) // RGBFgCol = dark navy
        d.appendUInt16BE(0x2200); d.appendUInt16BE(0x2200); d.appendUInt16BE(0x4400)
        d.appendUInt16BE(0x0007) // PnSize 2x2
        d.appendUInt16BE(2); d.appendUInt16BE(2)
        d.appendUInt16BE(0x0030) // FrameRect outer
        appendRect(&d, top: 6, left: 6, bottom: Int16(h - 6), right: Int16(w - 6))
        d.appendUInt16BE(0x0030) // FrameRect stripe box
        appendRect(&d, top: 52, left: 22, bottom: 128, right: Int16(w - 22))

        // White title banner + QuickDraw LongText
        d.appendUInt16BE(0x001A)
        d.appendUInt16BE(0xFFFF); d.appendUInt16BE(0xFFFF); d.appendUInt16BE(0xFFFF)
        d.appendUInt16BE(0x0031) // PaintRect
        appendRect(&d, top: 142, left: 24, bottom: 178, right: Int16(w - 24))
        d.appendUInt16BE(0x001A)
        d.appendUInt16BE(0x1100); d.appendUInt16BE(0x1100); d.appendUInt16BE(0x3300)
        d.appendUInt16BE(0x0007)
        d.appendUInt16BE(1); d.appendUInt16BE(1)
        d.appendUInt16BE(0x0030)
        appendRect(&d, top: 142, left: 24, bottom: 178, right: Int16(w - 24))
        d.appendUInt16BE(0x000D) // TxSize = 18
        d.appendUInt16BE(18)
        d.appendUInt16BE(0x0028) // LongText
        d.appendUInt16BE(167)    // y
        d.appendUInt16BE(46)     // x
        let label = "QUICKDRAW PICT V2"
        d.append(UInt8(label.count))
        d.append(contentsOf: Array(label.utf8))
        if d.count % 2 != 0 { d.append(0) }

        d.appendUInt16BE(0x00FF) // OpEndPic
        return d
    }

    /// Builds a SimpleText / TeachText MacRoman TEXT + StScrpRec 'styl' pair demonstrating
    /// classic fonts, point sizes, RGB colors, bold, italic, underline, outline, and shadow.
    private static func buildDemoSimpleTextPair() -> (text: Data, styl: Data) {
        struct Span {
            let text: String
            let fontID: Int16
            let face: UInt8
            let size: Int16
            let r: UInt16
            let g: UInt16
            let b: UInt16
        }
        let spans: [Span] = [
            Span(text: "Welcome to Mac OS 9\r", fontID: 0, face: 0x11, size: 22, r: 0x2222, g: 0x2222, b: 0x6666), // Chicago 22pt Bold+Shadow Navy
            Span(text: "SimpleText Styled Document Preview\r\r", fontID: 21, face: 0x06, size: 13, r: 0x9999, g: 0x1111, b: 0x2222), // Helvetica Italic+Underline Crimson
            Span(text: "Classic Macintosh ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0), // Geneva Plain
            Span(text: "SimpleText", fontID: 3, face: 0x01, size: 12, r: 0x0000, g: 0x4444, b: 0xAAAA), // Geneva Bold Blue
            Span(text: " and ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "TeachText", fontID: 20, face: 0x02, size: 14, r: 0x0000, g: 0x6666, b: 0x2222), // Times Italic Green
            Span(text: " store rich typography inside the resource fork's ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "'styl'", fontID: 4, face: 0x01, size: 12, r: 0x7777, g: 0x2222, b: 0x8888), // Monaco Bold Purple
            Span(text: " resource (StScrpRec).\r\r", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "Supported Text Styles:\r", fontID: 0, face: 0x04, size: 14, r: 0, g: 0, b: 0), // Chicago Underline
            Span(text: "  • Bold, ", fontID: 3, face: 0x01, size: 12, r: 0x1111, g: 0x1111, b: 0x1111),
            Span(text: "Italic, ", fontID: 20, face: 0x02, size: 13, r: 0x1111, g: 0x1111, b: 0x1111),
            Span(text: "Underline, ", fontID: 3, face: 0x04, size: 12, r: 0x0000, g: 0x3333, b: 0xBBBB),
            Span(text: "Outline", fontID: 0, face: 0x08, size: 15, r: 0xCC00, g: 0x3300, b: 0x0000),
            Span(text: ", and ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "Shadow\r\r", fontID: 0, face: 0x10, size: 15, r: 0x2222, g: 0x4444, b: 0x8888),
            Span(text: "Code sample in Monaco 11pt:\r", fontID: 2, face: 0x02, size: 12, r: 0x4444, g: 0x4444, b: 0x4444),
            Span(text: "  aft afp connect --host 65280.42.250 --user eric\r", fontID: 4, face: 0x00, size: 11, r: 0x0000, g: 0x5555, b: 0x2222),
        ]

        var textData = Data()
        var stylData = Data()
        stylData.appendUInt16BE(UInt16(spans.count))

        for span in spans {
            let startOffset = Int32(textData.count)
            let encoded = MacRomanCodec.encodeWithReplacement(span.text)
            textData.append(encoded)

            stylData.appendUInt32BE(UInt32(bitPattern: startOffset))
            stylData.appendUInt16BE(UInt16(bitPattern: span.size + 4))
            stylData.appendUInt16BE(UInt16(bitPattern: span.size))
            stylData.appendUInt16BE(UInt16(bitPattern: span.fontID))
            stylData.append(span.face)
            stylData.append(0) // filler
            stylData.appendUInt16BE(UInt16(bitPattern: span.size))
            stylData.appendUInt16BE(span.r)
            stylData.appendUInt16BE(span.g)
            stylData.appendUInt16BE(span.b)
        }
        return (textData, stylData)
    }

    /// Captures focused Retina screenshots of all new Issue #58 rich Classic Mac viewers:
    /// 1) Resource Viewer 'snd ' waveform + audio controls
    /// 2) Resource Viewer 'PICT' v2 preview
    /// 3) Standalone PICT File Viewer (512-byte header)
    /// 4) SimpleText 'styl' Styled Text Viewer
    /// 5) Resource Viewer 'styl' Style Table inspector
    private static func runRichViewersCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.showToolbar = false
        appState.showChooser = false

        let client = AFPClient(transport: DemoNoOpAFPTransport())
        let session = BrowserSession(
            client: client,
            volumeID: 1,
            volumeName: "Macintosh HD",
            serverName: "Quadra 800",
            ownsVolume: false
        )
        var dirFI = FinderInfo(isDirectory: true)
        dirFI.windowRect = (top: 80, left: 80, bottom: 400, right: 600)
        session.directoryFinderInfo = dirFI
        appState.browserSessions = [session]

        let rsrcData = buildDemoResourceFork()
        session.setResourceViewer(data: rsrcData, fileName: "Scrapbook File")

        // 1. Resource Viewer — 'snd ' waveform & Play / Export WAV controls
        if let sndIdx = session.resourceViewerTypes.firstIndex(where: { $0.type == "snd " }) {
            session.resourceViewerSelectedTypeIndex = Int32(sndIdx)
            session.resourceViewerSelectedResIndex = 0
            session.updateSelectedResourcePreview()
        }
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(450)
        await snap("viewer-01-resource-snd.png", in: outputDir, focusedOnly: true)

        // 2. Resource Viewer — 'PICT' v2 resource preview
        if let pictIdx = session.resourceViewerTypes.firstIndex(where: { $0.type == "PICT" }) {
            session.resourceViewerSelectedTypeIndex = Int32(pictIdx)
            session.resourceViewerSelectedResIndex = 0
            session.updateSelectedResourcePreview()
        }
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(400)
        await snap("viewer-02-resource-pict.png", in: outputDir, focusedOnly: true)

        // 3. Resource Viewer — 'styl' resource Style Table inspector
        if let stylIdx = session.resourceViewerTypes.firstIndex(where: { $0.type == "styl" }) {
            session.resourceViewerSelectedTypeIndex = Int32(stylIdx)
            session.resourceViewerSelectedResIndex = 0
            session.updateSelectedResourcePreview()
            session.resourceViewerStylShowTable = true
        }
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(400)
        await snap("viewer-03-resource-styl-table.png", in: outputDir, focusedOnly: true)
        session.closeResourceViewer()

        // 4. Standalone PICT File Viewer (512-byte header stripped automatically)
        var pictFile = Data(count: 512)
        pictFile.append(buildDemoPICTResource())
        session.setContentViewerPICT(pictFile, fileName: "Platinum Banner.pict")
        SetWindowFocus.now("###textviewer_\(session.id)")
        await waitFrames(400)
        await snap("viewer-04-pict-file-viewer.png", in: outputDir, focusedOnly: true)

        // 5. SimpleText Styled Text Viewer ('TEXT' + 'styl')
        let (stylText, stylData) = buildDemoSimpleTextPair()
        session.setContentViewerStyledText(textData: stylText, stylData: stylData, fileName: "Read Me First")
        SetWindowFocus.now("###textviewer_\(session.id)")
        await waitFrames(400)
        await snap("viewer-05-simpletext-styl.png", in: outputDir, focusedOnly: true)
        session.closeContentViewer()

        await waitFrames(150)
        Application.quit()
    }

    /// Build a real Disk Copy 4.2 HFS volume in memory for authentic Classic Mac archive & disk image QA captures.
    private static func buildDemoDiskCopy42Image() -> Data {
        let blockSize = 512
        let firstAllocSector = 4
        let totalAllocBlocks = 64
        var img = Data(count: (firstAllocSector + totalAllocBlocks) * blockSize)

        func writeBE16(_ off: Int, _ v: UInt16) {
            img[off] = UInt8(v >> 8); img[off + 1] = UInt8(v & 0xFF)
        }
        func writeBE32(_ off: Int, _ v: UInt32) {
            img[off] = UInt8((v >> 24) & 0xFF); img[off + 1] = UInt8((v >> 16) & 0xFF)
            img[off + 2] = UInt8((v >> 8) & 0xFF); img[off + 3] = UInt8(v & 0xFF)
        }
        func writeBlocks(startBlock: Int, data: Data) {
            let start = (firstAllocSector + startBlock) * blockSize
            let len = min(data.count, img.count - start)
            img.replaceSubrange(start..<(start + len), with: data.prefix(len))
        }
        func makeHeaderNode(firstLeaf: UInt32, lastLeaf: UInt32, totalNodes: UInt32, numRecs: UInt32) -> Data {
            var node = Data(count: 512)
            node[8] = 0x01; node[11] = 3
            func put16(_ o: Int, _ v: UInt16) { node[o] = UInt8(v >> 8); node[o + 1] = UInt8(v & 0xFF) }
            func put32(_ o: Int, _ v: UInt32) {
                node[o] = UInt8((v >> 24) & 0xFF); node[o + 1] = UInt8((v >> 16) & 0xFF)
                node[o + 2] = UInt8((v >> 8) & 0xFF); node[o + 3] = UInt8(v & 0xFF)
            }
            put16(14, 1); put32(16, firstLeaf); put32(20, numRecs)
            put32(24, firstLeaf); put32(28, lastLeaf); put16(32, 512)
            put16(34, 37); put32(36, totalNodes)
            put16(510, 14); put16(508, 120); put16(506, 248); put16(504, 504)
            return node
        }
        func makeLeafNode(fLink: UInt32, bLink: UInt32, records: [Data]) -> Data {
            var node = Data(count: 512)
            func put16(_ o: Int, _ v: UInt16) { node[o] = UInt8(v >> 8); node[o + 1] = UInt8(v & 0xFF) }
            func put32(_ o: Int, _ v: UInt32) {
                node[o] = UInt8((v >> 24) & 0xFF); node[o + 1] = UInt8((v >> 16) & 0xFF)
                node[o + 2] = UInt8((v >> 8) & 0xFF); node[o + 3] = UInt8(v & 0xFF)
            }
            put32(0, fLink); put32(4, bLink); node[8] = 0xFF; node[9] = 1
            put16(10, UInt16(records.count))
            var cursor = 14
            for (i, rec) in records.enumerated() {
                put16(512 - 2 * (i + 1), UInt16(cursor))
                node.replaceSubrange(cursor..<(cursor + rec.count), with: rec)
                cursor += rec.count
            }
            put16(512 - 2 * (records.count + 1), UInt16(cursor))
            return node
        }
        func makeKey(parentID: UInt32, name: String) -> Data {
            let nb = Array(MacRomanCodec.encodeWithReplacement(name).prefix(31))
            var k = Data([UInt8(6 + nb.count), 0])
            k.appendUInt32BE(parentID)
            k.append(UInt8(nb.count))
            k.append(contentsOf: nb)
            if k.count % 2 != 0 { k.append(0) }
            return k
        }
        let macTs = ClassicMacDate.macTimestamp(from: Date(timeIntervalSince1970: 943_920_000))
        func makeDir(parentID: UInt32, id: UInt32, name: String, valence: UInt16, label: Int = 0) -> Data {
            var rec = makeKey(parentID: parentID, name: name)
            var b = Data(count: 70)
            b[0] = 1
            b[4] = UInt8(valence >> 8); b[5] = UInt8(valence & 0xFF)
            for (i, byte) in id.bigEndianBytes.enumerated() { b[6 + i] = byte }
            for (i, byte) in macTs.bigEndianBytes.enumerated() { b[10 + i] = byte; b[14 + i] = byte }
            var fi = FinderInfo(isDirectory: true)
            fi.finderFlags.setLabelColor(label)
            let fiData = fi.data
            b.replaceSubrange(22..<38, with: fiData.prefix(16))
            b.replaceSubrange(38..<54, with: fiData.suffix(16))
            rec.append(b)
            return rec
        }
        func makeFile(parentID: UInt32, id: UInt32, name: String, type: String, creator: String, label: Int = 0,
                      dataLen: Int, rsrcLen: Int, dataExt: (UInt16, UInt16), rsrcExt: (UInt16, UInt16)) -> Data {
            var rec = makeKey(parentID: parentID, name: name)
            var b = Data(count: 102)
            b[0] = 2
            var fi = FinderInfo(isDirectory: false)
            fi.fileType = Utilities.FourCharCode(type)
            fi.creator = Utilities.FourCharCode(creator)
            fi.finderFlags = [.hasBeenInited, .hasBundle]
            fi.finderFlags.setLabelColor(label)
            let fiData = fi.data
            b.replaceSubrange(4..<20, with: fiData.prefix(16))
            b.replaceSubrange(56..<72, with: fiData.suffix(16))
            func p32(_ o: Int, _ v: UInt32) {
                for (i, byte) in v.bigEndianBytes.enumerated() { b[o + i] = byte }
            }
            p32(20, id); p32(26, UInt32(dataLen)); p32(30, UInt32(((dataLen + 511) / 512) * 512))
            p32(36, UInt32(rsrcLen)); p32(40, UInt32(((rsrcLen + 511) / 512) * 512))
            p32(44, macTs); p32(48, macTs)
            b[74] = UInt8(dataExt.0 >> 8); b[75] = UInt8(dataExt.0 & 0xFF)
            b[76] = UInt8(dataExt.1 >> 8); b[77] = UInt8(dataExt.1 & 0xFF)
            b[86] = UInt8(rsrcExt.0 >> 8); b[87] = UInt8(rsrcExt.0 & 0xFF)
            b[88] = UInt8(rsrcExt.1 >> 8); b[89] = UInt8(rsrcExt.1 & 0xFF)
            rec.append(b)
            return rec
        }

        let readmeData = Data(demoReadmeText.utf8)
        let rsrcData = buildDemoResourceFork()
        let appData = Data(repeating: 0x4E, count: 1024)
        let rsrcBlocks = UInt16((rsrcData.count + 511) / 512)

        writeBlocks(startBlock: 10, data: readmeData)
        writeBlocks(startBlock: 14, data: appData)
        writeBlocks(startBlock: 18, data: rsrcData)

        // Empty Extents Overflow (block 0)
        writeBlocks(startBlock: 0, data: makeHeaderNode(firstLeaf: 0, lastLeaf: 0, totalNodes: 1, numRecs: 0))

        // Catalog B-Tree (blocks 1..3: header + 2 leaves)
        let leaf1 = makeLeafNode(fLink: 2, bLink: 0, records: [
            makeDir(parentID: 2, id: 16, name: "Utilities", valence: 2, label: 5),
            makeDir(parentID: 2, id: 17, name: "Documentation", valence: 1, label: 0),
            makeFile(parentID: 2, id: 18, name: "StuffIt Expander", type: "APPL", creator: "SITx", label: 6,
                     dataLen: appData.count, rsrcLen: rsrcData.count, dataExt: (14, 2), rsrcExt: (18, rsrcBlocks)),
        ])
        let leaf2 = makeLeafNode(fLink: 0, bLink: 1, records: [
            makeFile(parentID: 2, id: 19, name: "Read Me First", type: "TEXT", creator: "ttxt", label: 0,
                     dataLen: readmeData.count, rsrcLen: 0, dataExt: (10, 2), rsrcExt: (0, 0)),
            makeFile(parentID: 16, id: 20, name: "ResEdit 2.1.3", type: "APPL", creator: "RSED", label: 2,
                     dataLen: appData.count, rsrcLen: rsrcData.count, dataExt: (14, 2), rsrcExt: (18, rsrcBlocks)),
            makeFile(parentID: 16, id: 21, name: "Disk Copy 4.2", type: "APPL", creator: "dCpy", label: 0,
                     dataLen: appData.count, rsrcLen: 0, dataExt: (14, 2), rsrcExt: (0, 0)),
            makeFile(parentID: 17, id: 22, name: "Release Notes", type: "TEXT", creator: "ttxt", label: 0,
                     dataLen: readmeData.count, rsrcLen: 0, dataExt: (10, 2), rsrcExt: (0, 0)),
        ])
        writeBlocks(startBlock: 1, data: makeHeaderNode(firstLeaf: 1, lastLeaf: 2, totalNodes: 3, numRecs: 7))
        writeBlocks(startBlock: 2, data: leaf1)
        writeBlocks(startBlock: 3, data: leaf2)

        // MDB at offset 1024
        let mdb = 1024
        writeBE16(mdb, 0x4244)
        writeBE32(mdb + 2, macTs); writeBE32(mdb + 6, macTs)
        writeBE16(mdb + 12, 2); writeBE16(mdb + 18, UInt16(totalAllocBlocks))
        writeBE32(mdb + 20, UInt32(blockSize)); writeBE16(mdb + 28, UInt16(firstAllocSector))
        writeBE32(mdb + 30, 30); writeBE16(mdb + 34, 38)
        let vn = Array("StuffIt Expander 5.5".utf8)
        img[mdb + 36] = UInt8(vn.count)
        for (i, b) in vn.enumerated() { img[mdb + 37 + i] = b }
        writeBE32(mdb + 130, 512); writeBE16(mdb + 134, 0); writeBE16(mdb + 136, 1)
        writeBE32(mdb + 146, 1536); writeBE16(mdb + 150, 1); writeBE16(mdb + 152, 3)

        // Wrap in Disk Copy 4.2 header
        var dc42 = Data(count: 84)
        dc42[0] = UInt8(vn.count)
        for (i, b) in vn.enumerated() { dc42[1 + i] = b }
        for (i, b) in UInt32(img.count).bigEndianBytes.enumerated() { dc42[64 + i] = b }
        for (i, b) in ClassicMacCRC.diskCopy42Checksum(img).bigEndianBytes.enumerated() { dc42[72 + i] = b }
        dc42[80] = 0x03; dc42[81] = 0x22; dc42[82] = 0x01; dc42[83] = 0x00
        return dc42 + img
    }

    private static func runArchivesCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10)
        appState.stopDiscovery()
        appState.showChooser = false
        appState.showToolbar = false

        // 1. Read-Only HFS Disk Image Browser (List View with expanded folder + Type/Creator + Resource Fork icon)
        let dc42Data = buildDemoDiskCopy42Image()
        if let volume = try? HFSVolume.parse(dc42Data) {
            appState.openDiskImage(
                volume: volume,
                sourceName: "stuffit_expander_5.5.img",
                sourceLocation: "Quadra 800 — Macintosh HD"
            )
            if let diskSession = appState.diskImageSessions.first {
                diskSession.viewMode = .list
                if let utilDir = diskSession.items.first(where: { $0.name == "Utilities" }) {
                    diskSession.toggleFolderExpanded(utilDir)
                }
                if let expApp = diskSession.items.first(where: { $0.name == "StuffIt Expander" }) {
                    diskSession.selectedNodeIDs = [expApp.nodeID]
                }
                SetWindowFocus.now("###diskimage_\(diskSession.id)")
                await waitFrames(450)
                await snap("01-hfs-disk-image-list.png", in: outputDir, focusedOnly: true)

                // 2. Icon View of the same HFS Disk Image
                diskSession.viewMode = .icon
                await waitFrames(350)
                await snap("02-hfs-disk-image-icons.png", in: outputDir, focusedOnly: true)

                diskSession.isOpen = false
                await waitFrames(150)
            }
        }

        // 3. Platinum Finder window with Classic Mac archive files & Context Menu open
        let baseDate = Date(timeIntervalSince1970: 943_920_000)
        let archiveItems: [AFPFileInfo] = [
            makeDemoItem(nodeID: 10, parentID: 2, name: "Applications", isDir: true, label: 5, loc: (24, 18), offspring: 8, modDate: baseDate),
            makeDemoItem(nodeID: 11, parentID: 2, name: "MacTCP_2.0.6.sit", isDir: false, type: "SITD", creator: "SIT!", label: 0, loc: (132, 18), dataLen: 184_320, rsrcLen: 4096, modDate: baseDate),
            makeDemoItem(nodeID: 12, parentID: 2, name: "ResEdit_2.1.3.hqx", isDir: false, type: "TEXT", creator: "BnHq", label: 0, loc: (240, 18), dataLen: 612_400, rsrcLen: 0, modDate: baseDate),
            makeDemoItem(nodeID: 13, parentID: 2, name: "System_7.5.3.bin", isDir: false, type: "mBIN", creator: "MACS", label: 0, loc: (348, 18), dataLen: 1_474_688, rsrcLen: 0, modDate: baseDate),
            makeDemoItem(nodeID: 14, parentID: 2, name: "StuffIt_5.5.img", isDir: false, type: "dImg", creator: "dCpy", label: 6, loc: (24, 108), dataLen: 1_474_644, rsrcLen: 0, modDate: baseDate),
            makeDemoItem(nodeID: 15, parentID: 2, name: "SimpleText", isDir: false, type: "APPL", creator: "ttxt", label: 0, loc: (132, 108), dataLen: 4096, rsrcLen: 1837, modDate: baseDate),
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
        volInfo.freeBytes = 1_932_735_283
        session.volumeInfo = volInfo
        var dirFI = FinderInfo(isDirectory: true)
        dirFI.windowRect = (top: 80, left: 80, bottom: 440, right: 640)
        session.directoryFinderInfo = dirFI
        session.items = archiveItems
        session.rebuildListRows()
        session.viewMode = .icon
        session.selectedNodeIDs = [11] // MacTCP_2.0.6.sit
        appState.browserSessions = [session]
        SetWindowFocus.now("###browser_\(session.id)")
        await waitFrames(300)
        session.demoOpenContextMenuNodeID = 11
        await waitFrames(300)
        await snap("03-finder-archive-context-menu.png", in: outputDir, focusedOnly: true)
        session.isOpen = false
        appState.browserSessions = []
        await waitFrames(150)

        // 4. Settings -> Finder tab showing Classic Mac Archives auto-decode checkbox
        appState.openFinderIntegrationWindow()
        await waitFrames(350)
        await snap("04-settings-finder-archives.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false
        await waitFrames(150)
        PlatformBridge.exitProcess(0)
    }

    /// Captures macOS Finder Settings tab (regression check) and Linux FUSE Mounts Settings,
    /// AppleTalk Settings, Mounted Volumes, and Volume Select previews.
    private static func runFuseSettingsCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.showChooser = false
        appState.showToolbar = false
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        await waitFrames(250)

        let savedPlatformOverride = appState.mountUIPlatformOverride
        let savedFuseStatus = appState.fskitService.linuxFuseStatus
        let savedMountBase = appState.fskitService.linuxMountBaseDirectory
        let savedMounts = appState.fskitService.mountedVolumes
        let savedSelectedID = appState.fskitService.selectedMountID
        let savedExtStatus = appState.fskitService.extensionStatus

        // 1. macOS Settings -> Finder tab (confirm no regression on macOS)
        appState.mountUIPlatformOverride = .macOS
        appState.selectedSettingsTab = 1
        appState.showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("01-settings-macos-finder.png", in: outputDir, focusedOnly: true)

        // 2. Linux Settings -> FUSE Mounts tab (Ready state with active fuse.aftertalk mounts)
        appState.mountUIPlatformOverride = .linux
        appState.fskitService.linuxFuseStatus = LinuxFuseStatusInfo(
            fuseDevicePath: "/dev/fuse",
            fuseDeviceExists: true,
            fuseDeviceAccessible: true,
            fusermountPath: "/usr/bin/fusermount3"
        )
        appState.fskitService.extensionStatus = .enabled
        appState.fskitService.linuxMountBaseDirectory = "~/AfterTalk"
        appState.fskitService.mountedVolumes = [
            MountedVolumeEntry(
                id: "/home/eric/AfterTalk/Macintosh HD",
                name: "Macintosh HD",
                sourceURL: "aft://192.168.1.42/Macintosh HD",
                serverHost: "192.168.1.42",
                mountPoint: URL(fileURLWithPath: "/home/eric/AfterTalk/Macintosh HD", isDirectory: true),
                isReadOnly: false,
                totalBytes: 4_294_967_296,
                freeBytes: 2_847_391_744
            ),
            MountedVolumeEntry(
                id: "/home/eric/AfterTalk/Classic Archive",
                name: "Classic Archive",
                sourceURL: "aft://65280.226.251/Classic Archive",
                serverHost: "65280.226.251",
                mountPoint: URL(fileURLWithPath: "/home/eric/AfterTalk/Classic Archive", isDirectory: true),
                isReadOnly: true,
                totalBytes: 1_073_741_824,
                freeBytes: 412_316_860
            ),
        ]
        appState.fskitService.selectedMountID = "/home/eric/AfterTalk/Macintosh HD"
        appState.selectedSettingsTab = 1
        SetWindowFocus.now(AfterTalkWindowID.settings)
        await waitFrames(350)
        await snap("02-settings-linux-fuse-ready.png", in: outputDir, focusedOnly: true)

        // 3. Linux Settings -> FUSE Mounts tab (Unavailable state showing /dev/fuse + fusermount3 guidance)
        appState.fskitService.linuxFuseStatus = LinuxFuseStatusInfo(
            fuseDevicePath: "/dev/fuse",
            fuseDeviceExists: true,
            fuseDeviceAccessible: false,
            fusermountPath: nil
        )
        appState.fskitService.extensionStatus = .notInstalled
        appState.fskitService.mountedVolumes = []
        appState.fskitService.selectedMountID = nil
        await waitFrames(300)
        await snap("03-settings-linux-fuse-unavailable.png", in: outputDir, focusedOnly: true)

        // 4. Linux Settings -> AppleTalk tab (no macOS Helper / Network Access controls)
        let savedAdvancedOpen = appState.showAppleTalkAdvancedSection
        appState.showAppleTalkAdvancedSection = true
        appState.selectedSettingsTab = 0
        await waitFrames(300)
        await snap("04-settings-linux-appletalk.png", in: outputDir, focusedOnly: true)
        appState.showAppleTalkAdvancedSection = savedAdvancedOpen
        appState.showSettings = false

        // 5. Linux Mounted Volumes window
        appState.fskitService.extensionStatus = .enabled
        appState.fskitService.mountedVolumes = [
            MountedVolumeEntry(
                id: "/home/eric/AfterTalk/Macintosh HD",
                name: "Macintosh HD",
                sourceURL: "aft://192.168.1.42/Macintosh HD",
                serverHost: "192.168.1.42",
                mountPoint: URL(fileURLWithPath: "/home/eric/AfterTalk/Macintosh HD", isDirectory: true),
                isReadOnly: false,
                totalBytes: 4_294_967_296,
                freeBytes: 2_847_391_744
            ),
        ]
        appState.fskitService.selectedMountID = "/home/eric/AfterTalk/Macintosh HD"
        appState.showMountedVolumes = true
        SetWindowFocus.now(AfterTalkWindowID.mountedVolumes)
        await waitFrames(350)
        await snap("05-mounted-volumes-linux.png", in: outputDir, focusedOnly: true)
        appState.showMountedVolumes = false

        // 6. Linux Volume Select dialog ("File Manager (FUSE)")
        let demoClient = AFPClient(transport: DemoNoOpAFPTransport())
        appState.volumeSelectState = VolumeSelectState(
            client: demoClient,
            serverName: "Quadra 800",
            machineType: "Macintosh",
            selection: ServerSelection(name: "Quadra 800", transport: .tcp(host: "192.168.1.42", port: 548)),
            volumes: [("Macintosh HD", false), ("Classic Archive", false)],
            selectedVolumeIndex: 0,
            volumePassword: "",
            openDestination: 1
        )
        SetWindowFocus.now(AfterTalkWindowID.volumeSelect)
        await waitFrames(350)
        await snap("06-volume-select-linux.png", in: outputDir, focusedOnly: true)
        appState.volumeSelectState = nil

        // Restore state cleanly
        appState.mountUIPlatformOverride = savedPlatformOverride
        appState.fskitService.linuxFuseStatus = savedFuseStatus
        appState.fskitService.linuxMountBaseDirectory = savedMountBase
        appState.fskitService.mountedVolumes = savedMounts
        appState.fskitService.selectedMountID = savedSelectedID
        appState.fskitService.extensionStatus = savedExtStatus
        await waitFrames(150)
        PlatformBridge.exitProcess(0)
    }
}
