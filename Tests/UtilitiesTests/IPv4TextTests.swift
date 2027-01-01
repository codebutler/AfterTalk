// IPv4TextTests.swift
// UtilitiesTests

import Testing
import Utilities

@Suite struct IPv4TextTests {
    @Test(arguments: [
        ("0.0.0.0", 0), ("192.168.1.10", 0xC0A8_010A), ("255.255.255.255", 0xFFFF_FFFF),
    ] as [(String, UInt32)])
    func bothWays(text: String, address: UInt32) {
        #expect(IPv4Text.parse(text) == address)
        #expect(IPv4Text.format(address) == text)
    }

    @Test func leadingZerosAreDecimal() {
        #expect(IPv4Text.parse("010.001.000.099") == 0x0A01_0063)
        // Refusing this one would hand it to the system's name lookup, which reads octal: another computer.
        #expect(IPv4Text.parse("192.168.000010.20") == 0xC0A8_0A14)
    }

    @Test func octetsAreInNetworkOrder() {
        #expect(IPv4Text.octets("10.1.2.3") == [10, 1, 2, 3])
        #expect(IPv4Text.octets("10.1.2") == nil)
    }

    @Test(arguments: [
        "", ".", "...", "1.2.3", "1.2.3.4.5", "1..2.3", "1.2.3.4.", ".1.2.3.4", "256.1.1.1", "1.2.3.999",
        "+1.2.3.4", "-1.2.3.4", " 1.2.3.4", "1.2.3.4 ", "0x1.2.3.4", "1,2,3,4", "::1", "localhost",
        "١.٢.٣.٤", "1.2.3.4\u{301}",
    ])
    func refuses(text: String) {
        #expect(IPv4Text.parse(text) == nil)
    }
}
