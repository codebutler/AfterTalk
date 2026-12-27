// DESEncryptor.swift
// AfterTalk
//
// DES encryption for AFP Randnum authentication
// Provides a clean interface over platform-specific implementations

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// DES encryption for AFP authentication
public enum DESEncryptor {

    /// Error types for DES operations
    public enum EncryptionError: Error, LocalizedError {
        case invalidDataSize
        case invalidKeySize
        case encryptionFailed(Int32)

        public var errorDescription: String? {
            switch self {
            case .invalidDataSize:
                return "Data must be exactly 8 bytes for DES encryption"
            case .invalidKeySize:
                return "Key must be exactly 8 bytes for DES encryption"
            case .encryptionFailed(let status):
                return "DES encryption failed with status \(status)"
            }
        }
    }

    /// Encrypt 8 bytes of data using DES ECB mode
    /// - Parameters:
    ///   - data: 8 bytes of data to encrypt
    ///   - key: 8-byte DES key
    /// - Returns: 8 bytes of encrypted data
    /// - Throws: EncryptionError if inputs are invalid or encryption fails
    public static func encrypt(_ data: Data, key: Data) throws -> Data {
        guard data.count == 8 else {
            throw EncryptionError.invalidDataSize
        }
        guard key.count == 8 else {
            throw EncryptionError.invalidKeySize
        }

        #if canImport(CommonCrypto)
        return try encryptCommonCrypto(data: data, key: key)
        #else
        return try encryptSoftware(data: data, key: key)
        #endif
    }

    /// Decrypt 8 bytes of data using DES ECB mode
    /// - Parameters:
    ///   - data: 8 bytes of encrypted data
    ///   - key: 8-byte DES key
    /// - Returns: 8 bytes of decrypted data
    /// - Throws: EncryptionError if inputs are invalid or decryption fails
    public static func decrypt(_ data: Data, key: Data) throws -> Data {
        guard data.count == 8 else {
            throw EncryptionError.invalidDataSize
        }
        guard key.count == 8 else {
            throw EncryptionError.invalidKeySize
        }

        #if canImport(CommonCrypto)
        return try decryptCommonCrypto(data: data, key: key)
        #else
        return try decryptSoftware(data: data, key: key)
        #endif
    }

    // MARK: - CommonCrypto Implementation (macOS/iOS)

    #if canImport(CommonCrypto)
    private static func encryptCommonCrypto(data: Data, key: Data) throws -> Data {
        var outLength = 0
        var outData = Data(count: 8)

        let status = unsafe outData.withUnsafeMutableBytes { outBuffer in
            unsafe data.withUnsafeBytes { dataBuffer in
                unsafe key.withUnsafeBytes { keyBuffer in
                    unsafe CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmDES),
                        CCOptions(kCCOptionECBMode),
                        keyBuffer.baseAddress,
                        kCCKeySizeDES,
                        nil,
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
            throw EncryptionError.encryptionFailed(status)
        }

        return outData
    }

    private static func decryptCommonCrypto(data: Data, key: Data) throws -> Data {
        var outLength = 0
        var outData = Data(count: 8)

        let status = unsafe outData.withUnsafeMutableBytes { outBuffer in
            unsafe data.withUnsafeBytes { dataBuffer in
                unsafe key.withUnsafeBytes { keyBuffer in
                    unsafe CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmDES),
                        CCOptions(kCCOptionECBMode),
                        keyBuffer.baseAddress,
                        kCCKeySizeDES,
                        nil,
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
            throw EncryptionError.encryptionFailed(status)
        }

        return outData
    }
    #endif

    // MARK: - Software Implementation (Linux)

    // Compiled everywhere (used where CommonCrypto is absent: Linux, WASI)
    // so native tests can check it against CommonCrypto.
    static func encryptSoftware(data: Data, key: Data) throws -> Data {
        return try performDES(data: data, key: key, encrypt: true)
    }

    static func decryptSoftware(data: Data, key: Data) throws -> Data {
        return try performDES(data: data, key: key, encrypt: false)
    }

    private static func performDES(data: Data, key: Data, encrypt: Bool) throws -> Data {
        // Software DES implementation - same tables as in RandNumAuth.swift
        // This is a minimal implementation for AFP authentication only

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
            32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9,
            8, 9, 10, 11, 12, 13, 12, 13, 14, 15, 16, 17,
            16, 17, 18, 19, 20, 21, 20, 21, 22, 23, 24, 25,
            24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1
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

        // P permutation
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

        let rotations = [1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1]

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

        let dataBytes = Array(data)
        let keyBytes = Array(key)

        // Initial permutation
        let permuted = permute(dataBytes, IP, 64)

        // Split into halves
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

        // For decryption, use subkeys in reverse order
        if !encrypt {
            subkeys.reverse()
        }

        // 16 rounds
        for round in 0..<16 {
            let prevL = L
            L = R

            var rBytes = [UInt8](repeating: 0, count: 4)
            for i in 0..<32 {
                if (R >> (31 - i)) & 1 == 1 { setBit(&rBytes, i + 1, 1) }
            }
            let expanded = permute(rBytes, E, 48)

            var xored = [UInt8](repeating: 0, count: 6)
            for i in 0..<6 {
                xored[i] = expanded[i] ^ subkeys[round][i]
            }

            var sboxResult: UInt32 = 0
            for i in 0..<8 {
                let bitOffset = i * 6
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
}

// MARK: - Two-Way Auth Verifier

/// Verifies server response in Two-Way Randnum authentication
public enum TwoWayAuthVerifier {

    /// Verify the server's response in two-way randnum exchange
    /// - Parameters:
    ///   - serverResponse: 8-byte encrypted response from server
    ///   - clientChallenge: Our 8-byte challenge that was sent to server
    ///   - key: The DES key (prepared with shift for 2-Way)
    /// - Returns: true if server's response is valid
    /// - Throws: If encryption fails
    public static func verifyResponse(
        _ serverResponse: Data,
        clientChallenge: Data,
        key: Data
    ) throws -> Bool {
        guard serverResponse.count == 8 else { return false }
        // Server should have encrypted our challenge with the same key
        let expected = try DESEncryptor.encrypt(clientChallenge, key: key)
        guard expected.count == 8 else { return false }
        // Constant-time comparison
        var diff: UInt8 = 0
        for i in 0..<8 {
            diff |= serverResponse[serverResponse.startIndex + i] ^ expected[expected.startIndex + i]
        }
        return diff == 0
    }
}
