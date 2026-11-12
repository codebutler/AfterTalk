// MacRomanTableTests.swift
// Tests
//
// MacRomanCodec is table-driven on every platform, because swift-foundation's
// `.macOSRoman` outside Darwin maps the high half wrongly (é became 0xBC,
// not 0x8E, on the Swift 6.4.2 WASI SDK). These pin the table: known answers
// everywhere, and byte-for-byte agreement with Darwin's encoding where it
// exists.

import Foundation
import Testing
@testable import Utilities

@Suite struct MacRomanTableTests {
    @Test func knownAnswers() {
        #expect(MacRomanCodec.encode("Café™π") == Data([0x43, 0x61, 0x66, 0x8E, 0xAA, 0xB9]))
        #expect(MacRomanCodec.decode(Data([0x43, 0x61, 0x66, 0x8E, 0xAA, 0xB9])) == "Café™π")
        #expect(MacRomanCodec.encode("\u{F8FF}") == Data([0xF0]))  // the Apple logo
    }

    @Test func everyByteRoundTrips() {
        for byte in UInt8.min...UInt8.max {
            let text = MacRomanCodec.decode(Data([byte]))
            #expect(text != nil, "byte \(byte)")
            #expect(text.flatMap(MacRomanCodec.encode) == Data([byte]), "byte \(byte)")
        }
    }

    #if canImport(Darwin)
    @Test func matchesDarwinForEveryByte() {
        for byte in UInt8.min...UInt8.max {
            let darwin = String(data: Data([byte]), encoding: .macOSRoman)
            #expect(MacRomanCodec.decode(Data([byte])) == darwin, "byte \(byte)")
            if let darwin {
                #expect(MacRomanCodec.encode(darwin) == darwin.data(using: .macOSRoman), "byte \(byte)")
            }
        }
    }
    #endif
}
