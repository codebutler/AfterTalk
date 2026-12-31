// InterfaceTrafficRegistryTests.swift
// AppleTalkCoreTests
//
// The per-interface traffic counts behind the Network Map.

import Testing
@testable import AppleTalkCore

@Suite("Interface traffic registry")
struct InterfaceTrafficRegistryTests {
    @Test("A new interface replaces the one that has been quiet longest")
    func newInterfaceReplacesTheQuietest() {
        let registry = AppleTalkInterfaceTrafficRegistry()
        let limit = AppleTalkInterfaceTrafficRegistry.maxTrackedInterfaces
        func record(_ index: Int) {
            registry.recordRx(interface: "aurp://\(index)", sourceNetwork: 1, sourceNode: 2)
        }
        func received(_ index: Int) -> UInt64 {
            registry.snapshot(forInterface: "aurp://\(index)").rxPackets
        }

        for index in 0..<limit { record(index) }
        record(0) // Interface 1 is now the one that has been quiet longest.
        record(limit)

        #expect(received(limit) == 1)
        #expect(received(1) == 0)
        #expect(received(0) == 2)
        #expect((2..<limit).allSatisfy { received($0) == 1 })
    }
}
