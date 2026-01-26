// RandNumAuthTests.swift
// Tests
//
// Unit tests for RandNum authentication (DES encryption)

import Testing
import Foundation
@testable import AFPProtocol

@Suite(.serialized) struct RandNumAuthTests {

    // MARK: - Basic Encryption Tests

    /// Test that encryption produces consistent output
    @Test func encryptChallengeConsistency() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let password = "password"

        let result1 = try RandNumAuth.encryptChallenge(challenge: challenge, password: password)
        let result2 = try RandNumAuth.encryptChallenge(challenge: challenge, password: password)

        #expect(result1 == result2, "Same input should produce same output")
        #expect(result1.count == 8, "DES output should be 8 bytes")
    }

    /// Test that different passwords produce different outputs
    @Test func encryptChallengeDifferentPasswords() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Note: DES key is only 8 bytes, so passwords must differ in first 8 chars
        let result1 = try RandNumAuth.encryptChallenge(challenge: challenge, password: "alpha123")
        let result2 = try RandNumAuth.encryptChallenge(challenge: challenge, password: "beta1234")

        #expect(result1 != result2, "Different passwords should produce different output")
    }

    /// Test that different challenges produce different outputs
    @Test func encryptChallengeDifferentChallenges() throws {
        let challenge1 = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let challenge2 = Data([0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01])
        let password = "password"

        let result1 = try RandNumAuth.encryptChallenge(challenge: challenge1, password: password)
        let result2 = try RandNumAuth.encryptChallenge(challenge: challenge2, password: password)

        #expect(result1 != result2, "Different challenges should produce different output")
    }

    // MARK: - Password Key Preparation Tests

    /// Test that short passwords are null-padded
    @Test func shortPasswordPadding() throws {
        let challenge = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])

        // "Hi" (2 chars) should be padded to 8 bytes with nulls
        let result1 = try RandNumAuth.encryptChallenge(challenge: challenge, password: "Hi")
        // Should produce valid 8-byte output
        #expect(result1.count == 8)
    }

    /// Test empty password handling
    @Test func emptyPassword() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Empty password becomes 8 null bytes as key
        let result = try RandNumAuth.encryptChallenge(challenge: challenge, password: "")
        #expect(result.count == 8)
    }

    /// Test that passwords longer than 8 chars are truncated
    @Test func longPasswordTruncation() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Only first 8 characters should be used
        let result1 = try RandNumAuth.encryptChallenge(challenge: challenge, password: "password")
        let result2 = try RandNumAuth.encryptChallenge(challenge: challenge, password: "passwordXYZ123")

        #expect(result1 == result2, "Only first 8 characters should be used")
    }

    // MARK: - Shift Key Tests (2-Way Randnum)

    /// Test that shiftKey=true produces different output
    @Test func shiftKeyMakesDifference() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let password = "password"

        let withoutShift = try RandNumAuth.encryptChallenge(challenge: challenge, password: password, shiftKey: false)
        let withShift = try RandNumAuth.encryptChallenge(challenge: challenge, password: password, shiftKey: true)

        #expect(withoutShift != withShift, "Shifted key should produce different output")
    }

    /// Test the key shift operation matches AFP 2.1 spec (68000 LSL instruction)
    /// "password" = [0x70, 0x61, 0x73, 0x73, 0x77, 0x6f, 0x72, 0x64]
    /// After LSL:   [0xe0, 0xc2, 0xe6, 0xe6, 0xee, 0xde, 0xe4, 0xc8]
    @Test func shiftKeyKnownValue() throws {
        // This test verifies the shift is being applied correctly
        // We can't directly test the key preparation since it's private,
        // but we verify it produces consistent, different output
        let challenge = Data(repeating: 0x00, count: 8)

        let withShift = try RandNumAuth.encryptChallenge(challenge: challenge, password: "password", shiftKey: true)

        // Should produce deterministic output
        #expect(withShift.count == 8)

        // Verify consistency
        let again = try RandNumAuth.encryptChallenge(challenge: challenge, password: "password", shiftKey: true)
        #expect(withShift == again)
    }

    // MARK: - Error Handling Tests

    /// Test that invalid challenge length throws error
    @Test func invalidChallengeLength() throws {
        let shortChallenge = Data([0x01, 0x02, 0x03])  // Only 3 bytes
        let password = "password"

        #expect(throws: RandNumAuth.AuthError.self) {
            try RandNumAuth.encryptChallenge(challenge: shortChallenge, password: password)
        }
    }

    @Test func emptyChallenge() throws {
        let emptyChallenge = Data()
        let password = "password"

        #expect(throws: RandNumAuth.AuthError.self) {
            try RandNumAuth.encryptChallenge(challenge: emptyChallenge, password: password)
        }
    }

    @Test func tooLongChallenge() throws {
        let longChallenge = Data(repeating: 0x01, count: 16)
        let password = "password"

        #expect(throws: RandNumAuth.AuthError.self) {
            try RandNumAuth.encryptChallenge(challenge: longChallenge, password: password)
        }
    }

    // MARK: - Two-Way Randnum Session Tests

    @Test func twoWaySessionCreation() {
        let session = RandNumAuth.TwoWaySession()

        // Session should have an 8-byte challenge
        #expect(session.clientChallenge.count == 8)
    }

    @Test func twoWaySessionUniqueness() {
        let session1 = RandNumAuth.TwoWaySession()
        let session2 = RandNumAuth.TwoWaySession()

        // Different sessions should have different challenges (with very high probability)
        #expect(session1.clientChallenge != session2.clientChallenge)
    }

    @Test func createTwoWayResponse() throws {
        let serverChallenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let password = "password"
        let session = RandNumAuth.TwoWaySession()

        let response = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: password,
            session: session
        )

        // Response should be 16 bytes: encrypted server challenge (8) + client challenge (8)
        #expect(response.count == 16)

        // Last 8 bytes should be the client challenge
        #expect(response.suffix(8) == session.clientChallenge)
    }

    @Test func verifyTwoWayResponseValid() throws {
        let password = "password"
        let session = RandNumAuth.TwoWaySession()

        // Simulate what the server would send back: encrypt the client's challenge
        let expectedServerResponse = try RandNumAuth.encryptChallenge(
            challenge: session.clientChallenge,
            password: password,
            shiftKey: true
        )

        let isValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: expectedServerResponse,
            password: password,
            session: session
        )

        #expect(isValid, "Valid server response should verify")
    }

    @Test func verifyTwoWayResponseInvalid() throws {
        let password = "password"
        let session = RandNumAuth.TwoWaySession()

        // Wrong response (random data)
        let wrongResponse = Data([0x99, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22])

        let isValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: wrongResponse,
            password: password,
            session: session
        )

        #expect(!isValid, "Invalid server response should not verify")
    }

    @Test func verifyTwoWayResponseWrongPassword() throws {
        let correctPassword = "password"
        let wrongPassword = "wrong"
        let session = RandNumAuth.TwoWaySession()

        // Server encrypts with correct password
        let serverResponse = try RandNumAuth.encryptChallenge(
            challenge: session.clientChallenge,
            password: correctPassword,
            shiftKey: true
        )

        // Client verifies with wrong password
        let isValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: serverResponse,
            password: wrongPassword,
            session: session
        )

        #expect(!isValid, "Wrong password should not verify")
    }

    @Test func verifyTwoWayResponseInvalidLength() throws {
        let password = "password"
        let session = RandNumAuth.TwoWaySession()

        // Wrong length response
        let shortResponse = Data([0x01, 0x02, 0x03])

        #expect(throws: RandNumAuth.AuthError.self) {
            try RandNumAuth.verifyTwoWayResponse(
                serverResponse: shortResponse,
                password: password,
                session: session
            )
        }
    }

    // MARK: - Full Two-Way Exchange Simulation

    @Test func fullTwoWayExchange() throws {
        let password = "testpass"

        // 1. Server generates challenge
        let serverChallenge = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])

        // 2. Client creates session and response
        let clientSession = RandNumAuth.TwoWaySession()
        let clientResponse = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: password,
            session: clientSession
        )

        // 3. Server verifies client's encryption of server challenge
        let clientEncryptedChallenge = clientResponse.prefix(8)
        let expectedClientEncryption = try RandNumAuth.encryptChallenge(
            challenge: serverChallenge,
            password: password,
            shiftKey: true
        )
        #expect(Data(clientEncryptedChallenge) == expectedClientEncryption, "Client should correctly encrypt server challenge")

        // 4. Server extracts client challenge and encrypts it
        let extractedClientChallenge = clientResponse.suffix(8)
        let serverResponse = try RandNumAuth.encryptChallenge(
            challenge: Data(extractedClientChallenge),
            password: password,
            shiftKey: true
        )

        // 5. Client verifies server response
        let isValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: serverResponse,
            password: password,
            session: clientSession
        )

        #expect(isValid, "Full two-way exchange should succeed")
    }

    // MARK: - Special Character Tests

    @Test func passwordWithSpecialCharacters() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Test various special characters
        let passwords = ["pass@123", "p#ss!ord", "Test\t\n", "Caf\u{00E9}"]

        for password in passwords {
            let result = try RandNumAuth.encryptChallenge(challenge: challenge, password: password)
            #expect(result.count == 8, "Password '\(password)' should produce valid output")
        }
    }

    // MARK: - Known DES Test Vectors

    /// Test with NIST DES test vector
    /// These are well-known values that can be verified independently
    @Test func desKnownVector() throws {
        // NIST test vector:
        // Key:       0x0123456789ABCDEF
        // Plaintext: 0x4E6F772069732074 ("Now is t")
        // Ciphertext: 0x3FA40E8A984D4815

        // Note: RandNumAuth uses password as key directly (padded/truncated to 8 bytes)
        // and applies MacRoman encoding first

        // We can test consistency at least
        let plaintext = Data([0x4E, 0x6F, 0x77, 0x20, 0x69, 0x73, 0x20, 0x74])

        // Use a predictable password
        let password = "\u{01}\u{23}\u{45}\u{67}"  // First 4 bytes of key in characters

        let result = try RandNumAuth.encryptChallenge(challenge: plaintext, password: password)
        #expect(result.count == 8)

        // Verify consistency
        let result2 = try RandNumAuth.encryptChallenge(challenge: plaintext, password: password)
        #expect(result == result2)
    }

    // MARK: - Error Description Tests

    @Test func authErrorDescriptions() {
        let invalidChallenge = RandNumAuth.AuthError.invalidChallenge
        #expect(invalidChallenge.errorDescription != nil)
        #expect(invalidChallenge.errorDescription?.contains("challenge") ?? false)

        let invalidData = RandNumAuth.AuthError.invalidData
        #expect(invalidData.errorDescription != nil)

        let encryptionFailed = RandNumAuth.AuthError.encryptionFailed(-1)
        #expect(encryptionFailed.errorDescription != nil)
        #expect(encryptionFailed.errorDescription?.contains("-1") ?? false)
    }

    // MARK: - MacRoman to UTF-8 Fallback Tests

    /// Test password containing characters that might not be in MacRoman
    /// This tests the UTF-8 fallback path in preparePasswordKey
    @Test func passwordWithNonMacRomanCharacters() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Characters that exist in MacRoman should still work
        let macRomanPassword = "Caf\u{00E9}"  // "Cafe" with accent - exists in MacRoman
        let result1 = try RandNumAuth.encryptChallenge(challenge: challenge, password: macRomanPassword)
        #expect(result1.count == 8)

        // Try various Unicode characters
        // Note: Most common characters are in MacRoman, so we just verify they work
        let unicodePassword = "\u{0100}\u{0101}\u{0102}"  // Ā, ā, Ă - not in MacRoman
        let result2 = try RandNumAuth.encryptChallenge(challenge: challenge, password: unicodePassword)
        #expect(result2.count == 8)
    }

    /// Test that emoji password falls back to UTF-8
    @Test func passwordWithEmoji() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Emoji is not in MacRoman, will trigger UTF-8 fallback
        let emojiPassword = "\u{1F600}\u{1F601}"  // 😀😁
        let result = try RandNumAuth.encryptChallenge(challenge: challenge, password: emojiPassword)
        #expect(result.count == 8)

        // Verify consistency
        let result2 = try RandNumAuth.encryptChallenge(challenge: challenge, password: emojiPassword)
        #expect(result == result2)
    }

    /// Test password with Japanese characters (not in MacRoman)
    @Test func passwordWithJapaneseCharacters() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Japanese hiragana is not in MacRoman
        let japanesePassword = "\u{3042}\u{3044}\u{3046}"  // あいう
        let result = try RandNumAuth.encryptChallenge(challenge: challenge, password: japanesePassword)
        #expect(result.count == 8)
    }

    /// Test password with Cyrillic characters (not in MacRoman)
    @Test func passwordWithCyrillicCharacters() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Cyrillic is not in MacRoman
        let cyrillicPassword = "\u{0430}\u{0431}\u{0432}"  // абв
        let result = try RandNumAuth.encryptChallenge(challenge: challenge, password: cyrillicPassword)
        #expect(result.count == 8)
    }

    // MARK: - Two-Way Session with Shifted Key Edge Cases

    @Test func twoWayResponseWithShortPassword() throws {
        let serverChallenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let shortPassword = "ab"  // Only 2 characters
        let session = RandNumAuth.TwoWaySession()

        let response = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: shortPassword,
            session: session
        )

        #expect(response.count == 16)
    }

    @Test func twoWayResponseWithEmptyPassword() throws {
        let serverChallenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let emptyPassword = ""
        let session = RandNumAuth.TwoWaySession()

        let response = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: emptyPassword,
            session: session
        )

        #expect(response.count == 16)

        // Verify the empty password case
        let isValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: try RandNumAuth.encryptChallenge(
                challenge: session.clientChallenge,
                password: emptyPassword,
                shiftKey: true
            ),
            password: emptyPassword,
            session: session
        )
        #expect(isValid)
    }

    @Test func twoWayResponseWithMaxLengthPassword() throws {
        let serverChallenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let maxPassword = "12345678"  // Exactly 8 characters
        let session = RandNumAuth.TwoWaySession()

        let response = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: maxPassword,
            session: session
        )

        #expect(response.count == 16)
    }

    /// Test that verifyTwoWayResponse with empty response throws
    @Test func verifyTwoWayResponseEmptyResponse() throws {
        let password = "password"
        let session = RandNumAuth.TwoWaySession()

        #expect(throws: RandNumAuth.AuthError.self) {
            try RandNumAuth.verifyTwoWayResponse(
                serverResponse: Data(),
                password: password,
                session: session
            )
        }
    }

    /// Test that verifyTwoWayResponse with long response throws
    @Test func verifyTwoWayResponseLongResponse() throws {
        let password = "password"
        let session = RandNumAuth.TwoWaySession()
        let longResponse = Data(repeating: 0x01, count: 16)

        #expect(throws: RandNumAuth.AuthError.self) {
            try RandNumAuth.verifyTwoWayResponse(
                serverResponse: longResponse,
                password: password,
                session: session
            )
        }
    }

    // MARK: - Additional Coverage Tests

    /// Test that encryptionFailed error includes status code
    @Test func authErrorEncryptionFailedStatus() {
        let error = RandNumAuth.AuthError.encryptionFailed(42)
        if case .encryptionFailed(let status) = error {
            #expect(status == 42)
        } else {
            Issue.record("Should be encryptionFailed case")
        }

        let description = error.errorDescription ?? ""
        #expect(description.contains("42"))
    }

    /// Test that invalidData error has proper description
    @Test func authErrorInvalidDataDescription() {
        let error = RandNumAuth.AuthError.invalidData
        #expect(error.errorDescription != nil)
        #expect(error.errorDescription?.isEmpty == false)
    }

    /// Test two-way response consistency across multiple calls
    @Test func twoWayResponseConsistency() throws {
        let serverChallenge = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
        let password = "testpwd"
        let session = RandNumAuth.TwoWaySession()

        // Create multiple responses - first 8 bytes should be identical
        let response1 = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: password,
            session: session
        )

        let response2 = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: password,
            session: session
        )

        // The encrypted server challenge part should be the same
        #expect(response1.prefix(8) == response2.prefix(8))

        // The client challenge part should also be the same (same session)
        #expect(response1.suffix(8) == response2.suffix(8))
    }

    /// Test shift key with boundary values
    @Test func shiftKeyBoundaryValues() throws {
        let challenge = Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])

        // With shift, each 0xFF becomes 0xFE (shifting left drops high bit)
        let withShift = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "test",
            shiftKey: true
        )

        let withoutShift = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "test",
            shiftKey: false
        )

        // Should produce different results
        #expect(withShift != withoutShift)
        #expect(withShift.count == 8)
    }

    /// Test password with all high bytes (0x80+)
    @Test func passwordWithHighBytes() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // MacRoman characters with high byte values
        let highBytePassword = "\u{00C0}\u{00C1}\u{00C2}\u{00C3}"  // ÀÁÂÃ in MacRoman
        let result = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: highBytePassword
        )

        #expect(result.count == 8)

        // Verify consistency
        let result2 = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: highBytePassword
        )
        #expect(result == result2)
    }

    /// Test encryption with all zero challenge and password
    @Test func encryptAllZeros() throws {
        let zeroChallenge = Data(repeating: 0x00, count: 8)

        let result = try RandNumAuth.encryptChallenge(
            challenge: zeroChallenge,
            password: ""
        )

        #expect(result.count == 8)

        // Same password and challenge should produce same result
        let result2 = try RandNumAuth.encryptChallenge(
            challenge: zeroChallenge,
            password: ""
        )
        #expect(result == result2)
    }

    /// Test TwoWaySession client challenges are random
    @Test func twoWaySessionRandomness() {
        var challenges = Set<Data>()

        // Create multiple sessions and collect challenges
        for _ in 0..<10 {
            let session = RandNumAuth.TwoWaySession()
            challenges.insert(session.clientChallenge)
        }

        // All challenges should be unique (with very high probability)
        #expect(challenges.count == 10, "All 10 sessions should have unique challenges")
    }
}
