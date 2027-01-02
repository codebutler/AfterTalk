// ZoneSweepTests.swift
// AfterTalkGUITests

import Testing
@testable import AfterTalkGUI

@Suite("Searching the zones for the Network Map")
struct ZoneSweepTests {
    private let start = ContinuousClock.now

    private func server(_ name: String, node: UInt8 = 1) -> DiscoveredServer {
        DiscoveredServer(object: name, type: "AFPServer", zone: "B", network: 4000, node: node, socket: 250, interface: "eth0")
    }

    @Test("One zone at a time, open ones first, and then each one seldom")
    func zonePace() {
        var sweep = ZoneSweep()
        var asked: [(second: Int, zone: String)] = []
        for second in 0..<1_000 {
            let now = start + .seconds(second)
            if let zone = sweep.next(of: ["A", "B", "C"], open: ["C"], now: now) { asked.append((second, zone)) }
            #expect(sweep.next(of: ["A", "B", "C"], open: ["C"], now: now + .milliseconds(500)) == nil)
        }
        #expect(asked.prefix(3).map(\.zone) == ["C", "A", "B"])
        #expect(asked.count { $0.zone == "A" } == 6) // At 1, 11, 31, and then every 300 seconds.
        #expect(asked.count { $0.zone == "C" } > 30)
    }

    @Test("A device that stays silent disappears after three lookups")
    func silentDevice() {
        var sweep = ZoneSweep()
        #expect(sweep.searchedZones.isEmpty)
        for second in 0..<400 {
            let now = start + .seconds(second)
            guard sweep.next(of: ["B"], open: ["B"], now: now) != nil else { continue }
            sweep.add(server("Stays"), in: "b", now: now)
            if second == 0 { sweep.add(server("Leaves", node: 2), in: "B", now: now) }
            let names = sweep.entries(except: "*").map(\.object)
            #expect(names == (second < 90 ? ["Leaves", "Stays"] : ["Stays"]), "at \(second)")
        }
        #expect(sweep.entries(except: "B").isEmpty)
    }

    @Test("An empty zone counts as searched after the second lookup")
    func emptyZone() {
        var sweep = ZoneSweep()
        _ = sweep.next(of: ["A"], open: [], now: start)
        #expect(sweep.searchedZones.isEmpty)
        _ = sweep.next(of: ["A"], open: [], now: start + .seconds(10))
        #expect(sweep.searchedZones == ["A"])
        // A zone that the router no longer knows is forgotten.
        _ = sweep.next(of: ["B"], open: [], now: start + .seconds(20))
        #expect(sweep.searchedZones.isEmpty)
    }

    @Test("Made-up names fill only so much")
    func zoneLimits() {
        var sweep = ZoneSweep()
        _ = sweep.next(of: ["B"], open: [], now: start)
        for number in 0..<200 { sweep.add(server("\(number)"), in: "B", now: start) }
        #expect(sweep.entries(except: "*").count == NBPBrowseService.maxEntriesPerNode)
        sweep.add(server("x"), in: "Never asked", now: start)
        #expect(sweep.entries(except: "*").count == NBPBrowseService.maxEntriesPerNode)
    }
}
