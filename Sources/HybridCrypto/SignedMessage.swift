// SignedMessage.swift
// HybridCrypto
//
// Signed and sealed messages between nodes (docs/P2P_PROTOCOL.md section 3.2). Directory cards,
// trust requests, connection offers and admin offers all use this one format.

#if !os(WASI)

import Crypto
public import Foundation

/// A signed message: `hasKeys || [public keys] || proof-of-work nonce || signature || payload`.
///
/// The signature covers `recipient ID || sender ID || nonce || payload`, so a message cannot be
/// passed on to somebody else, and it is made for one `label`, so it cannot be used as another
/// kind of message. It covers the payload bytes as sent: nothing is parsed or rebuilt before it was
/// checked.
public struct SignedMessage: Sendable {
    /// The sender's keys, if the message brought them along.
    public let includedKeys: NodePublicKeys?
    /// What the sender says. Not to be trusted before ``verify(label:recipientID:senderKeys:minPowDifficulty:)``.
    public let payload: Data
    private let nonce: Data
    private let signature: Data

    private static let nonceByteCount = 8
    /// The recipient of a message to everybody.
    private static let everybody = Data(count: 32)

    /// What verification proves.
    public struct Verified: Sendable {
        public let payload: Data
        public let senderKeys: NodePublicKeys
        /// The bytes that were signed. A hash of them names this message.
        public let signedBytes: Data
    }

    /// Takes a message apart. Returns nil if it is too short.
    public init?(_ frame: Data) {
        let frame = Data(frame)
        guard let hasKeys = frame.first, hasKeys <= 1 else { return nil }
        let keysEnd = 1 + (hasKeys == 1 ? NodePublicKeys.byteCount : 0)
        let nonceEnd = keysEnd + Self.nonceByteCount
        let signatureEnd = nonceEnd + HybridSignature.byteCount
        guard frame.count >= signatureEnd else { return nil }
        includedKeys = hasKeys == 1 ? NodePublicKeys(bundle: frame[1..<keysEnd]) : nil
        nonce = Data(frame[keysEnd..<nonceEnd])
        signature = Data(frame[nonceEnd..<signatureEnd])
        payload = Data(frame[signatureEnd...])
    }

    /// Signs a message and returns it with the bytes that the signature covers.
    ///
    /// - Parameters:
    ///   - recipientID: Nil for a message to everybody.
    ///   - includesKeys: Whether the receiver may not know the sender's keys yet.
    ///   - powDifficulty: Leading zero bits of the proof of work (as in Nostr's NIP-13), which makes
    ///     unasked messages costly.
    public static func sign(
        _ payload: Data, label: String, sender: NodeKeys, recipientID: Data? = nil,
        includesKeys: Bool = false, powDifficulty: Int = 0
    ) throws -> (frame: Data, signedBytes: Data) {
        let recipient = recipientID ?? everybody
        let senderID = sender.publicKeys.id
        let nonce = mine(powChallenge(label, recipient, senderID, payload), difficulty: powDifficulty)
        let signedBytes = recipient + senderID + nonce + payload
        let signature = try sender.sign(signedBytes, context: label)
        let keys = includesKeys ? sender.publicKeys.bundle : Data()
        return (Data([includesKeys ? 1 : 0]) + keys + nonce + signature + payload, signedBytes)
    }

    /// Checks the proof of work, which is cheap, and then the signature.
    ///
    /// - Parameter senderKeys: The keys that the sender must have; nil to accept anybody whose keys
    ///   are included.
    public func verify(
        label: String, recipientID: Data? = nil, senderKeys: NodePublicKeys? = nil, minPowDifficulty: Int = 0
    ) -> Verified? {
        guard let keys = senderKeys ?? includedKeys, includedKeys == nil || includedKeys == keys else { return nil }
        let recipient = recipientID ?? Self.everybody
        let challenge = Self.powChallenge(label, recipient, keys.id, payload)
        guard Self.leadingZeroBits(SHA256.hash(data: challenge + nonce)) >= minPowDifficulty else { return nil }
        let signedBytes = recipient + keys.id + nonce + payload
        guard HybridSignature.verify(signature, for: signedBytes, context: label, publicKey: keys.signingKey) else {
            return nil
        }
        return Verified(payload: payload, senderKeys: keys, signedBytes: signedBytes)
    }

    // MARK: Proof of work

    private static func powChallenge(_ label: String, _ recipient: Data, _ sender: Data, _ payload: Data) -> Data {
        Data(SHA256.hash(data: Data(label.utf8) + recipient + sender + payload))
    }

    private static func mine(_ challenge: Data, difficulty: Int) -> Data {
        var nonce: UInt64 = 0
        while true {
            let bytes = withUnsafeBytes(of: nonce.bigEndian) { Data($0) }
            if difficulty <= 0 || leadingZeroBits(SHA256.hash(data: challenge + bytes)) >= difficulty { return bytes }
            nonce += 1
        }
    }

    private static func leadingZeroBits(_ digest: SHA256.Digest) -> Int {
        var bits = 0
        for byte in digest {
            guard byte == 0 else { return bits + byte.leadingZeroBitCount }
            bits += 8
        }
        return bits
    }
}

/// Encrypts a message to one node: `format || X-Wing ciphertext || AES-256-GCM ciphertext || tag`.
/// It shows nobody else who sent it.
public enum SealedMessage {
    /// Names this format. The value keeps its meaning forever, so that a later format is recognized.
    private static let format: UInt8 = 1

    private static func key(
        _ sharedSecret: SymmetricKey, ciphertext: Data, label: String, recipient: NodePublicKeys
    ) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: sharedSecret,
            salt: Data(SHA256.hash(data: ciphertext + recipient.encryptionKey)),
            info: Data("\(label)|".utf8) + recipient.id, outputByteCount: 32
        )
    }

    public static func seal(_ message: Data, label: String, to recipient: NodePublicKeys) throws -> Data {
        let (ciphertext, secret) = try XWing.encapsulate(to: recipient.encryptionKey)
        // Each key encrypts one message, so the nonce can be constant (SP 800-38D section 8).
        let box = try AES.GCM.seal(
            message, using: key(secret, ciphertext: ciphertext, label: label, recipient: recipient),
            nonce: AES.GCM.Nonce(data: Data(count: 12))
        )
        return Data([format]) + ciphertext + box.ciphertext + box.tag
    }

    /// Returns nil for a message that is damaged, of another format or not for `recipient`.
    public static func open(_ sealed: Data, label: String, recipient: NodeKeys) -> Data? {
        let sealed = Data(sealed)
        let bodyStart = 1 + XWing.ciphertextByteCount
        guard sealed.first == format, sealed.count >= bodyStart + 16 else { return nil }
        let ciphertext = Data(sealed[1..<bodyStart])
        guard let secret = try? recipient.encryptionKey.decapsulate(ciphertext),
              let box = try? AES.GCM.SealedBox(
                  nonce: AES.GCM.Nonce(data: Data(count: 12)),
                  ciphertext: sealed[bodyStart...].dropLast(16), tag: sealed.suffix(16)
              ) else { return nil }
        return try? AES.GCM.open(
            box, using: key(secret, ciphertext: ciphertext, label: label, recipient: recipient.publicKeys)
        )
    }
}

#endif
