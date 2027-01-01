// WallClock.swift
// Utilities

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Converts between points in time and the local time that classic Macs and MS-DOS store.
///
/// HFS, MacBinary and StuffIt dates count the seconds shown by the Mac's own clock, which runs on
/// local time and knows no time zone (*Inside Macintosh: Files*, Ch. 2; *Operating System
/// Utilities*, Ch. 4). The dates of a ZIP entry are local time too (PKWARE APPNOTE, section 4.4.6).
/// A "clock reading" here is such a date, in seconds since 1970-01-01 00:00 on that clock.
extension TimeZone {
    /// The moment at which clocks in this time zone show `reading`.
    ///
    /// When clocks are put back, one hour is shown twice; this returns one of the two moments.
    public func date(ofClockReading reading: TimeInterval) -> Date {
        // The difference to UTC depends on the moment that is looked for. The first guess is off by a
        // few hours at most, so only a guess across a clock change needs the second step.
        let guess = Date(timeIntervalSince1970: reading)
        let nearby = guess.addingTimeInterval(-TimeInterval(secondsFromGMT(for: guess)))
        return guess.addingTimeInterval(-TimeInterval(secondsFromGMT(for: nearby)))
    }

    /// What clocks in this time zone show at `date`.
    public func clockReading(at date: Date) -> TimeInterval {
        date.timeIntervalSince1970 + TimeInterval(secondsFromGMT(for: date))
    }
}
