// SecureSession.swift
// HybridCrypto
//
// Keys and records of AfterTalk's own encryption layer (docs/P2P_PROTOCOL.md, "Secure session").
// It runs inside WebRTC, WebSocket and local sockets, so what it carries does not depend on the
// classical key exchange of DTLS or TLS.

#if !os(WASI)

public import Crypto
public import Foundation

/// The secrets of one connection. Both sides derive the same ones from a one-time X-Wing secret and
/// a hash of everything they said to agree on it.
public struct SessionSecrets: Sendable {
    /// Who sends with a key. The initiator is the side that created the one-time key pair.
    public enum Sender: String, Sendable {
        case initiator
        case responder

        public var opposite: Sender { self == .initiator ? .responder : .initiator }
    }

    private let pseudoRandomKey: HashedAuthenticationCode<SHA256>

    /// HKDF-Extract (RFC 5869 section 2.2) with the transcript hash as salt. Two sides that saw a
    /// different exchange get unrelated keys.
    public init(sharedSecret: SymmetricKey, transcriptHash: Data) {
        pseudoRandomKey = HKDF<SHA256>.extract(inputKeyMaterial: sharedSecret, salt: transcriptHash)
    }

    /// HKDF-Expand (RFC 5869 section 2.3) to the key for one channel and direction. No two of them
    /// share a key, so a record cannot be moved to another channel or sent back to its author.
    public func key(channel: String, sender: Sender) -> SymmetricKey {
        HKDF<SHA256>.expand(
            pseudoRandomKey: pseudoRandomKey,
            info: Data("aftertalk.session.v1|\(channel)|\(sender.rawValue)".utf8),
            outputByteCount: 32
        )
    }
}

/// The layout that ``RecordSealer`` and ``RecordOpener`` share: an 8-byte big-endian counter, the
/// AES-256-GCM ciphertext and its 16-byte tag.
public enum SecureRecord {
    static let counterByteCount = 8
    static let tagByteCount = 16
    /// How much longer a record is than its plaintext.
    public static let overhead = counterByteCount + tagByteCount

    /// The GCM nonce: four zero bytes, then the counter. The key is used in one direction of one
    /// session only and the counter never repeats, as SP 800-38D section 8.2.1 requires.
    static func nonce(_ counterBytes: Data) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: Data(count: 4) + counterBytes)
    }
}

/// Encrypts the records of one channel in one direction.
public struct RecordSealer: Sendable {
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    public init(key: SymmetricKey) {
        self.key = key
    }

    public mutating func seal(_ plaintext: Data) throws -> Data {
        guard counter < .max else { throw HybridCryptoError.operationFailed }
        let counterBytes = withUnsafeBytes(of: counter.bigEndian) { Data($0) }
        let box = try AES.GCM.seal(plaintext, using: key, nonce: SecureRecord.nonce(counterBytes))
        counter += 1
        return counterBytes + box.ciphertext + box.tag
    }
}

/// Decrypts the records of one channel in one direction and refuses repeated ones.
public struct RecordOpener: Sendable {
    /// What the channel below promises about the order of records.
    public enum Order: Sendable {
        /// Reliable and ordered: every record must follow the one before. Anything else means that
        /// somebody removed, repeated or reordered records, and the channel must be closed.
        case strict
        /// Datagrams: records may be lost or overtake each other, but none is accepted twice.
        case window
    }

    private let key: SymmetricKey
    private let order: Order
    /// The next counter in strict order; one more than the highest accepted one otherwise.
    private var next: UInt64 = 0
    /// Which of the last 1,024 counters below `next` were accepted: bit `c % 1024` for counter `c`
    /// (a ring of words as in RFC 6479).
    private var seen = [UInt64](repeating: 0, count: Int(windowSize / 64))
    static let windowSize: UInt64 = 1024

    public init(key: SymmetricKey, order: Order) {
        self.key = key
        self.order = order
    }

    /// Returns the plaintext, or throws for a record that is altered, repeated, too old or, in
    /// strict order, not the next one. Nothing changes unless the record is genuine.
    public mutating func open(_ record: Data) throws -> Data {
        guard record.count >= SecureRecord.overhead else { throw HybridCryptoError.invalidMessage }
        let counterBytes = Data(record.prefix(SecureRecord.counterByteCount))
        let counter = counterBytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard counter < .max, isAcceptable(counter) else { throw HybridCryptoError.invalidMessage }

        let sealed = record.dropFirst(SecureRecord.counterByteCount)
        let box = try AES.GCM.SealedBox(
            nonce: SecureRecord.nonce(counterBytes),
            ciphertext: sealed.dropLast(SecureRecord.tagByteCount),
            tag: sealed.suffix(SecureRecord.tagByteCount)
        )
        guard let plaintext = try? AES.GCM.open(box, using: key) else { throw HybridCryptoError.invalidMessage }
        markAccepted(counter)
        return plaintext
    }

    private func isAcceptable(_ counter: UInt64) -> Bool {
        switch order {
        case .strict:
            return counter == next
        case .window:
            if counter >= next { return true }
            guard next - counter <= Self.windowSize else { return false }
            return seen[Self.word(counter)] & Self.bit(counter) == 0
        }
    }

    private mutating func markAccepted(_ counter: UInt64) {
        guard order == .window else {
            next = counter + 1
            return
        }
        if counter >= next {
            // Clear the bits of the counters skipped: they may still arrive.
            if counter - next >= Self.windowSize {
                seen = [UInt64](repeating: 0, count: seen.count)
            } else {
                for skipped in next...counter { seen[Self.word(skipped)] &= ~Self.bit(skipped) }
            }
            next = counter + 1
        }
        seen[Self.word(counter)] |= Self.bit(counter)
    }

    private static func word(_ counter: UInt64) -> Int { Int(counter % windowSize / 64) }
    private static func bit(_ counter: UInt64) -> UInt64 { 1 << (counter % 64) }
}

#endif
