// DESSoftwareTests.swift
// AFPProtocolTests
//
// The software DES (what WASI and Linux use) against a published vector
// and, where the platform has it, against the platform's DES.

import Foundation
import Testing
@testable import AFPProtocol

@Suite("Software DES")
struct DESSoftwareTests {
    @Test("FIPS-style vector: key 133457799BBCDFF1, plaintext 0123456789ABCDEF")
    func knownVector() throws {
        let key = Data([0x13, 0x34, 0x57, 0x79, 0x9B, 0xBC, 0xDF, 0xF1])
        let plain = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])
        let cipher = Data([0x85, 0xE8, 0x13, 0x54, 0x0F, 0x0A, 0xB4, 0x05])
        #expect(try DESEncryptor.encryptSoftware(data: plain, key: key) == cipher)
        #expect(try DESEncryptor.decryptSoftware(data: cipher, key: key) == plain)
    }

    @Test("Agrees with DESEncryptor.encrypt on random blocks and Randnum-style keys")
    func agreesWithPlatform() throws {
        var rng = SystemRandomNumberGenerator()
        for round in 0..<200 {
            let block = Data((0..<8).map { _ in UInt8.random(in: 0...255, using: &rng) })
            var keyBytes = (0..<8).map { _ in UInt8.random(in: 0...255, using: &rng) }
            if round % 2 == 0 { keyBytes = keyBytes.map { $0 << 1 } }  // 2-Way Randnum keys
            let key = Data(keyBytes)
            #expect(try DESEncryptor.encryptSoftware(data: block, key: key) == DESEncryptor.encrypt(block, key: key))
        }
    }
}
