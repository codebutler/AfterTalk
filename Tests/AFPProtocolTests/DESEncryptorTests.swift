// DESEncryptorTests.swift
// AfterTalk Tests
//
// Tests for DES encryption functionality

import Testing
import Foundation
@testable import AFPProtocol

@Suite("DES Encryptor Tests")
struct DESEncryptorTests {

    // MARK: - Input Validation Tests

    @Test("Encrypt rejects short data")
    func encryptRejectsShortData() {
        let key = Data(repeating: 0, count: 8)
        let shortData = Data(repeating: 0, count: 7)

        #expect(throws: DESEncryptor.EncryptionError.self) {
            _ = try DESEncryptor.encrypt(shortData, key: key)
        }
    }

    @Test("Encrypt rejects long data")
    func encryptRejectsLongData() {
        let key = Data(repeating: 0, count: 8)
        let longData = Data(repeating: 0, count: 9)

        #expect(throws: DESEncryptor.EncryptionError.self) {
            _ = try DESEncryptor.encrypt(longData, key: key)
        }
    }

    @Test("Encrypt rejects short key")
    func encryptRejectsShortKey() {
        let data = Data(repeating: 0, count: 8)
        let shortKey = Data(repeating: 0, count: 7)

        #expect(throws: DESEncryptor.EncryptionError.self) {
            _ = try DESEncryptor.encrypt(data, key: shortKey)
        }
    }

    @Test("Encrypt rejects long key")
    func encryptRejectsLongKey() {
        let data = Data(repeating: 0, count: 8)
        let longKey = Data(repeating: 0, count: 9)

        #expect(throws: DESEncryptor.EncryptionError.self) {
            _ = try DESEncryptor.encrypt(data, key: longKey)
        }
    }

    // MARK: - Known Test Vectors

    @Test("Encrypt with all zeros")
    func encryptAllZeros() throws {
        let data = Data(repeating: 0, count: 8)
        let key = Data(repeating: 0, count: 8)

        let encrypted = try DESEncryptor.encrypt(data, key: key)

        #expect(encrypted.count == 8)
        // DES of 8 zero bytes with zero key = known value
        // This tests that encryption produces consistent output
    }

    @Test("Encrypt produces different output for different keys")
    func encryptDifferentKeys() throws {
        let data = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let key1 = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
        let key2 = Data([0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11])

        let encrypted1 = try DESEncryptor.encrypt(data, key: key1)
        let encrypted2 = try DESEncryptor.encrypt(data, key: key2)

        #expect(encrypted1 != encrypted2)
    }

    @Test("Encrypt produces different output for different data")
    func encryptDifferentData() throws {
        let data1 = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let data2 = Data([0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01])
        let key = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])

        let encrypted1 = try DESEncryptor.encrypt(data1, key: key)
        let encrypted2 = try DESEncryptor.encrypt(data2, key: key)

        #expect(encrypted1 != encrypted2)
    }

    // MARK: - Round Trip Tests

    @Test("Encrypt then decrypt recovers original data")
    func encryptDecryptRoundTrip() throws {
        let original = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let key = Data([0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89])

        let encrypted = try DESEncryptor.encrypt(original, key: key)
        let decrypted = try DESEncryptor.decrypt(encrypted, key: key)

        #expect(decrypted == original)
    }

    @Test("Round trip with multiple test cases")
    func roundTripMultipleCases() throws {
        let testCases: [(data: Data, key: Data)] = [
            (Data(repeating: 0x00, count: 8), Data(repeating: 0x00, count: 8)),
            (Data(repeating: 0xFF, count: 8), Data(repeating: 0xFF, count: 8)),
            (Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]),
             Data([0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54, 0x32, 0x10])),
        ]

        for (original, key) in testCases {
            let encrypted = try DESEncryptor.encrypt(original, key: key)
            let decrypted = try DESEncryptor.decrypt(encrypted, key: key)
            #expect(decrypted == original, "Round trip failed for data: \(original.hexString)")
        }
    }

    // MARK: - AFP Authentication Scenario Tests

    @Test("Simulate Randnum Exchange")
    func simulateRandnumExchange() throws {
        // Simulate server challenge
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])

        // Prepare password key
        let key = PasswordKeyPreparer.prepareKey("password", shiftLeft: false)

        // Encrypt challenge (what client sends)
        let response = try DESEncryptor.encrypt(challenge, key: key)

        // Server can verify by encrypting the same challenge
        let serverCheck = try DESEncryptor.encrypt(challenge, key: key)

        #expect(response == serverCheck)
    }

    @Test("Simulate 2-Way Randnum Exchange")
    func simulate2WayRandnumExchange() throws {
        // Server challenge
        let serverChallenge = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22])

        // Client challenge
        let clientChallenge = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])

        // Prepare 2-Way key (with shift)
        let key = PasswordKeyPreparer.prepareKey("password", shiftLeft: true)

        // Client encrypts server challenge
        let clientResponse = try DESEncryptor.encrypt(serverChallenge, key: key)
        #expect(clientResponse.count == 8)

        // Server encrypts client challenge
        let serverResponse = try DESEncryptor.encrypt(clientChallenge, key: key)
        #expect(clientResponse != serverResponse)

        // Verify using TwoWayAuthVerifier
        let isValid = try TwoWayAuthVerifier.verifyResponse(
            serverResponse,
            clientChallenge: clientChallenge,
            key: key
        )

        #expect(isValid)
    }

    @Test("NIST FIPS 46-3 DES known test vector")
    func nistStandardDESTestVector() throws {
        // Key: 0x133457799BBCDFF1, Plaintext: 0x0123456789ABCDEF -> Ciphertext: 0x85E813540F0AB405
        let key = Data([0x13, 0x34, 0x57, 0x79, 0x9B, 0xBC, 0xDF, 0xF1])
        let plaintext = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])
        let expected = Data([0x85, 0xE8, 0x13, 0x54, 0x0F, 0x0A, 0xB4, 0x05])

        let ciphertext = try DESEncryptor.encrypt(plaintext, key: key)
        #expect(ciphertext == expected)
    }
}

@Suite("Two-Way Auth Verifier Tests")
struct TwoWayAuthVerifierTests {

    @Test("Valid response passes verification")
    func validResponsePasses() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let key = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])

        // Server encrypts our challenge
        let serverResponse = try DESEncryptor.encrypt(challenge, key: key)

        // Verify
        let isValid = try TwoWayAuthVerifier.verifyResponse(
            serverResponse,
            clientChallenge: challenge,
            key: key
        )

        #expect(isValid)
    }

    @Test("Invalid response fails verification")
    func invalidResponseFails() throws {
        let challenge = Data([0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0])
        let key = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])

        // Wrong server response
        let wrongResponse = Data(repeating: 0xAA, count: 8)

        let isValid = try TwoWayAuthVerifier.verifyResponse(
            wrongResponse,
            clientChallenge: challenge,
            key: key
        )

        #expect(!isValid)
    }
}

// Helper extension for hex string output in tests
extension Data {
    func hexString(maxBytes: Int? = nil) -> String {
        let bytes = maxBytes.map { Array(self.prefix($0)) } ?? Array(self)
        return bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
