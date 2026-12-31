// RandNumAuthTests.swift
// AfterTalk Tests
//
// Comprehensive tests for Randnum Exchange authentication

import Testing
import Foundation
@testable import AFPProtocol
import Utilities

@Suite("RandNum Auth Tests")
struct RandNumAuthTests {

    // MARK: - Challenge Validation Tests

    @Test("Encrypt challenge rejects short challenge")
    func encryptChallengeRejectsShortChallenge() {
        let shortChallenge = Data(repeating: 0x12, count: 7)

        #expect(throws: RandNumAuth.AuthError.self) {
            _ = try RandNumAuth.encryptChallenge(
                challenge: shortChallenge,
                password: "password"
            )
        }
    }

    @Test("Encrypt challenge rejects long challenge")
    func encryptChallengeRejectsLongChallenge() {
        let longChallenge = Data(repeating: 0x12, count: 9)

        #expect(throws: RandNumAuth.AuthError.self) {
            _ = try RandNumAuth.encryptChallenge(
                challenge: longChallenge,
                password: "password"
            )
        }
    }

    @Test("Encrypt challenge rejects empty challenge")
    func encryptChallengeRejectsEmptyChallenge() {
        let emptyChallenge = Data()

        #expect(throws: RandNumAuth.AuthError.self) {
            _ = try RandNumAuth.encryptChallenge(
                challenge: emptyChallenge,
                password: "password"
            )
        }
    }

    @Test("Invalid challenge error description is correct")
    func invalidChallengeErrorDescription() {
        let error = RandNumAuth.AuthError.invalidChallenge
        #expect(error.errorDescription?.contains("8 bytes") == true)
    }

    // MARK: - Regular Randnum Exchange Tests (no key shift)

    @Test("Encrypt challenge produces 8-byte output")
    func encryptChallengeOutputSize() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        let result = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "password"
        )

        #expect(result.count == 8)
    }

    @Test("Same challenge and password produces consistent output")
    func encryptChallengeConsistentOutput() throws {
        let challenge = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22])

        let result1 = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "testpass"
        )
        let result2 = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "testpass"
        )

        #expect(result1 == result2)
    }

    @Test("Different passwords produce different outputs")
    func differentPasswordsDifferentOutputs() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        // Use passwords that differ within first 8 characters (DES key truncation)
        let result1 = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "testpass"
        )
        let result2 = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "diffpass"
        )

        #expect(result1 != result2)
    }

    @Test("Different challenges produce different outputs")
    func differentChallengesDifferentOutputs() throws {
        let challenge1 = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let challenge2 = Data([0xF0, 0xDE, 0xBC, 0x9A, 0x78, 0x56, 0x34, 0x12])

        let result1 = try RandNumAuth.encryptChallenge(
            challenge: challenge1,
            password: "password"
        )
        let result2 = try RandNumAuth.encryptChallenge(
            challenge: challenge2,
            password: "password"
        )

        #expect(result1 != result2)
    }

    // MARK: - 2-Way Randnum Exchange Tests (with key shift)

    @Test("Shifted key produces different output than unshifted")
    func shiftedKeyDifferentOutput() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        let unshifted = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "password",
            shiftKey: false
        )
        let shifted = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "password",
            shiftKey: true
        )

        #expect(unshifted != shifted)
    }

    @Test("Known test vector for 2-Way Randnum with password shift")
    func knownTestVector2WayRandnum() throws {
        // This test verifies the LSL instruction emulation (68000 left shift)
        // "password" bytes: [0x70, 0x61, 0x73, 0x73, 0x77, 0x6f, 0x72, 0x64]
        // After shift: [0xe0, 0xc2, 0xe6, 0xe6, 0xee, 0xde, 0xe4, 0xc8]

        // Use a known challenge and verify encryption produces expected result
        let challenge = Data(repeating: 0x00, count: 8)

        // First verify key preparation matches expected
        let expectedShiftedKey = Data([0xe0, 0xc2, 0xe6, 0xe6, 0xee, 0xde, 0xe4, 0xc8])
        let actualKey = PasswordKeyPreparer.prepareKey("password", shiftLeft: true)
        #expect(actualKey == expectedShiftedKey)

        // Now verify encryption works with shifted key
        let result = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "password",
            shiftKey: true
        )

        #expect(result.count == 8)

        // Verify it matches direct DES encryption with the shifted key
        let directResult = try DESEncryptor.encrypt(challenge, key: expectedShiftedKey)
        #expect(result == directResult)
    }

    // MARK: - Edge Cases: Empty Password

    @Test("Empty password produces valid encryption")
    func emptyPasswordEncrypts() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        let result = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: ""
        )

        #expect(result.count == 8)
    }

    @Test("Empty password uses null key")
    func emptyPasswordNullKey() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        let result = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: ""
        )

        // Verify it matches direct encryption with null key
        let nullKey = Data(repeating: 0, count: 8)
        let expected = try DESEncryptor.encrypt(challenge, key: nullKey)

        #expect(result == expected)
    }

    @Test("Empty password with shift is still null key")
    func emptyPasswordShiftedStillNullKey() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        // Shifting null bytes still produces null bytes
        let unshifted = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "",
            shiftKey: false
        )
        let shifted = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "",
            shiftKey: true
        )

        #expect(unshifted == shifted)
    }

    // MARK: - Edge Cases: Max Length Password

    @Test("8-character password uses all characters")
    func maxLengthPasswordUsesAll() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        // "12345678" = 8 characters exactly
        let result = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "12345678"
        )

        // Verify by comparing with direct encryption using the expected key
        let expectedKey = Data([0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38])
        let expected = try DESEncryptor.encrypt(challenge, key: expectedKey)

        #expect(result == expected)
    }

    // MARK: - Edge Cases: Long Password (Truncation)

    @Test("Long password is truncated to 8 characters")
    func longPasswordTruncated() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        let resultShort = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "12345678"
        )
        let resultLong = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "12345678extracharacters"
        )

        // Both should produce same result since extra chars are truncated
        #expect(resultShort == resultLong)
    }

    // MARK: - Edge Cases: Special Characters

    @Test("Password with special ASCII characters")
    func passwordWithSpecialAscii() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        // Test with various special characters
        let result = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "!@#$%^&*"
        )

        #expect(result.count == 8)

        // Verify by comparing with expected key
        let expectedKey = Data([0x21, 0x40, 0x23, 0x24, 0x25, 0x5E, 0x26, 0x2A])
        let expected = try DESEncryptor.encrypt(challenge, key: expectedKey)

        #expect(result == expected)
    }

    @Test("Password with spaces")
    func passwordWithSpaces() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        let result = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "a b c d "
        )

        #expect(result.count == 8)

        // Spaces are 0x20 in ASCII
        let expectedKey = Data([0x61, 0x20, 0x62, 0x20, 0x63, 0x20, 0x64, 0x20])
        let expected = try DESEncryptor.encrypt(challenge, key: expectedKey)

        #expect(result == expected)
    }

    @Test("Password with null bytes treated as padding")
    func passwordNullHandling() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        // Short password gets null-padded
        let resultShort = try RandNumAuth.encryptChallenge(
            challenge: challenge,
            password: "abc"
        )

        // Key should be: [0x61, 0x62, 0x63, 0x00, 0x00, 0x00, 0x00, 0x00]
        let expectedKey = Data([0x61, 0x62, 0x63, 0x00, 0x00, 0x00, 0x00, 0x00])
        let expected = try DESEncryptor.encrypt(challenge, key: expectedKey)

        #expect(resultShort == expected)
    }
}

// MARK: - TwoWaySession Tests

@Suite("TwoWaySession Tests")
struct TwoWaySessionTests {

    @Test("Session creates 8-byte client challenge")
    func sessionCreates8ByteChallenge() {
        let session = RandNumAuth.TwoWaySession()
        #expect(session.clientChallenge.count == 8)
    }

    @Test("Each session creates unique challenge")
    func sessionsCreateUniqueChallenges() {
        let session1 = RandNumAuth.TwoWaySession()
        let session2 = RandNumAuth.TwoWaySession()

        // Extremely unlikely to be equal for random 8-byte values
        #expect(session1.clientChallenge != session2.clientChallenge)
    }

    @Test("Challenge is not all zeros")
    func challengeNotAllZeros() {
        // Create multiple sessions to ensure at least one has non-zero bytes
        var foundNonZero = false
        for _ in 0..<10 {
            let session = RandNumAuth.TwoWaySession()
            if session.clientChallenge != Data(repeating: 0, count: 8) {
                foundNonZero = true
                break
            }
        }
        #expect(foundNonZero)
    }
}

// MARK: - createTwoWayResponse Tests

@Suite("Create Two-Way Response Tests")
struct CreateTwoWayResponseTests {

    @Test("Response is 16 bytes (encrypted challenge + client challenge)")
    func responseIs16Bytes() throws {
        let serverChallenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let session = RandNumAuth.TwoWaySession()

        let response = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: "password",
            session: session
        )

        #expect(response.count == 16)
    }

    @Test("Response contains encrypted server challenge in first 8 bytes")
    func responseContainsEncryptedChallenge() throws {
        let serverChallenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let session = RandNumAuth.TwoWaySession()

        let response = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: "password",
            session: session
        )

        // First 8 bytes should be encrypted server challenge (with shifted key)
        let encryptedPart = response.prefix(8)
        let expected = try RandNumAuth.encryptChallenge(
            challenge: serverChallenge,
            password: "password",
            shiftKey: true
        )

        #expect(Data(encryptedPart) == expected)
    }

    @Test("Response contains client challenge in last 8 bytes")
    func responseContainsClientChallenge() throws {
        let serverChallenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let session = RandNumAuth.TwoWaySession()

        let response = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: "password",
            session: session
        )

        // Last 8 bytes should be the client challenge
        let challengePart = response.suffix(8)
        #expect(Data(challengePart) == session.clientChallenge)
    }

    @Test("Response uses shifted key (2-Way Randnum)")
    func responseUsesShiftedKey() throws {
        let serverChallenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let session = RandNumAuth.TwoWaySession()

        let response = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: "password",
            session: session
        )

        let encryptedPart = Data(response.prefix(8))

        // Verify it uses shifted key by comparing with unshifted encryption
        let unshiftedResult = try RandNumAuth.encryptChallenge(
            challenge: serverChallenge,
            password: "password",
            shiftKey: false
        )

        #expect(encryptedPart != unshiftedResult)
    }

    @Test("Invalid server challenge throws error")
    func invalidServerChallengeThrows() {
        let shortChallenge = Data(repeating: 0x12, count: 5)
        let session = RandNumAuth.TwoWaySession()

        #expect(throws: RandNumAuth.AuthError.self) {
            _ = try RandNumAuth.createTwoWayResponse(
                serverChallenge: shortChallenge,
                password: "password",
                session: session
            )
        }
    }
}

// MARK: - verifyTwoWayResponse Tests

@Suite("Verify Two-Way Response Tests")
struct VerifyTwoWayResponseTests {

    @Test("Valid server response passes verification")
    func validResponsePasses() throws {
        let session = RandNumAuth.TwoWaySession()
        let password = "password"

        // Server encrypts our challenge with the same shifted key
        let serverResponse = try RandNumAuth.encryptChallenge(
            challenge: session.clientChallenge,
            password: password,
            shiftKey: true
        )

        let isValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: serverResponse,
            password: password,
            session: session
        )

        #expect(isValid)
    }

    @Test("Wrong server response fails verification")
    func wrongResponseFails() throws {
        let session = RandNumAuth.TwoWaySession()
        let password = "password"

        // Server sends wrong response
        let wrongResponse = Data(repeating: 0xAA, count: 8)

        let isValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: wrongResponse,
            password: password,
            session: session
        )

        #expect(!isValid)
    }

    @Test("Response encrypted with wrong password fails")
    func wrongPasswordFails() throws {
        let session = RandNumAuth.TwoWaySession()

        // Server encrypts with different password
        let serverResponse = try RandNumAuth.encryptChallenge(
            challenge: session.clientChallenge,
            password: "wrongpass",
            shiftKey: true
        )

        let isValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: serverResponse,
            password: "password",
            session: session
        )

        #expect(!isValid)
    }

    @Test("Response encrypted without shift fails")
    func unshiftedResponseFails() throws {
        let session = RandNumAuth.TwoWaySession()
        let password = "password"

        // Server encrypts without shift (wrong for 2-way)
        let serverResponse = try RandNumAuth.encryptChallenge(
            challenge: session.clientChallenge,
            password: password,
            shiftKey: false
        )

        // Verification expects shifted key
        let isValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: serverResponse,
            password: password,
            session: session
        )

        #expect(!isValid)
    }

    @Test("Invalid response size throws error")
    func invalidResponseSizeThrows() {
        let session = RandNumAuth.TwoWaySession()
        let shortResponse = Data(repeating: 0x12, count: 5)

        #expect(throws: RandNumAuth.AuthError.self) {
            _ = try RandNumAuth.verifyTwoWayResponse(
                serverResponse: shortResponse,
                password: "password",
                session: session
            )
        }
    }

    @Test("Empty response throws error")
    func emptyResponseThrows() {
        let session = RandNumAuth.TwoWaySession()
        let emptyResponse = Data()

        #expect(throws: RandNumAuth.AuthError.self) {
            _ = try RandNumAuth.verifyTwoWayResponse(
                serverResponse: emptyResponse,
                password: "password",
                session: session
            )
        }
    }
}

// MARK: - Full Authentication Flow Tests

@Suite("Full Authentication Flow Tests")
struct FullAuthenticationFlowTests {

    @Test("Regular Randnum: client response matches server expectation")
    func regularRandnumFlow() throws {
        // Simulate the regular Randnum Exchange flow
        let serverChallenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let password = "secret"

        // Client encrypts challenge
        let clientResponse = try RandNumAuth.encryptChallenge(
            challenge: serverChallenge,
            password: password,
            shiftKey: false
        )

        // Server verifies by encrypting the same challenge
        let serverExpected = try RandNumAuth.encryptChallenge(
            challenge: serverChallenge,
            password: password,
            shiftKey: false
        )

        #expect(clientResponse == serverExpected)
    }

    @Test("2-Way Randnum: full mutual authentication flow")
    func twoWayRandnumFullFlow() throws {
        // Step 1: Client creates session
        let session = RandNumAuth.TwoWaySession()
        let password = "secret"

        // Step 2: Server sends challenge
        let serverChallenge = Data([0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89])

        // Step 3: Client creates response (encrypted server challenge + client challenge)
        let clientResponse = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: password,
            session: session
        )

        #expect(clientResponse.count == 16)

        // Step 4: Server would verify client's encryption and send back encrypted client challenge
        // Simulate server encrypting client challenge
        let clientChallengeFromResponse = Data(clientResponse.suffix(8))
        #expect(clientChallengeFromResponse == session.clientChallenge)

        let serverResponse = try RandNumAuth.encryptChallenge(
            challenge: clientChallengeFromResponse,
            password: password,
            shiftKey: true
        )

        // Step 5: Client verifies server's response
        let isServerValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: serverResponse,
            password: password,
            session: session
        )

        #expect(isServerValid)
    }

    @Test("2-Way Randnum: mutual auth fails with mismatched passwords")
    func twoWayMismatchedPasswordsFails() throws {
        let session = RandNumAuth.TwoWaySession()
        let clientPassword = "client_secret"
        let serverPassword = "server_secret"

        let serverChallenge = Data([0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89])

        // Client uses their password
        let clientResponse = try RandNumAuth.createTwoWayResponse(
            serverChallenge: serverChallenge,
            password: clientPassword,
            session: session
        )

        // Server uses different password to "verify"
        let clientChallengeFromResponse = Data(clientResponse.suffix(8))
        let serverResponse = try RandNumAuth.encryptChallenge(
            challenge: clientChallengeFromResponse,
            password: serverPassword,
            shiftKey: true
        )

        // Client's verification should fail
        let isServerValid = try RandNumAuth.verifyTwoWayResponse(
            serverResponse: serverResponse,
            password: clientPassword,
            session: session
        )

        #expect(!isServerValid)
    }
}

// MARK: - Error Description Tests

@Suite("Auth Error Tests")
struct AuthErrorTests {

    @Test("All error cases have descriptions")
    func allErrorsHaveDescriptions() {
        let errors: [RandNumAuth.AuthError] = [
            .invalidChallenge,
            .invalidData,
            .encryptionFailed(-1)
        ]

        for error in errors {
            #expect(error.errorDescription != nil)
            #expect(!error.errorDescription!.isEmpty)
        }
    }

    @Test("Invalid challenge error description")
    func invalidChallengeDescription() {
        let error = RandNumAuth.AuthError.invalidChallenge
        #expect(error.errorDescription?.contains("8 bytes") == true)
    }

    @Test("Invalid data error description")
    func invalidDataDescription() {
        let error = RandNumAuth.AuthError.invalidData
        #expect(error.errorDescription?.contains("Invalid data") == true)
    }

    @Test("Encryption failed error includes status")
    func encryptionFailedDescription() {
        let error = RandNumAuth.AuthError.encryptionFailed(-12345)
        #expect(error.errorDescription?.contains("-12345") == true)
    }
}

// MARK: - Known Test Vectors

@Suite("Known Test Vectors")
struct KnownTestVectorTests {

    @Test("DES encryption with known key and data")
    func desKnownVector() throws {
        // Standard DES test vector
        // Key: 0x0123456789ABCDEF
        // Plaintext: 0x4E6F772069732074 ("Now is t")
        // Expected ciphertext: 0x3FA40E8A984D4815

        let key = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])
        let plaintext = Data([0x4E, 0x6F, 0x77, 0x20, 0x69, 0x73, 0x20, 0x74])
        let expectedCiphertext = Data([0x3F, 0xA4, 0x0E, 0x8A, 0x98, 0x4D, 0x48, 0x15])

        // Use RandNumAuth indirectly through a password that produces this key
        // Since we can't directly set the key in RandNumAuth, we verify via DESEncryptor
        let result = try DESEncryptor.encrypt(plaintext, key: key)

        #expect(result == expectedCiphertext)
    }

    @Test("Password key shift transformation - password string")
    func passwordShiftTransformation() {
        // "password" = [0x70, 0x61, 0x73, 0x73, 0x77, 0x6f, 0x72, 0x64]
        // After LSL: [0xe0, 0xc2, 0xe6, 0xe6, 0xee, 0xde, 0xe4, 0xc8]

        let unshiftedKey = PasswordKeyPreparer.prepareKey("password", shiftLeft: false)
        let shiftedKey = PasswordKeyPreparer.prepareKey("password", shiftLeft: true)

        // Verify unshifted bytes
        #expect(Array(unshiftedKey) == [0x70, 0x61, 0x73, 0x73, 0x77, 0x6f, 0x72, 0x64])

        // Verify shifted bytes (LSL instruction simulation)
        #expect(Array(shiftedKey) == [0xe0, 0xc2, 0xe6, 0xe6, 0xee, 0xde, 0xe4, 0xc8])
    }

    @Test("Bit shift verification for each byte")
    func bitShiftVerification() {
        // Verify the shift operation byte by byte
        let testCases: [(input: UInt8, expected: UInt8)] = [
            (0x70, 0xe0),  // 'p' -> shifted
            (0x61, 0xc2),  // 'a' -> shifted
            (0x73, 0xe6),  // 's' -> shifted
            (0x77, 0xee),  // 'w' -> shifted
            (0x6f, 0xde),  // 'o' -> shifted
            (0x72, 0xe4),  // 'r' -> shifted
            (0x64, 0xc8),  // 'd' -> shifted
            (0x00, 0x00),  // null stays null
            (0xFF, 0xFE),  // all ones loses high bit
            (0x80, 0x00),  // high bit only -> zero
            (0x40, 0x80),  // second bit -> high bit
        ]

        for (input, expected) in testCases {
            let shifted = input << 1
            #expect(shifted == expected, "0x\(String(input, radix: 16)) << 1 should be 0x\(String(expected, radix: 16))")
        }
    }
}
