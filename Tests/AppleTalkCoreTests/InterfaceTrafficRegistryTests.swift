// InterfaceTrafficRegistryTests.swift
// AppleTalkCoreTests
//
// The per-interface packet counters behind the Network Map.

import Testing
@testable import AppleTalkCore

@Suite("Traffic per interface")
struct InterfaceTrafficRegistryTests {
    @Test("A link opened after many others is counted, and only the oldest is forgotten")
    func countsLateInterfaces() {
        let registry = AppleTalkInterfaceTrafficRegistry()
        let limit = AppleTalkInterfaceTrafficRegistry.maxTrackedInterfaces
        for number in 0...limit {
            registry.recordRx(interface: "link\(number)", sourceNetwork: 1, sourceNode: 2)
        }
        #expect(registry.snapshot(forInterface: "link\(limit)").rxPackets == 1)
        #expect(registry.snapshot(forInterface: "link1").rxPackets == 1)
        #expect(registry.snapshot(forInterface: "link0").rxPackets == 0)
    }
}
