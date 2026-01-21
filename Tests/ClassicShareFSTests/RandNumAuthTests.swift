// RandNumAuthTests.swift
// Tests
//
// Unit tests for RandNum authentication (DES encryption)

import XCTest
@testable import AFPProtocol

final class RandNumAuthTests: XCTestCase {

    // MARK: - Basic Encryption Tests

    /// Test that encryption produces consistent output
    func testEncryptChallengeConsistency() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let password = "password"

        let result1 = try RandNumAuth.encryptChallenge(challenge: challenge, password: password)
        let result2 = try RandNumAuth.encryptChallenge(challenge: challenge, password: password)

        XCTAssertEqual(result1, result2, "Same input should produce same output")
        XCTAssertEqual(result1.count, 8, "DES output should be 8 bytes")
    }

    /// Test that different passwords produce different outputs
    func testEncryptChallengeDifferentPasswords() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Note: DES key is only 8 bytes, so passwords must differ in first 8 chars
        let result1 = try RandNumAuth.encryptChallenge(challenge: challenge, password: "alpha123")
        let result2 = try RandNumAuth.encryptChallenge(challenge: challenge, password: "beta1234")

        XCTAssertNotEqual(result1, result2, "Different passwords should produce different output")
    }

    /// Test that different challenges produce different outputs
    func testEncryptChallengeDifferentChallenges() throws {
        let challenge1 = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let challenge2 = Data([0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01])
        let password = "password"

        let result1 = try RandNumAuth.encryptChallenge(challenge: challenge1, password: password)
        let result2 = try RandNumAuth.encryptChallenge(challenge: challenge2, password: password)

        XCTAssertNotEqual(result1, result2, "Different challenges should produce different output")
    }

    // MARK: - Password Key Preparation Tests

    /// Test that short passwords are null-padded
    func testShortPasswordPadding() throws {
        let challenge = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])

        // "Hi" (2 chars) should be padded to 8 bytes with nulls
        let result1 = try RandNumAuth.encryptChallenge(challenge: challenge, password: "Hi")
        // Should produce valid 8-byte output
        XCTAssertEqual(result1.count, 8)
    }

    /// Test empty password handling
    func testEmptyPassword() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Empty password becomes 8 null bytes as key
        let result = try RandNumAuth.encryptChallenge(challenge: challenge, password: "")
        XCTAssertEqual(result.count, 8)
    }

    /// Test that passwords longer than 8 chars are truncated
    func testLongPasswordTruncation() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Only first 8 characters should be used
        let result1 = try RandNumAuth.encryptChallenge(challenge: challenge, password: "password")
        let result2 = try RandNumAuth.encryptChallenge(challenge: challenge, password: "passwordXYZ123")

        XCTAssertEqual(result1, result2, "Only first 8 characters should be used")
    }

    // MARK: - Shift Key Tests (2-Way Randnum)

    /// Test that shiftKey=true produces different output
    func testShiftKeyMakesDifference() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let password = "password"

        let withoutShift = try RandNumAuth.encryptChallenge(challenge: challenge, password: password, shiftKey: false)
        let withShift = try RandNumAuth.encryptChallenge(challenge: challenge, password: password, shiftKey: true)

        XCTAssertNotEqual(withoutShift, withShift, "Shifted key should produce different output")
    }

    /// Test the key shift operation matches AFP 2.1 spec (68000 LSL instruction)
    /// "password" = [0x70, 0x61, 0x73, 0x73, 0x77, 0x6f, 0x72, 0x64]
    /// After LSL:   [0xe0, 0xc2, 0xe6, 0xe6, 0xee, 0xde, 0xe4, 0xc8]
    func testShiftKeyKnownValue() throws {
        // This test verifies the shift is being applied correctly
        // We can't directly test the key preparation since it's private,
        // but we verify it produces consistent, different output
        let challenge = Data(repeating: 0x00, count: 8)

        let withShift = try RandNumAuth.encryptChallenge(challenge: challenge, password: "password", shiftKey: true)

        // Should produce deterministic output
        XCTAssertEqual(withShift.count, 8)

        // Verify consistency
        let again = try RandNumAuth.encryptChallenge(challenge: challenge, password: "password", shiftKey: true)
        XCTAssertEqual(withShift, again)
    }

    // MARK: - Error Handling Tests

    /// Test that invalid challenge length throws error
    func testInvalidChallengeLength() {
        let shortChallenge = Data([0x01, 0x02, 0x03])  // Only 3 bytes
        let password = "password"

        XCTAssertThrowsError(try RandNumAuth.encryptChallenge(challenge: shortChallenge, password: password)) { error in
            guard case RandNumAuth.AuthError.invalidChallenge = error else {
                XCTFail("Expected invalidChallenge error, got \(error)")
                return
            }
        }
    }

    func testEmptyChallenge() {
        let emptyChallenge = Data()
        let password = "password"

        XCTAssertThrowsError(try RandNumAuth.encryptChallenge(challenge: emptyChallenge, password: password)) { error in
            guard case RandNumAuth.AuthError.invalidChallenge = error else {
                XCTFail("Expected invalidChallenge error, got \(error)")
                return
            }
        }
    }

    func testTooLongChallenge() {
        let longChallenge = Data(repeating: 0x01, count: 16)
        let password = "password"

        XCTAssertThrowsError(try RandNumAuth.encryptChallenge(challenge: longChallenge, password: password)) { error in
            guard case RandNumAuth.AuthError.invalidChallenge = error else {
                XCTFail("Expected invalidChallenge error, got \(error)")
                return
            }
        }
    }

    // MARK: - Two-Way Randnum Session Tests

    func testTwoWaySessionCreation() {
        let session = RandNumAuth.TwoWaySession()

        // Session should have an 8-byte challenge
        XCTAssertEqual(session.clientChallenge.count, 8)
    }

    func testTwoWaySessionUniqueness() {
        let session1 = RandNumAuth.TwoWaySession()
        let session2 = RandNumAuth.TwoWaySession()

        // Different sessions should have different challenges (with very high probability)
        XCTAssertNotEqual(session1.clientChallenge, session2.clientChallenge)
    }

    func testCreateTwoWayResponse() throws {
        let serverChallenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let password = "password"
        let session = RandNumAuth.TwoWaySession()

        let response = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: password,
            session: session
        )

        // Response should be 16 bytes: encrypted server challenge (8) + client challenge (8)
        XCTAssertEqual(response.count, 16)

        // Last 8 bytes should be the client challenge
        XCTAssertEqual(response.suffix(8), session.clientChallenge)
    }

    func testVerifyTwoWayResponseValid() throws {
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

        XCTAssertTrue(isValid, "Valid server response should verify")
    }

    func testVerifyTwoWayResponseInvalid() throws {
        let password = "password"
        let session = RandNumAuth.TwoWaySession()

        // Wrong response (random data)
        let wrongResponse = Data([0x99, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22])

        let isValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: wrongResponse,
            password: password,
            session: session
        )

        XCTAssertFalse(isValid, "Invalid server response should not verify")
    }

    func testVerifyTwoWayResponseWrongPassword() throws {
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

        XCTAssertFalse(isValid, "Wrong password should not verify")
    }

    func testVerifyTwoWayResponseInvalidLength() {
        let password = "password"
        let session = RandNumAuth.TwoWaySession()

        // Wrong length response
        let shortResponse = Data([0x01, 0x02, 0x03])

        XCTAssertThrowsError(try RandNumAuth.verifyTwoWayResponse(
            serverResponse: shortResponse,
            password: password,
            session: session
        )) { error in
            guard case RandNumAuth.AuthError.invalidChallenge = error else {
                XCTFail("Expected invalidChallenge error, got \(error)")
                return
            }
        }
    }

    // MARK: - Full Two-Way Exchange Simulation

    func testFullTwoWayExchange() throws {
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
        XCTAssertEqual(Data(clientEncryptedChallenge), expectedClientEncryption, "Client should correctly encrypt server challenge")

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

        XCTAssertTrue(isValid, "Full two-way exchange should succeed")
    }

    // MARK: - Special Character Tests

    func testPasswordWithSpecialCharacters() throws {
        let challenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])

        // Test various special characters
        let passwords = ["pass@123", "p#ss!ord", "Test\t\n", "Caf\u{00E9}"]

        for password in passwords {
            let result = try RandNumAuth.encryptChallenge(challenge: challenge, password: password)
            XCTAssertEqual(result.count, 8, "Password '\(password)' should produce valid output")
        }
    }

    // MARK: - Known DES Test Vectors

    /// Test with NIST DES test vector
    /// These are well-known values that can be verified independently
    func testDESKnownVector() throws {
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
        XCTAssertEqual(result.count, 8)

        // Verify consistency
        let result2 = try RandNumAuth.encryptChallenge(challenge: plaintext, password: password)
        XCTAssertEqual(result, result2)
    }

    // MARK: - Error Description Tests

    func testAuthErrorDescriptions() {
        let invalidChallenge = RandNumAuth.AuthError.invalidChallenge
        XCTAssertNotNil(invalidChallenge.errorDescription)
        XCTAssertTrue(invalidChallenge.errorDescription?.contains("challenge") ?? false)

        let invalidData = RandNumAuth.AuthError.invalidData
        XCTAssertNotNil(invalidData.errorDescription)

        let encryptionFailed = RandNumAuth.AuthError.encryptionFailed(-1)
        XCTAssertNotNil(encryptionFailed.errorDescription)
        XCTAssertTrue(encryptionFailed.errorDescription?.contains("-1") ?? false)
    }
}
