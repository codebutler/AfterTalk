// ANAClipboardTypingTests.swift
// AppleNetworkAssistantTests
//
// Unit tests for ANA "Type Clipboard as Keystrokes" fallback keystroke planning
// (CRLF/LF -> Return normalization, shifted ASCII, US-ANSI Option MacRoman symbols,
// and safe skipping of unsupported Unicode scalars).

import Foundation
import Testing
@testable import AppleNetworkAssistant

@Suite("ANA Clipboard Keystroke Fallback")
struct ANAClipboardTypingTests {

    @Test("planClipboardKeystrokes normalizes CRLF and LF to single Return keystrokes and handles tabs")
    func testLineEndingsAndTabs() {
        let plan = ANAAdbKeyMapper.planClipboardKeystrokes("Hi\r\nthere\n\tMac!")
        #expect(plan.skippedCount == 0)
        // H, i, Return, t, h, e, r, e, Return, Tab, M, a, c, ! -> 14 keystrokes
        #expect(plan.keystrokes.count == 14)

        // 'H' -> shift + 0x04
        #expect(plan.keystrokes[0].virtualKeyCode == 0x04)
        #expect(plan.keystrokes[0].macRomanChar == 0x48)
        #expect(plan.keystrokes[0].impliedModifiers == .shift)

        // Return -> 0x24 / 0x0D (single keystroke for \r\n)
        #expect(plan.keystrokes[2].virtualKeyCode == ANAKeyEvent.ADBKeyCode.returnKey)
        #expect(plan.keystrokes[2].macRomanChar == 0x0D)

        // Tab -> 0x30 / 0x09
        #expect(plan.keystrokes[9].virtualKeyCode == ANAKeyEvent.ADBKeyCode.tab)
        #expect(plan.keystrokes[9].macRomanChar == 0x09)
    }

    @Test("planClipboardKeystrokes maps common MacRoman typographic symbols via Option keys and skips emoji cleanly")
    func testMacRomanSymbolsAndEmojiSkipping() {
        let plan = ANAAdbKeyMapper.planClipboardKeystrokes("©2026 €5 — “ok” 🚀\u{00A0}end")
        // Emoji 🚀 is skipped cleanly without failing the rest of the paste
        #expect(plan.skippedCount == 1)

        // © -> Option+G (0x05, 0xA9)
        #expect(plan.keystrokes[0].virtualKeyCode == 0x05)
        #expect(plan.keystrokes[0].macRomanChar == 0xA9)
        #expect(plan.keystrokes[0].impliedModifiers == .option)

        // € -> Option+Shift+2 (0x13, 0xDB)
        let euro = plan.keystrokes.first(where: { $0.macRomanChar == 0xDB })
        #expect(euro?.virtualKeyCode == 0x13)
        #expect(euro?.impliedModifiers == [.option, .shift])

        // Non-breaking space becomes regular space (0x31 / 0x20)
        let lastFourChars = plan.keystrokes.suffix(4).map(\.macRomanChar)
        #expect(lastFourChars == [0x20, 0x65, 0x6E, 0x64]) // " end"
    }
}
