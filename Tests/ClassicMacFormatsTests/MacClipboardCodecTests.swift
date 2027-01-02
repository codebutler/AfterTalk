// MacClipboardCodecTests.swift
// ClassicMacFormatsTests
//
// Unit tests for MacClipboardCodec (UTF-8 <-> MacRoman + LF <-> CR, PNG <-> PICT v2,
// Classic Mac OS Scrap Manager buffer framing) and MacPICTEncoder.

import Foundation
import Testing
@testable import ClassicMacFormats
@testable import Utilities

@Suite("MacClipboardCodec & MacPICTEncoder")
struct MacClipboardCodecTests {

    @Test("UTF-8 to MacRoman text conversion normalizes LF/CRLF to CR and round-trips losslessly")
    func testTextConversionRoundTrip() {
        let hostText = "Line 1: Café €5 — “Hello”\r\nLine 2: Macintosh™ ©1994\nLine 3: 100%"
        let classicData = MacClipboardCodec.hostUTF8ToClassicText(hostText)

        // Verify Classic Mac CR line endings (0x0D) and zero LF bytes (0x0A)
        #expect(classicData.contains(0x0D))
        #expect(!classicData.contains(0x0A))
        // Verify MacRoman Euro (0xDB), em-dash (0xD1), smart quotes (0xD2/0xD3), ™ (0xAA), © (0xA9)
        #expect(classicData.contains(0xDB))
        #expect(classicData.contains(0xD1))
        #expect(classicData.contains(0xAA))
        #expect(classicData.contains(0xA9))

        let roundTripped = MacClipboardCodec.classicTextToHostUTF8(classicData)
        #expect(roundTripped == "Line 1: Café €5 — “Hello”\nLine 2: Macintosh™ ©1994\nLine 3: 100%")
    }

    @Test("Line ending normalization handles mixed CR, LF, CRLF, and trailing breaks")
    func testLineEndingNormalization() {
        #expect(MacClipboardCodec.normalizeLineEndingsToLF("a\r\nb\rc\nd\r") == "a\nb\nc\nd\n")
        #expect(MacClipboardCodec.normalizeLineEndingsToCR("a\r\nb\nc\rd\n") == "a\rb\rc\rd\r")
        // Swift treats "\r\n" as a single grapheme cluster; verify pure-CRLF strings normalize cleanly.
        #expect(MacClipboardCodec.normalizeLineEndingsToCR("Hi\r\nMac") == "Hi\rMac")
        #expect(MacClipboardCodec.normalizeLineEndingsToLF("Hi\r\nMac") == "Hi\nMac")
        #expect(MacClipboardCodec.normalizeLineEndingsToLF("") == "")
        #expect(MacClipboardCodec.normalizeLineEndingsToCR("") == "")
    }

    @Test("MacPICTEncoder round-trips 1px wide (packType 1), narrow (1B PackBits), and wide (2B PackBits) images")
    func testPICTEncoderDecoderRoundTrip() throws {
        // Test three rowBytes regimes: < 8 (packType 1), 8..250 (packType 4, 1-byte count), > 250 (packType 4, 2-byte count)
        let sizes = [(1, 4), (12, 8), (80, 4)]

        for (w, h) in sizes {
            var rgba = [UInt8](repeating: 0xFF, count: w * h * 4)
            for y in 0..<h {
                for x in 0..<w {
                    let off = (y * w + x) * 4
                    rgba[off] = UInt8((x * 17 + y * 31) & 0xFF)
                    rgba[off + 1] = UInt8((x * 7 + y * 53) & 0xFF)
                    rgba[off + 2] = UInt8((x * 3 + y * 19 + 40) & 0xFF)
                    rgba[off + 3] = 0xFF
                }
            }

            let pict = try #require(MacPICTEncoder.encode(rgba: rgba, width: w, height: h, includeFileHeader: false))
            #expect(MacPICTDecoder.looksLikePICT(pict))
            let decoded = try #require(MacPICTDecoder.decode(pict, hasFileHeader: false))
            #expect(decoded.version == 2)
            #expect(decoded.isExtendedV2)
            #expect(decoded.width == w)
            #expect(decoded.height == h)
            #expect(decoded.rgba == rgba)
        }
    }

    @Test("MacPICTEncoder alpha-composites translucent pixels over QuickDraw white background")
    func testPICTAlphaCompositingOverWhite() throws {
        // 2x1: pixel 0 is transparent red (alpha 0 -> pure white), pixel 1 is 50% black (~128 gray)
        let rgba: [UInt8] = [
            255, 0, 0, 0,
            0, 0, 0, 128,
        ]
        let pict = try #require(MacPICTEncoder.encode(rgba: rgba, width: 2, height: 1))
        let decoded = try #require(MacPICTDecoder.decode(pict))
        // Pixel 0 -> white
        #expect(decoded.rgba[0] == 255 && decoded.rgba[1] == 255 && decoded.rgba[2] == 255)
        // Pixel 1 -> (0*128 + 255*127 + 127) / 255 = 127
        #expect(decoded.rgba[4] == 127 && decoded.rgba[5] == 127 && decoded.rgba[6] == 127)
    }

    @Test("Lossless PNG <-> QuickDraw PICT v2 conversion round-trips pixel-identically")
    func testPNGToPICTToPNGRoundTrip() throws {
        let w = 16
        let h = 10
        var rgba = [UInt8](repeating: 0xFF, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 4
                rgba[off] = UInt8((x * 16) & 0xFF)
                rgba[off + 1] = UInt8((y * 25) & 0xFF)
                rgba[off + 2] = 0xCC
                rgba[off + 3] = 0xFF
            }
        }
        let origPNG = try #require(MacIconParser.encodePNG(rgba: Data(rgba), width: w, height: h))
        let pictData = try MacClipboardCodec.hostPNGToClassicPICT(origPNG)
        let back = try #require(MacClipboardCodec.classicPICTToHostPNG(pictData))
        #expect(back.width == w)
        #expect(back.height == h)
        let decodedBack = try MacPNGDecoder.decode(back.png)
        #expect(decodedBack.width == w)
        #expect(decodedBack.height == h)
        #expect(decodedBack.rgba == rgba)
    }

    @Test("Classic Mac Scrap Manager buffer encoding enforces even-byte alignment and round-trips multi-flavor scrap")
    func testScrapBufferRoundTrip() throws {
        let oddText = MacClipboardCodec.hostUTF8ToClassicText("Hello") // 5 bytes (odd -> 1 pad byte)
        let rgba: [UInt8] = [0x10, 0x20, 0x30, 0xFF, 0x40, 0x50, 0x60, 0xFF]
        let pict = try #require(MacPICTEncoder.encode(rgba: rgba, width: 2, height: 1))

        let flavors = [
            MacScrapFlavor(type: MacScrapFlavor.typeTEXT, data: oddText),
            MacScrapFlavor(type: MacScrapFlavor.typePICT, data: pict),
        ]
        let (wire, maxFlavorBytes) = MacClipboardCodec.encodeScrapBuffer(flavors)

        // Expected size: (8 + 5 + 1 pad) + (8 + pict.count + (pict.count & 1))
        let expectedLen = 14 + 8 + pict.count + (pict.count & 1)
        #expect(wire.count == expectedLen)
        #expect(maxFlavorBytes == UInt32(pict.count + (pict.count & 1)))

        let decodedFlavors = try MacClipboardCodec.decodeScrapBuffer(wire)
        #expect(decodedFlavors.count == 2)
        #expect(decodedFlavors[0].type == MacScrapFlavor.typeTEXT)
        #expect(decodedFlavors[0].data == oddText)
        #expect(decodedFlavors[1].type == MacScrapFlavor.typePICT)
        #expect(decodedFlavors[1].data == pict)

        let content = MacClipboardCodec.content(fromScrapFlavors: decodedFlavors)
        #expect(content.text == "Hello")
        #expect(content.imageWidth == 2)
        #expect(content.imageHeight == 1)
        #expect(content.pngImage != nil)
    }

    @Test("Truncated Scrap buffer throws truncatedScrapBuffer error")
    func testTruncatedScrapBufferThrows() {
        let bad = Data([0x54, 0x45, 0x58, 0x54, 0x00, 0x00, 0x00, 0x10, 0x41, 0x42])
        #expect(throws: MacClipboardCodecError.self) {
            _ = try MacClipboardCodec.decodeScrapBuffer(bad)
        }
    }
}
