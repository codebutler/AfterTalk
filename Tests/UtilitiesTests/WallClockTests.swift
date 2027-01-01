// WallClockTests.swift
// UtilitiesTests

import Foundation
import Testing
@testable import Utilities

@Suite("Local time without a time zone")
struct WallClockTests {
    private let newYork = TimeZone(identifier: "America/New_York")!

    /// 2026: clocks go forward on March 8, 07:00 UTC, and back on November 1, 06:00 UTC.
    @Test("A clock reading and the moment it means fit together", arguments: [
        (1_768_478_400, -5), // 2026-01-15 12:00 UTC
        (1_784_116_800, -4), // 2026-07-15 12:00 UTC
        (1_772_953_199, -5), // 1 second before clocks go forward
        (1_772_953_200, -4),
        (1_793_512_800 - 3601, -4), // the last second that clocks show only once
        (1_793_512_800 + 3600, -5), // the first such second in winter time
    ] as [(Int, Int)])
    func roundTrip(moment: Int, hours: Int) {
        let date = Date(timeIntervalSince1970: TimeInterval(moment))
        let reading = newYork.clockReading(at: date)
        #expect(reading == TimeInterval(moment + hours * 3600))
        #expect(newYork.date(ofClockReading: reading) == date)
    }

    @Test("Where UTC is kept, nothing changes")
    func utc() {
        #expect(TimeZone.gmt.clockReading(at: Date(timeIntervalSince1970: 5)) == 5)
        #expect(TimeZone.gmt.date(ofClockReading: 5) == Date(timeIntervalSince1970: 5))
    }
}
