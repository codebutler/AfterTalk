// HybridSignature.swift
// HybridCrypto
//
// Composite signatures of ML-DSA-65 (FIPS 204) and Ed25519 (RFC 8032), built as
// `MLDSA65-Ed25519-SHA512` in draft-ietf-lamps-pq-composite-sigs. Both parts must verify, so a
// forger has to break both.

#if !os(WASI)

import Crypto
public import Foundation
import CPostQuantum

/// Sizes and verification of composite signatures.
public enum HybridSignature {
    /// `mldsaPK || ed25519PK` (draft section 5.1).
    public static let publicKeyByteCount = Int(CPQ_MLDSA65_PUBLIC_KEY_BYTES) + 32
    /// `mldsaSig || ed25519Sig` (draft section 5.3).
    public static let byteCount = Int(CPQ_MLDSA65_SIGNATURE_BYTES) + 64

    /// Label of this algorithm, also the ML-DSA context (draft sections 3.2 and 6).
    fileprivate static let label = Data("COMPSIG-MLDSA65-Ed25519-SHA512".utf8)

    /// Checks both signatures (draft section 3.3).
    ///
    /// - Parameter context: What the signature is for. Each kind of message has its own, so that a
    ///   signature made for one is worthless for another.
    public static func verify(_ signature: Data, for message: Data, context: String, publicKey: Data) -> Bool {
        guard signature.count == byteCount, publicKey.count == publicKeyByteCount,
              let representative = representative(of: message, context: context),
              let ed25519Key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey.suffix(32)),
              // The cheap check first.
              ed25519Key.isValidSignature(signature.suffix(64), for: representative) else { return false }
        return cpq_mldsa65_verify(
            [UInt8](signature.prefix(Int(CPQ_MLDSA65_SIGNATURE_BYTES))),
            [UInt8](publicKey.prefix(Int(CPQ_MLDSA65_PUBLIC_KEY_BYTES))),
            [UInt8](representative), representative.count, [UInt8](label), label.count
        )
    }

    /// `M' = Prefix || Label || len(ctx) || ctx || PH(M)` with SHA-512 as PH (draft section 3.2).
    fileprivate static func representative(of message: Data, context: String) -> Data? {
        let context = Data(context.utf8)
        guard let contextLength = UInt8(exactly: context.count) else { return nil }
        var bytes = Data("CompositeAlgorithmSignatures2025".utf8)
        bytes.append(label)
        bytes.append(contextLength)
        bytes.append(context)
        bytes.append(contentsOf: SHA512.hash(data: message))
        return bytes
    }
}

/// The private keys for composite signatures, each kept as its 32-byte seed.
public struct HybridSigningKey: Sendable {
    private let mldsaSeed: [UInt8]
    private let ed25519: Curve25519.Signing.PrivateKey
    /// `mldsaPK || ed25519PK`, 1984 bytes.
    public let publicKey: Data

    public init(mldsaSeed: Data, ed25519Seed: Data) throws {
        guard mldsaSeed.count == Int(CPQ_MLDSA65_SEED_BYTES), ed25519Seed.count == 32 else {
            throw HybridCryptoError.invalidKey
        }
        self.mldsaSeed = [UInt8](mldsaSeed)
        ed25519 = try Curve25519.Signing.PrivateKey(rawRepresentation: ed25519Seed)
        var mldsaPublicKey = [UInt8](repeating: 0, count: Int(CPQ_MLDSA65_PUBLIC_KEY_BYTES))
        guard cpq_mldsa65_public_key(&mldsaPublicKey, self.mldsaSeed) else { throw HybridCryptoError.operationFailed }
        publicKey = Data(mldsaPublicKey) + ed25519.publicKey.rawRepresentation
    }

    /// Signs with both keys (draft section 3.2). `context` has at most 255 bytes.
    public func sign(_ message: Data, context: String) throws -> Data {
        guard let representative = HybridSignature.representative(of: message, context: context) else {
            throw HybridCryptoError.invalidMessage
        }
        let label = HybridSignature.label
        var mldsaSignature = [UInt8](repeating: 0, count: Int(CPQ_MLDSA65_SIGNATURE_BYTES))
        guard cpq_mldsa65_sign(
            &mldsaSignature, mldsaSeed, [UInt8](representative), representative.count, [UInt8](label), label.count
        ) else { throw HybridCryptoError.operationFailed }
        return try Data(mldsaSignature) + ed25519.signature(for: representative)
    }
}

#endif
