// ScreenshotCapture.swift
// AfterTalkGUI
//
// Automated Retina Metal screenshot capture driver for documentation and visual QA.
// Only active when the AFTERTALK_CAPTURE_DIR environment variable is set.

import Darwin
import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import AppleTalkCore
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
        guard let dirPath = ProcessInfo.processInfo.environment["AFTERTALK_CAPTURE_DIR"],
              !dirPath.isEmpty else {
            return
        }
        appState.hasAutoStartedDiscovery = true
        let outputDir = URL(fileURLWithPath: dirPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        Task { @MainActor in
            await runCaptureSequence(appState: appState, outputDir: outputDir)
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
        let sz = getxattr(path, name, nil, 0, 0, 0)
        guard sz > 0 else { return nil }
        var buf = Data(count: sz)
        let n = buf.withUnsafeMutableBytes { ptr in
            getxattr(path, name, ptr.baseAddress, ptr.count, 0, 0)
        }
        guard n > 0 else { return nil }
        return n < sz ? buf.prefix(n) : buf
    }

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

    private static func runCaptureSequence(appState: AppState, outputDir: URL) async {
        // Ensure Lavender scheme initially
        appState.selectScheme(10)
        appState.stopDiscovery()
        appState.discoveryError = ""

        // 1. Classic Mac OS 9 Chooser (with discovered AppleTalk servers & default OK button ring)
        appState.transportMode = 0
        appState.discoveredServers = [
            DiscoveredServer(object: "PowerMac G4", type: "AFPServer", zone: "*", network: 65280, node: 142, socket: 254, lastSeen: Date(), isUnavailable: false),
            DiscoveredServer(object: "Macintosh SE/30", type: "AFPServer", zone: "*", network: 65280, node: 88, socket: 254, lastSeen: Date(), isUnavailable: false),
            DiscoveredServer(object: "Quadra 840AV", type: "AFPServer", zone: "*", network: 65280, node: 201, socket: 254, lastSeen: Date(), isUnavailable: false),
        ]
        appState.selectedServerIndex = 0
        appState.showChooser = true
        await waitFrames(350)
        await snap("01-chooser.png", in: outputDir)

        // Build rich demo BrowserSession backed by /tmp/aft-demo artifacts
        let demoRoot = "/tmp/aft-demo"
        let rsrcData = readXattr("\(demoRoot)/SimpleText", name: "com.apple.ResourceFork") ?? Data()
        let readmeData = (try? Data(contentsOf: URL(fileURLWithPath: "\(demoRoot)/Read Me First"))) ?? Data()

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
        }

        // Restore Lavender scheme before exiting
        appState.selectScheme(10)
        await waitFrames(150)
        Application.quit()
    }
}
