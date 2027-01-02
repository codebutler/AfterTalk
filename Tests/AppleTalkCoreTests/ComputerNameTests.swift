// ComputerNameTests.swift
// AppleTalkCoreTests

import Testing
@testable import AppleTalkCore

@Suite("The computer's name in all services")
struct ComputerNameTests {
    @Test("A host name loses its domain", arguments: [
        ("studio", "studio"), ("studio.local", "studio"), ("studio.example.com", "studio"),
        ("", "AfterTalk"), ("localhost", "AfterTalk"), ("localhost.localdomain", "AfterTalk"),
        ("3f9c01ab77de", "AfterTalk"), ("workstation1", "workstation1"),
    ])
    func hostNames(host: String, name: String) {
        #expect(ComputerName.name(ofHost: host) == name)
    }

    @Test("Names are trimmed, cut to 31 bytes and never empty")
    func fitted() {
        #expect(ComputerName.fitted("  Eric’s Mac mini \n") == "Eric’s Mac mini")
        #expect(ComputerName.fitted(" \n") == "AfterTalk")
        #expect(ComputerName.fitted(String(repeating: "A", count: 50)).count == 31)
        // 30 letters and a space: the space is not left at the end.
        #expect(ComputerName.fitted(String(repeating: "A", count: 30) + " B").count == 30)
        // MacRoman has one byte for each of these, UTF-8 has two.
        #expect(ComputerName.fitted(String(repeating: "é", count: 40)).count == 31)
    }

    @Test("A computer's zone has its name, except one that lookups take for other zones", arguments: [
        ("Eric’s Mac", "Eric’s Mac"), (" ", "AfterTalk"), ("*", "AfterTalk"), ("=", "AfterTalk"), ("≈", "AfterTalk"),
    ])
    func zones(name: String, zone: String) {
        #expect(ComputerName.zone(of: name) == zone)
    }

    @Test("A word added to a long name stays whole")
    func adding() {
        #expect(ComputerName.adding("NetBoot", to: "Studio") == "Studio NetBoot")
        let long = ComputerName.adding("NetBoot", to: String(repeating: "A", count: 31))
        #expect(long == String(repeating: "A", count: 23) + " NetBoot")
        #expect(long.utf8.count == ComputerName.maxBytes)
    }
}
