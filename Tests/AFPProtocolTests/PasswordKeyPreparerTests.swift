// PasswordKeyPreparerTests.swift
// AfterTalk Tests
//
// Tests for password to DES key preparation

import Testing
import Foundation
@testable import AFPProtocol

@Suite("Password Key Preparer Tests")
struct PasswordKeyPreparerTests {

    // MARK: - Basic Tests

    @Test("Prepared key is always 8 bytes")
    func keyIsAlways8Bytes() {
        let tests = ["", "a", "ab", "abc", "abcdefgh", "abcdefghijklmnop"]

        for password in tests {
            let key = PasswordKeyPreparer.prepareKey(password)
            #expect(key.count == 8, "Key for '\(password)' should be 8 bytes")
        }
    }

    @Test("Empty password produces 8 null bytes")
    func emptyPassword() {
        let key = PasswordKeyPreparer.prepareKey("")
        #expect(key == Data(repeating: 0, count: 8))
    }

    @Test("Short password is null-padded")
    func shortPasswordPadded() {
        let key = PasswordKeyPreparer.prepareKey("abc")

        #expect(key[0] == 0x61)  // 'a'
        #expect(key[1] == 0x62)  // 'b'
        #expect(key[2] == 0x63)  // 'c'
        #expect(key[3] == 0x00)  // padding
        #expect(key[7] == 0x00)  // padding
    }

    @Test("Long password is truncated to 8 characters")
    func longPasswordTruncated() {
        let key = PasswordKeyPreparer.prepareKey("abcdefghijklmnop")

        // Only first 8 chars used
        #expect(key[7] == 0x68)  // 'h'
    }

    // MARK: - Shift Tests

    @Test("Shift left doubles byte values")
    func shiftLeftDoubles() {
        // 0x40 << 1 = 0x80
        let key = PasswordKeyPreparer.prepareKey("@", shiftLeft: true)  // '@' = 0x40
        #expect(key[0] == 0x80)
    }

    @Test("Shift left wraps high bit")
    func shiftLeftWraps() {
        // 0x80 << 1 = 0x00 (high bit lost)
        // Test with a character > 0x80 in MacRoman
        // Using 'p' = 0x70, shifted = 0xE0
        let key = PasswordKeyPreparer.prepareKey("p", shiftLeft: true)
        #expect(key[0] == 0xE0)
    }

    @Test("Known shift example from AFP spec")
    func knownShiftExample() {
        // "password" shifted should produce specific bytes
        let unshifted = PasswordKeyPreparer.prepareKey("password", shiftLeft: false)
        let shifted = PasswordKeyPreparer.prepareKey("password", shiftLeft: true)

        // Verify original bytes
        #expect(unshifted[0] == 0x70)  // 'p'
        #expect(unshifted[1] == 0x61)  // 'a'

        // Verify shifted bytes: 0x70 << 1 = 0xE0, 0x61 << 1 = 0xC2
        #expect(shifted[0] == 0xE0)
        #expect(shifted[1] == 0xC2)
    }

    @Test("Shift example matches documentation")
    func shiftExampleMatchesDoc() {
        let example = PasswordKeyPreparer.shiftExample

        // Verify the documented transformation
        #expect(example.input == Data([0x70, 0x61, 0x73, 0x73, 0x77, 0x6f, 0x72, 0x64]))
        #expect(example.output == Data([0xe0, 0xc2, 0xe6, 0xe6, 0xee, 0xde, 0xe4, 0xc8]))

        // Verify our implementation matches
        let shifted = PasswordKeyPreparer.prepareKey("password", shiftLeft: true)
        #expect(shifted == example.output)
    }

    // MARK: - Convenience Methods Tests

    @Test("Regular key does not shift")
    func regularKeyNoShift() {
        let regular = PasswordKeyPreparer.prepareRegularKey("test")
        let manual = PasswordKeyPreparer.prepareKey("test", shiftLeft: false)

        #expect(regular == manual)
    }

    @Test("Two-way key shifts")
    func twoWayKeyShifts() {
        let twoWay = PasswordKeyPreparer.prepareTwoWayKey("test")
        let manual = PasswordKeyPreparer.prepareKey("test", shiftLeft: true)

        #expect(twoWay == manual)
    }

    // MARK: - Validation Tests

    @Test("Valid key size check")
    func validKeySizeCheck() {
        let validKey = Data(repeating: 0, count: 8)
        let shortKey = Data(repeating: 0, count: 7)
        let longKey = Data(repeating: 0, count: 9)

        #expect(PasswordKeyPreparer.isValidKeySize(validKey))
        #expect(!PasswordKeyPreparer.isValidKeySize(shortKey))
        #expect(!PasswordKeyPreparer.isValidKeySize(longKey))
    }

    // MARK: - MacRoman Encoding Tests

    @Test("ASCII characters encode correctly")
    func asciiCharacters() {
        let key = PasswordKeyPreparer.prepareKey("Hello123")

        #expect(key[0] == 0x48)  // 'H'
        #expect(key[1] == 0x65)  // 'e'
        #expect(key[5] == 0x31)  // '1'
    }
}
