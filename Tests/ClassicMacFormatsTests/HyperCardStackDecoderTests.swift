// HyperCardStackDecoderTests.swift
// ClassicMacFormatsTests
//
// Unit tests for Classic Macintosh HyperCard 1.x / 2.x ('STAK') stack parsing,
// WOBA ("Wrath of Bill Atkinson") 1-bit bitmap compression/decompression,
// LIST/PAGE card ordering, background+card compositing, fields, buttons,
// HyperTalk scripts, MacBinary unwrapping, and PNG export.

import Foundation
import Testing
@testable import ClassicMacFormats
@testable import Utilities

@Suite("HyperCard ('STAK') Parser & WOBA Bitmap Tests")
struct HyperCardStackDecoderTests {

    @Test("WOBA decompresses whole-row opcodes, repeats, nibbles, and (dh, dv) XOR delta filters")
    func testWOBADecompressionOpcodes() {
        // 32px wide (4 bytes/row) x 10 rows
        let rect = HyperCardRect(top: 0, left: 0, bottom: 10, right: 32)
        var stream = Data()
        // Row 0: 0x82 = all black (0xFF x 4)
        stream.append(0x82)
        // Row 1: 0x81 = all white (0x00 x 4)
        stream.append(0x81)
        // Row 2: 0x83 0xAA = fill row with 0xAA and record pattern[2] = 0xAA
        stream.append(contentsOf: [0x83, 0xAA])
        // Row 3: 0x85 = copy row y - 1 (0xAA x 4)
        stream.append(0x85)
        // Row 4: 0x86 = copy row y - 2 (0xAA x 4)
        stream.append(0x86)
        // Row 5: 0x80 = uncompressed row [0x12, 0x34, 0x56, 0x78]
        stream.append(contentsOf: [0x80, 0x12, 0x34, 0x56, 0x78])
        // Row 6: packed nibble op: 0x21 (1 zero + 2 literals [0xF0, 0x0F]), 0x01 (1 zero) -> [0x00, 0xF0, 0x0F, 0x00]
        stream.append(contentsOf: [0x21, 0xF0, 0x0F, 0x01])
        // Row 7: enable dh=8, dv=0 (0x8F), emit [0x55, 0x00, 0x00, 0x00] -> cumulative byte XOR restores [0x55, 0x55, 0x55, 0x55]!
        stream.append(contentsOf: [0x8F, 0x10, 0x55, 0x03])
        // Row 8: enable dh=0, dv=1 (0x8A), emit [0xFF, 0x00, 0xFF, 0x00] -> XOR with row 7 (0x55) -> [0xAA, 0x55, 0xAA, 0x55]!
        stream.append(contentsOf: [0x8A, 0x40, 0xFF, 0x00, 0xFF, 0x00])
        // Row 9: reset dh=0, dv=0 (0x89), 0x81 white
        stream.append(contentsOf: [0x89, 0x81])

        let decoded = HyperCardStackDecoder.decompressWOBA(stream, rect: rect)
        #expect(decoded.rowBytes == 4)
        #expect(decoded.height == 10)
        #expect(Array(decoded.bits[0..<4]) == [0xFF, 0xFF, 0xFF, 0xFF])
        #expect(Array(decoded.bits[4..<8]) == [0x00, 0x00, 0x00, 0x00])
        #expect(Array(decoded.bits[8..<12]) == [0xAA, 0xAA, 0xAA, 0xAA])
        #expect(Array(decoded.bits[12..<16]) == [0xAA, 0xAA, 0xAA, 0xAA])
        #expect(Array(decoded.bits[16..<20]) == [0xAA, 0xAA, 0xAA, 0xAA])
        #expect(Array(decoded.bits[20..<24]) == [0x12, 0x34, 0x56, 0x78])
        #expect(Array(decoded.bits[24..<28]) == [0x00, 0xF0, 0x0F, 0x00])
        #expect(Array(decoded.bits[28..<32]) == [0x55, 0x55, 0x55, 0x55])
        #expect(Array(decoded.bits[32..<36]) == [0xAA, 0x55, 0xAA, 0x55])
        #expect(Array(decoded.bits[36..<40]) == [0x00, 0x00, 0x00, 0x00])
    }

    @Test("A card with thousands of parts that cover it is still drawn quickly", .timeLimit(.minutes(1)))
    func manyLargeParts() throws {
        let part = HyperCardPart(
            id: 1, kind: .field, isBackgroundPart: false, name: "", rect: HyperCardRect(top: 0, left: 0, bottom: 342, right: 512),
            style: .shadow
        )
        let data = HyperCardStackDecoder.buildStack(
            backgrounds: [.init(id: 1000, name: "", bitmapID: 0, parts: [])],
            cards: [.init(id: 2001, backgroundID: 1000, name: "", bitmapID: 0, parts: Array(repeating: part, count: 30_000))]
        )
        let stack = try #require(HyperCardStackDecoder.decode(data))
        let started = ContinuousClock.now
        #expect(stack.renderCardPNG(cardIndex: 0) != nil)
        #expect(ContinuousClock.now - started < .seconds(30))
    }

    @Test("Parses multi-card HyperCard 2.x stack with LIST/PAGE order, WOBA bitmaps, fields, buttons, and HyperTalk scripts")
    func testHyperCard2StackParsingAndCompositing() throws {
        // Background BMAP: 64x32 black rectangle on top-left
        let bgRect = HyperCardRect(top: 0, left: 0, bottom: 32, right: 64)
        let bgBits = [UInt8](repeating: 0xFF, count: 8 * 32)

        // Card 1 BMAP: white mask at (8,8)-(24,24) punching a hole in the black background,
        // plus black dot at (12,12)
        let maskRect = HyperCardRect(top: 8, left: 0, bottom: 24, right: 32)
        let maskBits = [UInt8](repeating: 0xFF, count: 4 * 16)
        let cardImgRect = HyperCardRect(top: 12, left: 0, bottom: 16, right: 32)
        var cardImgBits = [UInt8](repeating: 0x00, count: 4 * 4)
        cardImgBits[1] = 0x80 // pixel x=8, y=12 black

        let bgParts: [HyperCardPart] = [
            HyperCardPart(
                id: 1,
                kind: .field,
                isBackgroundPart: true,
                name: "Title",
                rect: HyperCardRect(top: 40, left: 20, bottom: 72, right: 300),
                style: .rectangle,
                sharedText: false,
                textFontID: 0,
                textSize: 14,
                script: "on closeField\n  save this stack\nend closeField"
            ),
            HyperCardPart(
                id: 2,
                kind: .field,
                isBackgroundPart: true,
                name: "Header",
                rect: HyperCardRect(top: 4, left: 100, bottom: 26, right: 400),
                style: .transparent,
                sharedText: true
            ),
            HyperCardPart(
                id: 3,
                kind: .button,
                isBackgroundPart: true,
                name: "Next Card",
                rect: HyperCardRect(top: 290, left: 390, bottom: 318, right: 492),
                style: .roundRect,
                showName: true,
                script: "on mouseUp\n  visual effect wipe left\n  go to next card\nend mouseUp"
            ),
        ]

        let card1Parts: [HyperCardPart] = [
            HyperCardPart(
                id: 10,
                kind: .button,
                isBackgroundPart: false,
                name: "Beep",
                rect: HyperCardRect(top: 200, left: 20, bottom: 226, right: 110),
                style: .defaultButton,
                showName: true,
                script: "on mouseUp\n  beep 2\nend mouseUp"
            ),
            HyperCardPart(
                id: 11,
                kind: .field,
                isBackgroundPart: false,
                name: "Notes",
                rect: HyperCardRect(top: 90, left: 20, bottom: 180, right: 480),
                style: .scrolling
            ),
        ]

        let stackData = HyperCardStackDecoder.buildStack(
            formatVersion: 10,
            createdByBCD: 0x0241_8000,
            cardWidth: 512,
            cardHeight: 342,
            userLevel: 5,
            flags: 0x8000, // cantModify
            stackScript: "on openStack\n  put \"Ready\" into msg\nend openStack",
            backgrounds: [
                .init(
                    id: 1000,
                    name: "Address Master",
                    bitmapID: 500,
                    parts: bgParts,
                    sharedContents: [2: "Classic Rolodex"],
                    script: "on openBackground\n  pass openBackground\nend openBackground"
                ),
            ],
            cards: [
                .init(
                    id: 2001,
                    backgroundID: 1000,
                    name: "Home",
                    bitmapID: 501,
                    parts: card1Parts,
                    backgroundContents: [1: "Bill Atkinson"],
                    cardContents: [11: "Creator of MacPaint and HyperCard."],
                    script: "on openCard\n  select empty\nend openCard"
                ),
                .init(
                    id: 2002,
                    backgroundID: 1000,
                    name: "Second Card",
                    bitmapID: 0,
                    parts: [],
                    backgroundContents: [1: "Dan Winkler"],
                    cardContents: [:],
                    script: ""
                ),
            ],
            bitmaps: [
                .init(id: 500, cardRect: HyperCardRect(top: 0, left: 0, bottom: 342, right: 512), imageRect: bgRect, imageBits: bgBits),
                .init(id: 501, cardRect: HyperCardRect(top: 0, left: 0, bottom: 342, right: 512), maskRect: maskRect, maskBits: maskBits, imageRect: cardImgRect, imageBits: cardImgBits),
            ]
        )

        #expect(HyperCardStackDecoder.looksLikeHyperCardStack(stackData))
        let detected = FileTypeDetector.detect(data: stackData, filename: "Rolodex")
        #expect(detected?.type == "STAK")
        #expect(detected?.creator == "WILD")

        let stack = try #require(HyperCardStackDecoder.decode(stackData))
        #expect(stack.isHyperCard2)
        #expect(stack.formatVersion == 10)
        #expect(stack.createdByVersion == "2.4.1")
        #expect(stack.cardWidth == 512)
        #expect(stack.cardHeight == 342)
        #expect(stack.userLevel == 5)
        #expect(stack.cantModify)
        #expect(stack.backgrounds.count == 1)
        #expect(stack.cards.count == 2)
        #expect(stack.bitmaps.count == 2)
        #expect(stack.blockCounts["STAK"] == 1)
        #expect(stack.blockCounts["MAST"] == 1)
        #expect(stack.blockCounts["LIST"] == 1)
        #expect(stack.blockCounts["PAGE"] == 1)
        #expect(stack.blockCounts["BKGD"] == 1)
        #expect(stack.blockCounts["CARD"] == 2)
        #expect(stack.blockCounts["BMAP"] == 2)

        // Verify card order & text resolution (per-card bkgnd field, shared bkgnd field, card field)
        let card0 = stack.cards[0]
        let card1 = stack.cards[1]
        let bg = try #require(stack.background(for: card0))
        #expect(card0.name == "Home")
        #expect(card1.name == "Second Card")
        #expect(stack.resolvedText(for: bg.parts[0], on: card0, background: bg) == "Bill Atkinson")
        #expect(stack.resolvedText(for: bg.parts[0], on: card1, background: bg) == "Dan Winkler")
        #expect(stack.resolvedText(for: bg.parts[1], on: card0, background: bg) == "Classic Rolodex")
        #expect(stack.resolvedText(for: card0.parts[1], on: card0, background: bg) == "Creator of MacPaint and HyperCard.")

        // Verify all 6 HyperTalk scripts extracted cleanly
        let scripts = stack.allScripts()
        #expect(scripts.count == 6)
        #expect(scripts[0].ownerKind == "Stack")
        #expect(scripts[0].script.contains("on openStack"))
        #expect(scripts.contains { $0.ownerKind == "Bkgnd Button" && $0.ownerName == "Next Card" && $0.script.contains("go to next card") })
        #expect(scripts.contains { $0.ownerKind == "Card Button" && $0.ownerName == "Beep" && $0.script.contains("beep 2") })

        let exportedTxt = stack.exportAllScriptsText(stackName: "Rolodex")
        #expect(exportedTxt.contains("Stack Script"))
        #expect(exportedTxt.contains("go to next card"))

        // Verify background + card WOBA compositing (without part overlays)
        let rawCard0 = stack.renderCardRGBA(cardIndex: 0, includePartOverlays: false)
        // Pixel (2, 2): black from background BMAP
        let pBgIdx = (2 * 512 + 2) * 4
        #expect(Array(rawCard0.rgba[pBgIdx..<(pBgIdx + 4)]) == [0x00, 0x00, 0x00, 0xFF])
        // Pixel (10, 10): punched WHITE by card mask!
        let pMaskIdx = (10 * 512 + 10) * 4
        #expect(Array(rawCard0.rgba[pMaskIdx..<(pMaskIdx + 4)]) == [0xFF, 0xFF, 0xFF, 0xFF])
        // Pixel (8, 12): painted BLACK by card image over the white mask!
        let pInkIdx = (12 * 512 + 8) * 4
        #expect(Array(rawCard0.rgba[pInkIdx..<(pInkIdx + 4)]) == [0x00, 0x00, 0x00, 0xFF])

        // Verify PNG export with overlays decodes cleanly via MacPNGDecoder
        let png = try #require(stack.renderCardPNG(cardIndex: 0, includePartOverlays: true))
        let decodedPNG = try MacPNGDecoder.decode(png)
        #expect(decodedPNG.width == 512)
        #expect(decodedPNG.height == 342)
    }

    @Test("Parses HyperCard 1.x stack (format v8, fixed 512x342) and MacBinary-wrapped stack")
    func testHyperCard1xAndMacBinary() throws {
        let hc1Data = HyperCardStackDecoder.buildStack(
            formatVersion: 8,
            createdByBCD: 0x0125_8000,
            cardWidth: 512,
            cardHeight: 342,
            stackScript: "on idle\n  pass idle\nend idle",
            backgrounds: [.init(id: 1, name: "Main", bitmapID: 0, parts: [
                HyperCardPart(id: 1, kind: .field, isBackgroundPart: true, name: "Body", rect: HyperCardRect(top: 10, left: 10, bottom: 100, right: 300), style: .rectangle),
            ], sharedContents: [:], script: "")],
            cards: [.init(id: 10, backgroundID: 1, name: "Card One", bitmapID: 0, backgroundContents: [1: "HyperCard 1.2.5 text"])],
            bitmaps: []
        )

        let parsed1 = try #require(HyperCardStackDecoder.decode(hc1Data))
        #expect(!parsed1.isHyperCard2)
        #expect(parsed1.createdByVersion == "1.2.5")
        #expect(parsed1.cardWidth == 512)
        #expect(parsed1.cardHeight == 342)
        #expect(parsed1.cards.count == 1)
        #expect(parsed1.cards[0].backgroundContents[1] == "HyperCard 1.2.5 text")

        // Wrap in a 128-byte MacBinary header and confirm transparent unwrapping
        var mb = Data(count: 128)
        let name = Array("Home.stak".utf8)
        mb[1] = UInt8(name.count)
        for (i, b) in name.enumerated() { mb[2 + i] = b }
        mb[65] = 0x53; mb[66] = 0x54; mb[67] = 0x41; mb[68] = 0x4B // 'STAK'
        mb[69] = 0x57; mb[70] = 0x49; mb[71] = 0x4C; mb[72] = 0x44 // 'WILD'
        let len = UInt32(hc1Data.count)
        mb[83] = UInt8((len >> 24) & 0xFF)
        mb[84] = UInt8((len >> 16) & 0xFF)
        mb[85] = UInt8((len >> 8) & 0xFF)
        mb[86] = UInt8(len & 0xFF)
        mb.append(hc1Data)

        #expect(HyperCardStackDecoder.looksLikeHyperCardStack(mb))
        let unwrapped = try #require(HyperCardStackDecoder.decode(mb))
        #expect(unwrapped.hadMacBinaryHeader)
        #expect(unwrapped.cards.count == 1)
        #expect(unwrapped.script.contains("on idle"))
    }

    /// The size of a card's entry is at +28 of `LIST`; the pages are always listed in 6 bytes each.
    @Test("Cards keep their order when their entries hold a longer search index", arguments: [UInt32(8), 10])
    func cardOrder(formatVersion: UInt32) throws {
        let ids: [Int32] = [30, 10, 20]
        let data = HyperCardStackDecoder.buildStack(
            formatVersion: formatVersion,
            backgrounds: [.init(id: 1, name: "BG", bitmapID: 0, parts: [], sharedContents: [:], script: "")],
            cards: ids.map { .init(id: $0, backgroundID: 1, name: "Card \($0)", bitmapID: 0, backgroundContents: [:]) },
            bitmaps: []
        )
        let stack = try #require(HyperCardStackDecoder.decode(data))
        #expect(stack.cards.map(\.id) == ids)
        #expect(stack.cards.map(\.name) == ids.map { "Card \($0)" })
        // The sizes that HyperCard itself writes in small stacks, so that the test data is not of our own making.
        let list = try #require(data.range(of: Data("LIST".utf8))).lowerBound - 4
        #expect(data.readUInt16(at: list + (formatVersion == 8 ? 24 : 28)) == 16)
        let page = try #require(data.range(of: Data("PAGE".utf8))).lowerBound - 4
        #expect(ids.indices.map { data.readUInt32(at: page + 24 + 16 * $0) } == [30, 10, 20])
    }

    @Test("A PartContent ID of 0x8000 in a background does not trap")
    func testMinimumPartContentID() throws {
        let data = HyperCardStackDecoder.buildStack(
            backgrounds: [.init(id: 1000, name: "BG", bitmapID: 0, parts: [], sharedContents: [Int16.min: "text"], script: "")],
            cards: [.init(id: 2001, backgroundID: 1000, name: "Card", bitmapID: 0, parts: [], backgroundContents: [:], cardContents: [:], script: "")]
        )
        let stack = try #require(HyperCardStackDecoder.decode(data))
        #expect(stack.backgrounds.first?.sharedContents[Int16.max] == "text")
    }

    @Test("Bitmap planes past the per-stack allowance are not decompressed")
    func testBitmapAllowance() throws {
        let rect = HyperCardRect(top: 0, left: 0, bottom: 32, right: 64)
        let data = HyperCardStackDecoder.buildStack(
            backgrounds: [.init(id: 1000, name: "BG", bitmapID: 500, parts: [], sharedContents: [:], script: "")],
            cards: [.init(id: 2001, backgroundID: 1000, name: "Card", bitmapID: 0, parts: [], backgroundContents: [:], cardContents: [:], script: "")],
            bitmaps: [.init(id: 500, cardRect: rect, imageRect: rect, imageBits: [UInt8](repeating: 0xFF, count: 8 * 32))]
        )
        let tag = try #require(data.range(of: Data("BMAP".utf8)))
        let start = tag.lowerBound - 4
        let block = data.subdata(in: start..<(start + Int(data.readUInt32(at: start))))

        var tooSmall = 255
        #expect(HyperCardStackDecoder.parseBitmapBlock(block, id: 500, allowance: &tooSmall) == nil)
        #expect(tooSmall == 255)

        var enough = 300
        #expect(HyperCardStackDecoder.parseBitmapBlock(block, id: 500, allowance: &enough) != nil)
        #expect(enough == 300 - 256)
    }

    @Test("A LIST block that repeats one page reads that page once")
    func testRepeatedPageInCardList() throws {
        var data = HyperCardStackDecoder.buildStack(
            backgrounds: [.init(id: 1000, name: "BG", bitmapID: 0, parts: [], sharedContents: [:], script: "")],
            cards: [2001, 2002].map {
                .init(id: $0, backgroundID: 1000, name: "Card", bitmapID: 0, parts: [], backgroundContents: [:], cardContents: [:], script: "")
            }
        )
        func appendBlock(_ tag: String, id: UInt32, header: Data, body: Data) {
            data.appendUInt32BE(UInt32(16 + header.count + body.count))
            data.append(Data(tag.utf8))
            data.appendUInt32BE(id)
            data.appendUInt32BE(0)
            data.append(header)
            data.append(body)
        }
        // A page of 250,000 entries: card 2002 first, card 2001 last, and unknown cards between them.
        var page = Data()
        for index in 0..<250_000 {
            page.appendUInt32BE(index == 0 ? 2002 : index == 249_999 ? 2001 : 9)
            page.appendUInt16BE(0)
        }
        appendBlock("PAGE", id: 77, header: Data(count: 8), body: page)
        // A list of 4,096 entries that all name it and give no card count, so the whole page is read. Later LIST blocks replace earlier ones.
        var listHeader = Data()
        listHeader.appendUInt32BE(4_096)
        listHeader.append(Data(count: 8))
        listHeader.appendUInt16BE(6)
        listHeader.appendUInt16BE(6)
        listHeader.append(Data(count: 16))
        var entry = Data()
        entry.appendUInt32BE(77)
        entry.appendUInt16BE(0)
        appendBlock("LIST", id: 78, header: listHeader, body: Data((0..<4_096).flatMap { _ in entry }))

        // Reading the page for every entry takes 1 billion steps: over a minute in a debug build, against a fraction of a second.
        let start = ContinuousClock.now
        let stack = try #require(HyperCardStackDecoder.decode(data))
        #expect(ContinuousClock.now - start < .seconds(10))
        #expect(stack.cards.map(\.id) == [2002, 2001])
    }
}
