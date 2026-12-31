// MessageTests.swift

import Crypto
import Foundation
import Testing
@testable import HybridCrypto

private let alice = try! NodeKeys(seed: Data(repeating: 7, count: 32))
private let bob = try! NodeKeys(seed: Data(repeating: 9, count: 32))
private let mallory = try! NodeKeys(seed: Data(repeating: 11, count: 32))

struct SignedMessageTests {
    private let payload = Data("hello".utf8)

    @Test("A message is accepted only with its label, recipient and sender")
    func binding() throws {
        let (frame, signedBytes) = try SignedMessage.sign(payload, label: "a", sender: alice, recipientID: bob.publicKeys.id)
        let message = try #require(SignedMessage(frame))
        let keys = alice.publicKeys
        let verified = try #require(message.verify(label: "a", recipientID: bob.publicKeys.id, senderKeys: keys))
        #expect(verified.payload == payload)
        #expect(verified.signedBytes == signedBytes)
        #expect(message.verify(label: "b", recipientID: bob.publicKeys.id, senderKeys: keys) == nil)
        #expect(message.verify(label: "a", recipientID: mallory.publicKeys.id, senderKeys: keys) == nil)
        #expect(message.verify(label: "a", senderKeys: keys) == nil)
        #expect(message.verify(label: "a", recipientID: bob.publicKeys.id, senderKeys: mallory.publicKeys) == nil)
        // Without keys nobody can be identified.
        #expect(message.verify(label: "a", recipientID: bob.publicKeys.id) == nil)
    }

    @Test("Included keys must be those of the expected sender")
    func includedKeys() throws {
        let frame = try SignedMessage.sign(payload, label: "a", sender: mallory, includesKeys: true).frame
        let message = try #require(SignedMessage(frame))
        #expect(message.verify(label: "a")?.senderKeys == mallory.publicKeys)
        #expect(message.verify(label: "a", senderKeys: alice.publicKeys) == nil)
    }

    @Test("Any changed byte is noticed")
    func tampering() throws {
        let frame = try SignedMessage.sign(payload, label: "a", sender: alice, includesKeys: true).frame
        for index in stride(from: 0, to: frame.count, by: 97) {
            var damaged = frame
            damaged[index] ^= 1
            #expect(SignedMessage(damaged)?.verify(label: "a") == nil, "byte \(index)")
        }
        #expect(SignedMessage(frame.prefix(100)) == nil)
        #expect(SignedMessage(Data()) == nil)
        #expect(SignedMessage(Data([2]) + frame.dropFirst()) == nil)
    }

    @Test("Proof of work is demanded")
    func proofOfWork() throws {
        let cheap = try SignedMessage.sign(payload, label: "a", sender: alice, includesKeys: true).frame
        let costly = try SignedMessage.sign(payload, label: "a", sender: alice, includesKeys: true, powDifficulty: 8).frame
        #expect(SignedMessage(costly)?.verify(label: "a", minPowDifficulty: 8) != nil)
        #expect(SignedMessage(cheap)?.verify(label: "a", minPowDifficulty: 20) == nil)
    }
}

struct SealedMessageTests {
    @Test("Only the recipient can open a sealed message, under the same label")
    func sealing() throws {
        let sealed = try SealedMessage.seal(Data("secret".utf8), label: "a", to: bob.publicKeys)
        #expect(SealedMessage.open(sealed, label: "a", recipient: bob) == Data("secret".utf8))
        #expect(SealedMessage.open(sealed, label: "b", recipient: bob) == nil)
        #expect(SealedMessage.open(sealed, label: "a", recipient: alice) == nil)
        for index in stride(from: 0, to: sealed.count, by: 53) {
            var damaged = sealed
            damaged[index] ^= 1
            #expect(SealedMessage.open(damaged, label: "a", recipient: bob) == nil, "byte \(index)")
        }
        #expect(SealedMessage.open(sealed.prefix(1000), label: "a", recipient: bob) == nil)
    }

    @Test("A key card opens only with the peer ID that belongs to its keys")
    func keyCard() throws {
        let card = try KeyCard.seal(alice.publicKeys)
        #expect(KeyCard.open(card, id: alice.publicKeys.id) == alice.publicKeys)
        #expect(KeyCard.open(card, id: bob.publicKeys.id) == nil)
        #expect(KeyCard.open("?", id: alice.publicKeys.id) == nil)
        // Whoever knows Alice's ID can encrypt other keys under it.
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: alice.publicKeys.id), salt: Data("aftertalk.key-card.v2".utf8),
            info: Data("content".utf8), outputByteCount: 32
        )
        func forge(_ keys: NodePublicKeys) throws -> NodePublicKeys? {
            let box = try #require(AES.GCM.seal(keys.bundle, using: key).combined)
            return KeyCard.open(box.base64EncodedString(), id: alice.publicKeys.id)
        }
        #expect(try forge(alice.publicKeys) == alice.publicKeys)
        #expect(try forge(bob.publicKeys) == nil)
    }
}

struct SecureSessionTests {
    private let secrets = SessionSecrets(sharedSecret: SymmetricKey(data: Data(count: 32)), transcriptHash: Data([1]))

    private func pair(_ order: RecordOpener.Order) -> (RecordSealer, RecordOpener) {
        let key = secrets.key(channel: "c", sender: .initiator)
        return (RecordSealer(key: key), RecordOpener(key: key, order: order))
    }

    @Test("Every channel, direction and transcript has its own key")
    func separateKeys() {
        let other = SessionSecrets(sharedSecret: SymmetricKey(data: Data(count: 32)), transcriptHash: Data([2]))
        let keys = [
            secrets.key(channel: "a", sender: .initiator), secrets.key(channel: "a", sender: .responder),
            secrets.key(channel: "b", sender: .initiator), other.key(channel: "a", sender: .initiator),
        ].map(bytes)
        #expect(Set(keys).count == 4)
    }

    @Test("A reliable channel accepts records only once and in order")
    func strictOrder() throws {
        var (sealer, opener) = pair(.strict)
        let records = try (0..<4).map { try sealer.seal(Data([$0])) }
        #expect(records[0].count == 1 + SecureRecord.overhead)
        #expect(try opener.open(records[0]) == Data([0]))
        #expect(throws: HybridCryptoError.self) { try opener.open(records[0]) }
        #expect(throws: HybridCryptoError.self) { try opener.open(records[2]) }
        #expect(try opener.open(records[1]) == Data([1]))
    }

    @Test("A datagram channel accepts records in any order, but none twice")
    func window() throws {
        var (sealer, opener) = pair(.window)
        let records = try (0..<2100).map { try sealer.seal(Data("\($0)".utf8)) }
        func accepts(_ index: Int) -> Bool { (try? opener.open(records[index])) == Data("\(index)".utf8) }
        #expect(accepts(5))
        #expect(accepts(3))
        #expect(!accepts(3))
        #expect(!accepts(5))
        #expect(accepts(1026))
        #expect(!accepts(2), "older than the window")
        #expect(!accepts(3))
        #expect(!accepts(5))
        #expect(accepts(4))
        #expect(!accepts(4))
        // The bit of 1026 is that of 2: a jump must clear skipped counters and nothing else.
        #expect(accepts(1030))
        #expect(!accepts(1026))
        #expect(accepts(1027))
        // A jump by more than the window forgets everything older.
        #expect(accepts(2099))
        #expect(accepts(2098))
        #expect(!accepts(1030))
        #expect(!accepts(2099))
    }

    @Test("Altered, short and foreign records are refused and change nothing")
    func tampering() throws {
        for order in [RecordOpener.Order.strict, .window] {
            var (sealer, opener) = pair(order)
            let record = try sealer.seal(Data("datagram".utf8))
            for index in record.indices {
                var damaged = record
                damaged[index] ^= 1
                #expect(throws: HybridCryptoError.self) { try opener.open(damaged) }
            }
            #expect(throws: HybridCryptoError.self) { try opener.open(record.prefix(23)) }
            var foreign = RecordOpener(key: secrets.key(channel: "c", sender: .responder), order: order)
            #expect(throws: HybridCryptoError.self) { try foreign.open(record) }
            #expect(try opener.open(record) == Data("datagram".utf8))
        }
    }
}
