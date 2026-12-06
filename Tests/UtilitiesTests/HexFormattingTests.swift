// HexFormattingTests.swift
// Tests
//
// The printf-free helpers must print what `String(format:)` printed.

import Foundation
import Testing
@testable import Utilities

@Suite struct HexFormattingTests {
    @Test func integersMatchPrintf() {
        let values: [UInt32] = [0, 1, 0x0A, 0xAB, 0xBEEF, 0x1234, 0xDEADBEEF]
        for value in values {
            #expect(value.hex(2) == String(format: "%02X", value))
            #expect(value.hex(4) == String(format: "%04X", value))
            #expect(value.hex(8) == String(format: "%08X", value))
            #expect(value.hex(2, uppercase: false) == String(format: "%02x", value))
        }
        #expect(UInt8(10).hex() == "0A")
        #expect(Int16(-1).hex(4) == "FFFF")
        #expect(Int32(-2).hex(8) == "FFFFFFFE")
    }

    @Test func bytes() {
        #expect([UInt8]([0x0A, 0xFF, 0x00]).hex(separator: " ") == "0A FF 00")
        #expect(Data([0xAB, 0xCD]).hex(uppercase: false) == "abcd")
    }

    @Test func fixedMatchesPrintf() {
        let values: [Double] = [0, 0.04, 0.05, 0.25, 1.5, 2.5, 12.0, 1023.95, 1536.0 / 1024, -3.25, -0.04, 99.99, 0.15, 0.35, 1.45]
        for value in values {
            #expect(value.fixed(1) == String(format: "%.1f", value), "\(value)")
            #expect(value.fixed(0) == String(format: "%.0f", value), "\(value)")
        }
    }
}
