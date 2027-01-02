// MacStyledTextDecoderTests.swift
// ClassicMacFormatsTests
//
// Comprehensive unit tests for SimpleText / TeachText 'styl' (StScrpRec) decoding.

import Foundation
import Testing
@testable import ClassicMacFormats
@testable import Utilities

@Suite struct MacStyledTextDecoderTests {

    private func makeStyleElement(
        startChar: Int32,
        height: Int16 = 16,
        ascent: Int16 = 12,
        fontID: Int16,
        face: UInt8,
        size: Int16,
        r: UInt16,
        g: UInt16,
        b: UInt16
    ) -> Data {
        var d = Data(capacity: 20)
        d.appendUInt32BE(UInt32(bitPattern: startChar))
        d.appendUInt16BE(UInt16(bitPattern: height))
        d.appendUInt16BE(UInt16(bitPattern: ascent))
        d.appendUInt16BE(UInt16(bitPattern: fontID))
        d.append(face)
        d.append(0) // filler
        d.appendUInt16BE(UInt16(bitPattern: size))
        d.appendUInt16BE(r)
        d.appendUInt16BE(g)
        d.appendUInt16BE(b)
        return d
    }

    @Test func parseStyleRecordsAndDecodeMacRomanRuns() {
        // Text in MacRoman: "Café\rHello Monaco!"
        // 'C'(0) 'a'(1) 'f'(2) 'é'=0x8E(3) '\r'(4) 'H'(5) 'e'(6) 'l'(7) 'l'(8) 'o'(9) ' '(10) 'M'(11)...
        let textData = MacRomanCodec.encode("Café\rHello Monaco!")!
        #expect(textData.count == 18)

        var styl = Data()
        styl.appendUInt16BE(3) // scrpNStyles = 3
        // Run 0: offset 0, Chicago (0), 18pt, Bold+Shadow, Blue (#0033CC)
        styl.append(makeStyleElement(
            startChar: 0, height: 22, ascent: 17,
            fontID: 0, face: 0x11, size: 18,
            r: 0x0000, g: 0x3333, b: 0xCCCC
        ))
        // Run 1: offset 5 ("Hello "), Geneva (3), 12pt, Italic+Underline, Crimson (#CC0033)
        styl.append(makeStyleElement(
            startChar: 5, height: 16, ascent: 12,
            fontID: 3, face: 0x06, size: 12,
            r: 0xCCCC, g: 0x0000, b: 0x3333
        ))
        // Run 2: offset 11 ("Monaco!"), Monaco (4), 10pt, Plain, Dark Green (#008000)
        styl.append(makeStyleElement(
            startChar: 11, height: 14, ascent: 10,
            fontID: 4, face: 0x00, size: 10,
            r: 0x0000, g: 0x8000, b: 0x0000
        ))

        let decoded = MacStyledTextDecoder.decode(textData: textData, stylData: styl)
        #expect(decoded != nil)
        guard let decoded else { return }

        #expect(decoded.runs.count == 3)
        #expect(decoded.plainText == "Café\nHello Monaco!")
        #expect(decoded.uniqueFontNames == ["Chicago", "Geneva", "Monaco"])

        // Run 0
        #expect(decoded.runs[0].text == "Café\n")
        #expect(decoded.runs[0].style.fontName == "Chicago")
        #expect(decoded.runs[0].style.fontCategory == .system)
        #expect(decoded.runs[0].style.fontSize == 18)
        #expect(decoded.runs[0].style.face == [.bold, .shadow])
        #expect(decoded.runs[0].style.face.label == "Bold, Shadow")
        #expect(decoded.runs[0].style.color.hexString == "#0033CC")
        #expect(decoded.runs[0].style.color.b == 0xCC)

        // Run 1
        #expect(decoded.runs[1].text == "Hello ")
        #expect(decoded.runs[1].style.fontName == "Geneva")
        #expect(decoded.runs[1].style.face == [.italic, .underline])
        #expect(decoded.runs[1].style.color.hexString == "#CC0033")

        // Run 2
        #expect(decoded.runs[2].text == "Monaco!")
        #expect(decoded.runs[2].style.fontName == "Monaco")
        #expect(decoded.runs[2].style.fontCategory == .monospace)
        #expect(decoded.runs[2].style.face.label == "Plain")
        #expect(decoded.runs[2].style.color.g == 0x80)
    }

    @Test func handlesUnsortedAndLeadingGapRunsSafely() {
        let textData = Data("LeadBodyTail".utf8)
        var styl = Data()
        styl.appendUInt16BE(2)
        // Intentionally out-of-order: offset 8 before offset 4
        styl.append(makeStyleElement(startChar: 8, fontID: 22, face: 0x01, size: 12, r: 0, g: 0, b: 0))
        styl.append(makeStyleElement(startChar: 4, fontID: 20, face: 0x02, size: 14, r: 0xFFFF, g: 0, b: 0))

        let decoded = MacStyledTextDecoder.decode(textData: textData, stylData: styl)
        #expect(decoded != nil)
        guard let decoded else { return }

        #expect(decoded.runs.count == 3)
        #expect(decoded.runs[0].text == "Lead")
        #expect(decoded.runs[0].style.fontName == "Geneva") // default plain leading run
        #expect(decoded.runs[1].text == "Body")
        #expect(decoded.runs[1].style.fontName == "Times")
        #expect(decoded.runs[1].style.fontCategory == .serif)
        #expect(decoded.runs[2].text == "Tail")
        #expect(decoded.runs[2].style.fontName == "Courier")
    }

    @Test func classicFontIDMapping() {
        #expect(MacStyledTextDecoder.fontName(for: 0) == "Chicago")
        #expect(MacStyledTextDecoder.fontName(for: 16383) == "Chicago")
        #expect(MacStyledTextDecoder.fontCategory(for: 16383) == .system)
        #expect(MacStyledTextDecoder.fontName(for: 1792) == "Charcoal")
        #expect(MacStyledTextDecoder.fontCategory(for: 1792) == .system)
        #expect(MacStyledTextDecoder.fontName(for: 2001) == "Font #2001")
        #expect(MacStyledTextDecoder.fontName(for: 1) == "Geneva")
        #expect(MacStyledTextDecoder.fontName(for: 2) == "New York")
        #expect(MacStyledTextDecoder.fontName(for: 3) == "Geneva")
        #expect(MacStyledTextDecoder.fontName(for: 4) == "Monaco")
        #expect(MacStyledTextDecoder.fontName(for: 20) == "Times")
        #expect(MacStyledTextDecoder.fontName(for: 21) == "Helvetica")
        #expect(MacStyledTextDecoder.fontName(for: 22) == "Courier")
        #expect(MacStyledTextDecoder.fontName(for: 23) == "Symbol")
        #expect(MacStyledTextDecoder.fontName(for: 999) == "Font #999")
    }

    @Test func malformedStyleDataReturnsNil() {
        #expect(MacStyledTextDecoder.parseStyleRecords(Data()) == nil)
        #expect(MacStyledTextDecoder.parseStyleRecords(Data([0x00, 0x02, 0x01, 0x02])) == nil) // truncated
    }
}
