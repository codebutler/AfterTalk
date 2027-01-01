// AFPServerClockTests.swift
// AFPProtocolTests

import Foundation
import Testing
@testable import AFPProtocol

/// *Inside AppleTalk, 2nd Ed.*, Ch. 13, "Date-time values".
@Suite("The clock of an AFP server")
struct AFPServerClockTests {
    private let newYork = TimeZone(identifier: "America/New_York")!
    private let january = Date(timeIntervalSince1970: 1_768_478_400) // 2026-01-15 12:00 UTC
    private let july = Date(timeIntervalSince1970: 1_784_116_800) // 2026-07-15 12:00 UTC

    @Test("A server that keeps UTC, a little slow, needs no change")
    func utcServer() {
        let clock = AFPServerClock(serverTime: january.addingTimeInterval(-70), now: january, machineType: "Macintosh", timeZone: newYork)
        #expect(clock.date(fromServer: july) == july)
        #expect(clock.serverDate(from: july) == july)
    }

    @Test("A Mac in this time zone keeps local time, also for dates in the other half of the year")
    func localServer() {
        let clock = AFPServerClock(serverTime: january.addingTimeInterval(-5 * 3600 + 20), now: january, machineType: "Macintosh", timeZone: newYork)
        #expect(clock.date(fromServer: january.addingTimeInterval(-5 * 3600)) == january)
        #expect(clock.date(fromServer: july.addingTimeInterval(-4 * 3600)) == july)
        #expect(clock.serverDate(from: july) == july.addingTimeInterval(-4 * 3600))
    }

    @Test("A server elsewhere, or with a wrong clock, is corrected by the difference")
    func otherServer() {
        let clock = AFPServerClock(serverTime: january.addingTimeInterval(5.5 * 3600), now: january, machineType: "Macintosh", timeZone: newYork)
        #expect(clock.date(fromServer: july.addingTimeInterval(5.5 * 3600)) == july)
        #expect(clock.serverDate(from: july) == july.addingTimeInterval(5.5 * 3600))
    }

    @Test("In London in winter, the kind of server tells local time and UTC apart", arguments: [
        ("Macintosh", -1), ("AfterTalk", 0), ("Netatalk3.1.18", 0),
    ])
    func londonInWinter(machineType: String, hours: Int) {
        let clock = AFPServerClock(
            serverTime: january, now: january, machineType: machineType, timeZone: TimeZone(identifier: "Europe/London")!)
        #expect(clock.date(fromServer: january) == january)
        #expect(clock.date(fromServer: july) == july.addingTimeInterval(Double(hours) * 3600))
        #expect(clock.serverDate(from: july.addingTimeInterval(Double(hours) * 3600)) == july)
    }

    @Test("The date that means never stays as it is")
    func never() {
        let never = AFPDateConverter.fromAFPTimestamp(0x8000_0000)
        let clock = AFPServerClock(serverTime: january.addingTimeInterval(3600), now: january, machineType: "Macintosh", timeZone: newYork)
        #expect(clock.date(fromServer: never) == never)
        #expect(clock.serverDate(from: never) == never)
    }
}
