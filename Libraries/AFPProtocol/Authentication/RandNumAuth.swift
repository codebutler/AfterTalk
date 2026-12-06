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
            _ = keyData.withUnsafeMutableBytes { buf in
                buf.initializeMemory(as: UInt8.self, repeating: 0)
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
            if SecRandomCopyBytes(kSecRandomDefault, 8, &bytes) == errSecSuccess {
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
}
