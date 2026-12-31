// XWing.swift
// HybridCrypto
//
// The X-Wing key encapsulation mechanism: ML-KEM-768 (FIPS 203) combined with X25519 (RFC 7748),
// as specified in draft-connolly-cfrg-xwing-kem. The shared secret stays unknown to an attacker as
// long as one of the two is unbroken.

#if !os(WASI)

public import Crypto
public import Foundation
import CPostQuantum

/// What can go wrong with keys and messages in this module.
public enum HybridCryptoError: Error, LocalizedError, Sendable {
    case invalidKey
    case invalidMessage
    case operationFailed

    public var errorDescription: String? {
        switch self {
        case .invalidKey: return "The cryptographic key is not valid."
        case .invalidMessage: return "The encrypted message is damaged or not meant for this key."
        case .operationFailed: return "A cryptographic operation failed."
        }
    }
}

/// Sizes and sender's side of X-Wing (draft-connolly-cfrg-xwing-kem, sections 5.3 to 5.6).
public enum XWing {
    public static let seedByteCount = 32
    public static let publicKeyByteCount = Int(CPQ_MLKEM768_PUBLIC_KEY_BYTES) + 32
    public static let ciphertextByteCount = Int(CPQ_MLKEM768_CIPHERTEXT_BYTES) + 32

    /// `\.//^\`, the ASCII art that the draft uses as its domain separator (section 5.3).
    private static let label = Data([0x5C, 0x2E, 0x2F, 0x2F, 0x5E, 0x5C])

    /// Creates a fresh secret that only the owner of `publicKey` can recover (section 5.4).
    /// The public key and the ciphertext are the ML-KEM part followed by the X25519 part.
    public static func encapsulate(to publicKey: Data) throws -> (ciphertext: Data, sharedSecret: SymmetricKey) {
        guard publicKey.count == publicKeyByteCount else { throw HybridCryptoError.invalidKey }
        let mlkemKey = [UInt8](publicKey.prefix(Int(CPQ_MLKEM768_PUBLIC_KEY_BYTES)))
        let x25519Key = Data(publicKey.suffix(32))

        var mlkemCiphertext = [UInt8](repeating: 0, count: Int(CPQ_MLKEM768_CIPHERTEXT_BYTES))
        var mlkemSecret = [UInt8](repeating: 0, count: Int(CPQ_MLKEM768_SHARED_SECRET_BYTES))
        guard cpq_mlkem768_encapsulate(&mlkemCiphertext, &mlkemSecret, mlkemKey) else {
            throw HybridCryptoError.invalidKey
        }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let x25519Ciphertext = ephemeral.publicKey.rawRepresentation
        let x25519Secret = try ephemeral.sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: x25519Key)
        )
        return (
            Data(mlkemCiphertext) + x25519Ciphertext,
            combine(
                mlkemSecret: Data(mlkemSecret), x25519Secret: x25519Secret,
                x25519Ciphertext: x25519Ciphertext, x25519PublicKey: x25519Key
            )
        )
    }

    /// SHA3-256(ss_M || ss_X || ct_X || pk_X || label) (section 5.3).
    fileprivate static func combine(
        mlkemSecret: Data, x25519Secret: SharedSecret, x25519Ciphertext: Data, x25519PublicKey: Data
    ) -> SymmetricKey {
        var input = mlkemSecret
        x25519Secret.withUnsafeBytes { input.append(contentsOf: $0) }
        input.append(x25519Ciphertext)
        input.append(x25519PublicKey)
        input.append(label)
        return SymmetricKey(data: Keccak.sha3_256(input))
    }
}

/// An X-Wing decapsulation key, kept as its 32-byte seed (draft section 5.2).
public struct XWingPrivateKey: Sendable {
    private let mlkemSeed: [UInt8]
    private let x25519: Curve25519.KeyAgreement.PrivateKey
    /// `pk_M || pk_X`, 1216 bytes.
    public let publicKey: Data

    /// A new one-time key.
    public init() throws {
        try self.init(seed: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    public init(seed: Data) throws {
        guard seed.count == XWing.seedByteCount else { throw HybridCryptoError.invalidKey }
        // expandDecapsulationKey: SHAKE256(sk, 96) = d || z || sk_X.
        let expanded = Keccak.shake256(seed, outputByteCount: 96)
        mlkemSeed = [UInt8](expanded.prefix(64))
        x25519 = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(expanded.suffix(32)))
        var mlkemPublicKey = [UInt8](repeating: 0, count: Int(CPQ_MLKEM768_PUBLIC_KEY_BYTES))
        guard cpq_mlkem768_public_key(&mlkemPublicKey, mlkemSeed) else { throw HybridCryptoError.operationFailed }
        publicKey = Data(mlkemPublicKey) + x25519.publicKey.rawRepresentation
    }

    /// Recovers the secret of ``XWing/encapsulate(to:)`` (draft section 5.5). ML-KEM rejects an
    /// altered ciphertext implicitly: the result is then a wrong secret, not an error.
    public func decapsulate(_ ciphertext: Data) throws -> SymmetricKey {
        guard ciphertext.count == XWing.ciphertextByteCount else { throw HybridCryptoError.invalidMessage }
        let x25519Ciphertext = Data(ciphertext.suffix(32))
        var mlkemSecret = [UInt8](repeating: 0, count: Int(CPQ_MLKEM768_SHARED_SECRET_BYTES))
        guard cpq_mlkem768_decapsulate(
            &mlkemSecret, [UInt8](ciphertext.prefix(Int(CPQ_MLKEM768_CIPHERTEXT_BYTES))), mlkemSeed
        ) else { throw HybridCryptoError.operationFailed }
        let x25519Secret = try x25519.sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: x25519Ciphertext)
        )
        return XWing.combine(
            mlkemSecret: Data(mlkemSecret), x25519Secret: x25519Secret,
            x25519Ciphertext: x25519Ciphertext, x25519PublicKey: x25519.publicKey.rawRepresentation
        )
    }
}

#endif
