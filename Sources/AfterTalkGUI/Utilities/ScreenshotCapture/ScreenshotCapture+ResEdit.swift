// ScreenshotCapture+ResEdit.swift
// AfterTalkGUI
//
// Rich ResEdit & 68K Disassembler Resource Fork fixture and Light/Dark 2x Retina
// headless offscreen Metal QA capture sequence (`AFTERTALK_RESEDIT_CAPTURE=1`).

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import ClassicMacFormats
import Utilities

extension ScreenshotCapture {
    /// Builds a comprehensive Classic Mac OS application resource fork exercising
    /// ResEdit structured decoders (DLOG/DITL, ALRT, MENU/MBAR, CURS, PAT , ppat,
    /// cicn, ICN#/icl8, clut, NFNT, vers, STR#, BNDL/FREF, SIZE, cfrg) and 68K
    /// disassembler resources (CODE 0 Jump Table, CODE 1 segment with A-line traps, DRVR).
    static func buildResEditDemoResourceFork() -> Data {
        // 1. DLOG #128 + DITL #128 ("Connect to AppleShare Server")
        var dlog = Data()
        rect(&dlog, 60, 80, 236, 420) // 340 x 176
        be16s(&dlog, 5) // movableDBoxProc
        dlog.append(contentsOf: [1, 0, 1, 0]) // visible, goAway
        be32(&dlog, 0x41465032) // 'AFP2'
        be16s(&dlog, 128) // DITL 128
        pstr(&dlog, "Connect to AppleShare")
        if dlog.count % 2 != 0 { dlog.append(0) }
        be16(&dlog, 0x280A) // centerMainScreen

        let ditl = demoDialogItems()

        // 2. MENU #129 ("File") & MBAR #128
        var menuFile = Data()
        be16s(&menuFile, 129); be32(&menuFile, 0); be16s(&menuFile, 0); be16(&menuFile, 0)
        be32(&menuFile, 0xFFFF_FFFB) // item 2 separator disabled
        pstr(&menuFile, "File")
        pstr(&menuFile, "New Folder"); menuFile.append(contentsOf: [0, UInt8(ascii: "N"), 0, 0])
        pstr(&menuFile, "Open..."); menuFile.append(contentsOf: [0, UInt8(ascii: "O"), 0, 0])
        pstr(&menuFile, "-"); menuFile.append(contentsOf: [0, 0, 0, 0])
        pstr(&menuFile, "Get Info"); menuFile.append(contentsOf: [0, UInt8(ascii: "I"), 0, 0])
        pstr(&menuFile, "Quit"); menuFile.append(contentsOf: [0, UInt8(ascii: "Q"), 0, 0])
        menuFile.append(0)

        var mbar = Data()
        be16(&mbar, 1); be16s(&mbar, 129)

        // 3. CURS #128 (Classic Mac Arrow Cursor, hotspot (1, 1))
        let curs = demoArrowCursor()

        // 4. PAT  #128 (Classic Mac Desktop Weave)
        let pat = Data([0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55])

        // 5. clut #128 (Classic 16-Color System Palette)
        let clut = demoSystemPalette()

        // 6. CODE #0 (Jump Table) & CODE #1 (Classic Mac 68K Main Event Loop with A-line Traps + MacsBug symbol)
        var code0 = Data()
        be32(&code0, 0x0030); be32(&code0, 0x0400); be32(&code0, 0x0010); be32(&code0, 0x0020)
        be16(&code0, 0x0000); be16(&code0, 0x3F3C); be16(&code0, 0x0001); be16(&code0, 0xA9F0)
        be16(&code0, 0x0048); be16(&code0, 0x3F3C); be16(&code0, 0x0002); be16(&code0, 0xA9F0)

        let code1 = demoMainCodeSegment()

        // 7. SIZE #-1, vers #1, cfrg #0
        var sizeRes = Data()
        be16(&sizeRes, 0x58F8); be32(&sizeRes, 2_097_152); be32(&sizeRes, 1_048_576)

        var vers = Data([0x01, 0x40, 0x80, 0x00, 0x00, 0x00])
        pstr(&vers, "1.4"); pstr(&vers, "AfterTalk ResEdit Demo 1.4, Mac OS 9.2.2")

        var cfrg = Data(count: 32)
        cfrg[11] = 1; cfrg[31] = 1
        var cMember = Data("pwpc".utf8)
        be32(&cMember, 0); be32(&cMember, 0x0140_8000); be32(&cMember, 0x0100_8000)
        be32(&cMember, 65536); be16s(&cMember, 0); cMember.append(1); cMember.append(1)
        be32(&cMember, 0); be32(&cMember, 0); be32(&cMember, 0); be32(&cMember, 0)
        let cName = "AppleShareClient"
        let cSize = ((42 + 1 + cName.count) + 3) & ~3
        be16(&cMember, UInt16(cSize)); pstr(&cMember, cName)
        while cMember.count < cSize { cMember.append(0) }
        cfrg.append(cMember)

        let entries: [DemoResource] = [
            DemoResource(type: "cfrg", id: 0, name: "PowerPC Fragment", data: cfrg),
            DemoResource(type: "clut", id: 128, name: "System 16 Colors", data: clut),
            DemoResource(type: "CODE", id: 0, name: "Jump Table", data: code0),
            DemoResource(type: "CODE", id: 1, name: "Main Segment", data: code1),
            DemoResource(type: "CURS", id: 128, name: "Arrow Cursor", data: curs),
            DemoResource(type: "DITL", id: 128, name: "Connect Items", data: ditl),
            DemoResource(type: "DLOG", id: 128, name: "Connect Dialog", data: dlog),
            DemoResource(type: "MBAR", id: 128, name: "Main Menu Bar", data: mbar),
            DemoResource(type: "MENU", id: 129, name: "File Menu", data: menuFile),
            DemoResource(type: "PAT ", id: 128, name: "Desktop Weave", data: pat),
            DemoResource(type: "PICT", id: 128, name: "Platinum Banner", data: buildDemoPICTResource()),
            DemoResource(type: "SIZE", id: -1, name: "App Partition", data: sizeRes),
            DemoResource(type: "snd ", id: 128, name: "Sosumi Chime", data: buildDemoSoundResource()),
            DemoResource(type: "vers", id: 1, name: "Application Version", data: vers),
        ]

        return demoResourceFile(entries)
    }

    /// The items of the dialog, as a `DITL` resource.
    private static func demoDialogItems() -> Data {
        var ditl = Data()
        be16(&ditl, 6) // 7 items
        // #1 Connect button
        be32(&ditl, 0); rect(&ditl, 138, 244, 160, 324); ditl.append(4); pstr(&ditl, "Connect")
        if "Connect".count % 2 != 0 { ditl.append(0) }
        // #2 Cancel button
        be32(&ditl, 0); rect(&ditl, 138, 160, 160, 232); ditl.append(4); pstr(&ditl, "Cancel")
        // #3 Static text label
        be32(&ditl, 0); rect(&ditl, 16, 16, 34, 320); ditl.append(0x88); pstr(&ditl, "Select a Classic Mac server on AppleTalk:")
        if "Select a Classic Mac server on AppleTalk:".count % 2 != 0 { ditl.append(0) }
        // #4 Edit text server address
        be32(&ditl, 0); rect(&ditl, 42, 16, 62, 320); ditl.append(16); pstr(&ditl, "Quadra 800:AFPServer@Studio")
        if "Quadra 800:AFPServer@Studio".count % 2 != 0 { ditl.append(0) }
        // #5 Checkbox
        be32(&ditl, 0); rect(&ditl, 74, 18, 92, 240); ditl.append(5); pstr(&ditl, "Save password in Keychain")
        if "Save password in Keychain".count % 2 != 0 { ditl.append(0) }
        // #6 Radio button 1
        be32(&ditl, 0); rect(&ditl, 100, 18, 118, 164); ditl.append(6); pstr(&ditl, "Registered User")
        if "Registered User".count % 2 != 0 { ditl.append(0) }
        // #7 Radio button 2
        be32(&ditl, 0); rect(&ditl, 100, 174, 118, 280); ditl.append(6); pstr(&ditl, "Guest")
        if "Guest".count % 2 != 0 { ditl.append(0) }
        return ditl
    }

    /// The arrow as a `CURS` resource, with its hot spot at (1, 1).
    private static func demoArrowCursor() -> Data {
        var curs = Data(count: 68)
        let arrowData: [UInt16] = [
            0x0000, 0x4000, 0x6000, 0x7000, 0x7800, 0x7C00, 0x7E00, 0x7F00,
            0x7F80, 0x7C00, 0x6C00, 0x4600, 0x0600, 0x0300, 0x0300, 0x0000,
        ]
        let arrowMask: [UInt16] = [
            0xC000, 0xE000, 0xF000, 0xF800, 0xFC00, 0xFE00, 0xFF00, 0xFF80,
            0xFFC0, 0xFFE0, 0xFE00, 0xEF00, 0xCF00, 0x8780, 0x0780, 0x0380,
        ]
        for i in 0..<16 {
            curs[i * 2] = UInt8(arrowData[i] >> 8); curs[i * 2 + 1] = UInt8(arrowData[i] & 0xFF)
            curs[32 + i * 2] = UInt8(arrowMask[i] >> 8); curs[32 + i * 2 + 1] = UInt8(arrowMask[i] & 0xFF)
        }
        curs[65] = 1; curs[67] = 1
        return curs
    }

    /// The 16 colors of the classic system palette as a `clut` resource.
    private static func demoSystemPalette() -> Data {
        let sys16: [(UInt16, UInt16, UInt16)] = [
            (0xFFFF, 0xFFFF, 0xFFFF), (0xFC00, 0xF37D, 0x052F), (0xFFFF, 0x648A, 0x028C), (0xDD6B, 0x08C2, 0x06A2),
            (0xF2D7, 0x0856, 0x84EC), (0x46E3, 0x0000, 0xA53E), (0x0000, 0x0000, 0xD400), (0x0241, 0xAB54, 0xEAFF),
            (0x1F21, 0xB793, 0x1431), (0x0000, 0x64AF, 0x11B0), (0x5600, 0x2C9D, 0x0524), (0x90D7, 0x7160, 0x3A34),
            (0xC000, 0xC000, 0xC000), (0x8000, 0x8000, 0x8000), (0x4000, 0x4000, 0x4000), (0x0000, 0x0000, 0x0000),
        ]
        var clut = Data()
        be32(&clut, 0x0000_0004); be16(&clut, 0); be16(&clut, UInt16(sys16.count - 1))
        for (idx, rgb) in sys16.enumerated() {
            be16(&clut, UInt16(idx)); be16(&clut, rgb.0); be16(&clut, rgb.1); be16(&clut, rgb.2)
        }
        return clut
    }

    private struct DemoResource { let type: String; let id: Int16; let name: String; let data: Data }

    // Big-endian fields, Pascal strings and QuickDraw rectangles.
    private static func be16(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
    }
    private static func be16s(_ d: inout Data, _ v: Int16) { be16(&d, UInt16(bitPattern: v)) }
    private static func be32(_ d: inout Data, _ v: UInt32) {
        d.append(UInt8((v >> 24) & 0xFF)); d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
    }
    private static func pstr(_ d: inout Data, _ text: String) {
        let b = Array(text.utf8)
        d.append(UInt8(b.count)); d.append(contentsOf: b)
    }
    private static func rect(_ d: inout Data, _ t: Int16, _ l: Int16, _ b: Int16, _ r: Int16) {
        be16s(&d, t); be16s(&d, l); be16s(&d, b); be16s(&d, r)
    }

    /// A 68K event loop with A-line traps, for the disassembler.
    private static func demoMainCodeSegment() -> Data {
        var code1 = Data()
        be16(&code1, 0x0000); be16(&code1, 0x0001) // 4-byte near-model segment header
        be16(&code1, 0x4E56); be16(&code1, 0xFFE8) // LINK A6,#-$18
        be16(&code1, 0x48E7); be16(&code1, 0x1F38) // MOVEM.L D3-D7/A2-A4,-(A7)
        be16(&code1, 0x486D); be16(&code1, 0xFFFC) // PEA -$04(A5)
        be16(&code1, 0xA86E)                       // _InitGraf
        be16(&code1, 0xA8FE)                       // _InitFonts
        be16(&code1, 0xA912)                       // _InitWindows
        be16(&code1, 0xA930)                       // _InitMenus
        be16(&code1, 0xA97B)                       // _InitDialogs
        be16(&code1, 0xA850)                       // _InitCursor
        be16(&code1, 0x4267)                       // CLR.W -(A7)
        be16(&code1, 0x3F3C); be16(&code1, 0x0080) // MOVE.W #$0080,-(A7)
        be16(&code1, 0x42A7)                       // CLR.L -(A7)
        be16(&code1, 0x2F3C); be32(&code1, 0xFFFF_FFFF) // MOVE.L #$FFFFFFFF,-(A7)
        be16(&code1, 0xA97C)                       // _GetNewDialog
        be16(&code1, 0x285F)                       // MOVEA.L (A7)+,A4
        be16(&code1, 0x42A7)                       // CLR.L -(A7)
        be16(&code1, 0x486E); be16(&code1, 0xFFFE) // PEA -$02(A6)
        be16(&code1, 0xA991)                       // _ModalDialog
        be16(&code1, 0x2F0C)                       // MOVE.L A4,-(A7)
        be16(&code1, 0xA983)                       // _DisposDialog
        be16(&code1, 0xA9F4)                       // _ExitToShell
        be16(&code1, 0x4CDF); be16(&code1, 0x1CF8) // MOVEM.L (A7)+,D3-D7/A2-A4
        be16(&code1, 0x4E5E)                       // UNLK A6
        be16(&code1, 0x4E75)                       // RTS
        code1.append(contentsOf: [0x80, 0x08] + Array("MainLoop".utf8) + [0x00, 0x00])
        return code1
    }

    /// Puts resources into a resource fork: header, data and the map that lists them by type.
    private static func demoResourceFile(_ entries: [DemoResource]) -> Data {
        // Group entries by 4-character type to build a spec-valid Resource Map
        var grouped: [(type: String, items: [DemoResource])] = []
        for e in entries {
            if let idx = grouped.firstIndex(where: { $0.type == e.type }) {
                grouped[idx].items.append(e)
            } else {
                grouped.append((e.type, [e]))
            }
        }

        var dataSec = Data()
        var nameSec = Data()
        var typeList = Data()
        be16(&typeList, UInt16(grouped.count - 1))
        let typeListLen = 2 + grouped.count * 8
        var refList = Data()

        for group in grouped {
            let refOffset = typeListLen + refList.count
            typeList.append(contentsOf: Array(group.type.utf8.prefix(4)))
            be16(&typeList, UInt16(group.items.count - 1))
            be16(&typeList, UInt16(refOffset))

            for e in group.items {
                let dataOff = UInt32(dataSec.count)
                be32(&dataSec, UInt32(e.data.count))
                dataSec.append(e.data)

                let nameOff = Int16(nameSec.count)
                pstr(&nameSec, e.name)

                be16s(&refList, e.id)
                be16s(&refList, nameOff)
                refList.append(0x00)
                refList.append(UInt8((dataOff >> 16) & 0xFF))
                refList.append(UInt8((dataOff >> 8) & 0xFF))
                refList.append(UInt8(dataOff & 0xFF))
                be32(&refList, 0)
            }
        }

        let dataOffset: UInt32 = 256
        let dataLen = UInt32(dataSec.count)
        let mapOffset = dataOffset + dataLen
        let mapHeaderLen = 28
        let nameListOffset = UInt16(mapHeaderLen + typeList.count + refList.count)
        let mapLen = UInt32(Int(nameListOffset) + nameSec.count)

        var header = Data()
        be32(&header, dataOffset); be32(&header, mapOffset)
        be32(&header, dataLen); be32(&header, mapLen)

        var file = header
        file.append(Data(count: 256 - header.count))
        file.append(dataSec)
        file.append(header)
        file.append(Data(count: 8))
        be16(&file, UInt16(mapHeaderLen))
        be16(&file, nameListOffset)
        file.append(typeList)
        file.append(refList)
        file.append(nameSec)
        return file
    }

    /// Captures Light and Dark 2x Retina headless Metal screenshots of the upgraded
    /// ResEdit Resource Viewer (DLOG/DITL wireframe, 68K Disassembler with A-line traps,
    /// CURS with hotspot crosshair, and clut color palette grid).
    static func runResEditCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.appearance.selectScheme(10, persist: false) // Classic Mac OS 9 Lavender
        appState.discovery.stop()
        appState.discovery.bonjour.clearResults()
        appState.showMainWindow = false

        let client = AFPClient(transport: DemoNoOpAFPTransport())
        let session = BrowserSession(
            client: client,
            volumeID: 1,
            volumeName: "Macintosh HD",
            serverName: "Quadra 800",
            ownsVolume: false
        )
        appState.browserSessions = [session]
        session.setResourceViewer(data: buildResEditDemoResourceFork(), fileName: "AppleShare Client")

        func selectResource(type: String, id: Int16? = nil) {
            if let tIdx = session.resourceViewerTypes.firstIndex(where: { $0.type == type }) {
                session.resourceViewerSelectedTypeIndex = Int32(tIdx)
                let list = session.resourcesForSelectedType()
                if let id, let rIdx = list.firstIndex(where: { $0.id == id }) {
                    session.resourceViewerSelectedResIndex = Int32(rIdx)
                } else {
                    session.resourceViewerSelectedResIndex = 0
                }
                session.resourceViewer.activeInspectorTab = 0
                session.updateSelectedResourcePreview()
            }
        }

        // Light Platinum captures
        appState.appearance.modeOverride = .light
        appState.appearance.applyMode()
        await waitFrames(250)

        selectResource(type: "DLOG", id: 128)
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(450)
        await snap("resedit-dlog-light.png", in: outputDir, focusedOnly: true)

        selectResource(type: "CODE", id: 1)
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(400)
        await snap("resedit-68k-light.png", in: outputDir, focusedOnly: true)

        selectResource(type: "CURS", id: 128)
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(400)
        await snap("resedit-curs-light.png", in: outputDir, focusedOnly: true)

        selectResource(type: "clut", id: 128)
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(400)
        await snap("resedit-clut-light.png", in: outputDir, focusedOnly: true)

        // Dark Platinum captures
        appState.appearance.modeOverride = .dark
        appState.appearance.applyMode()
        await waitFrames(250)

        selectResource(type: "DLOG", id: 128)
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(450)
        await snap("resedit-dlog-dark.png", in: outputDir, focusedOnly: true)

        selectResource(type: "CODE", id: 1)
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(400)
        await snap("resedit-68k-dark.png", in: outputDir, focusedOnly: true)

        session.closeResourceViewer()
        await waitFrames(150)
        Application.quit()
    }
}
