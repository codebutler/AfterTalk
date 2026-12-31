// RandNumAuth.swift
// AfterTalkFS
//
// Randnum Exchange authentication for AFP 2.1/2.2
// Uses DES encryption with password as key
//
// This module uses PasswordKeyPreparer and DESEncryptor for the actual
// cryptographic operations - no code duplication.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

#if canImport(Security)
import Security
#endif
import Utilities

/// Randnum Exchange authentication for Classic Mac OS AFP servers
/// This is the primary secure authentication method for System 7/8/9
enum RandNumAuth {

    /// Authentication errors
    enum AuthError: Error, LocalizedError {
        case invalidChallenge
        case invalidData
        case encryptionFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidChallenge:
                return "Invalid challenge data (must be 8 bytes)"
            case .invalidData:
                return "Invalid data for encryption"
            case .encryptionFailed(let status):
                return "Encryption failed with status \(status)"
            }
        }
    }

    /// Encrypt the server's challenge using the password as DES key
    /// - Parameters:
    ///   - challenge: 8-byte random challenge from server
    ///   - password: User's password (up to 8 characters used)
    ///   - shiftKey: For 2-Way Randnum UAM, set to true to shift password left per AFP 2.1 spec
    /// - Returns: 8-byte encrypted response
    static func encryptChallenge(challenge: Data, password: String, shiftKey: Bool = false) throws -> Data {
        guard challenge.count == 8 else {
            throw AuthError.invalidChallenge
        }

        // Use PasswordKeyPreparer for key preparation (no duplication)
        // For 2-Way Randnum, shift each byte left per AFP 2.1 spec
        var keyData = PasswordKeyPreparer.prepareKey(password, shiftLeft: shiftKey)
        defer {
            _ = unsafe keyData.withUnsafeMutableBytes { buf in
                _ = unsafe buf.initializeMemory(as: UInt8.self, repeating: 0)
            }
        }

        // Use DESEncryptor for encryption (no duplication)
        do {
            return try DESEncryptor.encrypt(challenge, key: keyData)
        } catch let error as DESEncryptor.EncryptionError {
            switch error {
            case .encryptionFailed(let status):
                throw AuthError.encryptionFailed(status)
            default:
                throw AuthError.invalidData
            }
        }
    }

    /// Session state for 2-Way Randnum Exchange
    /// Holds the client's random challenge that the server must also encrypt
    final class TwoWaySession: Sendable {
        let clientChallenge: Data

        init() {
            // Generate 8 cryptographically secure random bytes for client challenge
            var bytes = [UInt8](repeating: 0, count: 8)
            var filled = false
            #if canImport(Security)
            if unsafe SecRandomCopyBytes(kSecRandomDefault, 8, &bytes) == errSecSuccess {
                filled = true
            }
            #endif
            if !filled {
                // SystemRandomNumberGenerator uses arc4random_buf on Darwin, getrandom(2) on Linux, random_get on WASI
                var rng = SystemRandomNumberGenerator()
                for i in bytes.indices {
                    bytes[i] = rng.next()
                }
            }
            self.clientChallenge = Data(bytes)
        }
    }

    /// Create response for two-way randnum exchange
    /// Uses shifted password key per AFP 2.1 spec (68000 LSL instruction)
    static func createTwoWayResponse(
        serverChallenge: Data,
        password: String,
        session: TwoWaySession
    ) throws -> Data {
        // 2-Way Randnum uses shifted key (each byte << 1) per AFP 2.1 spec
        let encryptedServerChallenge = try encryptChallenge(
            challenge: serverChallenge,
            password: password,
            shiftKey: true
        )

        // Response is: encrypted server challenge (8 bytes) + our challenge (8 bytes)
        var response = encryptedServerChallenge
        response.append(session.clientChallenge)
        return response
    }

    /// Verify server's response in two-way randnum
    /// Uses shifted password key per AFP 2.1 spec (68000 LSL instruction)
    static func verifyTwoWayResponse(
        serverResponse: Data,
        password: String,
        session: TwoWaySession
    ) throws -> Bool {
        guard serverResponse.count == 8 else {
            throw AuthError.invalidChallenge
        }

        // Server should have encrypted our challenge with the same shifted password key
        let expected = try encryptChallenge(
            challenge: session.clientChallenge,
            password: password,
            shiftKey: true
        )

        // Constant-time comparison
        var diff: UInt8 = 0
        for i in 0..<8 {
            diff |= serverResponse[serverResponse.startIndex + i] ^ expected[expected.startIndex + i]
        }
        return diff == 0
    }

    /// Build the 16-byte `UserAuthInfo` block for `FPChangePassword` (`0x24`) using `"Randnum Exchange"`.
    ///
    /// Spec: *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-58–13-59; *AFP Version 2.1* pp. 4–5;
    /// verified against `ASIP 6.2.0` (`ChangePassword @ 1007a9e8`) & `RandnumUAM.pef` (`FUN_10000114(..., 1)`):
    /// - Bytes `0..<8`: `DES_ECB(key = unshifted(newPwd[8]), data = oldPwd[8])`
    /// - Bytes `8..<16`: `DES_ECB(key = unshifted(oldPwd[8]), data = newPwd[8])`
    /// Both keys are strictly **UNSHIFTED** (`shiftLeft = false`). `"2-Way Randnum exchange"` is
    /// forbidden for `FPChangePassword` and clients MUST fall back to `"Randnum Exchange"`.
    static func encryptChangePassword(oldPassword: String, newPassword: String) throws -> Data {
        var oldKey = PasswordKeyPreparer.prepareKey(oldPassword, shiftLeft: false)
        var newKey = PasswordKeyPreparer.prepareKey(newPassword, shiftLeft: false)
        defer {
            _ = unsafe oldKey.withUnsafeMutableBytes { _ = unsafe $0.initializeMemory(as: UInt8.self, repeating: 0) }
            _ = unsafe newKey.withUnsafeMutableBytes { _ = unsafe $0.initializeMemory(as: UInt8.self, repeating: 0) }
        }
        return try encryptChangePasswordBlocks(oldBlock: oldKey, newBlock: newKey)
    }

    /// Build the 16-byte `FPChangePassword` `"Randnum Exchange"` `UserAuthInfo` from raw MacRoman password bytes.
    static func encryptChangePassword(oldPasswordBytes: [UInt8], newPasswordBytes: [UInt8]) throws -> Data {
        var oldBlock = Data(AFPWire.paddedPassword(oldPasswordBytes))
        var newBlock = Data(AFPWire.paddedPassword(newPasswordBytes))
        defer {
            _ = unsafe oldBlock.withUnsafeMutableBytes { _ = unsafe $0.initializeMemory(as: UInt8.self, repeating: 0) }
            _ = unsafe newBlock.withUnsafeMutableBytes { _ = unsafe $0.initializeMemory(as: UInt8.self, repeating: 0) }
        }
        return try encryptChangePasswordBlocks(oldBlock: oldBlock, newBlock: newBlock)
    }

    private static func encryptChangePasswordBlocks(oldBlock: Data, newBlock: Data) throws -> Data {
        do {
            // Block 0 (bytes 0..<8): old password encrypted with NEW password as unshifted DES key
            let encryptedOld = try DESEncryptor.encrypt(oldBlock, key: newBlock)
            // Block 1 (bytes 8..<16): new password encrypted with OLD password as unshifted DES key
            let encryptedNew = try DESEncryptor.encrypt(newBlock, key: oldBlock)
            var result = Data(capacity: 16)
            result.append(encryptedOld)
            result.append(encryptedNew)
            return result
        } catch let error as DESEncryptor.EncryptionError {
            switch error {
            case .encryptionFailed(let status):
                throw AuthError.encryptionFailed(status)
            default:
                throw AuthError.invalidData
            }
        }
    }
}
