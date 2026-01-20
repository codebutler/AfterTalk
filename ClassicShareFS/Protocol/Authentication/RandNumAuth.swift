// RandNumAuth.swift
// ClassicShareFS
//
// Randnum Exchange authentication for AFP 2.1/2.2
// Uses DES encryption with password as key

import Foundation

#if canImport(CommonCrypto)
import CommonCrypto
#endif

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

        #if canImport(CommonCrypto)
        return try desEncryptCommonCrypto(data: data, key: key)
        #else
        return try desEncryptSoftware(data: data, key: key)
        #endif
    }

    #if canImport(CommonCrypto)
    private static func desEncryptCommonCrypto(data: Data, key: Data) throws -> Data {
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
            throw AuthError.encryptionFailed(Int32(status))
        }

        return outData
    }
    #endif

    #if !canImport(CommonCrypto)
    // Software DES implementation for Linux
    // This is a minimal implementation for AFP authentication only
    private static func desEncryptSoftware(data: Data, key: Data) throws -> Data {
        // DES initial permutation table
        let IP: [Int] = [
            58, 50, 42, 34, 26, 18, 10, 2,
            60, 52, 44, 36, 28, 20, 12, 4,
            62, 54, 46, 38, 30, 22, 14, 6,
            64, 56, 48, 40, 32, 24, 16, 8,
            57, 49, 41, 33, 25, 17, 9, 1,
            59, 51, 43, 35, 27, 19, 11, 3,
            61, 53, 45, 37, 29, 21, 13, 5,
            63, 55, 47, 39, 31, 23, 15, 7
        ]

        // DES final permutation table (inverse of IP)
        let FP: [Int] = [
            40, 8, 48, 16, 56, 24, 64, 32,
            39, 7, 47, 15, 55, 23, 63, 31,
            38, 6, 46, 14, 54, 22, 62, 30,
            37, 5, 45, 13, 53, 21, 61, 29,
            36, 4, 44, 12, 52, 20, 60, 28,
            35, 3, 43, 11, 51, 19, 59, 27,
            34, 2, 42, 10, 50, 18, 58, 26,
            33, 1, 41, 9, 49, 17, 57, 25
        ]

        // Expansion table
        let E: [Int] = [
            32, 1, 2, 3, 4, 5,
            4, 5, 6, 7, 8, 9,
            8, 9, 10, 11, 12, 13,
            12, 13, 14, 15, 16, 17,
            16, 17, 18, 19, 20, 21,
            20, 21, 22, 23, 24, 25,
            24, 25, 26, 27, 28, 29,
            28, 29, 30, 31, 32, 1
        ]

        // S-boxes
        let S: [[[UInt8]]] = [
            [[14,4,13,1,2,15,11,8,3,10,6,12,5,9,0,7],
             [0,15,7,4,14,2,13,1,10,6,12,11,9,5,3,8],
             [4,1,14,8,13,6,2,11,15,12,9,7,3,10,5,0],
             [15,12,8,2,4,9,1,7,5,11,3,14,10,0,6,13]],
            [[15,1,8,14,6,11,3,4,9,7,2,13,12,0,5,10],
             [3,13,4,7,15,2,8,14,12,0,1,10,6,9,11,5],
             [0,14,7,11,10,4,13,1,5,8,12,6,9,3,2,15],
             [13,8,10,1,3,15,4,2,11,6,7,12,0,5,14,9]],
            [[10,0,9,14,6,3,15,5,1,13,12,7,11,4,2,8],
             [13,7,0,9,3,4,6,10,2,8,5,14,12,11,15,1],
             [13,6,4,9,8,15,3,0,11,1,2,12,5,10,14,7],
             [1,10,13,0,6,9,8,7,4,15,14,3,11,5,2,12]],
            [[7,13,14,3,0,6,9,10,1,2,8,5,11,12,4,15],
             [13,8,11,5,6,15,0,3,4,7,2,12,1,10,14,9],
             [10,6,9,0,12,11,7,13,15,1,3,14,5,2,8,4],
             [3,15,0,6,10,1,13,8,9,4,5,11,12,7,2,14]],
            [[2,12,4,1,7,10,11,6,8,5,3,15,13,0,14,9],
             [14,11,2,12,4,7,13,1,5,0,15,10,3,9,8,6],
             [4,2,1,11,10,13,7,8,15,9,12,5,6,3,0,14],
             [11,8,12,7,1,14,2,13,6,15,0,9,10,4,5,3]],
            [[12,1,10,15,9,2,6,8,0,13,3,4,14,7,5,11],
             [10,15,4,2,7,12,9,5,6,1,13,14,0,11,3,8],
             [9,14,15,5,2,8,12,3,7,0,4,10,1,13,11,6],
             [4,3,2,12,9,5,15,10,11,14,1,7,6,0,8,13]],
            [[4,11,2,14,15,0,8,13,3,12,9,7,5,10,6,1],
             [13,0,11,7,4,9,1,10,14,3,5,12,2,15,8,6],
             [1,4,11,13,12,3,7,14,10,15,6,8,0,5,9,2],
             [6,11,13,8,1,4,10,7,9,5,0,15,14,2,3,12]],
            [[13,2,8,4,6,15,11,1,10,9,3,14,5,0,12,7],
             [1,15,13,8,10,3,7,4,12,5,6,11,0,14,9,2],
             [7,11,4,1,9,12,14,2,0,6,10,13,15,3,5,8],
             [2,1,14,7,4,10,8,13,15,12,9,0,3,5,6,11]]
        ]

        // Permutation table
        let P: [Int] = [
            16, 7, 20, 21, 29, 12, 28, 17,
            1, 15, 23, 26, 5, 18, 31, 10,
            2, 8, 24, 14, 32, 27, 3, 9,
            19, 13, 30, 6, 22, 11, 4, 25
        ]

        // PC1 - key permutation
        let PC1: [Int] = [
            57, 49, 41, 33, 25, 17, 9,
            1, 58, 50, 42, 34, 26, 18,
            10, 2, 59, 51, 43, 35, 27,
            19, 11, 3, 60, 52, 44, 36,
            63, 55, 47, 39, 31, 23, 15,
            7, 62, 54, 46, 38, 30, 22,
            14, 6, 61, 53, 45, 37, 29,
            21, 13, 5, 28, 20, 12, 4
        ]

        // PC2 - key compression
        let PC2: [Int] = [
            14, 17, 11, 24, 1, 5,
            3, 28, 15, 6, 21, 10,
            23, 19, 12, 4, 26, 8,
            16, 7, 27, 20, 13, 2,
            41, 52, 31, 37, 47, 55,
            30, 40, 51, 45, 33, 48,
            44, 49, 39, 56, 34, 53,
            46, 42, 50, 36, 29, 32
        ]

        // Key rotation schedule
        let rotations = [1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1]

        // Helper functions
        func getBit(_ data: [UInt8], _ pos: Int) -> UInt8 {
            let byteIndex = (pos - 1) / 8
            let bitIndex = 7 - ((pos - 1) % 8)
            return (data[byteIndex] >> bitIndex) & 1
        }

        func setBit(_ data: inout [UInt8], _ pos: Int, _ value: UInt8) {
            let byteIndex = (pos - 1) / 8
            let bitIndex = 7 - ((pos - 1) % 8)
            if value == 1 {
                data[byteIndex] |= (1 << bitIndex)
            } else {
                data[byteIndex] &= ~(1 << bitIndex)
            }
        }

        func permute(_ input: [UInt8], _ table: [Int], _ outputBits: Int) -> [UInt8] {
            var output = [UInt8](repeating: 0, count: (outputBits + 7) / 8)
            for i in 0..<table.count {
                let bit = getBit(input, table[i])
                setBit(&output, i + 1, bit)
            }
            return output
        }

        func leftRotate(_ input: UInt32, _ count: Int, _ bits: Int) -> UInt32 {
            let mask = UInt32((1 << bits) - 1)
            return ((input << count) | (input >> (bits - count))) & mask
        }

        // Convert data to bit array
        let dataBytes = Array(data)
        let keyBytes = Array(key)

        // Initial permutation
        var permuted = permute(dataBytes, IP, 64)

        // Split into left and right halves
        var L: UInt32 = 0
        var R: UInt32 = 0
        for i in 0..<32 {
            if getBit(permuted, i + 1) == 1 { L |= (1 << (31 - i)) }
            if getBit(permuted, i + 33) == 1 { R |= (1 << (31 - i)) }
        }

        // Generate subkeys
        let pc1Result = permute(keyBytes, PC1, 56)
        var C: UInt32 = 0
        var D: UInt32 = 0
        for i in 0..<28 {
            if getBit(pc1Result, i + 1) == 1 { C |= (1 << (27 - i)) }
            if getBit(pc1Result, i + 29) == 1 { D |= (1 << (27 - i)) }
        }

        var subkeys = [[UInt8]]()
        for round in 0..<16 {
            C = leftRotate(C, rotations[round], 28)
            D = leftRotate(D, rotations[round], 28)

            var cd = [UInt8](repeating: 0, count: 7)
            for i in 0..<28 {
                if (C >> (27 - i)) & 1 == 1 { setBit(&cd, i + 1, 1) }
                if (D >> (27 - i)) & 1 == 1 { setBit(&cd, i + 29, 1) }
            }

            subkeys.append(permute(cd, PC2, 48))
        }

        // 16 rounds
        for round in 0..<16 {
            let prevL = L
            L = R

            // Expand R to 48 bits
            var rBytes = [UInt8](repeating: 0, count: 4)
            for i in 0..<32 {
                if (R >> (31 - i)) & 1 == 1 { setBit(&rBytes, i + 1, 1) }
            }
            let expanded = permute(rBytes, E, 48)

            // XOR with subkey
            var xored = [UInt8](repeating: 0, count: 6)
            for i in 0..<6 {
                xored[i] = expanded[i] ^ subkeys[round][i]
            }

            // S-box substitution
            var sboxResult: UInt32 = 0
            for i in 0..<8 {
                let bitOffset = i * 6
                let byteIndex = bitOffset / 8
                let bitIndex = bitOffset % 8

                var sixBits: UInt8 = 0
                for j in 0..<6 {
                    let pos = bitOffset + j
                    let byte = pos / 8
                    let bit = 7 - (pos % 8)
                    if (xored[byte] >> bit) & 1 == 1 {
                        sixBits |= (1 << (5 - j))
                    }
                }

                let row = Int(((sixBits >> 5) & 1) << 1 | (sixBits & 1))
                let col = Int((sixBits >> 1) & 0xF)
                let sboxValue = S[i][row][col]
                sboxResult |= UInt32(sboxValue) << (28 - i * 4)
            }

            // P permutation
            var sboxBytes = [UInt8](repeating: 0, count: 4)
            for i in 0..<32 {
                if (sboxResult >> (31 - i)) & 1 == 1 { setBit(&sboxBytes, i + 1, 1) }
            }
            let pResult = permute(sboxBytes, P, 32)

            var pValue: UInt32 = 0
            for i in 0..<32 {
                if getBit(pResult, i + 1) == 1 { pValue |= (1 << (31 - i)) }
            }

            R = prevL ^ pValue
        }

        // Final swap and permutation
        var preOutput = [UInt8](repeating: 0, count: 8)
        for i in 0..<32 {
            if (R >> (31 - i)) & 1 == 1 { setBit(&preOutput, i + 1, 1) }
            if (L >> (31 - i)) & 1 == 1 { setBit(&preOutput, i + 33, 1) }
        }

        let output = permute(preOutput, FP, 64)
        return Data(output)
    }
    #endif

    enum AuthError: Error, LocalizedError {
        case invalidChallenge
        case invalidData
        case encryptionFailed(Int32)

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
            #if canImport(Security)
            _ = SecRandomCopyBytes(kSecRandomDefault, 8, &bytes)
            #else
            // Linux: use /dev/urandom
            if let urandom = FileHandle(forReadingAtPath: "/dev/urandom") {
                let data = urandom.readData(ofLength: 8)
                if data.count == 8 {
                    bytes = Array(data)
                }
                urandom.closeFile()
            }
            #endif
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
