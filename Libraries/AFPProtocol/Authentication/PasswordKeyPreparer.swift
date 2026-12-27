// PasswordKeyPreparer.swift
// AfterTalk
//
// Pure functions for preparing passwords as DES keys
// These functions are network-independent and fully testable

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Pure functions for preparing passwords as DES keys for AFP authentication
public enum PasswordKeyPreparer {

    /// Prepare a password string as a DES key
    /// - Parameters:
    ///   - password: The user's password
    ///   - shiftLeft: For 2-Way Randnum UAM, each byte must be shifted left 1 bit
    /// - Returns: 8-byte DES key
    ///
    /// Key preparation process:
    /// 1. Convert to MacRoman encoding (Classic Mac OS native encoding)
    /// 2. Take up to 8 characters
    /// 3. Pad with nulls to 8 bytes
    /// 4. Optionally shift each byte left 1 bit (for 2-Way Randnum)
    ///
    /// Note: The left shift for 2-Way Randnum simulates the 68000 LSL instruction
    /// per AFP 2.1 spec. This makes the high-order bit ignored.
    public static func prepareKey(_ password: String, shiftLeft: Bool = false) -> Data {
        // Convert to MacRoman (Classic Mac OS encoding)
        var keyBytes: [UInt8]
        if let macRoman = MacRomanCodec.encode(password) {
            keyBytes = Array(macRoman.prefix(8))
        } else {
            // Fallback to UTF-8 if MacRoman conversion fails
            keyBytes = Array(password.utf8.prefix(8))
        }

        // Pad to 8 bytes with nulls
        while keyBytes.count < 8 {
            keyBytes.append(0)
        }

        // For 2-Way Randnum: shift each byte left one bit
        // This simulates the 68000 LSL instruction per AFP 2.1 spec
        if shiftLeft {
            for i in 0..<keyBytes.count {
                keyBytes[i] = keyBytes[i] << 1
            }
        }

        return Data(keyBytes)
    }

    /// Prepare a password for regular Randnum Exchange (no shift)
    public static func prepareRegularKey(_ password: String) -> Data {
        return prepareKey(password, shiftLeft: false)
    }

    /// Prepare a password for 2-Way Randnum Exchange (with shift)
    public static func prepareTwoWayKey(_ password: String) -> Data {
        return prepareKey(password, shiftLeft: true)
    }

    /// Validate that a key is the correct size for DES
    public static func isValidKeySize(_ key: Data) -> Bool {
        return key.count == 8
    }

    /// Example of the bit shift transformation:
    /// Input:  "password" = [0x70, 0x61, 0x73, 0x73, 0x77, 0x6f, 0x72, 0x64]
    /// Output: (shifted)  = [0xe0, 0xc2, 0xe6, 0xe6, 0xee, 0xde, 0xe4, 0xc8]
    public static var shiftExample: (input: Data, output: Data) {
        let input = Data([0x70, 0x61, 0x73, 0x73, 0x77, 0x6f, 0x72, 0x64])
        let output = Data([0xe0, 0xc2, 0xe6, 0xe6, 0xee, 0xde, 0xe4, 0xc8])
        return (input, output)
    }
}
