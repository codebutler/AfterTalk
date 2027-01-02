// AFPDateConverter.swift
// AfterTalk
//
// Pure date conversion functions for AFP protocol
// AFP uses seconds since 2000-01-01 00:00:00 UTC

import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Converts dates between AFP, which counts seconds from 1 January 2000, and Foundation.
public enum AFPDateConverter {

    /// AFP epoch: January 1, 2000, 00:00:00 UTC
    /// This is 946,684,800 seconds after Unix epoch (1970-01-01)
    public static let afpEpoch: TimeInterval = 946_684_800

    /// Convert an AFP timestamp to a Date
    /// - Parameter timestamp: Seconds since AFP epoch (2000-01-01), signed 32-bit
    /// - Returns: Corresponding Date
    public static func fromAFPTimestamp(_ timestamp: UInt32) -> Date {
        let afpEpochDate = Date(timeIntervalSince1970: afpEpoch)
        // AFP timestamps are signed - allow negative values for dates before 2000
        let signedTimestamp = Int32(bitPattern: timestamp)
        return afpEpochDate.addingTimeInterval(TimeInterval(signedTimestamp))
    }

    /// Convert a Date to AFP timestamp (clamped to valid Int32 range to prevent traps on extreme dates)
    /// - Parameter date: The date to convert
    /// - Returns: Seconds since AFP epoch as unsigned 32-bit
    public static func toAFPTimestamp(_ date: Date) -> UInt32 {
        let interval = date.timeIntervalSince1970 - afpEpoch
        guard interval.isFinite else {
            return zeroTimestamp
        }
        let minVal = TimeInterval(Int32.min)
        let maxVal = TimeInterval(Int32.max)
        let clamped = min(max(interval, minVal), maxVal)
        return UInt32(bitPattern: Int32(clamped))
    }

    /// Check if a date is within the valid AFP timestamp range
    /// - Parameter date: Date to check
    /// - Returns: true if date can be represented as AFP timestamp
    public static func isValidAFPDate(_ date: Date) -> Bool {
        let interval = date.timeIntervalSince1970 - afpEpoch
        return interval >= TimeInterval(Int32.min) && interval <= TimeInterval(Int32.max)
    }

    /// AFP "zero" date (represents no date or invalid date)
    /// This is 0x80000000 as unsigned, which is Int32.min as signed
    public static let zeroTimestamp: UInt32 = 0x80000000

    /// Check if timestamp represents "no date"
    public static func isZeroTimestamp(_ timestamp: UInt32) -> Bool {
        return timestamp == zeroTimestamp
    }
}

// MARK: - Date Extension

extension Date {
    /// Create a Date from AFP time (seconds since Jan 1, 2000 00:00:00 UTC)
    public init(afpTimestamp: UInt32) {
        self = AFPDateConverter.fromAFPTimestamp(afpTimestamp)
    }

    /// Convert to AFP timestamp
    public var afpTimestamp: UInt32 {
        return AFPDateConverter.toAFPTimestamp(self)
    }
}

// Note: Date.init(parsingAFPTimestamp:) is defined in Utilities/MacRomanParsing.swift
