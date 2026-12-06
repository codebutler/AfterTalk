// AFPConstantsTests.swift
// Tests
//
// Unit tests for AFP protocol constants

import Foundation
import Testing
@testable import Shared

@Suite(.serialized) struct AFPConstantsTests {

    // MARK: - AFPConstants Tests

    @Test func defaultPort() {
        #expect(AFPConstants.defaultPort == 548)
    }

    @Test func maxFilenameLength() {
        #expect(AFPConstants.maxFilenameLength == 31)
    }

    @Test func maxPathLength() {
        #expect(AFPConstants.maxPathLength == 255)
    }

    @Test func maxFileSize() {
        // AFP 2.x max file size is 2GB - 1 (Int32.max)
        #expect(AFPConstants.maxFileSize == Int64(Int32.max))
        #expect(AFPConstants.maxFileSize == 2_147_483_647)
    }

    @Test func rootDirectoryID() {
        #expect(AFPConstants.rootDirectoryID == 2)
    }

    @Test func rootParentID() {
        #expect(AFPConstants.rootParentID == 1)
    }

    @Test func dsiHeaderSize() {
        #expect(AFPConstants.dsiHeaderSize == 16)
    }

    @Test func dsiDefaultQuantum() {
        #expect(AFPConstants.dsiDefaultQuantum == 1024)
    }

    @Test func dsiTickleInterval() {
        #expect(AFPConstants.dsiTickleInterval == 30.0)
    }

    @Test func afpEpoch() {
        // AFP epoch is January 1, 2000 00:00:00 UTC
        // which is 946,684,800 seconds since Unix epoch (January 1, 1970)
        #expect(AFPConstants.afpEpoch == 946_684_800)

        // Verify this corresponds to the correct date
        let epochDate = Date(timeIntervalSince1970: AFPConstants.afpEpoch)
        let calendar = Calendar(identifier: .gregorian)
        var components = DateComponents()
        components.year = 2000
        components.month = 1
        components.day = 1
        components.hour = 0
        components.minute = 0
        components.second = 0
        components.timeZone = TimeZone(identifier: "UTC")
        let expectedDate = calendar.date(from: components)!

        #expect(epochDate == expectedDate)
    }

    @Test func writeChunkSize() {
        #expect(AFPConstants.writeChunkSize == 4096)
    }

    @Test func enumerateMaxReplySize() {
        #expect(AFPConstants.enumerateMaxReplySize == 16384)
    }

    // MARK: - AFPVolumeSignature Tests

    @Test func volumeSignatureFlat() {
        #expect(AFPVolumeSignature.flat.rawValue == 1)
    }

    @Test func volumeSignatureFixedDirectoryID() {
        #expect(AFPVolumeSignature.fixedDirectoryID.rawValue == 2)
    }

    @Test func volumeSignatureVariableDirectoryID() {
        #expect(AFPVolumeSignature.variableDirectoryID.rawValue == 3)
    }

    @Test func volumeSignatureFromRawValue() {
        #expect(AFPVolumeSignature(rawValue: 1) == .flat)
        #expect(AFPVolumeSignature(rawValue: 2) == .fixedDirectoryID)
        #expect(AFPVolumeSignature(rawValue: 3) == .variableDirectoryID)
        #expect(AFPVolumeSignature(rawValue: 0) == nil)
        #expect(AFPVolumeSignature(rawValue: 4) == nil)
    }

    // MARK: - ClassicFinderFlags Tests

    @Test func classicFinderFlagsInit() {
        let flags = ClassicFinderFlags(rawValue: 0)
        #expect(flags.rawValue == 0)
    }

    @Test func classicFinderFlagsRawValues() {
        #expect(ClassicFinderFlags.isOnDesk.rawValue == 0x0001)
        #expect(ClassicFinderFlags.color1.rawValue == 0x0002)
        #expect(ClassicFinderFlags.color2.rawValue == 0x0004)
        #expect(ClassicFinderFlags.color3.rawValue == 0x0008)
        #expect(ClassicFinderFlags.requireSwitchLaunch.rawValue == 0x0020)
        #expect(ClassicFinderFlags.isShared.rawValue == 0x0040)
        #expect(ClassicFinderFlags.hasNoINITs.rawValue == 0x0080)
        #expect(ClassicFinderFlags.hasBeenInited.rawValue == 0x0100)
        #expect(ClassicFinderFlags.hasCustomIcon.rawValue == 0x0400)
        #expect(ClassicFinderFlags.isStationery.rawValue == 0x0800)
        #expect(ClassicFinderFlags.nameLocked.rawValue == 0x1000)
        #expect(ClassicFinderFlags.hasBundle.rawValue == 0x2000)
        #expect(ClassicFinderFlags.isInvisible.rawValue == 0x4000)
        #expect(ClassicFinderFlags.isAlias.rawValue == 0x8000)
    }

    @Test func classicFinderFlagsContains() {
        let flags: ClassicFinderFlags = [.isInvisible, .hasBeenInited]
        #expect(flags.contains(.isInvisible))
        #expect(flags.contains(.hasBeenInited))
        #expect(!flags.contains(.isAlias))
        #expect(!flags.contains(.isOnDesk))
    }

    @Test func classicFinderFlagsUnion() {
        let flags1: ClassicFinderFlags = [.isOnDesk]
        let flags2: ClassicFinderFlags = [.isInvisible]
        let combined = flags1.union(flags2)
        #expect(combined.contains(.isOnDesk))
        #expect(combined.contains(.isInvisible))
    }

    @Test func classicFinderFlagsIntersection() {
        let flags1: ClassicFinderFlags = [.isOnDesk, .isInvisible]
        let flags2: ClassicFinderFlags = [.isInvisible, .isAlias]
        let intersection = flags1.intersection(flags2)
        #expect(!intersection.contains(.isOnDesk))
        #expect(intersection.contains(.isInvisible))
        #expect(!intersection.contains(.isAlias))
    }

    @Test func classicFinderFlagsColorBits() {
        // Color bits are 1, 2, 3 (bits 1-3)
        let color1 = ClassicFinderFlags.color1
        let color2 = ClassicFinderFlags.color2
        let color3 = ClassicFinderFlags.color3

        // These can be combined for label colors
        let labelColor = color1.union(color2)
        #expect(labelColor.rawValue == 0x0006)  // bits 1 and 2 set
        #expect(labelColor.union(color3).rawValue == 0x000E)  // bits 1, 2, and 3 set
    }

    @Test func classicFinderFlagsFromRawValue() {
        let flags = ClassicFinderFlags(rawValue: 0x4100)  // isInvisible + hasBeenInited
        #expect(flags.contains(.isInvisible))
        #expect(flags.contains(.hasBeenInited))
        #expect(!flags.contains(.isAlias))
    }

    @Test func classicFinderFlagsEmpty() {
        let empty: ClassicFinderFlags = []
        #expect(empty.rawValue == 0)
        #expect(empty.isEmpty)
    }

    @Test func classicFinderFlagsAllValues() {
        // Combine all defined flags
        let allFlags: ClassicFinderFlags = [
            .isOnDesk,
            .color1,
            .color2,
            .color3,
            .requireSwitchLaunch,
            .isShared,
            .hasNoINITs,
            .hasBeenInited,
            .hasCustomIcon,
            .isStationery,
            .nameLocked,
            .hasBundle,
            .isInvisible,
            .isAlias
        ]

        // Expected raw value: 0x0001 | 0x0002 | 0x0004 | 0x0008 | 0x0020 | 0x0040 | 0x0080 |
        //                     0x0100 | 0x0400 | 0x0800 | 0x1000 | 0x2000 | 0x4000 | 0x8000
        let expectedRaw: UInt16 = 0x0001 | 0x0002 | 0x0004 | 0x0008 | 0x0020 | 0x0040 | 0x0080 |
                                  0x0100 | 0x0400 | 0x0800 | 0x1000 | 0x2000 | 0x4000 | 0x8000
        #expect(allFlags.rawValue == expectedRaw)
    }

    // MARK: - UAMName Tests

    @Test func uamNameNoUserAuth() {
        #expect(UAMName.noUserAuth.rawValue == "No User Authent")
    }

    @Test func uamNameCleartextPassword() {
        #expect(UAMName.cleartextPassword.rawValue == "Cleartxt Passwrd")
    }

    @Test func uamNameRandnumExchange() {
        #expect(UAMName.randnumExchange.rawValue == "Randnum Exchange")
    }

    @Test func uamNameTwoWayRandnum() {
        #expect(UAMName.twoWayRandnum.rawValue == "2-Way Randnum exchange")
    }

    @Test func uamNameFromRawValue() {
        #expect(UAMName(rawValue: "No User Authent") == .noUserAuth)
        #expect(UAMName(rawValue: "Cleartxt Passwrd") == .cleartextPassword)
        #expect(UAMName(rawValue: "Randnum Exchange") == .randnumExchange)
        #expect(UAMName(rawValue: "2-Way Randnum exchange") == .twoWayRandnum)
        #expect(UAMName(rawValue: "Unknown UAM") == nil)
    }

    @Test func uamNameStringLengths() {
        // UAM names have specific lengths for protocol compatibility
        #expect(UAMName.noUserAuth.rawValue.count == 15)
        #expect(UAMName.cleartextPassword.rawValue.count == 16)
        #expect(UAMName.randnumExchange.rawValue.count == 16)
        #expect(UAMName.twoWayRandnum.rawValue.count == 22)
    }
}
