// PBKDF2.swift
// HybridCrypto
//
// Password-based key derivation for encrypted files: identity backups and the credential vault.

#if !os(WASI)

public import Crypto
public import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// PBKDF2 (RFC 8018 section 5.2) with HMAC-SHA256.
public enum PBKDF2 {
    /// Derives a 256-bit key, which is one block of output (`T1`).
    ///
    /// Uses CommonCrypto on Darwin, which stays fast in debug builds.
    ///
    /// - Parameter iterations: At least 1.
    public static func sha256Key(password: Data, salt: Data, iterations: Int) -> SymmetricKey {
        precondition(iterations > 0)
        #if canImport(CommonCrypto)
        var key = [UInt8](repeating: 0, count: 32)
        let passwordBytes = [CChar](password.map { CChar(bitPattern: $0) })
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2), passwordBytes, passwordBytes.count, [UInt8](salt), salt.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &key, key.count
        )
        if status == kCCSuccess { return SymmetricKey(data: key) }
        #endif

        // Copying this state saves hashing the password again in every iteration.
        let keyed = HMAC<SHA256>(key: SymmetricKey(data: password))
        // U1 = PRF(P, S || INT(1)), Ui = PRF(P, Ui-1), T1 = U1 xor U2 xor ... xor Uc.
        var mac = keyed
        mac.update(data: salt)
        mac.update(data: Data([0, 0, 0, 1]))
        var block = Array(mac.finalize())
        var result = block
        for _ in 1..<max(iterations, 2) where iterations > 1 {
            mac = keyed
            block.withUnsafeBytes { mac.update(data: $0) }
            mac.finalize().withUnsafeBytes { bytes in
                for i in 0..<32 {
                    block[i] = bytes[i]
                    result[i] ^= bytes[i]
                }
            }
        }
        return SymmetricKey(data: result)
    }
}

#endif
