#if os(Linux)
import Testing
@testable import SwiftImGui

/// What the keyboard types in a window that gets no text from SDL. The tests use SDL's US layout.
@MainActor
struct LinuxTypedCharacterTests {
    @Test("Letters, digits and the characters above them are typed")
    func characters() {
        #expect(TypedCharacter.of(scancode: 4, modifiers: 0) == 0x61)
        #expect(TypedCharacter.of(scancode: 4, modifiers: 0x001) == 0x41)
        #expect(TypedCharacter.of(scancode: 30, modifiers: 0x001) == 0x21)
        #expect(TypedCharacter.of(scancode: 44, modifiers: 0) == 0x20)
    }

    @Test("The keypad types digits while Num Lock is on")
    func keypad() {
        #expect(TypedCharacter.of(scancode: 89, modifiers: 0x1000) == 0x31)
        #expect(TypedCharacter.of(scancode: 97, modifiers: 0x1000) == 0x39)
        #expect(TypedCharacter.of(scancode: 98, modifiers: 0x1000) == 0x30)
        #expect(TypedCharacter.of(scancode: 98, modifiers: 0) == nil)
        #expect(TypedCharacter.of(scancode: 98, modifiers: 0x1001) == nil)
        #expect(TypedCharacter.of(scancode: 87, modifiers: 0) == 0x2B)
    }

    /// Ctrl, Alt and Super with A, then Return, forward Delete, Left, F1 and Shift.
    @Test("Shortcuts and keys without a character type nothing", arguments: [
        (4, 0x040), (4, 0x100), (4, 0x400),
        (40, 0), (76, 0), (80, 0), (58, 0), (225, 0),
    ] as [(UInt32, UInt16)])
    func nothing(scancode: UInt32, modifiers: UInt16) {
        #expect(TypedCharacter.of(scancode: scancode, modifiers: modifiers) == nil)
    }
}
#endif
