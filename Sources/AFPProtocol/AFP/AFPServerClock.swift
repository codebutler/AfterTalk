// AFPServerClock.swift
// AFPProtocol

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// The difference between a server's clock and this computer's.
///
/// An AFP date counts the seconds on the server's clock, and a classic Mac's clock runs on local time.
/// *Inside AppleTalk, 2nd Ed.*, Ch. 13, "Date-time values", has the workstation read the server's clock
/// after it logs in, take the difference off every date it reads, and add it to every date it sends.
struct AFPServerClock: Equatable, Sendable {
    /// How the server's clock differs from UTC.
    private enum Difference: Equatable {
        /// The server's clock is ahead of UTC by this many seconds.
        case fixed(TimeInterval)
        /// The server's clock shows the local time of this time zone.
        case localTime(TimeZone)
    }

    private let difference: Difference

    /// - Parameters:
    ///   - serverTime: What the server's clock showed, read as if it were UTC.
    ///   - now: The time at that moment.
    ///   - machineType: The kind of computer that the server says it is in `FPGetSrvrInfo`.
    ///   - timeZone: This computer's time zone.
    init(serverTime: Date, now: Date, machineType: String, timeZone: TimeZone = .current) {
        // Time zones differ by whole quarters of an hour. The rest is the time the answer took and a clock
        // that is a little off. It would give the same file another date in every session.
        let quarter: TimeInterval = 15 * 60
        let ahead = (serverTime.timeIntervalSince(now) / quarter).rounded() * quarter
        // In London in winter, local time and UTC are the same. Only the kind of computer tells which one
        // the server keeps: classic Macs call themselves "Macintosh", servers on Unix don't.
        let canBeLocal = ahead != 0 || machineType.hasPrefix("Macintosh")
        if canBeLocal, ahead == TimeInterval(timeZone.secondsFromGMT(for: now)) {
            // A date from the other half of the year gets the difference to UTC that applied then, so it reads the
            // same as on the Mac.
            difference = .localTime(timeZone)
        } else {
            difference = .fixed(ahead)
        }
    }

    /// The moment that a date from the server means.
    func date(fromServer date: Date) -> Date {
        guard !Self.meansNever(date) else { return date }
        switch difference {
        case .fixed(let ahead): return date.addingTimeInterval(-ahead)
        case .localTime(let timeZone): return timeZone.date(ofClockReading: date.timeIntervalSince1970)
        }
    }

    /// A date as the server's clock counts it, for sending.
    func serverDate(from date: Date) -> Date {
        guard !Self.meansNever(date) else { return date }
        switch difference {
        case .fixed(let ahead): return date.addingTimeInterval(ahead)
        case .localTime(let timeZone): return Date(timeIntervalSince1970: timeZone.clockReading(at: date))
        }
    }

    /// $80000000, "never", which a file that was not backed up has as its backup date.
    private static func meansNever(_ date: Date) -> Bool {
        AFPDateConverter.isZeroTimestamp(AFPDateConverter.toAFPTimestamp(date))
    }
}
