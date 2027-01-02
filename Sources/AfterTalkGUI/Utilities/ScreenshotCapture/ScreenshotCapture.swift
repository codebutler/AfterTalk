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
import ClassicMacFormats

/// A connection that does nothing, for screenshots of windows that need a server.
actor DemoNoOpAFPTransport: AFPTransport {
    func connect() async throws {}
    func disconnect() async {}
    func getServerStatus() async throws -> Data { Data() }
    func openSession() async throws {}
    func sendAFPCommand(_ commandData: Data) async throws -> Data { Data() }
    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data { Data() }
}

/// Takes the screenshots for the documentation and for checking changes.
@MainActor
enum ScreenshotCapture {
    /// True when launched in live interactive mock mode (`AFTERTALK_MOCK=1` or `--mock`).
    static var isInteractiveMockMode: Bool {
        ProcessInfo.processInfo.environment["AFTERTALK_MOCK"] == "1"
            || CommandLine.arguments.contains("--mock")
    }

    /// True when running an automated headless screenshot, idle-purity, Wayland demo,
    /// or interactive mock session that must never overwrite the host's `UserDefaults`.
    static var isAutomatedCaptureSession: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["AFTERTALK_CAPTURE_DIR"]?.isEmpty == false
            || env["AFTERTALK_IDLE_PURITY_CHECK"] == "1"
            || env["AFTERTALK_WAYLAND_DEMO"] == "1"
            || env["AFTERTALK_WAYLAND_HERO"] == "1"
            || isInteractiveMockMode
    }

    /// Every capture with the environment variable that starts it. Without one, `runCaptureSequence` runs.
    private static let captures: [(variable: String, run: @MainActor (AppState, URL) async -> Void)] = [
        ("AFTERTALK_NETWORK_MAP_CAPTURE", { await runNetworkMapCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_AIRPRINT_CAPTURE", { await runAirPrintCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_WEBSITE_DOCS_CAPTURE", { await runWebsiteDocsCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_BACKUP_CAPTURE", { await runBackupCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_TOOLBAR_CAPTURE", { await runToolbarCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_SETTINGS_NAV_CAPTURE", { await runSettingsNavCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_SETUP_WIZARD_CAPTURE", { await runSetupWizardCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_HELPER_UI_CAPTURE", { await runHelperUICaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_ABOUT_CAPTURE", { await runAboutCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_UPDATE_CAPTURE", { await runUpdateCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_KEYBOARD_NAV_CAPTURE", { await runKeyboardNavCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_MCP_CAPTURE", { await runMCPCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_REMOTE_MANAGEMENT_CAPTURE", { await runRemoteManagementCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_CHANGE_PASSWORD_CAPTURE", { await runChangePasswordCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_ANA_CAPTURE", { await runANACaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_REMOTE_CAPTURE", { await runRemoteCaptureAndKeysSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_PPC_CAPTURE", { await runPPCCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_SCRIPT_EDITOR_CAPTURE", { await runScriptEditorCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_P2P_CAPTURE", { await runP2PCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_APPLESHARE_LIVE_CAPTURE", { await runAppleShareLiveCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_DISK_IMAGE_SHARING_CAPTURE", { await runDiskImageSharingCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_REMOTE_AFP_PROXY_CAPTURE", { await runRemoteAFPProxyCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_SERVER_MESSAGES_CAPTURE", { await runServerMessagesCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_MACPAINT_HYPERCARD_CAPTURE", { await runMacPaintHyperCardCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_QUICKLOOK_CAPTURE", { await runQuickLookCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_RESEDIT_CAPTURE", { await runResEditCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_VIEWERS_CAPTURE", { await runRichViewersCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_ARCHIVES_CAPTURE", { await runArchivesCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_RECURSIVE_UNPACK_CAPTURE", { await runRecursiveUnpackCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_OMARCHY_CAPTURE", { await runOmarchyAppearanceCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_FUSE_CAPTURE", { await runFuseSettingsCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_ROUTER_CAPTURE", { await runRouterCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_ARAP_CAPTURE", { await runARAPCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_PROXY_CAPTURE", { await runProxyCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_INSPECTOR_CAPTURE", { await runInspectorCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_TASHTALK_CAPTURE", { await runTashTalkCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_MACIP_CAPTURE", { await runMacIPCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_CHAT_CAPTURE", { await runChatCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_TIME_CAPTURE", { await runTimeCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_NETBOOT_CAPTURE", { await runNetBootCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_PACKET_MONITOR_CAPTURE", { await runPacketMonitorCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_PING_CAPTURE", { await runPingCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_PRINTERS_CONSISTENCY_CAPTURE", { await runPrintersConsistencyCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_LASERWRITER_UTILITY_CAPTURE", { await runLaserWriterUtilityCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_CLASSIC_PRINTERS_CAPTURE", { await runClassicPrintersCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_LPR_CAPTURE", { await runLPRPrintingCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_LIVE_PAP_CAPTURE", { await runLivePAPCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_LIVE_HERO", { await runLiveHeroCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_ALIGNED_HERO", { await runAlignedHeroCaptureSequence(appState: $0, outputDir: $1) }),
        ("AFTERTALK_HERO_CAPTURE", { await runHeroCaptureSequence(appState: $0, outputDir: $1) }),
    ]

    static func startIfRequested(appState: AppState) {
        if appState.showWidgetGallery {
            appState.hasAutoStartedDiscovery = true
            appState.showMainWindow = false
            return
        }
        if isInteractiveMockMode {
            appState.hasAutoStartedDiscovery = true
            Task { @MainActor in
                await setupInteractiveMockMode(appState: appState)
            }
            return
        }
        if ProcessInfo.processInfo.environment["AFTERTALK_WAYLAND_DEMO"] == "1" {
            appState.hasAutoStartedDiscovery = true
            Task { @MainActor in
                await setupMultiWindowDemo(appState: appState)
            }
            return
        }
        if ProcessInfo.processInfo.environment["AFTERTALK_WAYLAND_HERO"] == "1" {
            appState.hasAutoStartedDiscovery = true
            Task { @MainActor in
                await setupWaylandHeroDemo(appState: appState)
            }
            return
        }
        if ProcessInfo.processInfo.environment["AFTERTALK_IDLE_PURITY_CHECK"] == "1" {
            appState.hasAutoStartedDiscovery = true
            Task { @MainActor in
                await runIdlePurityCheck(appState: appState)
            }
            return
        }
        guard let dirPath = ProcessInfo.processInfo.environment["AFTERTALK_CAPTURE_DIR"],
              !dirPath.isEmpty else {
            return
        }
        appState.computerName.choose("AfterTalk Server", save: false)
        appState.hasAutoStartedDiscovery = true
        // The website shows the Mac app, also in pictures made on Linux.
        if ProcessInfo.processInfo.environment["AFTERTALK_CAPTURE_PLATFORM"] == "macos" {
            appState.mountUIPlatformOverride = .macOS
        }
        let outputDir = URL(fileURLWithPath: dirPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        Task { @MainActor in
            let env = ProcessInfo.processInfo.environment
            let capture = captures.first { env[$0.variable] == "1" }?.run ?? { await runCaptureSequence(appState: $0, outputDir: $1) }
            await capture(appState, outputDir)
        }
    }

    static func waitFrames(_ milliseconds: Int = 250) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    static func snap(_ name: String, in dir: URL, focusedOnly: Bool = false) async {
        let url = dir.appendingPathComponent(name)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Application.requestSnapshot(to: url, focusedOnly: focusedOnly) {
                cont.resume()
            }
        }
    }

    static func readXattr(_ path: String, name: String) -> Data? {
        PlatformBridge.readXattr(path, name: name)
    }

    /// Build a valid Classic Mac OS Resource Fork binary blob with icl8, ICN#, STR#, and vers
    /// so visual QA screenshots always show a populated ResEdit browser even without /tmp/aft-demo.
    static func buildDemoResourceFork() -> Data {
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

    static let demoReadmeText = """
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

    static func makeDemoItem(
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
            fi.fileType = ClassicMacFormats.FourCharCode(type)
            fi.creator = ClassicMacFormats.FourCharCode(creator)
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

}
