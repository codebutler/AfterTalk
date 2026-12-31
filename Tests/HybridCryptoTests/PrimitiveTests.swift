// PrimitiveTests.swift

import Crypto
import Foundation
import Testing
@testable import HybridCrypto

func hex(_ text: String) -> Data {
    let digits = Array(text.utf8)
    return Data(stride(from: 0, to: digits.count, by: 2).map {
        UInt8(String(decoding: digits[$0..<($0 + 2)], as: UTF8.self), radix: 16)!
    })
}

func bytes(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

struct KeccakTests {
    @Test("SHA3-256 and SHAKE256 give the known answers of FIPS 202")
    func knownAnswers() {
        #expect(Keccak.sha3_256(Data()) == hex("a7ffc6f8bf1ed76651c14756a061d662f580ff4de43b49fa82d80a4b80f8434a"))
        #expect(Keccak.sha3_256(Data("abc".utf8)) == hex("3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532"))
        #expect(Keccak.shake256(Data(), outputByteCount: 32) == hex("46b9dd2b0ba88d13233b3feb743eeb243fcd52ea62b81b82b50c27646ed5762f"))
        // 200 bytes of 0xA3, NIST's example with more than one input block.
        #expect(Keccak.sha3_256(Data(repeating: 0xA3, count: 200)) == hex("79f38adec5c20307a98ef76e8324afbfd46cfd81b22e3973c65fa1bd9de31787"))
        #expect(Keccak.shake256(Data(), outputByteCount: 300).prefix(32) == Keccak.shake256(Data(), outputByteCount: 32))
    }
}

struct XWingTests {
    @Test("Both sides get the same secret, and a damaged ciphertext gives another one")
    func roundTrip() throws {
        let key = try XWingPrivateKey()
        let (ciphertext, secret) = try XWing.encapsulate(to: key.publicKey)
        #expect(ciphertext.count == XWing.ciphertextByteCount)
        #expect(try key.decapsulate(ciphertext) == secret)
        for index in [0, 1087, 1088, 1119] {
            var damaged = ciphertext
            damaged[index] ^= 1
            #expect((try? key.decapsulate(damaged)) != secret)
        }
        #expect(throws: HybridCryptoError.self) { try key.decapsulate(ciphertext.dropLast()) }
        #expect(throws: HybridCryptoError.self) { try XWing.encapsulate(to: key.publicKey.dropLast()) }
    }

    @Test("X-Wing agrees with swift-crypto's")
    @available(macOS 26, *)
    func agreesWithSwiftCrypto() throws {
        let seed = Data(repeating: 5, count: 32)
        let mine = try XWingPrivateKey(seed: seed)
        let theirs = try XWingMLKEM768X25519.PrivateKey(
            seedRepresentation: seed, publicKey: XWingMLKEM768X25519.PublicKey(rawRepresentation: mine.publicKey)
        )
        #expect(theirs.publicKey.rawRepresentation == mine.publicKey)
        let fromThem = try theirs.publicKey.encapsulate()
        #expect(try mine.decapsulate(fromThem.encapsulated) == fromThem.sharedSecret)
        let fromMe = try XWing.encapsulate(to: mine.publicKey)
        #expect(try theirs.decapsulate(fromMe.ciphertext) == fromMe.sharedSecret)
    }
}

struct HybridSignatureTests {
    private let key = try! HybridSigningKey(mldsaSeed: Data(repeating: 1, count: 32), ed25519Seed: Data(repeating: 2, count: 32))

    @Test("A signature is good for its message, context and key only")
    func binding() throws {
        let message = Data("message".utf8)
        let signature = try key.sign(message, context: "a")
        #expect(signature.count == HybridSignature.byteCount)
        #expect(HybridSignature.verify(signature, for: message, context: "a", publicKey: key.publicKey))
        #expect(!HybridSignature.verify(signature, for: message, context: "b", publicKey: key.publicKey))
        #expect(!HybridSignature.verify(signature, for: message + [0], context: "a", publicKey: key.publicKey))
        let other = try HybridSigningKey(mldsaSeed: Data(repeating: 3, count: 32), ed25519Seed: Data(repeating: 2, count: 32))
        #expect(!HybridSignature.verify(signature, for: message, context: "a", publicKey: other.publicKey))
    }

    @Test("Both halves must be right")
    func bothHalves() throws {
        let message = Data("message".utf8)
        let signature = try key.sign(message, context: "")
        for index in [0, 3308, 3309, 3372] {
            var damaged = signature
            damaged[index] ^= 1
            #expect(!HybridSignature.verify(damaged, for: message, context: "", publicKey: key.publicKey))
        }
        #expect(!HybridSignature.verify(signature.dropLast(), for: message, context: "", publicKey: key.publicKey))
    }

    @Test("A context longer than 255 bytes is refused")
    func longContext() {
        #expect(throws: HybridCryptoError.self) { try key.sign(Data(), context: String(repeating: "x", count: 256)) }
    }
}
