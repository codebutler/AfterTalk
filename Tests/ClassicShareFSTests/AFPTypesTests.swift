// AFPTypesTests.swift
// Tests
//
// Unit tests for AFP protocol types

import XCTest
@testable import AFPProtocol

final class AFPTypesTests: XCTestCase {

    // MARK: - AFPVersion Comparison Tests

    func testAFPVersionComparison() {
        XCTAssertTrue(AFPVersion.afp21 < AFPVersion.afp22)
        XCTAssertTrue(AFPVersion.afp22 < AFPVersion.afp30)
        XCTAssertTrue(AFPVersion.afp30 < AFPVersion.afp31)
        XCTAssertTrue(AFPVersion.afp31 < AFPVersion.afp32)
        XCTAssertTrue(AFPVersion.afp32 < AFPVersion.afp33)
        XCTAssertTrue(AFPVersion.afp33 < AFPVersion.afp34)
    }

    func testAFPVersionEquality() {
        XCTAssertEqual(AFPVersion.afp22, AFPVersion.afp22)
        XCTAssertNotEqual(AFPVersion.afp21, AFPVersion.afp22)
    }

    func testAFPVersionGreaterThanOrEqual() {
        XCTAssertTrue(AFPVersion.afp30 >= AFPVersion.afp30)
        XCTAssertTrue(AFPVersion.afp31 >= AFPVersion.afp30)
        XCTAssertFalse(AFPVersion.afp22 >= AFPVersion.afp30)
    }

    // MARK: - AFPVersion Feature Tests

    func testAFPVersionSupportsLargeFiles() {
        XCTAssertFalse(AFPVersion.afp21.supportsLargeFiles)
        XCTAssertFalse(AFPVersion.afp22.supportsLargeFiles)
        XCTAssertTrue(AFPVersion.afp30.supportsLargeFiles)
        XCTAssertTrue(AFPVersion.afp31.supportsLargeFiles)
        XCTAssertTrue(AFPVersion.afp34.supportsLargeFiles)
    }

    func testAFPVersionSupportsUTF8() {
        XCTAssertFalse(AFPVersion.afp21.supportsUTF8)
        XCTAssertFalse(AFPVersion.afp22.supportsUTF8)
        XCTAssertTrue(AFPVersion.afp30.supportsUTF8)
        XCTAssertTrue(AFPVersion.afp34.supportsUTF8)
    }

    func testAFPVersionSupportsExtendedAttributes() {
        XCTAssertFalse(AFPVersion.afp21.supportsExtendedAttributes)
        XCTAssertFalse(AFPVersion.afp30.supportsExtendedAttributes)
        XCTAssertFalse(AFPVersion.afp31.supportsExtendedAttributes)
        XCTAssertTrue(AFPVersion.afp32.supportsExtendedAttributes)
        XCTAssertTrue(AFPVersion.afp34.supportsExtendedAttributes)
    }

    func testAFPVersionSupportsReconnect() {
        XCTAssertFalse(AFPVersion.afp21.supportsReconnect)
        XCTAssertFalse(AFPVersion.afp30.supportsReconnect)
        XCTAssertTrue(AFPVersion.afp31.supportsReconnect)
        XCTAssertTrue(AFPVersion.afp34.supportsReconnect)
    }

    func testAFPVersionRawValues() {
        // AFP 2.x uses "AFPVersion X.X" format (Classic Mac OS)
        // AFP 3.x uses "AFPX.X" format (Mac OS X)
        XCTAssertEqual(AFPVersion.afp21.rawValue, "AFPVersion 2.1")
        XCTAssertEqual(AFPVersion.afp22.rawValue, "AFPVersion 2.2")
        XCTAssertEqual(AFPVersion.afp30.rawValue, "AFP3.0")
        XCTAssertEqual(AFPVersion.afp31.rawValue, "AFP3.1")
        XCTAssertEqual(AFPVersion.afp32.rawValue, "AFP3.2")
        XCTAssertEqual(AFPVersion.afp33.rawValue, "AFP3.3")
        XCTAssertEqual(AFPVersion.afp34.rawValue, "AFP3.4")
    }

    // MARK: - AFP Date Conversion Tests

    func testAFPDateFromEpoch() {
        // AFP epoch is Jan 1, 2000 00:00:00 UTC
        let date = Date(afpTimestamp: 0)

        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: date)

        XCTAssertEqual(components.year, 2000)
        XCTAssertEqual(components.month, 1)
        XCTAssertEqual(components.day, 1)
        XCTAssertEqual(components.hour, 0)
        XCTAssertEqual(components.minute, 0)
        XCTAssertEqual(components.second, 0)
    }

    func testAFPDatePositiveOffset() {
        // 86400 seconds = 1 day after epoch = Jan 2, 2000
        let date = Date(afpTimestamp: 86400)

        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: date)

        XCTAssertEqual(components.year, 2000)
        XCTAssertEqual(components.month, 1)
        XCTAssertEqual(components.day, 2)
    }

    func testAFPDateNegativeOffset() {
        // Negative timestamp (before epoch) = Dec 31, 1999
        // -86400 as signed Int32, but stored as UInt32
        let negativeTimestamp = UInt32(bitPattern: -86400)
        let date = Date(afpTimestamp: negativeTimestamp)

        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: date)

        XCTAssertEqual(components.year, 1999)
        XCTAssertEqual(components.month, 12)
        XCTAssertEqual(components.day, 31)
    }

    func testAFPDateRoundTrip() {
        // Test that converting to AFP timestamp and back gives same result
        let originalTimestamp: UInt32 = 123456789

        let date = Date(afpTimestamp: originalTimestamp)
        let roundTripped = date.afpTimestamp

        XCTAssertEqual(roundTripped, originalTimestamp)
    }

    func testAFPDateRoundTripZero() {
        let date = Date(afpTimestamp: 0)
        let roundTripped = date.afpTimestamp
        XCTAssertEqual(roundTripped, 0)
    }

    func testAFPDateRoundTripNegative() {
        let negativeTimestamp = UInt32(bitPattern: -1000000)
        let date = Date(afpTimestamp: negativeTimestamp)
        let roundTripped = date.afpTimestamp
        XCTAssertEqual(roundTripped, negativeTimestamp)
    }

    // MARK: - FileBitmap Tests

    func testFileBitmapBasic() {
        let bitmap: FileBitmap = [.attributes, .parentDirID, .nodeID]

        XCTAssertTrue(bitmap.contains(.attributes))
        XCTAssertTrue(bitmap.contains(.parentDirID))
        XCTAssertTrue(bitmap.contains(.nodeID))
        XCTAssertFalse(bitmap.contains(.finderInfo))
        XCTAssertFalse(bitmap.contains(.longName))
    }

    func testFileBitmapRawValues() {
        XCTAssertEqual(FileBitmap.attributes.rawValue, 0x0001)
        XCTAssertEqual(FileBitmap.parentDirID.rawValue, 0x0002)
        XCTAssertEqual(FileBitmap.creationDate.rawValue, 0x0004)
        XCTAssertEqual(FileBitmap.modificationDate.rawValue, 0x0008)
        XCTAssertEqual(FileBitmap.backupDate.rawValue, 0x0010)
        XCTAssertEqual(FileBitmap.finderInfo.rawValue, 0x0020)
        XCTAssertEqual(FileBitmap.longName.rawValue, 0x0040)
        XCTAssertEqual(FileBitmap.shortName.rawValue, 0x0080)
        XCTAssertEqual(FileBitmap.nodeID.rawValue, 0x0100)
        XCTAssertEqual(FileBitmap.dataForkLength.rawValue, 0x0200)
        XCTAssertEqual(FileBitmap.resourceForkLength.rawValue, 0x0400)
    }

    func testFileBitmapPresets() {
        let basicFile = FileBitmap.basicFile
        XCTAssertTrue(basicFile.contains(.attributes))
        XCTAssertTrue(basicFile.contains(.parentDirID))
        XCTAssertTrue(basicFile.contains(.nodeID))
        XCTAssertTrue(basicFile.contains(.creationDate))
        XCTAssertTrue(basicFile.contains(.modificationDate))
        XCTAssertTrue(basicFile.contains(.dataForkLength))
        XCTAssertTrue(basicFile.contains(.utf8Name))
    }

    // MARK: - VolumeBitmap Tests

    func testVolumeBitmapRawValues() {
        XCTAssertEqual(VolumeBitmap.attributes.rawValue, 0x0001)
        XCTAssertEqual(VolumeBitmap.signature.rawValue, 0x0002)
        XCTAssertEqual(VolumeBitmap.creationDate.rawValue, 0x0004)
        XCTAssertEqual(VolumeBitmap.modificationDate.rawValue, 0x0008)
        XCTAssertEqual(VolumeBitmap.backupDate.rawValue, 0x0010)
        XCTAssertEqual(VolumeBitmap.volumeID.rawValue, 0x0020)
        XCTAssertEqual(VolumeBitmap.bytesFree.rawValue, 0x0040)
        XCTAssertEqual(VolumeBitmap.bytesTotal.rawValue, 0x0080)
        XCTAssertEqual(VolumeBitmap.name.rawValue, 0x0100)
    }

    // MARK: - ForkAccessMode Tests

    func testForkAccessModeRead() {
        let mode: ForkAccessMode = .read
        XCTAssertTrue(mode.contains(.read))
        XCTAssertFalse(mode.contains(.write))
        XCTAssertFalse(mode.contains(.denyRead))
        XCTAssertFalse(mode.contains(.denyWrite))
    }

    func testForkAccessModeReadOnly() {
        let mode: ForkAccessMode = .readOnly
        XCTAssertTrue(mode.contains(.read))
        XCTAssertFalse(mode.contains(.write))
        XCTAssertTrue(mode.contains(.denyWrite))
    }

    func testForkAccessModeReadWrite() {
        let mode: ForkAccessMode = .readWrite
        XCTAssertTrue(mode.contains(.read))
        XCTAssertTrue(mode.contains(.write))
    }

    func testForkAccessModeRawValues() {
        XCTAssertEqual(ForkAccessMode.read.rawValue, 0x0001)
        XCTAssertEqual(ForkAccessMode.write.rawValue, 0x0002)
        XCTAssertEqual(ForkAccessMode.denyRead.rawValue, 0x0010)
        XCTAssertEqual(ForkAccessMode.denyWrite.rawValue, 0x0020)
    }

    // MARK: - PathnameType Tests

    func testPathnameTypeRawValues() {
        XCTAssertEqual(PathnameType.shortName.rawValue, 1)
        XCTAssertEqual(PathnameType.longName.rawValue, 2)
        XCTAssertEqual(PathnameType.utf8Name.rawValue, 3)
    }

    // MARK: - AFPFileInfo Tests

    func testAFPFileInfoDefaults() {
        let info = AFPFileInfo()

        XCTAssertEqual(info.nodeID, 0)
        XCTAssertEqual(info.parentDirectoryID, 0)
        XCTAssertFalse(info.isDirectory)
        XCTAssertEqual(info.name, "")
        XCTAssertEqual(info.dataForkLength, 0)
        XCTAssertEqual(info.resourceForkLength, 0)
        XCTAssertEqual(info.offspringCount, 0)
        XCTAssertNil(info.creationDate)
        XCTAssertNil(info.modificationDate)
        XCTAssertNil(info.finderInfo)
    }

    func testAFPFileInfoInitWithValues() {
        let info = AFPFileInfo(
            nodeID: 123,
            parentDirectoryID: 456,
            isDirectory: true,
            name: "Test Folder"
        )

        XCTAssertEqual(info.nodeID, 123)
        XCTAssertEqual(info.parentDirectoryID, 456)
        XCTAssertTrue(info.isDirectory)
        XCTAssertEqual(info.name, "Test Folder")
    }

    func testAFPFileInfoAttributes() {
        var info = AFPFileInfo()
        info.attributes = [.invisible, .writeInhibit]

        XCTAssertTrue(info.attributes.contains(.invisible))
        XCTAssertTrue(info.attributes.contains(.writeInhibit))
        XCTAssertFalse(info.attributes.contains(.deleteInhibit))
    }

    func testAFPFileInfoAttributeRawValues() {
        XCTAssertEqual(AFPFileInfo.FileAttributes.invisible.rawValue, 0x0001)
        XCTAssertEqual(AFPFileInfo.FileAttributes.isMultiUser.rawValue, 0x0002)
        XCTAssertEqual(AFPFileInfo.FileAttributes.isSystem.rawValue, 0x0004)
        XCTAssertEqual(AFPFileInfo.FileAttributes.writeInhibit.rawValue, 0x0020)
        XCTAssertEqual(AFPFileInfo.FileAttributes.backupNeeded.rawValue, 0x0040)
        XCTAssertEqual(AFPFileInfo.FileAttributes.renameInhibit.rawValue, 0x0080)
        XCTAssertEqual(AFPFileInfo.FileAttributes.deleteInhibit.rawValue, 0x0100)
    }

    // MARK: - AFPVolumeInfo Tests

    func testAFPVolumeInfoDefaults() {
        let info = AFPVolumeInfo()

        XCTAssertEqual(info.volumeID, 0)
        XCTAssertEqual(info.signature, 0)
        XCTAssertEqual(info.totalBytes, 0)
        XCTAssertEqual(info.freeBytes, 0)
        XCTAssertEqual(info.blockSize, 512)
        XCTAssertEqual(info.name, "")
    }

    func testAFPVolumeInfoAttributes() {
        var info = AFPVolumeInfo()
        info.attributes = [.readOnly, .supportsFileIDs]

        XCTAssertTrue(info.attributes.contains(.readOnly))
        XCTAssertTrue(info.attributes.contains(.supportsFileIDs))
        XCTAssertFalse(info.attributes.contains(.hasVolumePassword))
    }

    // MARK: - ServerFlags Tests

    func testServerFlagsRawValues() {
        XCTAssertEqual(AFPServerInfo.ServerFlags.supportsCopyFile.rawValue, 0x0001)
        XCTAssertEqual(AFPServerInfo.ServerFlags.supportsChangeablePasswords.rawValue, 0x0002)
        XCTAssertEqual(AFPServerInfo.ServerFlags.noSavePassword.rawValue, 0x0004)
        XCTAssertEqual(AFPServerInfo.ServerFlags.supportsServerMessages.rawValue, 0x0008)
        XCTAssertEqual(AFPServerInfo.ServerFlags.supportsServerSignature.rawValue, 0x0010)
        XCTAssertEqual(AFPServerInfo.ServerFlags.supportsTCP.rawValue, 0x0020)
        XCTAssertEqual(AFPServerInfo.ServerFlags.supportsServerNotifications.rawValue, 0x0040)
        XCTAssertEqual(AFPServerInfo.ServerFlags.supportsReconnect.rawValue, 0x0080)
        XCTAssertEqual(AFPServerInfo.ServerFlags.supportsOpenDirectory.rawValue, 0x0100)
        XCTAssertEqual(AFPServerInfo.ServerFlags.supportsUTF8ServerName.rawValue, 0x0200)
    }

    // MARK: - AFPServerInfo Parsing Tests

    func testAFPServerInfoBasicParsing() throws {
        // Construct minimal valid server info data
        // Offset table: machineType(2) + afpVersions(2) + uam(2) + volumeIcon(2) + flags(2) = 10 bytes
        // Then server name (Pascal string)

        var data = Data()

        // Offset table (all offsets are from start of data)
        // AFP 2.x version strings are longer: "AFPVersion 2.1" = 13 chars each
        // Versions section: count(1) + len(1) + 13 + len(1) + 13 = 29 bytes
        let machineTypeOffset: UInt16 = 20   // Machine type at offset 20
        let afpVersionsOffset: UInt16 = 30   // AFP versions at offset 30
        let uamOffset: UInt16 = 70           // UAMs at offset 70 (after version strings)
        let volumeIconOffset: UInt16 = 0     // No volume icon

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: volumeIconOffset.bigEndianBytes)

        // Server flags - none for this basic test
        let flags: UInt16 = 0
        data.append(contentsOf: flags.bigEndianBytes)

        // Server name (Pascal string) - "Test"
        data.append(0x04)  // Length
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        // Pad to offset 20 for machine type
        while data.count < 20 {
            data.append(0x00)
        }

        // Machine type (Pascal string) - "Mac"
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to offset 30 for AFP versions
        while data.count < 30 {
            data.append(0x00)
        }

        // AFP versions: count + Pascal strings
        // Note: AFP 2.x uses "AFPVersion X.X" format (14 characters each)
        data.append(0x02)  // 2 versions
        data.append(0x0E)  // "AFPVersion 2.1" is 14 characters
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)
        data.append(0x0E)  // "AFPVersion 2.2" is 14 characters
        data.append(contentsOf: "AFPVersion 2.2".data(using: .macOSRoman)!)

        // Pad to offset 70 for UAMs
        while data.count < 70 {
            data.append(0x00)
        }

        // UAMs: count + Pascal strings
        data.append(0x01)  // 1 UAM
        data.append(0x0F)  // "No User Authent" is 15 characters
        data.append(contentsOf: "No User Authent".data(using: .macOSRoman)!)

        let serverInfo = try AFPServerInfo(data: data)

        XCTAssertEqual(serverInfo.serverName, "Test")
        XCTAssertEqual(serverInfo.machineType, "Mac")
        XCTAssertEqual(serverInfo.afpVersions.count, 2)
        XCTAssertTrue(serverInfo.afpVersions.contains("AFPVersion 2.1"))
        XCTAssertTrue(serverInfo.afpVersions.contains("AFPVersion 2.2"))
        XCTAssertEqual(serverInfo.uamList.count, 1)
        XCTAssertTrue(serverInfo.uamList.contains("No User Authent"))
        XCTAssertNil(serverInfo.serverSignature)
        XCTAssertNil(serverInfo.volumeIconAndMask)
    }

    func testAFPServerInfoBestVersion() throws {
        // Test that bestSupportedVersion picks newest available
        // Note: AFP 2.x uses "AFPVersion X.X" format, AFP 3.x uses "AFPX.X"
        var data = createMinimalServerInfoData(versions: ["AFPVersion 2.2", "AFPVersion 2.1"])
        var serverInfo = try AFPServerInfo(data: data)
        XCTAssertEqual(serverInfo.bestSupportedVersion, .afp22)

        data = createMinimalServerInfoData(versions: ["AFPVersion 2.1"])
        serverInfo = try AFPServerInfo(data: data)
        XCTAssertEqual(serverInfo.bestSupportedVersion, .afp21)

        data = createMinimalServerInfoData(versions: ["AFP3.0", "AFPVersion 2.2", "AFPVersion 2.1"])
        serverInfo = try AFPServerInfo(data: data)
        XCTAssertEqual(serverInfo.bestSupportedVersion, .afp30)
    }

    func testAFPServerInfoWithSignature() throws {
        var data = Data()

        // Offsets
        // "AFPVersion 2.2" is 14 chars, so versions section = count(1) + len(1) + 14 = 16 bytes
        data.append(contentsOf: UInt16(40).bigEndianBytes)  // machineType
        data.append(contentsOf: UInt16(50).bigEndianBytes)  // afpVersions
        data.append(contentsOf: UInt16(70).bigEndianBytes)  // uam (after version string ends at 66)
        data.append(contentsOf: UInt16(0).bigEndianBytes)   // volumeIcon

        // Flags with supportsServerSignature
        let flags: UInt16 = 0x0010  // supportsServerSignature
        data.append(contentsOf: flags.bigEndianBytes)

        // Server name
        data.append(0x06)
        data.append(contentsOf: "Server".data(using: .macOSRoman)!)

        // Pad to even boundary (current offset is 17, need to go to 18)
        data.append(0x00)

        // Server signature (16 bytes)
        let signature = Data(repeating: 0xAB, count: 16)
        data.append(signature)

        // Pad to offset 40
        while data.count < 40 {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to offset 50
        while data.count < 50 {
            data.append(0x00)
        }

        // AFP versions
        data.append(0x01)
        data.append(0x0E)  // "AFPVersion 2.2" is 14 characters
        data.append(contentsOf: "AFPVersion 2.2".data(using: .macOSRoman)!)

        // Pad to offset 70
        while data.count < 70 {
            data.append(0x00)
        }

        // UAMs
        data.append(0x01)
        data.append(0x0F)  // "No User Authent" is 15 characters
        data.append(contentsOf: "No User Authent".data(using: .macOSRoman)!)

        let serverInfo = try AFPServerInfo(data: data)

        XCTAssertEqual(serverInfo.serverName, "Server")
        XCTAssertNotNil(serverInfo.serverSignature)
        XCTAssertEqual(serverInfo.serverSignature?.count, 16)
        XCTAssertEqual(serverInfo.serverSignature, signature)
    }

    // MARK: - Helper Functions

    private func createMinimalServerInfoData(versions: [String]) -> Data {
        var data = Data()

        let versionsOffset: UInt16 = 20
        let uamOffset: UInt16 = 100

        // Offset table
        data.append(contentsOf: UInt16(15).bigEndianBytes)  // machineType
        data.append(contentsOf: versionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)   // volumeIcon

        // Flags
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Server name
        data.append(0x01)
        data.append(0x58)  // "X"

        // Pad to offset 15
        while data.count < 15 {
            data.append(0x00)
        }

        // Machine type
        data.append(0x01)
        data.append(0x4D)  // "M"

        // Pad to versions offset
        while data.count < Int(versionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(UInt8(versions.count))
        for version in versions {
            data.append(UInt8(version.count))
            data.append(contentsOf: version.data(using: .macOSRoman)!)
        }

        // Pad to UAM offset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x00)  // 0 UAMs

        return data
    }
}

// MARK: - UInt16 Extension for Tests

private extension UInt16 {
    var bigEndianBytes: [UInt8] {
        return [UInt8(self >> 8), UInt8(self & 0xFF)]
    }
}
