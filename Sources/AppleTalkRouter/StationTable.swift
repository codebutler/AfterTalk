// StationTable.swift
// AppleTalkRouter
//
// The hardware addresses of the stations on one cable.

import AppleTalkCore

/// Hardware addresses of the nodes on a cable, learned from AARP and from the frames they send.
///
/// This is the Address Mapping Table (*Inside AppleTalk, 2nd Ed.*, Ch. 2, pp. 2-9 to 2-11), limited in size and age.
///
/// Anyone on the cable can send frames with made-up source addresses, so the table holds two
/// generations. When the current one is full or old it becomes the previous one, and the previous one is
/// dropped. A station that is still in use moves to the current one with its next frame.
struct StationTable<Station: Hashable & Sendable>: Sendable {
    /// Stations in one generation. A cable has at most 253 nodes for each network number.
    static var capacity: Int { 1_024 }
    /// Longest time in one generation. AARP asks implementations to age entries (p. 2-10).
    static var lifetime: Duration { .seconds(300) }

    private var current: [Station: MacAddress] = [:]
    private var previous: [Station: MacAddress] = [:]
    private var started: ContinuousClock.Instant = .now

    var count: Int { current.count + previous.keys.count { current[$0] == nil } }

    func address(of station: Station) -> MacAddress? {
        current[station] ?? previous[station]
    }

    mutating func learn(_ station: Station, at address: MacAddress, now: ContinuousClock.Instant = .now) {
        if now - started >= Self.lifetime || (current.count >= Self.capacity && current[station] == nil) {
            previous = current
            current = [:]
            started = now
        }
        current[station] = address
    }

    mutating func forget(_ station: Station) {
        current[station] = nil
        previous[station] = nil
    }
}
