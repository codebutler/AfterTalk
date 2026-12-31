// NodeKeys.swift
// HybridCrypto
//
// The keys of an AfterTalk node, for peer-to-peer networking and remote administration
// (docs/P2P_PROTOCOL.md section 2.1). `scripts/wasm/crypto/hybrid.mjs` is the browser's version.

#if !os(WASI)

import Crypto
public import Foundation

/// The public keys of a node. The peer ID is their hash, so whoever knows the ID can check which
/// keys are right, wherever they came from.
public struct NodePublicKeys: Sendable, Hashable {
    /// `ML-DSA-65 key || Ed25519 key || X-Wing key`, 3,200 bytes.
    public let bundle: Data
    /// SHA-256("aftertalk.peer-id.v2" || bundle).
    public let id: Data

    public static let byteCount = HybridSignature.publicKeyByteCount + XWing.publicKeyByteCount

    /// - Returns: nil if `bundle` has another length.
    public init?(bundle: Data) {
        guard bundle.count == Self.byteCount else { return nil }
        self.bundle = Data(bundle)
        id = Data(SHA256.hash(data: Data("aftertalk.peer-id.v2".utf8) + bundle))
    }

    /// The peer ID as 64 lowercase hex digits.
    public var peerID: String { id.map { String(format: "%02x", $0) }.joined() }
    /// Checks signatures (``HybridSignature``).
    public var signingKey: Data { Data(bundle.prefix(HybridSignature.publicKeyByteCount)) }
    /// Seals messages to the node (``XWing``).
    public var encryptionKey: Data { Data(bundle.suffix(XWing.publicKeyByteCount)) }
}

/// The private keys of a node, all derived from one 32-byte seed. That way a backup holds one
/// secret, and yet no two algorithms share a key.
public struct NodeKeys: Sendable {
    public let publicKeys: NodePublicKeys
    let signingKey: HybridSigningKey
    let encryptionKey: XWingPrivateKey

    public init(seed: Data) throws {
        guard seed.count == 32 else { throw HybridCryptoError.invalidKey }
        signingKey = try HybridSigningKey(
            mldsaSeed: Self.deriveSecret("mldsa65", from: seed),
            ed25519Seed: Self.deriveSecret("ed25519", from: seed)
        )
        encryptionKey = try XWingPrivateKey(seed: Self.deriveSecret("xwing", from: seed))
        guard let publicKeys = NodePublicKeys(bundle: signingKey.publicKey + encryptionKey.publicKey) else {
            throw HybridCryptoError.invalidKey
        }
        self.publicKeys = publicKeys
    }

    /// Derives an independent secret from the seed with HKDF-SHA256 (RFC 5869).
    public static func deriveSecret(_ name: String, from seed: Data) -> Data {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: seed), salt: Data("aftertalk.identity.v2".utf8),
            info: Data(name.utf8), outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
    }

    /// Signs `message` for one purpose; ``HybridSignature/verify(_:for:context:publicKey:)`` needs
    /// the same `context`.
    public func sign(_ message: Data, context: String) throws -> Data {
        try signingKey.sign(message, context: context)
    }
}

/// A node's public keys as it publishes them on the signaling relays (docs/P2P_PROTOCOL.md
/// section 3.2.1). They are encrypted under the peer ID, so a relay cannot read whose they are
/// unless it knows the ID already.
public enum KeyCard {
    private static func key(for id: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: id), salt: Data("aftertalk.key-card.v2".utf8),
            info: Data("content".utf8), outputByteCount: 32
        )
    }

    /// Base64 of `nonce || ciphertext || tag`.
    public static func seal(_ keys: NodePublicKeys) throws -> String {
        guard let box = try AES.GCM.seal(keys.bundle, using: key(for: keys.id)).combined else {
            throw HybridCryptoError.operationFailed
        }
        return box.base64EncodedString()
    }

    /// Returns the keys only if they are the ones that belong to `id`.
    public static func open(_ content: String, id: Data) -> NodePublicKeys? {
        guard let bytes = Data(base64Encoded: content),
              let box = try? AES.GCM.SealedBox(combined: bytes),
              let bundle = try? AES.GCM.open(box, using: key(for: id)),
              let keys = NodePublicKeys(bundle: bundle), keys.id == id else { return nil }
        return keys
    }
}

#endif
