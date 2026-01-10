// RandNumAuth.swift
// ClassicShareFS
//
// Randnum Exchange authentication for AFP 2.1/2.2
// Uses DES encryption with password as key

import Foundation
import CommonCrypto

/// Randnum Exchange authentication for Classic Mac OS AFP servers
/// This is the primary secure authentication method for System 7/8/9
enum RandNumAuth {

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

        // Prepare password as DES key (8 bytes, null-padded)
        // For 2-Way Randnum, shift each byte left per AFP 2.1 spec
        let keyData = preparePasswordKey(password, shiftLeft: shiftKey)

        // DES encrypt the challenge
        let encrypted = try desEncrypt(data: challenge, key: keyData)

        return encrypted
    }

    /// Prepare a password string as a DES key
    /// - Takes up to 8 characters
    /// - Pads with nulls if shorter
    /// - Uses MacRoman encoding for consistency with Classic Mac OS
    /// - shiftLeft: For 2-Way Randnum UAM, each byte must be shifted left 1 bit (68000 LSL instruction)
    ///   per AFP 2.1 spec. Regular Randnum Exchange uses the password without change.
    private static func preparePasswordKey(_ password: String, shiftLeft: Bool = false) -> Data {
        // Convert to MacRoman (Classic Mac OS encoding)
        var keyBytes: [UInt8]
        if let macRoman = password.data(using: .macOSRoman) {
            keyBytes = Array(macRoman.prefix(8))
        } else {
            // Fallback to UTF-8
            keyBytes = Array(password.utf8.prefix(8))
        }

        // Pad to 8 bytes with nulls
        while keyBytes.count < 8 {
            keyBytes.append(0)
        }

        // For 2-Way Randnum: shift each byte left one bit (68000 LSL instruction)
        // This makes the high-order bit ignored, per AFP 2.1 spec
        if shiftLeft {
            for i in 0..<keyBytes.count {
                keyBytes[i] = keyBytes[i] << 1
            }
        }

        return Data(keyBytes)
    }

    /// Perform DES encryption (ECB mode)
    /// - Parameters:
    ///   - data: 8 bytes of data to encrypt
    ///   - key: 8-byte DES key
    /// - Returns: 8 bytes of encrypted data
    private static func desEncrypt(data: Data, key: Data) throws -> Data {
        guard data.count == 8, key.count == 8 else {
            throw AuthError.invalidData
        }

        var outLength = 0
        var outData = Data(count: 8)

        let status = outData.withUnsafeMutableBytes { outBuffer in
            data.withUnsafeBytes { dataBuffer in
                key.withUnsafeBytes { keyBuffer in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmDES),
                        CCOptions(kCCOptionECBMode),  // ECB mode, no padding
                        keyBuffer.baseAddress,
                        kCCKeySizeDES,
                        nil,  // No IV for ECB
                        dataBuffer.baseAddress,
                        8,
                        outBuffer.baseAddress,
                        8,
                        &outLength
                    )
                }
            }
        }

        guard status == kCCSuccess else {
            throw AuthError.encryptionFailed(status)
        }

        return outData
    }

    enum AuthError: Error, LocalizedError {
        case invalidChallenge
        case invalidData
        case encryptionFailed(CCCryptorStatus)

        var errorDescription: String? {
            switch self {
            case .invalidChallenge:
                return "Invalid challenge from server (expected 8 bytes)"
            case .invalidData:
                return "Invalid data for encryption"
            case .encryptionFailed(let status):
                return "DES encryption failed with status \(status)"
            }
        }
    }
}

// MARK: - Two-Way Randnum Exchange (AFP 2.2)

extension RandNumAuth {
    /// Two-way Randnum Exchange for AFP 2.2
    /// This provides mutual authentication - both client and server prove identity
    ///
    /// Flow:
    /// 1. Client sends: FPLogin with "2-Way Randnum"
    /// 2. Server sends: 8-byte random challenge
    /// 3. Client sends: encrypted server challenge + client's own 8-byte challenge
    /// 4. Server sends: encrypted client challenge
    /// 5. Client verifies server's response

    struct TwoWaySession {
        let clientChallenge: Data

        init() {
            // Generate 8 random bytes for our challenge
            var bytes = [UInt8](repeating: 0, count: 8)
            _ = SecRandomCopyBytes(kSecRandomDefault, 8, &bytes)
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

        return serverResponse == expected
    }
}
