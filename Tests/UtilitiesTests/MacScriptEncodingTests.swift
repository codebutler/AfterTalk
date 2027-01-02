// MacScriptEncodingTests.swift
// UtilitiesTests
//
// Unit tests for MacScriptEncoding (MacRoman + Shift-JIS / MacJapanese),
// multi-byte-safe truncation, trail-byte-safe case folding, and
// AFPUnicodeNormalization (NFC / NFD / preserve + pure-Swift WASI fallback).

import Foundation
import Testing
@testable import Utilities

@Suite("Mac Script Encodings & Unicode Normalization (#353)")
struct MacScriptEncodingTests {

    @Test("Shift-JIS encodes and decodes ASCII, half-width Katakana, Hiragana, Katakana, and Kanji")
    func shiftJISRoundTrip() {
        let samples = [
            "ReadMe.txt",
            "ｱｲｳｴｵ",
            "あいうえお",
            "マッキントッシュ",
            "日本語ファイル.txt",
            "東京・大阪_2026",
        ]
        #expect(MacJapaneseTable.shiftJISToUnicode.count == MacJapaneseTable.totalEntries)
        #expect(MacJapaneseTable.shiftJISToUnicode.filter { $0 != 0 }.count == 9604)
        for sample in samples {
            let encoded = MacScriptEncoding.shiftJIS.encode(sample)
            #expect(encoded != nil, "Expected Shift-JIS encoding to succeed for '\(sample)'")
            if let encoded {
                let decoded = MacScriptEncoding.shiftJIS.decode(encoded)
                #expect(decoded == sample)
            }
        }
    }

    @Test("Shift-JIS encodeTruncated never splits a 2-byte character across 31-byte or 12-byte boundaries")
    func shiftJISSafeTruncation() {
        // 16 full-width Kanji characters = 32 bytes in Shift-JIS.
        // Truncating to 31 bytes MUST stop at 30 bytes (15 complete Kanji), NOT 31 bytes!
        let sixteenKanji = String(repeating: "漢", count: 16)
        let truncated31 = MacScriptEncoding.shiftJIS.encodeTruncated(sixteenKanji, maxBytes: 31)
        #expect(truncated31.count == 30)
        #expect(MacScriptEncoding.shiftJIS.decode(truncated31) == String(repeating: "漢", count: 15))

        // 1-byte ASCII + 6 Kanji = 13 bytes; truncating to 12 bytes MUST yield 1 + 10 = 11 bytes.
        let mixed = "A" + String(repeating: "日", count: 6)
        let truncated12 = MacScriptEncoding.shiftJIS.encodeTruncated(mixed, maxBytes: 12)
        #expect(truncated12.count == 11)
        #expect(MacScriptEncoding.shiftJIS.decode(truncated12) == "A" + String(repeating: "日", count: 5))
    }

    @Test("Shift-JIS folding folds ASCII case without corrupting Shift-JIS trail bytes in 0x41..0x5A")
    func shiftJISTrailByteSafeFolding() {
        // 'ア' in Shift-JIS is [0x83, 0x41] (trail byte 0x41 == 'A').
        // 'ダ' in Shift-JIS is [0x83, 0x61] (trail byte 0x61 == 'a').
        // Naive byte-wise ASCII lowercasing would falsely treat 'ア' == 'ダ'!
        let aKatakana = "ア"
        let daKatakana = ShiftJISCodec.decode([0x83, 0x61]) ?? ""
        #expect(!daKatakana.isEmpty)
        let aBytes = ShiftJISCodec.encode(aKatakana)
        let daBytes = ShiftJISCodec.encode(daKatakana)
        #expect(aBytes == Data([0x83, 0x41]))
        #expect(daBytes == Data([0x83, 0x61]))

        #expect(!MacScriptEncoding.shiftJIS.equal(aKatakana, daKatakana))
        #expect(MacScriptEncoding.shiftJIS.equal("ア_File.TXT", "ア_file.txt"))
    }

    @Test("Unicode normalization supports NFC, NFD, preserve, and pure-Swift WASI fallback")
    func unicodeNormalizationPolicies() {
        // Latin: NFC U+00E9 ('é') vs NFD U+0065 U+0301 ('e' + combining acute)
        let latinNFC = "Caf\u{00E9}"
        let latinNFD = "Cafe\u{0301}"
        #expect(Array(latinNFC.utf8) != Array(latinNFD.utf8))

        #expect(Array(AFPUnicodeNormalization.nfc.normalize(latinNFD).utf8) == Array(latinNFC.utf8))
        #expect(Array(AFPUnicodeNormalization.nfd.normalize(latinNFC).utf8) == Array(latinNFD.utf8))
        #expect(Array(AFPUnicodeNormalization.preserve.normalize(latinNFD).utf8) == Array(latinNFD.utf8))

        // Verify pure-Swift WASI fallback directly for both Latin and Japanese kana dakuten/handakuten
        #expect(Array(UnicodeCanonicalNormalizer.pureSwiftToNFC(latinNFD).utf8) == Array(latinNFC.utf8))
        #expect(Array(UnicodeCanonicalNormalizer.pureSwiftToNFD(latinNFC).utf8) == Array(latinNFD.utf8))

        let kanaNFC = "\u{304C}\u{30D1}" // がパ
        let kanaNFD = "\u{304B}\u{3099}\u{30CF}\u{309A}" // か + ゙ + ハ + ゚
        #expect(Array(UnicodeCanonicalNormalizer.pureSwiftToNFC(kanaNFD).utf8) == Array(kanaNFC.utf8))
        #expect(Array(UnicodeCanonicalNormalizer.pureSwiftToNFD(kanaNFC).utf8) == Array(kanaNFD.utf8))
    }

    @Test("CLI/MCP parser helpers accept canonical and alias values for encoding and normalization")
    func parserAliases() {
        #expect(MacScriptEncoding.parse("macroman") == .macRoman)
        #expect(MacScriptEncoding.parse("shift-jis") == .shiftJIS)
        #expect(MacScriptEncoding.parse("sjis") == .shiftJIS)
        #expect(MacScriptEncoding.parse("macjapanese") == .shiftJIS)
        #expect(MacScriptEncoding.parse("unknown") == nil)

        #expect(AFPUnicodeNormalization.parse("nfc") == .nfc)
        #expect(AFPUnicodeNormalization.parse("nfd") == .nfd)
        #expect(AFPUnicodeNormalization.parse("preserve") == .preserve)
        #expect(AFPUnicodeNormalization.parse("bogus") == nil)
    }

    @Test("Shift-JIS has the extra characters of Japanese Macs")
    func shiftJIS() {
        #expect(ShiftJISCodec.encode("A\u{2014}B").map { [UInt8]($0) } == [0x41, 0x81, 0x5C, 0x42])
        #expect(ShiftJISCodec.encode("\u{A9}\u{2122}\u{2026}").map { [UInt8]($0) }?.count == 3)
        #expect(MacScriptEncoding.shiftJIS.decodeLossy([0x41, 0x81, 0x5C, 0xFD, 0xFE]) == "A\u{2014}\u{A9}\u{2122}")
        #expect(MacScriptEncoding.shiftJIS.decodeLossy([0x80]) == "\\")
    }
}
