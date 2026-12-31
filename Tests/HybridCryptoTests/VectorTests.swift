// VectorTests.swift
// The browser's cryptography (scripts/wasm/crypto/hybrid.mjs) and this module must agree.

import Crypto
import Foundation
import Testing
@testable import HybridCrypto

struct VectorTests {
    /// Written by scripts/wasm/crypto/make-vectors.mjs.
    private struct BrowserVectors: Decodable {
        let aliceSeed, bobSeed, alicePublicKeysSHA256, alicePeerID, bobPeerID, signature, label, payload, signedBytes,
            sealed, keyCard, sessionSeed, sessionCiphertext: String
        let records: [String]
    }

    /// Checked by scripts/wasm/demo/hybrid-crypto.test.mjs.
    private struct SwiftVectors: Encodable {
        let sealed, signedBytes, keyCard, sessionCiphertext, controlRecord: String
    }

    private func hexString(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    @Test("Messages, signatures and records made in the browser are accepted")
    func browserVectors() throws {
        let url = try #require(Bundle.module.url(forResource: "browser", withExtension: "json", subdirectory: "Vectors"))
        let vectors = try JSONDecoder().decode(BrowserVectors.self, from: Data(contentsOf: url))
        let alice = try NodeKeys(seed: hex(vectors.aliceSeed))
        let bob = try NodeKeys(seed: hex(vectors.bobSeed))
        #expect(Data(SHA256.hash(data: alice.publicKeys.bundle)) == hex(vectors.alicePublicKeysSHA256))
        #expect(alice.publicKeys.peerID == vectors.alicePeerID)
        #expect(bob.publicKeys.peerID == vectors.bobPeerID)
        #expect(HybridSignature.verify(
            hex(vectors.signature), for: Data("message".utf8), context: "context", publicKey: alice.publicKeys.signingKey
        ))
        let frame = try #require(SealedMessage.open(hex(vectors.sealed), label: vectors.label, recipient: bob))
        let message = try #require(SignedMessage(frame)?.verify(
            label: vectors.label, recipientID: bob.publicKeys.id, minPowDifficulty: 10
        ))
        #expect(message.senderKeys == alice.publicKeys)
        #expect(message.payload == hex(vectors.payload))
        #expect(message.signedBytes == hex(vectors.signedBytes))
        #expect(KeyCard.open(vectors.keyCard, id: alice.publicKeys.id) == alice.publicKeys)

        let secret = try XWingPrivateKey(seed: hex(vectors.sessionSeed)).decapsulate(hex(vectors.sessionCiphertext))
        let secrets = SessionSecrets(sharedSecret: secret, transcriptHash: Data(SHA256.hash(data: Data("transcript".utf8))))
        var opener = RecordOpener(key: secrets.key(channel: "ddp", sender: .initiator), order: .strict)
        #expect(try vectors.records.map { try opener.open(hex($0)) } == ["one", "two", ""].map { Data($0.utf8) })
    }

    /// Run with `AFTERTALK_WRITE_VECTORS=<path of Vectors/swift.json>` after changing a format.
    @Test("Writes the vectors for the browser", .enabled(if: ProcessInfo.processInfo.environment["AFTERTALK_WRITE_VECTORS"] != nil))
    func writeSwiftVectors() throws {
        let alice = try NodeKeys(seed: Data(repeating: 7, count: 32))
        let bob = try NodeKeys(seed: Data(repeating: 9, count: 32))
        let (frame, signedBytes) = try SignedMessage.sign(
            Data("Grüße".utf8), label: "aftertalk.test", sender: bob, recipientID: alice.publicKeys.id,
            includesKeys: true, powDifficulty: 10
        )
        let session = try XWing.encapsulate(to: XWingPrivateKey(seed: Data(repeating: 3, count: 32)).publicKey)
        let secrets = SessionSecrets(sharedSecret: session.sharedSecret, transcriptHash: Data(SHA256.hash(data: Data("transcript".utf8))))
        var sealer = RecordSealer(key: secrets.key(channel: "ctrl", sender: .responder))
        let vectors = try SwiftVectors(
            sealed: hexString(SealedMessage.seal(frame, label: "aftertalk.test", to: alice.publicKeys)),
            signedBytes: hexString(signedBytes),
            keyCard: KeyCard.seal(bob.publicKeys),
            sessionCiphertext: hexString(session.ciphertext),
            controlRecord: hexString(sealer.seal(Data("from Swift".utf8)))
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let path = try #require(ProcessInfo.processInfo.environment["AFTERTALK_WRITE_VECTORS"])
        try (encoder.encode(vectors) + Data("\n".utf8)).write(to: URL(fileURLWithPath: path))
    }
}
