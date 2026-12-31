// TrafficRegistryTests.swift
// The packet counters of each interface, kept for the Network Map.

import Testing
@testable import AppleTalkCore

@Suite("Packet counters of each interface")
struct TrafficRegistryTests {
    @Test("A new interface is counted even after many others, and one in use keeps its count")
    func manyInterfaces() {
        let registry = AppleTalkInterfaceTrafficRegistry()
        func record(_ interface: String) {
            registry.recordRx(interface: interface, sourceNetwork: 1, sourceNode: 2)
        }
        func count(_ interface: String) -> UInt64 {
            registry.snapshot(forInterface: interface).rxPackets
        }

        let others = AppleTalkInterfaceTrafficRegistry.maxTrackedInterfaces * 2
        for number in 0..<others {
            record("en0")
            record("aurp:\(number)")
        }

        #expect(count("aurp:\(others - 1)") == 1)
        #expect(count("en0") == UInt64(others))
        #expect(count("aurp:0") == 0, "The interface used least recently makes room")
    }
}
