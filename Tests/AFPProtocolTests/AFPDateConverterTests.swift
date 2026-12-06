// AFPDateConverterTests.swift
// AfterTalk Tests
//
// Tests for AFP date conversion

import Testing
import Foundation
@testable import AFPProtocol

@Suite("AFP Date Converter Tests")
struct AFPDateConverterTests {

    // MARK: - Constants Tests

    @Test("AFP epoch is correct")
    func afpEpochCorrect() {
        let epoch = Date(timeIntervalSince1970: AFPDateConverter.afpEpoch)

        // 2000-01-01 00:00:00 UTC
        var components = DateComponents()
        components.year = 2000
        components.month = 1
        components.day = 1
        components.hour = 0
        components.minute = 0
        components.second = 0
        components.timeZone = TimeZone(identifier: "UTC")

        let calendar = Calendar(identifier: .gregorian)
        let expected = calendar.date(from: components)!

        #expect(abs(epoch.timeIntervalSince(expected)) < 1)
    }

    // MARK: - From Timestamp Tests

    @Test("Convert zero timestamp to AFP epoch")
    func convertZeroTimestamp() {
        let date = AFPDateConverter.fromAFPTimestamp(0)
        let epochDate = Date(timeIntervalSince1970: AFPDateConverter.afpEpoch)

        #expect(abs(date.timeIntervalSince(epochDate)) < 1)
    }

    @Test("Convert positive timestamp")
    func convertPositiveTimestamp() {
        // 1 hour after epoch
        let date = AFPDateConverter.fromAFPTimestamp(3600)
        let expectedInterval = AFPDateConverter.afpEpoch + 3600

        #expect(abs(date.timeIntervalSince1970 - expectedInterval) < 1)
    }

    @Test("Convert negative timestamp (date before 2000)")
    func convertNegativeTimestamp() {
        // 1 year before epoch (approximately)
        let negativeSeconds: UInt32 = UInt32(bitPattern: Int32(-31536000))  // ~-1 year
        let date = AFPDateConverter.fromAFPTimestamp(negativeSeconds)

        // 1999-01-01 00:00 UTC. AFP times are UTC, so read the year in UTC:
        // in a zone west of UTC this instant is still 1998.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let year = calendar.component(.year, from: date)
        #expect(year == 1999)
    }

    @Test("Clamp extreme dates instead of trapping Int32 overflow")
    func clampExtremeDates() {
        let distantFuture = Date.distantFuture
        let distantPast = Date.distantPast
        #expect(Int32(bitPattern: AFPDateConverter.toAFPTimestamp(distantFuture)) == Int32.max)
        #expect(Int32(bitPattern: AFPDateConverter.toAFPTimestamp(distantPast)) == Int32.min)
    }

    // MARK: - To Timestamp Tests

    @Test("Convert AFP epoch to zero timestamp")
    func convertEpochToTimestamp() {
        let epochDate = Date(timeIntervalSince1970: AFPDateConverter.afpEpoch)
        let timestamp = AFPDateConverter.toAFPTimestamp(epochDate)

        #expect(timestamp == 0)
    }

    @Test("Convert future date to positive timestamp")
    func convertFutureDateToTimestamp() {
        // 1 day after epoch
        let futureDate = Date(timeIntervalSince1970: AFPDateConverter.afpEpoch + 86400)
        let timestamp = AFPDateConverter.toAFPTimestamp(futureDate)

        #expect(timestamp == 86400)
    }

    @Test("Convert past date to negative timestamp")
    func convertPastDateToTimestamp() {
        // 1 day before epoch
        let pastDate = Date(timeIntervalSince1970: AFPDateConverter.afpEpoch - 86400)
        let timestamp = AFPDateConverter.toAFPTimestamp(pastDate)
        let signedTimestamp = Int32(bitPattern: timestamp)

        #expect(signedTimestamp == -86400)
    }

    // MARK: - Round Trip Tests

    @Test("Round trip conversion preserves date")
    func roundTripPreservesDate() {
        let original = Date()
        let timestamp = AFPDateConverter.toAFPTimestamp(original)
        let recovered = AFPDateConverter.fromAFPTimestamp(timestamp)

        // Should be within 1 second (timestamp has second resolution)
        #expect(abs(original.timeIntervalSince(recovered)) < 1)
    }

    @Test("Round trip for year 2010")
    func roundTrip2010() {
        // 2010-06-15 12:30:00 UTC
        var components = DateComponents()
        components.year = 2010
        components.month = 6
        components.day = 15
        components.hour = 12
        components.minute = 30
        components.second = 0
        components.timeZone = TimeZone(identifier: "UTC")

        let calendar = Calendar(identifier: .gregorian)
        let original = calendar.date(from: components)!

        let timestamp = AFPDateConverter.toAFPTimestamp(original)
        let recovered = AFPDateConverter.fromAFPTimestamp(timestamp)

        #expect(abs(original.timeIntervalSince(recovered)) < 1)
    }

    // MARK: - Validity Tests

    @Test("Valid date check for normal dates")
    func validDateNormalDates() {
        let now = Date()
        #expect(AFPDateConverter.isValidAFPDate(now))

        let year2010 = Date(timeIntervalSince1970: 1276608600)
        #expect(AFPDateConverter.isValidAFPDate(year2010))
    }

    // MARK: - Zero Timestamp Tests

    @Test("Zero timestamp constant")
    func zeroTimestampConstant() {
        #expect(AFPDateConverter.zeroTimestamp == 0x80000000)
    }

    @Test("Is zero timestamp check")
    func isZeroTimestampCheck() {
        #expect(AFPDateConverter.isZeroTimestamp(0x80000000))
        #expect(!AFPDateConverter.isZeroTimestamp(0))
        #expect(!AFPDateConverter.isZeroTimestamp(12345))
    }

    // MARK: - Date Extension Tests

    @Test("Date init from AFP timestamp")
    func dateInitFromTimestamp() {
        let date = Date(afpTimestamp: 3600)
        let expected = AFPDateConverter.fromAFPTimestamp(3600)

        #expect(date == expected)
    }

    @Test("Date afpTimestamp property")
    func dateTimestampProperty() {
        let date = Date(timeIntervalSince1970: AFPDateConverter.afpEpoch + 7200)
        let timestamp = date.afpTimestamp

        #expect(timestamp == 7200)
    }
}
