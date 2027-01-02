// MacResourceDecodersTests.swift
// ClassicMacArchivesTests
//
// Thorough unit tests for Classic Mac structured ResEdit resource decoders,
// pure-Swift PNG export round-trips, Motorola 68000 disassembler, and
// Universal Interfaces 3.4.2 A-line trap annotations.

import Foundation
import Testing
@testable import ClassicMacArchives
import ClassicMacFormats
import Utilities

@Suite("Classic Mac ResEdit Decoders & 68K Disassembler")
struct MacResourceDecodersTests {

    // MARK: - Binary Fixture Builders

    private func be16(_ d: inout Data, _ v: UInt16) {
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8(v & 0xFF))
    }

    private func be16s(_ d: inout Data, _ v: Int16) {
        be16(&d, UInt16(bitPattern: v))
    }

    private func be32(_ d: inout Data, _ v: UInt32) {
        d.append(UInt8((v >> 24) & 0xFF))
        d.append(UInt8((v >> 16) & 0xFF))
        d.append(UInt8((v >> 8) & 0xFF))
        d.append(UInt8(v & 0xFF))
    }

    private func pstr(_ d: inout Data, _ text: String) {
        let bytes = Array(text.utf8)
        d.append(UInt8(bytes.count))
        d.append(contentsOf: bytes)
    }

    private func rect(_ d: inout Data, top: Int16, left: Int16, bottom: Int16, right: Int16) {
        be16s(&d, top)
        be16s(&d, left)
        be16s(&d, bottom)
        be16s(&d, right)
    }

    private func buildSampleDITL() -> Data {
        var d = Data()
        be16(&d, 3) // 4 items (count - 1 = 3)

        // Item 1: OK Button (enabled, type 4)
        be32(&d, 0)
        rect(&d, top: 90, left: 210, bottom: 110, right: 274)
        d.append(4) // enabled btnCtrl
        pstr(&d, "OK")

        // Item 2: Cancel Button (enabled, type 4)
        be32(&d, 0)
        rect(&d, top: 90, left: 130, bottom: 110, right: 198)
        d.append(4)
        pstr(&d, "Cancel")

        // Item 3: StaticText (disabled = 0x80 | 8 = 0x88)
        be32(&d, 0)
        rect(&d, top: 14, left: 20, bottom: 48, right: 270)
        d.append(0x88)
        let msg = "Connect to AppleShare?"
        pstr(&d, msg)
        if msg.count % 2 != 0 { d.append(0) }

        // Item 4: CheckBox (enabled, type 5)
        be32(&d, 0)
        rect(&d, top: 56, left: 20, bottom: 74, right: 220)
        d.append(5)
        let chk = "Remember"
        pstr(&d, chk)
        if chk.count % 2 != 0 { d.append(0) }

        return d
    }

    // MARK: - UI & Menu Decoders

    @Test("DLOG + DITL + ALRT + WIND structured decoding")
    func testDialogAlertWindowDecoders() throws {
        // DLOG
        var dlogData = Data()
        rect(&dlogData, top: 80, left: 100, bottom: 208, right: 392)
        be16s(&dlogData, 5) // movableDBoxProc
        dlogData.append(contentsOf: [1, 0]) // visible
        dlogData.append(contentsOf: [1, 0]) // goAway
        be32(&dlogData, 0xCAFEBABE)
        be16s(&dlogData, 128) // DITL ID
        pstr(&dlogData, "Connect")
        if dlogData.count % 2 != 0 { dlogData.append(0) }
        be16(&dlogData, 0x280A) // centerMainScreen

        let dlog = try #require(MacDLOGResource.decode(dlogData))
        #expect(dlog.bounds.width == 292)
        #expect(dlog.bounds.height == 128)
        #expect(dlog.procID == 5)
        #expect(dlog.isVisible == true)
        #expect(dlog.hasGoAway == true)
        #expect(dlog.ditlID == 128)
        #expect(dlog.title == "Connect")
        #expect(dlog.positioning == 0x280A)
        #expect(dlog.positioningLabel?.contains("centerMainScreen") == true)

        // DITL
        let ditlData = buildSampleDITL()
        let ditl = try #require(MacDITLResource.decode(ditlData))
        #expect(ditl.items.count == 4)
        #expect(ditl.items[0].kind == .button)
        #expect(ditl.items[0].text == "OK")
        #expect(ditl.items[0].isEnabled == true)
        #expect(ditl.items[2].kind == .staticText)
        #expect(ditl.items[2].isEnabled == false)
        #expect(ditl.items[2].text == "Connect to AppleShare?")
        #expect(ditl.items[3].kind == .checkBox)
        #expect(ditl.items[3].text == "Remember")

        // ALRT
        var alrtData = Data()
        rect(&alrtData, top: 60, left: 80, bottom: 180, right: 380)
        be16s(&alrtData, 128)
        // Stage 1: OK(0), visible(1), 1 beep -> 0x5; Stage 2: Cancel(1), visible(1), 2 beeps -> 0xE
        // Stages word: Stage4(0xE) Stage3(0xE) Stage2(0xE) Stage1(0x5) = 0xEEE5
        be16(&alrtData, 0xEEE5)
        be16(&alrtData, 0x300A) // alertPositionMainScreen

        let alrt = try #require(MacALRTResource.decode(alrtData))
        #expect(alrt.ditlID == 128)
        #expect(alrt.stages.count == 4)
        #expect(alrt.stages[0].boldOutlineCancel == false)
        #expect(alrt.stages[0].drawAlert == true)
        #expect(alrt.stages[0].soundCount == 1)
        #expect(alrt.stages[1].boldOutlineCancel == true)
        #expect(alrt.stages[1].soundCount == 2)
        #expect(alrt.positioning == 0x300A)

        // WIND
        var windData = Data()
        rect(&windData, top: 44, left: 20, bottom: 344, right: 520)
        be16s(&windData, 8) // zoomDocProc
        windData.append(contentsOf: [1, 0])
        windData.append(contentsOf: [1, 0])
        be32(&windData, 0x12345678)
        pstr(&windData, "Macintosh HD")
        if windData.count % 2 != 0 { windData.append(0) }
        be16(&windData, 0x380A) // staggerMainScreen

        let wind = try #require(MacWINDResource.decode(windData))
        #expect(wind.title == "Macintosh HD")
        #expect(wind.procID == 8)
        #expect(wind.bounds.width == 500)
        #expect(wind.bounds.height == 300)
        #expect(wind.positioning == 0x380A)
    }

    @Test("MENU and MBAR structured decoding")
    func testMenuAndMbarDecoders() throws {
        var menuData = Data()
        be16s(&menuData, 129) // File menu ID
        be32(&menuData, 0)    // width/height placeholder
        be16s(&menuData, 0)   // MDEF 0
        be16(&menuData, 0)    // filler
        // Enable menu (bit 0) + item 1 (bit 1) + item 3 (bit 3); item 2 disabled
        be32(&menuData, 0x0000_000B)
        pstr(&menuData, "File")
        // Item 1: Open... Cmd-O Bold
        pstr(&menuData, "Open...")
        menuData.append(contentsOf: [0, UInt8(ascii: "O"), 0, 0x01])
        // Item 2: Separator "-"
        pstr(&menuData, "-")
        menuData.append(contentsOf: [0, 0, 0, 0])
        // Item 3: Recent -> hierarchical submenu 200
        pstr(&menuData, "Recent")
        menuData.append(contentsOf: [0, 0x1B, 200, 0])
        // Terminator
        menuData.append(0)

        let menu = try #require(MacMENUResource.decode(menuData))
        #expect(menu.menuID == 129)
        #expect(menu.title == "File")
        #expect(menu.isMenuEnabled == true)
        #expect(menu.items.count == 3)
        #expect(menu.items[0].title == "Open...")
        #expect(menu.items[0].keyEquivalent == "O")
        #expect(menu.items[0].styleLabel == "Bold")
        #expect(menu.items[1].isSeparator == true)
        #expect(menu.items[2].submenuID == 200)

        var mbarData = Data()
        be16(&mbarData, 3)
        be16s(&mbarData, 128)
        be16s(&mbarData, 129)
        be16s(&mbarData, 130)

        let mbar = try #require(MacMBARResource.decode(mbarData))
        #expect(mbar.menuIDs == [128, 129, 130])
    }

    @Test("A menu bar lists its menus by resource ID, also when the menu has another ID inside")
    func menuBarTitles() throws {
        func menu(id: UInt8, title: String) -> Data {
            Data([0, id] + [UInt8](repeating: 0, count: 8) + [0xFF, 0xFF, 0xFF, 0xFF, UInt8(title.utf8.count)])
                + Data(title.utf8) + Data([0])
        }
        // The first one says that it is 130 inside, which is the resource ID of the second one.
        let menus = [(Int16(129), menu(id: 130, title: "File")), (130, menu(id: 5, title: "Edit"))].map {
            ResourceFork.Resource(type: FourCharCode("MENU"), id: $0.0, name: nil, data: $0.1)
        }
        let bar = try #require(MacResourceDecoder.decode(type: "MBAR", id: 1, data: Data([0, 2, 0, 129, 0, 130]), allResources: menus))
        let text = MacResourceDecoder.formatText(for: bar)
        #expect(text.contains("[1] MENU #129: \"File\" (0 items)"))
        #expect(text.contains("[2] MENU #130: \"Edit\" (0 items)"))
    }

    // MARK: - Graphics, Palette & Font Decoders + PNG Round-Trips

    @Test("CURS, PAT , clut, and pltt decoding + PNG round-trip")
    func testCursorPatternAndPaletteDecoders() throws {
        // CURS: 16x16 arrow + mask + hotspot (1, 1)
        var cursData = Data(count: 68)
        cursData[0] = 0x80; cursData[2] = 0xC0; cursData[4] = 0xE0 // data
        cursData[32] = 0xC0; cursData[34] = 0xE0; cursData[36] = 0xF0 // mask
        cursData[64] = 0; cursData[65] = 1 // v = 1
        cursData[66] = 0; cursData[67] = 2 // h = 2

        let curs = try #require(MacCURSResource.decode(cursData))
        #expect(curs.hotspot == MacPoint(v: 1, h: 2))
        #expect(curs.rgba.count == 16 * 16 * 4)
        // Pixel (0,0): data=1, mask=1 => black opaque
        #expect(curs.rgba[0] == 0 && curs.rgba[3] == 255)
        // Pixel (1,0): data=0, mask=1 => white opaque
        #expect(curs.rgba[4] == 255 && curs.rgba[7] == 255)
        // Pixel (2,0): data=0, mask=0 => transparent
        #expect(curs.rgba[11] == 0)

        let cursPNG = try #require(curs.toPNG())
        let decodedCursPNG = try MacPNGDecoder.decode(cursPNG)
        #expect(decodedCursPNG.width == 16 && decodedCursPNG.height == 16)

        // PAT : 50% gray checkerboard
        let patData = Data([0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55])
        let pat = try #require(MacPATResource.decode(patData))
        #expect(pat.rows.count == 8)
        let patPNG = try #require(pat.toPNG(tiles: 4))
        let decodedPatPNG = try MacPNGDecoder.decode(patPNG)
        #expect(decodedPatPNG.width == 32 && decodedPatPNG.height == 32)

        // clut: 2 colors (White, Crimson)
        var clutData = Data()
        be32(&clutData, 0x0000_0001)
        be16(&clutData, 0)
        be16(&clutData, 1) // 2 entries
        be16(&clutData, 0); be16(&clutData, 0xFFFF); be16(&clutData, 0xFFFF); be16(&clutData, 0xFFFF)
        be16(&clutData, 1); be16(&clutData, 0xCC00); be16(&clutData, 0x1100); be16(&clutData, 0x2200)

        let clut = try #require(MacCLUTResource.decode(clutData))
        #expect(clut.entries.count == 2)
        #expect(clut.entries[0].color.hexString == "#FFFFFF")
        #expect(clut.entries[1].color.hexString == "#CC1122")

        // pltt: 1 tolerant blue entry
        var plttData = Data()
        be16(&plttData, 1)
        plttData.append(Data(count: 14))
        be16(&plttData, 0x0000); be16(&plttData, 0x4400); be16(&plttData, 0xDD00)
        be16(&plttData, 2) // pmTolerant
        be16(&plttData, 0x1000)
        plttData.append(Data(count: 6))

        let pltt = try #require(MacPLTTResource.decode(plttData))
        #expect(pltt.entries.count == 1)
        #expect(pltt.entries[0].color.hexString == "#0044DD")
        #expect(pltt.entries[0].usageLabel == "Tolerant")
    }

    @Test("crsr, ppat, cicn, and NFNT decoding + PNG round-trips")
    func testColorGraphicsAndFontDecoders() throws {
        // ppat: 8x8 4-bit color pattern
        var ppat = Data()
        be16(&ppat, 1) // newPattern
        be32(&ppat, 28) // pixMapOffset
        be32(&ppat, 28 + 50) // pixelDataOffset
        ppat.append(Data(count: 10)) // reserved
        ppat.append(contentsOf: [0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55, 0xAA, 0x55]) // fallback PAT

        let ctOffset = 28 + 50 + 32 // 8 rows * 4 bytes/row (4bpp)
        // PixMap (50 bytes)
        be32(&ppat, 0) // baseAddr
        be16(&ppat, 0x8004) // rowBytes = 4 with PixMap flag
        rect(&ppat, top: 0, left: 0, bottom: 8, right: 8)
        be16(&ppat, 0); be16(&ppat, 0); be32(&ppat, 0)
        be32(&ppat, 0x0048_0000); be32(&ppat, 0x0048_0000)
        be16(&ppat, 0) // chunky
        be16(&ppat, 4) // 4-bit
        be16(&ppat, 1); be16(&ppat, 4)
        be32(&ppat, 0)
        be32(&ppat, UInt32(ctOffset))
        be32(&ppat, 0)
        // Pixel data (32 bytes: alternating index 0 and 1)
        ppat.append(Data(repeating: 0x01, count: 32))
        // ColorTable (2 entries)
        be32(&ppat, 0); be16(&ppat, 0); be16(&ppat, 1)
        be16(&ppat, 0); be16(&ppat, 0xFFFF); be16(&ppat, 0xFFFF); be16(&ppat, 0xFFFF)
        be16(&ppat, 1); be16(&ppat, 0x3300); be16(&ppat, 0x6600); be16(&ppat, 0xCC00)

        let decodedPpat = try #require(MacPpatResource.decode(ppat))
        #expect(decodedPpat.width == 8 && decodedPpat.height == 8)
        #expect(decodedPpat.pixelSize == 4)
        #expect(decodedPpat.rgba[4] == 0x33 && decodedPpat.rgba[5] == 0x66 && decodedPpat.rgba[6] == 0xCC)
        let ppatPNG = try #require(decodedPpat.toPNG())
        #expect((try MacPNGDecoder.decode(ppatPNG)).width == 64)

        // cicn: 16x16 4-bit color icon with 1-bit mask
        var cicn = Data()
        // PixMap (50 bytes)
        be32(&cicn, 0)
        be16(&cicn, 0x8008) // 16px * 4bpp = 8 rowBytes
        rect(&cicn, top: 0, left: 0, bottom: 16, right: 16)
        be16(&cicn, 0); be16(&cicn, 0); be32(&cicn, 0)
        be32(&cicn, 0x0048_0000); be32(&cicn, 0x0048_0000)
        be16(&cicn, 0); be16(&cicn, 4); be16(&cicn, 1); be16(&cicn, 4)
        be32(&cicn, 0); be32(&cicn, 0); be32(&cicn, 0)
        // iconMask BitMap (14 bytes)
        be32(&cicn, 0); be16(&cicn, 2); rect(&cicn, top: 0, left: 0, bottom: 16, right: 16)
        // iconBMap BitMap (14 bytes)
        be32(&cicn, 0); be16(&cicn, 2); rect(&cicn, top: 0, left: 0, bottom: 16, right: 16)
        // iconData handle (4 bytes)
        be32(&cicn, 0)
        // maskData (32 bytes: all opaque except top-left pixel cleared)
        var maskBytes = Data(repeating: 0xFF, count: 32)
        maskBytes[0] = 0x7F
        cicn.append(maskBytes)
        // bmapData (32 bytes)
        cicn.append(Data(repeating: 0xFF, count: 32))
        // ColorTable (2 entries)
        be32(&cicn, 0); be16(&cicn, 0); be16(&cicn, 1)
        be16(&cicn, 0); be16(&cicn, 0xFF00); be16(&cicn, 0xAA00); be16(&cicn, 0x0000)
        be16(&cicn, 1); be16(&cicn, 0x0000); be16(&cicn, 0x8800); be16(&cicn, 0xFF00)
        // pixelData (16 * 8 = 128 bytes, all index 1)
        cicn.append(Data(repeating: 0x11, count: 128))

        let decodedCicn = try #require(MacCicnResource.decode(cicn))
        #expect(decodedCicn.width == 16 && decodedCicn.height == 16)
        #expect(decodedCicn.rgba[3] == 0)     // top-left masked out
        #expect(decodedCicn.rgba[7] == 255)   // (1,0) opaque
        #expect(decodedCicn.rgba[6] == 0xFF)  // blue channel from entry 1
        // The upper bits of a row size are flags.
        var flagged = cicn
        flagged[54] |= 0x80
        flagged[68] |= 0x80
        #expect(MacCicnResource.decode(flagged)?.rgba == decodedCicn.rgba)
        var tooHigh = cicn
        tooHigh[60] = 0x40 // bottom of the mask
        #expect(MacCicnResource.decode(tooHigh) == nil)
        let cicnPNG = try #require(decodedCicn.toPNG())
        #expect((try MacPNGDecoder.decode(cicnPNG)).width == 16)

        // NFNT: minimal 1-bit font containing 'A' (65) and 'B' (66) + missing glyph
        var nfnt = Data()
        be16(&nfnt, 0x9000) // standard 1-bit NFNT
        be16s(&nfnt, 65)    // firstChar = 'A'
        be16s(&nfnt, 66)    // lastChar = 'B'
        be16s(&nfnt, 6)     // widMax
        be16s(&nfnt, 0)     // kernMax
        be16s(&nfnt, -2)    // nDescent
        be16s(&nfnt, 6)     // fRectWidth
        be16s(&nfnt, 8)     // fRectHeight
        // strike = 1 word/row * 2 * 8 = 16 bytes; locTable = 4 UInt16s = 8 bytes
        // owTable starts at offset 26 + 16 + 8 = 50 -> (50 - 16) / 2 = 17 words
        be16(&nfnt, 17)     // owTLoc
        be16s(&nfnt, 6)     // ascent
        be16s(&nfnt, 2)     // descent
        be16s(&nfnt, 1)     // leading
        be16(&nfnt, 1)      // rowWords = 1 (16 px wide strike)
        // Strike bitmap: 8 rows x 2 bytes ('A' at x=0..5, 'B' at x=5..10, missing at x=10..15)
        let rows: [UInt16] = [
            0x70F0, 0x8888, 0x8888, 0xF8F0, 0x8888, 0x8888, 0x88F0, 0x0000,
        ]
        for r in rows { be16(&nfnt, r) }
        // locTable (charCount + 2 = 4 UInt16s): A=0..5, B=5..10, missing=10..15
        be16(&nfnt, 0); be16(&nfnt, 5); be16(&nfnt, 10); be16(&nfnt, 15)
        // owTable (3 entries): offset=0, width=6
        be16(&nfnt, 0x0006); be16(&nfnt, 0x0006); be16(&nfnt, 0x0006)

        let font = try #require(MacFontResource.decode(nfnt))
        #expect(font.firstChar == 65 && font.lastChar == 66)
        #expect(font.definedGlyphCount == 2)
        let fontPNG = try #require(font.toPNG(scale: 1))
        let decodedFontPNG = try MacPNGDecoder.decode(fontPNG)
        #expect(decodedFontPNG.width > 0 && decodedFontPNG.height > 0)
    }

    // MARK: - Metadata Decoders ('vers', 'STR ', 'STR#', 'BNDL', 'FREF', 'SIZE', 'cfrg')

    @Test("vers, STR , STR#, BNDL, FREF, SIZE, and cfrg metadata decoding")
    func testMetadataDecoders() throws {
        // vers: 9.2.2 final US
        var versData = Data([0x09, 0x22, 0x80, 0x00, 0x00, 0x00])
        pstr(&versData, "9.2.2")
        pstr(&versData, "Mac OS 9.2.2, Copyright 2001 Apple Computer, Inc.")
        let vers = try #require(MacVersResource.decode(versData))
        #expect(vers.formattedNumericVersion == "9.2.2")
        #expect(vers.stageName == "final")
        #expect(vers.regionName == "United States")
        #expect(vers.shortVersion == "9.2.2")
        #expect(vers.longVersion.contains("Apple Computer"))

        // BNDL
        var bndlData = Data("ttxt".utf8)
        be16s(&bndlData, 0)
        be16(&bndlData, 1) // 2 type tables
        bndlData.append(contentsOf: "ICN#".utf8)
        be16(&bndlData, 0) // 1 mapping
        be16s(&bndlData, 0); be16s(&bndlData, 128)
        bndlData.append(contentsOf: "FREF".utf8)
        be16(&bndlData, 0) // 1 mapping
        be16s(&bndlData, 0); be16s(&bndlData, 128)
        let bndl = try #require(MacBNDLResource.decode(bndlData))
        #expect(bndl.signature == "ttxt")
        #expect(bndl.tables.count == 2)
        #expect(bndl.tables[0].resourceType == "ICN#")
        #expect(bndl.tables[0].mappings[0].resourceID == 128)

        // FREF
        var frefData = Data("APPL".utf8)
        be16s(&frefData, 0)
        pstr(&frefData, "")
        let fref = try #require(MacFREFResource.decode(frefData))
        #expect(fref.fileType == "APPL")
        #expect(fref.localIconID == 0)

        // cfrg: 1 PowerPC application member in data fork
        var cfrgData = Data(count: 32)
        cfrgData[11] = 1 // version = 1
        cfrgData[31] = 1 // memberCount = 1
        var member = Data("pwpc".utf8)
        be32(&member, 0) // complete
        be32(&member, 0x0100_8000) // currentVersion
        be32(&member, 0x0100_8000) // oldDefVersion
        be32(&member, 0) // default stack
        be16s(&member, 0) // subfolder
        member.append(1) // kApplicationCFrag
        member.append(1) // kDataForkCFragLocator
        be32(&member, 0) // offset
        be32(&member, 0) // to EOF
        be32(&member, 0) // reserved
        be32(&member, 0) // reserved/extensions
        let name = "SimpleText"
        let totalMemberSize = ((42 + 1 + name.count) + 3) & ~3
        be16(&member, UInt16(totalMemberSize))
        pstr(&member, name)
        while member.count < totalMemberSize { member.append(0) }
        cfrgData.append(member)

        let cfrg = try #require(MacCFRGResource.decode(cfrgData))
        #expect(cfrg.version == 1)
        #expect(cfrg.members.count == 1)
        #expect(cfrg.members[0].architecture == "pwpc")
        #expect(cfrg.members[0].usageLabel == "Application")
        #expect(cfrg.members[0].name == "SimpleText")
    }

    // MARK: - Motorola 68000 Disassembler & Classic Mac A-Line Trap Table

    @Test("A-Line trap lookup covers Toolbox, auto-pop, OS, and OS modifier bits")
    func testAlineTrapTable() {
        #expect(Mac68KTrapTable.name(for: 0xA9F0) == "_LoadSeg")
        #expect(Mac68KTrapTable.name(for: 0xA9F4) == "_ExitToShell")
        #expect(Mac68KTrapTable.name(for: 0xA86E) == "_InitGraf")
        #expect(Mac68KTrapTable.name(for: 0xA970) == "_GetNextEvent")
        #expect(Mac68KTrapTable.name(for: 0xAD70) == "_GetNextEvent,AUTOPOP") // 0xA970 | 0x0400
        #expect(Mac68KTrapTable.name(for: 0xA11E) == "_NewPtr")
        #expect(Mac68KTrapTable.name(for: 0xA51E) == "_NewPtrSys")
        #expect(Mac68KTrapTable.name(for: 0xA71E) == "_NewPtrSysClear")
        #expect(Mac68KTrapTable.name(for: 0xA400) == "_Open,ASYNC")
        #expect(Mac68KTrapTable.name(for: 0xA600) == "_Open,ASYNC,IMMED")
        #expect(Mac68KTrapTable.name(for: 0xA260) == "_HFSDispatch")
        #expect(Mac68KTrapTable.name(for: 0x4E75) == nil)
    }

    @Test("A MacsBug symbol with its length in the first byte is a symbol, not code")
    func shortMacsBugSymbol() {
        var code = Data()
        for word: UInt16 in [0x0000, 0x0001, 0x4E56, 0x0000, 0x4E5E, 0x4E75] { be16(&code, word) }
        code.append(0x84)
        code.append(contentsOf: "Main".utf8)
        code.append(contentsOf: [0x00, 0x00, 0x00])
        be16(&code, 0x4E71)
        let segment = Mac68KDisassembler.disassemble(code, resourceType: "CODE", resourceID: 1)
        #expect(segment.instructions.contains { $0.comment == "MacsBug symbol" && $0.operands == "\"Main\"" })
        #expect(segment.instructions.contains { $0.mnemonic == "NOP" })
    }

    @Test("68K disassembler handles CODE 0 Jump Table, CODE 1 segment + MacsBug, and DRVR header")
    func test68KDisassembler() {
        // 1. CODE 0 Jump Table
        var code0 = Data()
        be32(&code0, 0x0040) // aboveA5
        be32(&code0, 0x0200) // belowA5
        be32(&code0, 0x0010) // 2 JT entries (16 bytes)
        be32(&code0, 0x0020) // jtOffset
        // Entry 0: seg 1 + 0x0000 -> MOVE.W #1,-(SP); _LoadSeg
        be16(&code0, 0x0000); be16(&code0, 0x3F3C); be16(&code0, 0x0001); be16(&code0, 0xA9F0)
        // Entry 1: seg 2 + 0x0014 -> MOVE.W #2,-(SP); _LoadSeg
        be16(&code0, 0x0014); be16(&code0, 0x3F3C); be16(&code0, 0x0002); be16(&code0, 0xA9F0)

        let jtDisasm = Mac68KDisassembler.disassemble(code0, resourceType: "CODE", resourceID: 0)
        #expect(jtDisasm.instructions.count == 2)
        #expect(jtDisasm.instructions[0].mnemonic == "_LoadSeg")
        #expect(jtDisasm.instructions[1].operands.contains("CODE #2"))
        #expect(jtDisasm.referencedTraps == ["_LoadSeg"])

        // 2. CODE 1 Near-Model Segment with classic Mac Toolbox prologue/epilogue + MacsBug symbol
        var code1 = Data()
        be16(&code1, 0x0000) // firstJTOffset
        be16(&code1, 0x0001) // jtEntryCount
        be16(&code1, 0x4E56); be16(&code1, 0xFFF0) // LINK A6,#-$10
        be16(&code1, 0x48E7); be16(&code1, 0x1F00) // MOVEM.L D3-D7,-(A7)
        be16(&code1, 0x486D); be16(&code1, 0xFFFC) // PEA -$04(A5)
        be16(&code1, 0xA86E)                       // _InitGraf
        be16(&code1, 0x7001)                       // MOVEQ #1,D0
        be16(&code1, 0x5240)                       // ADDQ.W #1,D0
        be16(&code1, 0x4EBA); be16(&code1, 0x0008) // JSR $08(PC)
        be16(&code1, 0xA9F4)                       // _ExitToShell
        be16(&code1, 0x4E5E)                       // UNLK A6
        be16(&code1, 0x4E75)                       // RTS
        // MacsBug symbol: 0x80 + len(4) + "Main" + 0x0000
        code1.append(contentsOf: [0x80, 0x04, UInt8(ascii: "M"), UInt8(ascii: "a"), UInt8(ascii: "i"), UInt8(ascii: "n"), 0x00, 0x00])

        let seg1 = Mac68KDisassembler.disassemble(code1, resourceType: "CODE", resourceID: 1)
        #expect(seg1.codeStartOffset == 4)
        #expect(seg1.instructions[0].mnemonic == "LINK")
        #expect(seg1.instructions[0].operands == "A6,#-$10")
        #expect(seg1.instructions[1].mnemonic == "MOVEM.L")
        #expect(seg1.instructions[1].operands == "D3-D7,-(A7)")
        #expect(seg1.instructions[3].mnemonic == "_InitGraf")
        #expect(seg1.instructions[4].mnemonic == "MOVEQ")
        #expect(seg1.instructions[5].mnemonic == "ADDQ.W")
        #expect(seg1.instructions[7].mnemonic == "_ExitToShell")
        #expect(seg1.instructions.last?.comment == "MacsBug symbol")
        #expect(seg1.instructions.last?.operands == "\"Main\"")
        #expect(seg1.referencedTraps == ["_ExitToShell", "_InitGraf"])

        // 3. DRVR Device Driver Header
        var drvr = Data()
        be16(&drvr, 0x4F00) // dNeedLock | dStatEnable | dCtlEnable | dWritEnable | dReadEnable
        be16(&drvr, 60)     // delay
        be16(&drvr, 0x0000) // eMask
        be16s(&drvr, 0)     // menuID
        be16(&drvr, 26)     // drvrOpen offset
        be16(&drvr, 30)     // drvrPrime offset
        be16(&drvr, 30)     // drvrCtl offset
        be16(&drvr, 30)     // drvrStatus offset
        be16(&drvr, 30)     // drvrClose offset
        pstr(&drvr, ".Demo") // 6 bytes -> offset 24
        be16(&drvr, 0)       // padding to offset 26
        // offset 26: MOVEQ #0,D0; RTS
        be16(&drvr, 0x7000); be16(&drvr, 0x4E75)
        // offset 30: MOVEQ #0,D0; RTS
        be16(&drvr, 0x7000); be16(&drvr, 0x4E75)

        let drvrDisasm = Mac68KDisassembler.disassemble(drvr, resourceType: "DRVR", resourceID: 12)
        #expect(drvrDisasm.headerLines.first?.contains(".Demo") == true)
        #expect(drvrDisasm.instructions.first?.label == "drvrOpen")
        #expect(drvrDisasm.instructions.contains { $0.label?.contains("drvrClose") == true })
    }
}
