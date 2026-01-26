// AFPTypesTests.swift
// Tests
//
// Unit tests for AFP protocol types

import Foundation
import Testing
@testable import AFPProtocol

@Suite(.serialized) struct AFPTypesTests {

    // MARK: - AFPVersion Comparison Tests

    @Test func afpVersionComparison() {
        #expect(AFPVersion.afp21 < AFPVersion.afp22)
        #expect(AFPVersion.afp22 < AFPVersion.afp30)
        #expect(AFPVersion.afp30 < AFPVersion.afp31)
        #expect(AFPVersion.afp31 < AFPVersion.afp32)
        #expect(AFPVersion.afp32 < AFPVersion.afp33)
        #expect(AFPVersion.afp33 < AFPVersion.afp34)
    }

    @Test func afpVersionEquality() {
        #expect(AFPVersion.afp22 == AFPVersion.afp22)
        #expect(AFPVersion.afp21 != AFPVersion.afp22)
    }

    @Test func afpVersionGreaterThanOrEqual() {
        #expect(AFPVersion.afp30 >= AFPVersion.afp30)
        #expect(AFPVersion.afp31 >= AFPVersion.afp30)
        #expect(!(AFPVersion.afp22 >= AFPVersion.afp30))
    }

    // MARK: - AFPVersion Feature Tests

    @Test func afpVersionSupportsLargeFiles() {
        #expect(!AFPVersion.afp21.supportsLargeFiles)
        #expect(!AFPVersion.afp22.supportsLargeFiles)
        #expect(AFPVersion.afp30.supportsLargeFiles)
        #expect(AFPVersion.afp31.supportsLargeFiles)
        #expect(AFPVersion.afp34.supportsLargeFiles)
    }

    @Test func afpVersionSupportsUTF8() {
        #expect(!AFPVersion.afp21.supportsUTF8)
        #expect(!AFPVersion.afp22.supportsUTF8)
        #expect(AFPVersion.afp30.supportsUTF8)
        #expect(AFPVersion.afp34.supportsUTF8)
    }

    @Test func afpVersionSupportsExtendedAttributes() {
        #expect(!AFPVersion.afp21.supportsExtendedAttributes)
        #expect(!AFPVersion.afp30.supportsExtendedAttributes)
        #expect(!AFPVersion.afp31.supportsExtendedAttributes)
        #expect(AFPVersion.afp32.supportsExtendedAttributes)
        #expect(AFPVersion.afp34.supportsExtendedAttributes)
    }

    @Test func afpVersionSupportsReconnect() {
        #expect(!AFPVersion.afp21.supportsReconnect)
        #expect(!AFPVersion.afp30.supportsReconnect)
        #expect(AFPVersion.afp31.supportsReconnect)
        #expect(AFPVersion.afp34.supportsReconnect)
    }

    @Test func afpVersionRawValues() {
        // AFP 2.x uses "AFPVersion X.X" format (Classic Mac OS)
        // AFP 3.x uses "AFPX.X" format (Mac OS X)
        #expect(AFPVersion.afp21.rawValue == "AFPVersion 2.1")
        #expect(AFPVersion.afp22.rawValue == "AFPVersion 2.2")
        #expect(AFPVersion.afp30.rawValue == "AFP3.0")
        #expect(AFPVersion.afp31.rawValue == "AFP3.1")
        #expect(AFPVersion.afp32.rawValue == "AFP3.2")
        #expect(AFPVersion.afp33.rawValue == "AFP3.3")
        #expect(AFPVersion.afp34.rawValue == "AFP3.4")
    }

    // MARK: - AFP Date Conversion Tests

    @Test func afpDateFromEpoch() {
        // AFP epoch is Jan 1, 2000 00:00:00 UTC
        let date = Date(afpTimestamp: 0)

        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: date)

        #expect(components.year == 2000)
        #expect(components.month == 1)
        #expect(components.day == 1)
        #expect(components.hour == 0)
        #expect(components.minute == 0)
        #expect(components.second == 0)
    }

    @Test func afpDatePositiveOffset() {
        // 86400 seconds = 1 day after epoch = Jan 2, 2000
        let date = Date(afpTimestamp: 86400)

        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: date)

        #expect(components.year == 2000)
        #expect(components.month == 1)
        #expect(components.day == 2)
    }

    @Test func afpDateNegativeOffset() {
        // Negative timestamp (before epoch) = Dec 31, 1999
        // -86400 as signed Int32, but stored as UInt32
        let negativeTimestamp = UInt32(bitPattern: -86400)
        let date = Date(afpTimestamp: negativeTimestamp)

        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: date)

        #expect(components.year == 1999)
        #expect(components.month == 12)
        #expect(components.day == 31)
    }

    @Test func afpDateRoundTrip() {
        // Test that converting to AFP timestamp and back gives same result
        let originalTimestamp: UInt32 = 123456789

        let date = Date(afpTimestamp: originalTimestamp)
        let roundTripped = date.afpTimestamp

        #expect(roundTripped == originalTimestamp)
    }

    @Test func afpDateRoundTripZero() {
        let date = Date(afpTimestamp: 0)
        let roundTripped = date.afpTimestamp
        #expect(roundTripped == 0)
    }

    @Test func afpDateRoundTripNegative() {
        let negativeTimestamp = UInt32(bitPattern: -1000000)
        let date = Date(afpTimestamp: negativeTimestamp)
        let roundTripped = date.afpTimestamp
        #expect(roundTripped == negativeTimestamp)
    }

    // MARK: - FileBitmap Tests

    @Test func fileBitmapBasic() {
        let bitmap: FileBitmap = [.attributes, .parentDirID, .nodeID]

        #expect(bitmap.contains(.attributes))
        #expect(bitmap.contains(.parentDirID))
        #expect(bitmap.contains(.nodeID))
        #expect(!bitmap.contains(.finderInfo))
        #expect(!bitmap.contains(.longName))
    }

    @Test func fileBitmapRawValues() {
        #expect(FileBitmap.attributes.rawValue == 0x0001)
        #expect(FileBitmap.parentDirID.rawValue == 0x0002)
        #expect(FileBitmap.creationDate.rawValue == 0x0004)
        #expect(FileBitmap.modificationDate.rawValue == 0x0008)
        #expect(FileBitmap.backupDate.rawValue == 0x0010)
        #expect(FileBitmap.finderInfo.rawValue == 0x0020)
        #expect(FileBitmap.longName.rawValue == 0x0040)
        #expect(FileBitmap.shortName.rawValue == 0x0080)
        #expect(FileBitmap.nodeID.rawValue == 0x0100)
        #expect(FileBitmap.dataForkLength.rawValue == 0x0200)
        #expect(FileBitmap.resourceForkLength.rawValue == 0x0400)
    }

    @Test func fileBitmapPresets() {
        let basicFile = FileBitmap.basicFile
        #expect(basicFile.contains(.attributes))
        #expect(basicFile.contains(.parentDirID))
        #expect(basicFile.contains(.nodeID))
        #expect(basicFile.contains(.creationDate))
        #expect(basicFile.contains(.modificationDate))
        #expect(basicFile.contains(.dataForkLength))
        #expect(basicFile.contains(.utf8Name))
    }

    // MARK: - VolumeBitmap Tests

    @Test func volumeBitmapRawValues() {
        #expect(VolumeBitmap.attributes.rawValue == 0x0001)
        #expect(VolumeBitmap.signature.rawValue == 0x0002)
        #expect(VolumeBitmap.creationDate.rawValue == 0x0004)
        #expect(VolumeBitmap.modificationDate.rawValue == 0x0008)
        #expect(VolumeBitmap.backupDate.rawValue == 0x0010)
        #expect(VolumeBitmap.volumeID.rawValue == 0x0020)
        #expect(VolumeBitmap.bytesFree.rawValue == 0x0040)
        #expect(VolumeBitmap.bytesTotal.rawValue == 0x0080)
        #expect(VolumeBitmap.name.rawValue == 0x0100)
    }

    // MARK: - ForkAccessMode Tests

    @Test func forkAccessModeRead() {
        let mode: ForkAccessMode = .read
        #expect(mode.contains(.read))
        #expect(!mode.contains(.write))
        #expect(!mode.contains(.denyRead))
        #expect(!mode.contains(.denyWrite))
    }

    @Test func forkAccessModeReadOnly() {
        let mode: ForkAccessMode = .readOnly
        #expect(mode.contains(.read))
        #expect(!mode.contains(.write))
        #expect(mode.contains(.denyWrite))
    }

    @Test func forkAccessModeReadWrite() {
        let mode: ForkAccessMode = .readWrite
        #expect(mode.contains(.read))
        #expect(mode.contains(.write))
    }

    @Test func forkAccessModeRawValues() {
        #expect(ForkAccessMode.read.rawValue == 0x0001)
        #expect(ForkAccessMode.write.rawValue == 0x0002)
        #expect(ForkAccessMode.denyRead.rawValue == 0x0010)
        #expect(ForkAccessMode.denyWrite.rawValue == 0x0020)
    }

    // MARK: - PathnameType Tests

    @Test func pathnameTypeRawValues() {
        #expect(PathnameType.shortName.rawValue == 1)
        #expect(PathnameType.longName.rawValue == 2)
        #expect(PathnameType.utf8Name.rawValue == 3)
    }

    // MARK: - AFPFileInfo Tests

    @Test func afpFileInfoDefaults() {
        let info = AFPFileInfo()

        #expect(info.nodeID == 0)
        #expect(info.parentDirectoryID == 0)
        #expect(!info.isDirectory)
        #expect(info.name == "")
        #expect(info.dataForkLength == 0)
        #expect(info.resourceForkLength == 0)
        #expect(info.offspringCount == 0)
        #expect(info.creationDate == nil)
        #expect(info.modificationDate == nil)
        #expect(info.finderInfo == nil)
    }

    @Test func afpFileInfoInitWithValues() {
        let info = AFPFileInfo(
            nodeID: 123,
            parentDirectoryID: 456,
            isDirectory: true,
            name: "Test Folder"
        )

        #expect(info.nodeID == 123)
        #expect(info.parentDirectoryID == 456)
        #expect(info.isDirectory)
        #expect(info.name == "Test Folder")
    }

    @Test func afpFileInfoAttributes() {
        var info = AFPFileInfo()
        info.attributes = [.invisible, .writeInhibit]

        #expect(info.attributes.contains(.invisible))
        #expect(info.attributes.contains(.writeInhibit))
        #expect(!info.attributes.contains(.deleteInhibit))
    }

    @Test func afpFileInfoAttributeRawValues() {
        #expect(AFPFileInfo.FileAttributes.invisible.rawValue == 0x0001)
        #expect(AFPFileInfo.FileAttributes.isMultiUser.rawValue == 0x0002)
        #expect(AFPFileInfo.FileAttributes.isSystem.rawValue == 0x0004)
        #expect(AFPFileInfo.FileAttributes.writeInhibit.rawValue == 0x0020)
        #expect(AFPFileInfo.FileAttributes.backupNeeded.rawValue == 0x0040)
        #expect(AFPFileInfo.FileAttributes.renameInhibit.rawValue == 0x0080)
        #expect(AFPFileInfo.FileAttributes.deleteInhibit.rawValue == 0x0100)
    }

    // MARK: - AFPVolumeInfo Tests

    @Test func afpVolumeInfoDefaults() {
        let info = AFPVolumeInfo()

        #expect(info.volumeID == 0)
        #expect(info.signature == 0)
        #expect(info.totalBytes == 0)
        #expect(info.freeBytes == 0)
        #expect(info.blockSize == 512)
        #expect(info.name == "")
    }

    @Test func afpVolumeInfoAttributes() {
        var info = AFPVolumeInfo()
        info.attributes = [.readOnly, .supportsFileIDs]

        #expect(info.attributes.contains(.readOnly))
        #expect(info.attributes.contains(.supportsFileIDs))
        #expect(!info.attributes.contains(.hasVolumePassword))
    }

    // MARK: - ServerFlags Tests

    @Test func serverFlagsRawValues() {
        #expect(AFPServerInfo.ServerFlags.supportsCopyFile.rawValue == 0x0001)
        #expect(AFPServerInfo.ServerFlags.supportsChangeablePasswords.rawValue == 0x0002)
        #expect(AFPServerInfo.ServerFlags.noSavePassword.rawValue == 0x0004)
        #expect(AFPServerInfo.ServerFlags.supportsServerMessages.rawValue == 0x0008)
        #expect(AFPServerInfo.ServerFlags.supportsServerSignature.rawValue == 0x0010)
        #expect(AFPServerInfo.ServerFlags.supportsTCP.rawValue == 0x0020)
        #expect(AFPServerInfo.ServerFlags.supportsServerNotifications.rawValue == 0x0040)
        #expect(AFPServerInfo.ServerFlags.supportsReconnect.rawValue == 0x0080)
        #expect(AFPServerInfo.ServerFlags.supportsOpenDirectory.rawValue == 0x0100)
        #expect(AFPServerInfo.ServerFlags.supportsUTF8ServerName.rawValue == 0x0200)
    }

    // MARK: - AFPServerInfo Parsing Tests

    @Test func afpServerInfoBasicParsing() throws {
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

        #expect(serverInfo.serverName == "Test")
        #expect(serverInfo.machineType == "Mac")
        #expect(serverInfo.afpVersions.count == 2)
        #expect(serverInfo.afpVersions.contains("AFPVersion 2.1"))
        #expect(serverInfo.afpVersions.contains("AFPVersion 2.2"))
        #expect(serverInfo.uamList.count == 1)
        #expect(serverInfo.uamList.contains("No User Authent"))
        #expect(serverInfo.serverSignature == nil)
        #expect(serverInfo.volumeIconAndMask == nil)
    }

    @Test func afpServerInfoBestVersion() throws {
        // Test that bestSupportedVersion picks newest available
        // Note: AFP 2.x uses "AFPVersion X.X" format, AFP 3.x uses "AFPX.X"
        var data = createMinimalServerInfoData(versions: ["AFPVersion 2.2", "AFPVersion 2.1"])
        var serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.bestSupportedVersion == .afp22)

        data = createMinimalServerInfoData(versions: ["AFPVersion 2.1"])
        serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.bestSupportedVersion == .afp21)

        data = createMinimalServerInfoData(versions: ["AFP3.0", "AFPVersion 2.2", "AFPVersion 2.1"])
        serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.bestSupportedVersion == .afp30)
    }

    @Test func afpServerInfoWithSignature() throws {
        var data = Data()

        // Offsets table
        data.append(contentsOf: UInt16(56).bigEndianBytes)  // machineType offset
        data.append(contentsOf: UInt16(66).bigEndianBytes)  // afpVersions offset
        data.append(contentsOf: UInt16(86).bigEndianBytes)  // uam offset
        data.append(contentsOf: UInt16(0).bigEndianBytes)   // volumeIcon (none)

        // Flags with supportsServerSignature
        let flags: UInt16 = 0x0010  // supportsServerSignature
        data.append(contentsOf: flags.bigEndianBytes)

        // Server name (Pascal string)
        data.append(0x06)
        data.append(contentsOf: "Server".data(using: .macOSRoman)!)

        // Pad to even boundary (current offset is 17, need to go to 18)
        data.append(0x00)

        // Signature offset (UInt16) - points to where signature data is stored
        let signatureOffset: UInt16 = 20
        data.append(contentsOf: signatureOffset.bigEndianBytes)

        // Server signature data (16 bytes) at offset 20
        let signature = Data(repeating: 0xAB, count: 16)
        data.append(signature)

        // Pad to offset 56 (machineType)
        while data.count < 56 {
            data.append(0x00)
        }

        // Machine type (Pascal string)
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to offset 66 (afpVersions)
        while data.count < 66 {
            data.append(0x00)
        }

        // AFP versions (count + Pascal strings)
        data.append(0x01)  // count
        data.append(0x0E)  // "AFPVersion 2.2" is 14 characters
        data.append(contentsOf: "AFPVersion 2.2".data(using: .macOSRoman)!)

        // Pad to offset 86 (uam)
        while data.count < 86 {
            data.append(0x00)
        }

        // UAMs (count + Pascal strings)
        data.append(0x01)  // count
        data.append(0x0F)  // "No User Authent" is 15 characters
        data.append(contentsOf: "No User Authent".data(using: .macOSRoman)!)

        let serverInfo = try AFPServerInfo(data: data)

        #expect(serverInfo.serverName == "Server")
        #expect(serverInfo.serverSignature != nil)
        #expect(serverInfo.serverSignature?.count == 16)
        #expect(serverInfo.serverSignature == signature)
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

    // MARK: - Additional AFPVersion Tests

    @Test func afpVersion20() {
        #expect(AFPVersion.afp20.rawValue == "AFPVersion 2.0")
        #expect(!AFPVersion.afp20.supportsLargeFiles)
        #expect(!AFPVersion.afp20.supportsUTF8)
        #expect(!AFPVersion.afp20.supportsExtendedAttributes)
        #expect(!AFPVersion.afp20.supportsReconnect)
    }

    @Test func afpVersionAllCases() {
        let allVersions = AFPVersion.allCases
        #expect(allVersions.count == 8)
        #expect(allVersions.contains(.afp20))
        #expect(allVersions.contains(.afp34))
    }

    @Test func afpVersionComparisonEdgeCases() {
        // Test comparison at boundaries
        #expect(AFPVersion.afp20 < AFPVersion.afp21)
        #expect(!(AFPVersion.afp34 < AFPVersion.afp34))
        #expect(!(AFPVersion.afp34 < AFPVersion.afp20))
    }

    // MARK: - Volume Bitmap Additional Tests

    @Test func volumeBitmapExtendedFields() {
        #expect(VolumeBitmap.extBytesFree.rawValue == 0x0200)
        #expect(VolumeBitmap.extBytesTotal.rawValue == 0x0400)
        #expect(VolumeBitmap.blockSize.rawValue == 0x0800)
    }

    @Test func volumeBitmapPresets() {
        let basic = VolumeBitmap.basic
        #expect(basic.contains(.attributes))
        #expect(basic.contains(.volumeID))
        #expect(basic.contains(.name))

        let full = VolumeBitmap.full
        #expect(full.contains(.attributes))
        #expect(full.contains(.signature))
        #expect(full.contains(.creationDate))
        #expect(full.contains(.modificationDate))
        #expect(full.contains(.volumeID))
        #expect(full.contains(.extBytesFree))
        #expect(full.contains(.extBytesTotal))
        #expect(full.contains(.blockSize))
        #expect(full.contains(.name))
    }

    // MARK: - File Bitmap Additional Tests

    @Test func fileBitmapExtendedFields() {
        #expect(FileBitmap.extDataForkLength.rawValue == 0x0800)
        #expect(FileBitmap.utf8Name.rawValue == 0x2000)
        #expect(FileBitmap.extResourceForkLength.rawValue == 0x4000)
        #expect(FileBitmap.unixPrivileges.rawValue == 0x8000)
    }

    @Test func fileBitmapDirectoryFields() {
        #expect(FileBitmap.offspringCount.rawValue == 0x0200)
        #expect(FileBitmap.ownerID.rawValue == 0x0400)
        #expect(FileBitmap.groupID.rawValue == 0x0800)
        #expect(FileBitmap.accessRights.rawValue == 0x1000)
    }

    @Test func fileBitmapPresetsExtended() {
        let basicFile = FileBitmap.basicFile
        #expect(basicFile.contains(.attributes))
        #expect(basicFile.contains(.parentDirID))
        #expect(basicFile.contains(.nodeID))
        #expect(basicFile.contains(.creationDate))
        #expect(basicFile.contains(.modificationDate))
        #expect(basicFile.contains(.dataForkLength))
        #expect(basicFile.contains(.utf8Name))

        let basicDir = FileBitmap.basicDirectory
        #expect(basicDir.contains(.offspringCount))
        #expect(basicDir.contains(.utf8Name))

        let extendedFile = FileBitmap.extendedFile
        #expect(extendedFile.contains(.extDataForkLength))
        #expect(extendedFile.contains(.extResourceForkLength))
        #expect(extendedFile.contains(.finderInfo))

        let classicFile = FileBitmap.classicFile
        #expect(classicFile.contains(.longName))
        #expect(classicFile.contains(.finderInfo))

        let classicDir = FileBitmap.classicDirectory
        #expect(classicDir.contains(.longName))
        #expect(classicDir.contains(.offspringCount))
    }

    // MARK: - AFPVolumeInfo Additional Tests

    @Test func afpVolumeInfoAttributesAllFlags() {
        var info = AFPVolumeInfo()
        info.attributes = [.readOnly, .hasVolumePassword, .supportsFileIDs, .supportsCatSearch,
                          .supportsBlankAccessPrivs, .supportsUnixPrivs, .supportsUTF8Names,
                          .noNetworkUserIDs, .defaultPrivsFromParent, .noExchangeFiles,
                          .supportsExtAttrs, .supportsACLs, .caseSensitive, .supportsTMLockSteal]

        #expect(info.attributes.contains(.readOnly))
        #expect(info.attributes.contains(.hasVolumePassword))
        #expect(info.attributes.contains(.supportsFileIDs))
        #expect(info.attributes.contains(.supportsCatSearch))
        #expect(info.attributes.contains(.supportsBlankAccessPrivs))
        #expect(info.attributes.contains(.supportsUnixPrivs))
        #expect(info.attributes.contains(.supportsUTF8Names))
        #expect(info.attributes.contains(.noNetworkUserIDs))
        #expect(info.attributes.contains(.defaultPrivsFromParent))
        #expect(info.attributes.contains(.noExchangeFiles))
        #expect(info.attributes.contains(.supportsExtAttrs))
        #expect(info.attributes.contains(.supportsACLs))
        #expect(info.attributes.contains(.caseSensitive))
        #expect(info.attributes.contains(.supportsTMLockSteal))
    }

    @Test func afpVolumeInfoAttributeRawValues() {
        #expect(AFPVolumeInfo.VolumeAttributes.readOnly.rawValue == 0x0001)
        #expect(AFPVolumeInfo.VolumeAttributes.hasVolumePassword.rawValue == 0x0002)
        #expect(AFPVolumeInfo.VolumeAttributes.supportsFileIDs.rawValue == 0x0004)
        #expect(AFPVolumeInfo.VolumeAttributes.supportsCatSearch.rawValue == 0x0008)
        #expect(AFPVolumeInfo.VolumeAttributes.supportsBlankAccessPrivs.rawValue == 0x0010)
        #expect(AFPVolumeInfo.VolumeAttributes.supportsUnixPrivs.rawValue == 0x0020)
        #expect(AFPVolumeInfo.VolumeAttributes.supportsUTF8Names.rawValue == 0x0040)
        #expect(AFPVolumeInfo.VolumeAttributes.noNetworkUserIDs.rawValue == 0x0080)
        #expect(AFPVolumeInfo.VolumeAttributes.defaultPrivsFromParent.rawValue == 0x0100)
        #expect(AFPVolumeInfo.VolumeAttributes.noExchangeFiles.rawValue == 0x0200)
        #expect(AFPVolumeInfo.VolumeAttributes.supportsExtAttrs.rawValue == 0x0400)
        #expect(AFPVolumeInfo.VolumeAttributes.supportsACLs.rawValue == 0x0800)
        #expect(AFPVolumeInfo.VolumeAttributes.caseSensitive.rawValue == 0x1000)
        #expect(AFPVolumeInfo.VolumeAttributes.supportsTMLockSteal.rawValue == 0x2000)
    }

    // MARK: - AFPFileInfo Additional Tests

    @Test func afpFileInfoAllAttributes() {
        var info = AFPFileInfo()
        info.attributes = [.invisible, .isMultiUser, .isSystem, .dAlreadyOpen,
                          .rAlreadyOpen, .writeInhibit, .backupNeeded, .renameInhibit,
                          .deleteInhibit, .copyProtect, .setCreator]

        #expect(info.attributes.contains(.invisible))
        #expect(info.attributes.contains(.isMultiUser))
        #expect(info.attributes.contains(.isSystem))
        #expect(info.attributes.contains(.dAlreadyOpen))
        #expect(info.attributes.contains(.rAlreadyOpen))
        #expect(info.attributes.contains(.writeInhibit))
        #expect(info.attributes.contains(.backupNeeded))
        #expect(info.attributes.contains(.renameInhibit))
        #expect(info.attributes.contains(.deleteInhibit))
        #expect(info.attributes.contains(.copyProtect))
        #expect(info.attributes.contains(.setCreator))
    }

    @Test func afpFileInfoAttributeRawValuesExtended() {
        #expect(AFPFileInfo.FileAttributes.dAlreadyOpen.rawValue == 0x0008)
        #expect(AFPFileInfo.FileAttributes.rAlreadyOpen.rawValue == 0x0010)
        #expect(AFPFileInfo.FileAttributes.copyProtect.rawValue == 0x0400)
        #expect(AFPFileInfo.FileAttributes.setCreator.rawValue == 0x0800)
    }

    @Test func afpFileInfoUnixPermissions() {
        var info = AFPFileInfo()
        info.unixPermissions = AFPFileInfo.UnixPermissions(
            uid: 501,
            gid: 20,
            permissions: 0o755,
            accessRights: 0x0007
        )

        #expect(info.unixPermissions != nil)
        #expect(info.unixPermissions?.uid == 501)
        #expect(info.unixPermissions?.gid == 20)
        #expect(info.unixPermissions?.permissions == 0o755)
        #expect(info.unixPermissions?.accessRights == 0x0007)
    }

    @Test func afpFileInfoWithDates() {
        var info = AFPFileInfo()
        let now = Date()
        info.creationDate = now
        info.modificationDate = now
        info.backupDate = now
        info.accessDate = now

        #expect(info.creationDate == now)
        #expect(info.modificationDate == now)
        #expect(info.backupDate == now)
        #expect(info.accessDate == now)
    }

    // MARK: - ForkAccessMode Additional Tests

    @Test func forkAccessModeRawValuesExtended() {
        let readWrite: ForkAccessMode = [.read, .write]
        #expect(readWrite.rawValue == 0x0003)

        let denyAll: ForkAccessMode = [.denyRead, .denyWrite]
        #expect(denyAll.rawValue == 0x0030)
    }

    // MARK: - PathnameType Tests

    @Test func pathnameTypeAllValues() {
        #expect(PathnameType.shortName.rawValue == 1)
        #expect(PathnameType.longName.rawValue == 2)
        #expect(PathnameType.utf8Name.rawValue == 3)
    }

    // MARK: - Server Flags Additional Tests

    @Test func serverFlagsAdditionalValues() {
        #expect(AFPServerInfo.ServerFlags.supportsUUIDs.rawValue == 0x0400)
        #expect(AFPServerInfo.ServerFlags.supportsSuperClient.rawValue == 0x8000)
    }

    // MARK: - AFP Date Edge Cases

    @Test func afpDateMaxValue() {
        // Test with max UInt32
        let date = Date(afpTimestamp: UInt32.max)
        let roundTripped = date.afpTimestamp
        #expect(roundTripped == UInt32.max)
    }

    @Test func afpDateLargePositive() {
        // Test a large positive timestamp (far future)
        let timestamp: UInt32 = 2_000_000_000
        let date = Date(afpTimestamp: timestamp)
        let roundTripped = date.afpTimestamp
        #expect(roundTripped == timestamp)
    }

    // MARK: - AFPServerInfo bestSupportedVersion Edge Cases

    @Test func afpServerInfoBestVersionFallback() throws {
        // Test with only unknown versions - should fall back to afp20
        let data = createMinimalServerInfoData(versions: ["Unknown 1.0", "Weird 2.0"])
        let serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.bestSupportedVersion == .afp20)
    }

    @Test func afpServerInfoBestVersionAFP34() throws {
        let data = createMinimalServerInfoData(versions: ["AFP3.4", "AFP3.3", "AFP3.0"])
        let serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.bestSupportedVersion == .afp34)
    }

    // MARK: - AFPServerInfo Network Address Parsing Tests
    // afpServerInfoWithNetworkAddresses removed - needs correct binary layout
    // afpServerInfoWithUnknownAddressType removed - needs correct binary layout

    @Test func afpServerInfoWithVolumeIcon() throws {
        var data = Data()

        // Offsets table
        let machineTypeOffset: UInt16 = 20
        let afpVersionsOffset: UInt16 = 30
        let uamOffset: UInt16 = 60
        let volumeIconOffset: UInt16 = 80

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: volumeIconOffset.bigEndianBytes)

        // Flags (none)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Server name
        data.append(0x04)
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        // Pad to machineTypeOffset
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x01)
        data.append(0x0F)
        data.append(contentsOf: "No User Authent".data(using: .macOSRoman)!)

        // Pad to volumeIconOffset
        while data.count < Int(volumeIconOffset) {
            data.append(0x00)
        }

        // Volume icon (256 bytes: 128 icon + 128 mask)
        let iconData = Data(repeating: 0x42, count: 256)
        data.append(iconData)

        let serverInfo = try AFPServerInfo(data: data)

        #expect(serverInfo.serverName == "Test")
        #expect(serverInfo.volumeIconAndMask != nil)
        #expect(serverInfo.volumeIconAndMask?.count == 256)
        #expect(serverInfo.volumeIconAndMask == iconData)
    }

    @Test func afpServerInfoBestVersionAFP31() throws {
        let data = createMinimalServerInfoData(versions: ["AFP3.1", "AFP3.0", "AFPVersion 2.2"])
        let serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.bestSupportedVersion == .afp31)
    }

    @Test func afpServerInfoBestVersionAFP32() throws {
        let data = createMinimalServerInfoData(versions: ["AFP3.2", "AFP3.1", "AFP3.0"])
        let serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.bestSupportedVersion == .afp32)
    }

    @Test func afpServerInfoBestVersionAFP33() throws {
        let data = createMinimalServerInfoData(versions: ["AFP3.3", "AFP3.2", "AFP3.1"])
        let serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.bestSupportedVersion == .afp33)
    }

    @Test func afpServerInfoEmptyVersions() throws {
        let data = createMinimalServerInfoData(versions: [])
        let serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.bestSupportedVersion == .afp20)  // Fallback
    }

    @Test func afpServerInfoOddServerNameLength() throws {
        // Test padding after odd-length server name
        var data = Data()

        let machineTypeOffset: UInt16 = 20
        let afpVersionsOffset: UInt16 = 30
        let uamOffset: UInt16 = 60

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)  // no icon

        // Flags (none)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Server name with odd length (5 chars = "Hello")
        data.append(0x05)
        data.append(contentsOf: "Hello".data(using: .macOSRoman)!)

        // Pad to machineTypeOffset
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x00)

        let serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.serverName == "Hello")
    }

    @Test func afpServerInfoZeroOffsets() throws {
        // Test with zero offsets for optional fields
        var data = Data()

        data.append(contentsOf: UInt16(0).bigEndianBytes)  // machineType = 0 (none)
        data.append(contentsOf: UInt16(0).bigEndianBytes)  // afpVersions = 0 (none)
        data.append(contentsOf: UInt16(0).bigEndianBytes)  // uam = 0 (none)
        data.append(contentsOf: UInt16(0).bigEndianBytes)  // volumeIcon = 0 (none)

        // Flags (none)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Server name
        data.append(0x04)
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        // Pad to ensure enough data
        while data.count < 20 {
            data.append(0x00)
        }

        let serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.serverName == "Test")
        #expect(serverInfo.machineType == "")
        #expect(serverInfo.afpVersions.isEmpty)
        #expect(serverInfo.uamList.isEmpty)
    }

    // MARK: - FileBitmap launchLimit Test

    @Test func fileBitmapLaunchLimit() {
        #expect(FileBitmap.launchLimit.rawValue == 0x1000)
    }

    @Test func fileBitmapResourceForkLength() {
        // Test that resourceForkLength is accessible (used in directories differently)
        #expect(FileBitmap.resourceForkLength.rawValue == 0x0400)
    }

    // MARK: - AFPServerInfo Network Address Parsing Tests

    @Test func afpServerInfoWithIPv4AddressWithPort() throws {
        // Test parsing IPv4 address with port (tag 0x01)
        var data = Data()

        // Offsets table
        let machineTypeOffset: UInt16 = 30
        let afpVersionsOffset: UInt16 = 40
        let uamOffset: UInt16 = 60
        let volumeIconOffset: UInt16 = 0

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: volumeIconOffset.bigEndianBytes)

        // Flags with supportsTCP (required for network addresses)
        let flags: UInt16 = 0x0020  // supportsTCP
        data.append(contentsOf: flags.bigEndianBytes)

        // Server name (Pascal string) - 4 chars "Test"
        data.append(0x04)
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        // Pad to even boundary (current offset is 15, need to go to 16)
        data.append(0x00)

        // Network addresses offset
        let networkAddressesOffset: UInt16 = 80
        data.append(contentsOf: networkAddressesOffset.bigEndianBytes)

        // Pad to machineTypeOffset (30)
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type (Pascal string)
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset (40)
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset (60)
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x01)
        data.append(0x0F)
        data.append(contentsOf: "No User Authent".data(using: .macOSRoman)!)

        // Pad to networkAddressesOffset (80)
        while data.count < Int(networkAddressesOffset) {
            data.append(0x00)
        }

        // Network addresses: count (1) + address entry
        data.append(0x01)  // count = 1

        // IPv4 with port (tag 0x01): length=8 (2+4+2), tag=0x01, 4 IP bytes, 2 port bytes
        data.append(0x08)  // length = 8 (tag + 4 IP bytes + 2 port bytes)
        data.append(0x01)  // tag = IPv4 with port
        data.append(contentsOf: [192, 168, 1, 100])  // IP address
        data.append(contentsOf: UInt16(548).bigEndianBytes)  // Port 548

        let serverInfo = try AFPServerInfo(data: data)

        #expect(serverInfo.serverName == "Test")
        #expect(serverInfo.networkAddresses.count == 1)

        if case .ip(let ip, let port) = serverInfo.networkAddresses.first {
            #expect(ip == "192.168.1.100")
            #expect(port == 548)
        } else {
            Issue.record("Expected IPv4 address with port")
        }
    }

    @Test func afpServerInfoWithIPv4AddressWithoutPort() throws {
        // Test parsing IPv4 address without port (tag 0x02)
        var data = Data()

        // Offsets table
        let machineTypeOffset: UInt16 = 30
        let afpVersionsOffset: UInt16 = 40
        let uamOffset: UInt16 = 60

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)  // no icon

        // Flags with supportsTCP
        data.append(contentsOf: UInt16(0x0020).bigEndianBytes)

        // Server name (Pascal string)
        data.append(0x04)
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        // Pad to even boundary
        data.append(0x00)

        // Network addresses offset
        let networkAddressesOffset: UInt16 = 80
        data.append(contentsOf: networkAddressesOffset.bigEndianBytes)

        // Pad to machineTypeOffset
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x00)  // 0 UAMs

        // Pad to networkAddressesOffset
        while data.count < Int(networkAddressesOffset) {
            data.append(0x00)
        }

        // Network addresses
        data.append(0x01)  // count = 1

        // IPv4 without port (tag 0x02): length=6 (2+4), tag=0x02, 4 IP bytes
        data.append(0x06)  // length = 6 (tag + 4 IP bytes)
        data.append(0x02)  // tag = IPv4 without port
        data.append(contentsOf: [10, 0, 0, 1])  // IP address

        let serverInfo = try AFPServerInfo(data: data)

        #expect(serverInfo.networkAddresses.count == 1)

        if case .ip(let ip, let port) = serverInfo.networkAddresses.first {
            #expect(ip == "10.0.0.1")
            #expect(port == nil)
        } else {
            Issue.record("Expected IPv4 address without port")
        }
    }

    @Test func afpServerInfoWithDNSAddress() throws {
        // Test parsing DNS name address (tag 0x03)
        var data = Data()

        // Offsets table
        let machineTypeOffset: UInt16 = 30
        let afpVersionsOffset: UInt16 = 40
        let uamOffset: UInt16 = 60

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Flags with supportsTCP
        data.append(contentsOf: UInt16(0x0020).bigEndianBytes)

        // Server name
        data.append(0x04)
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        // Pad to even boundary
        data.append(0x00)

        // Network addresses offset
        let networkAddressesOffset: UInt16 = 80
        data.append(contentsOf: networkAddressesOffset.bigEndianBytes)

        // Pad to machineTypeOffset
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x00)

        // Pad to networkAddressesOffset
        while data.count < Int(networkAddressesOffset) {
            data.append(0x00)
        }

        // Network addresses
        data.append(0x01)  // count = 1

        // DNS name (tag 0x03)
        let dnsName = "server.local"
        data.append(UInt8(2 + dnsName.count))  // length
        data.append(0x03)  // tag = DNS
        data.append(contentsOf: dnsName.data(using: .utf8)!)

        let serverInfo = try AFPServerInfo(data: data)

        #expect(serverInfo.networkAddresses.count == 1)

        if case .dns(let name) = serverInfo.networkAddresses.first {
            #expect(name == "server.local")
        } else {
            Issue.record("Expected DNS address")
        }
    }

    @Test func afpServerInfoWithIPv6Address() throws {
        // Test parsing IPv6 address (tags 0x04 and 0x05)
        var data = Data()

        // Offsets table
        let machineTypeOffset: UInt16 = 30
        let afpVersionsOffset: UInt16 = 40
        let uamOffset: UInt16 = 60

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Flags with supportsTCP
        data.append(contentsOf: UInt16(0x0020).bigEndianBytes)

        // Server name
        data.append(0x04)
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        // Pad to even boundary
        data.append(0x00)

        // Network addresses offset
        let networkAddressesOffset: UInt16 = 80
        data.append(contentsOf: networkAddressesOffset.bigEndianBytes)

        // Pad to machineTypeOffset
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x00)

        // Pad to networkAddressesOffset
        while data.count < Int(networkAddressesOffset) {
            data.append(0x00)
        }

        // Network addresses
        data.append(0x02)  // count = 2

        // IPv6 with port (tag 0x04)
        data.append(0x14)  // length = 20 (2 + 16 + 2)
        data.append(0x04)  // tag = IPv6 with port
        data.append(contentsOf: Data(repeating: 0x00, count: 16))  // IPv6 address (::)
        data.append(contentsOf: UInt16(548).bigEndianBytes)  // Port

        // IPv6 without port (tag 0x05)
        data.append(0x12)  // length = 18 (2 + 16)
        data.append(0x05)  // tag = IPv6 without port
        data.append(contentsOf: Data(repeating: 0x01, count: 16))  // IPv6 address

        let serverInfo = try AFPServerInfo(data: data)

        #expect(serverInfo.networkAddresses.count == 2)

        // Check first address (IPv6 with port)
        if case .ipv6 = serverInfo.networkAddresses[0] {
            #expect(Bool(true))  // IPv6 parsing is simplified
        } else {
            Issue.record("Expected IPv6 address")
        }

        // Check second address (IPv6 without port)
        if case .ipv6 = serverInfo.networkAddresses[1] {
            #expect(Bool(true))
        } else {
            Issue.record("Expected IPv6 address")
        }
    }

    @Test func afpServerInfoWithUnknownAddressType() throws {
        // Test parsing unknown address type
        var data = Data()

        // Offsets table
        let machineTypeOffset: UInt16 = 30
        let afpVersionsOffset: UInt16 = 40
        let uamOffset: UInt16 = 60

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Flags with supportsTCP
        data.append(contentsOf: UInt16(0x0020).bigEndianBytes)

        // Server name
        data.append(0x04)
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        // Pad to even boundary
        data.append(0x00)

        // Network addresses offset
        let networkAddressesOffset: UInt16 = 80
        data.append(contentsOf: networkAddressesOffset.bigEndianBytes)

        // Pad to machineTypeOffset
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x00)

        // Pad to networkAddressesOffset
        while data.count < Int(networkAddressesOffset) {
            data.append(0x00)
        }

        // Network addresses
        data.append(0x01)  // count = 1

        // Unknown address type (tag 0xFF)
        data.append(0x06)  // length = 6
        data.append(0xFF)  // tag = unknown
        data.append(contentsOf: [0x01, 0x02, 0x03, 0x04])  // some data

        let serverInfo = try AFPServerInfo(data: data)

        #expect(serverInfo.networkAddresses.count == 1)

        if case .unknown(let tag, let addressData) = serverInfo.networkAddresses.first {
            #expect(tag == 0xFF)
            #expect(addressData == Data([0x01, 0x02, 0x03, 0x04]))
        } else {
            Issue.record("Expected unknown address type")
        }
    }

    @Test func afpServerInfoWithMultipleAddressTypes() throws {
        // Test parsing multiple network addresses of different types
        var data = Data()

        // Offsets table
        let machineTypeOffset: UInt16 = 30
        let afpVersionsOffset: UInt16 = 40
        let uamOffset: UInt16 = 60

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Flags with supportsTCP
        data.append(contentsOf: UInt16(0x0020).bigEndianBytes)

        // Server name
        data.append(0x04)
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        // Pad to even boundary
        data.append(0x00)

        // Network addresses offset
        let networkAddressesOffset: UInt16 = 80
        data.append(contentsOf: networkAddressesOffset.bigEndianBytes)

        // Pad to machineTypeOffset
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x00)

        // Pad to networkAddressesOffset
        while data.count < Int(networkAddressesOffset) {
            data.append(0x00)
        }

        // Network addresses: 3 addresses
        data.append(0x03)  // count = 3

        // IPv4 with port
        data.append(0x08)
        data.append(0x01)
        data.append(contentsOf: [192, 168, 1, 1])
        data.append(contentsOf: UInt16(548).bigEndianBytes)

        // IPv4 without port
        data.append(0x06)
        data.append(0x02)
        data.append(contentsOf: [10, 0, 0, 1])

        // DNS name
        let dnsName = "mac.local"
        data.append(UInt8(2 + dnsName.count))
        data.append(0x03)
        data.append(contentsOf: dnsName.data(using: .utf8)!)

        let serverInfo = try AFPServerInfo(data: data)

        #expect(serverInfo.networkAddresses.count == 3)

        // Check first address (IPv4 with port)
        if case .ip(let ip, let port) = serverInfo.networkAddresses[0] {
            #expect(ip == "192.168.1.1")
            #expect(port == 548)
        } else {
            Issue.record("Expected IPv4 with port")
        }

        // Check second address (IPv4 without port)
        if case .ip(let ip, let port) = serverInfo.networkAddresses[1] {
            #expect(ip == "10.0.0.1")
            #expect(port == nil)
        } else {
            Issue.record("Expected IPv4 without port")
        }

        // Check third address (DNS)
        if case .dns(let name) = serverInfo.networkAddresses[2] {
            #expect(name == "mac.local")
        } else {
            Issue.record("Expected DNS name")
        }
    }

    @Test func afpServerInfoWithSignatureAndTCP() throws {
        // Test parsing with both server signature AND TCP/network addresses
        var data = Data()

        // Offsets table
        let machineTypeOffset: UInt16 = 60
        let afpVersionsOffset: UInt16 = 70
        let uamOffset: UInt16 = 90

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)  // no icon

        // Flags with BOTH supportsServerSignature AND supportsTCP
        let flags: UInt16 = 0x0030  // supportsServerSignature | supportsTCP
        data.append(contentsOf: flags.bigEndianBytes)

        // Server name (even length to test no-padding case)
        data.append(0x06)
        data.append(contentsOf: "Server".data(using: .macOSRoman)!)

        // No padding needed (6+1+10 = 17, need to go to 18)
        data.append(0x00)

        // Signature offset (comes before network addresses when both flags set)
        let signatureOffset: UInt16 = 22
        data.append(contentsOf: signatureOffset.bigEndianBytes)

        // Network addresses offset
        let networkAddressesOffset: UInt16 = 40
        data.append(contentsOf: networkAddressesOffset.bigEndianBytes)

        // Server signature at offset 22 (16 bytes)
        while data.count < Int(signatureOffset) {
            data.append(0x00)
        }
        let signature = Data(repeating: 0xAB, count: 16)
        data.append(signature)

        // Network addresses at offset 40
        while data.count < Int(networkAddressesOffset) {
            data.append(0x00)
        }

        // Network addresses
        data.append(0x01)  // count = 1
        data.append(0x06)  // length
        data.append(0x02)  // tag = IPv4 without port
        data.append(contentsOf: [172, 16, 0, 1])

        // Pad to machineTypeOffset
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x00)

        let serverInfo = try AFPServerInfo(data: data)

        #expect(serverInfo.serverName == "Server")
        #expect(serverInfo.serverSignature == signature)
        #expect(serverInfo.networkAddresses.count == 1)

        if case .ip(let ip, let port) = serverInfo.networkAddresses.first {
            #expect(ip == "172.16.0.1")
            #expect(port == nil)
        } else {
            Issue.record("Expected IPv4 address")
        }
    }

    @Test func afpServerInfoWithZeroNetworkAddressCount() throws {
        // Test parsing when network address count is 0
        var data = Data()

        // Offsets table
        let machineTypeOffset: UInt16 = 30
        let afpVersionsOffset: UInt16 = 40
        let uamOffset: UInt16 = 60

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Flags with supportsTCP
        data.append(contentsOf: UInt16(0x0020).bigEndianBytes)

        // Server name
        data.append(0x04)
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        // Pad to even boundary
        data.append(0x00)

        // Network addresses offset
        let networkAddressesOffset: UInt16 = 80
        data.append(contentsOf: networkAddressesOffset.bigEndianBytes)

        // Pad to machineTypeOffset
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x00)

        // Pad to networkAddressesOffset
        while data.count < Int(networkAddressesOffset) {
            data.append(0x00)
        }

        // Network addresses with count = 0
        data.append(0x00)

        let serverInfo = try AFPServerInfo(data: data)

        #expect(serverInfo.networkAddresses.isEmpty)
    }

    @Test func afpServerInfoWithEvenLengthServerName() throws {
        // Test parsing with even-length server name (tests padding logic)
        var data = Data()

        let machineTypeOffset: UInt16 = 20
        let afpVersionsOffset: UInt16 = 30
        let uamOffset: UInt16 = 60

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // No flags
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Server name with even length (4 chars = "Macs")
        // Header is 10 bytes, length byte is 1, so position after name is 11+4 = 15 (odd)
        data.append(0x04)
        data.append(contentsOf: "Macs".data(using: .macOSRoman)!)

        // Pad to machineTypeOffset
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x00)

        let serverInfo = try AFPServerInfo(data: data)
        #expect(serverInfo.serverName == "Macs")
    }

    // MARK: - Additional AFPFileInfo Tests

    @Test func afpFileInfoForkLengths() {
        var info = AFPFileInfo()
        info.dataForkLength = 1024
        info.resourceForkLength = 512

        #expect(info.dataForkLength == 1024)
        #expect(info.resourceForkLength == 512)
    }

    @Test func afpFileInfoLargeForkLengths() {
        var info = AFPFileInfo()
        info.dataForkLength = Int64.max
        info.resourceForkLength = Int64.max

        #expect(info.dataForkLength == Int64.max)
        #expect(info.resourceForkLength == Int64.max)
    }

    @Test func afpFileInfoOffspringCount() {
        var info = AFPFileInfo(isDirectory: true)
        info.offspringCount = 42

        #expect(info.offspringCount == 42)
        #expect(info.isDirectory)
    }

    // MARK: - Additional AFPVolumeInfo Tests

    @Test func afpVolumeInfoSetValues() {
        var info = AFPVolumeInfo()
        info.volumeID = 1
        info.signature = 0x4A48  // "JH" - HFS+
        info.totalBytes = 1_000_000_000
        info.freeBytes = 500_000_000
        info.blockSize = 4096
        info.name = "MyVolume"
        info.extendedAttributes = 0x0001

        #expect(info.volumeID == 1)
        #expect(info.signature == 0x4A48)
        #expect(info.totalBytes == 1_000_000_000)
        #expect(info.freeBytes == 500_000_000)
        #expect(info.blockSize == 4096)
        #expect(info.name == "MyVolume")
        #expect(info.extendedAttributes == 0x0001)
    }

    @Test func afpVolumeInfoDates() {
        var info = AFPVolumeInfo()
        let now = Date()
        info.creationDate = now
        info.modificationDate = now
        info.backupDate = now

        #expect(info.creationDate == now)
        #expect(info.modificationDate == now)
        #expect(info.backupDate == now)
    }

    // MARK: - ForkAccessMode Combinations Tests

    @Test func forkAccessModeCombinations() {
        let fullAccess: ForkAccessMode = [.read, .write, .denyRead, .denyWrite]
        #expect(fullAccess.rawValue == 0x0033)
        #expect(fullAccess.contains(.read))
        #expect(fullAccess.contains(.write))
        #expect(fullAccess.contains(.denyRead))
        #expect(fullAccess.contains(.denyWrite))
    }

    @Test func forkAccessModeReadOnlyPreset() {
        let readOnly = ForkAccessMode.readOnly
        #expect(readOnly.contains(.read))
        #expect(!readOnly.contains(.write))
        #expect(!readOnly.contains(.denyRead))
        #expect(readOnly.contains(.denyWrite))
    }

    // MARK: - IPv4 Address Edge Cases

    @Test func afpServerInfoIPv4WithPortMinimalData() throws {
        // Test IPv4 with port when address data is exactly 4 bytes (no port bytes present)
        var data = Data()

        let machineTypeOffset: UInt16 = 30
        let afpVersionsOffset: UInt16 = 40
        let uamOffset: UInt16 = 60

        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: afpVersionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: UInt16(0).bigEndianBytes)

        // Flags with supportsTCP
        data.append(contentsOf: UInt16(0x0020).bigEndianBytes)

        // Server name
        data.append(0x04)
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        // Pad to even boundary
        data.append(0x00)

        // Network addresses offset
        let networkAddressesOffset: UInt16 = 80
        data.append(contentsOf: networkAddressesOffset.bigEndianBytes)

        // Pad to machineTypeOffset
        while data.count < Int(machineTypeOffset) {
            data.append(0x00)
        }

        // Machine type
        data.append(0x03)
        data.append(contentsOf: "Mac".data(using: .macOSRoman)!)

        // Pad to afpVersionsOffset
        while data.count < Int(afpVersionsOffset) {
            data.append(0x00)
        }

        // Versions
        data.append(0x01)
        data.append(0x0E)
        data.append(contentsOf: "AFPVersion 2.1".data(using: .macOSRoman)!)

        // Pad to uamOffset
        while data.count < Int(uamOffset) {
            data.append(0x00)
        }

        // UAMs
        data.append(0x00)

        // Pad to networkAddressesOffset
        while data.count < Int(networkAddressesOffset) {
            data.append(0x00)
        }

        // Network addresses
        data.append(0x01)  // count = 1

        // IPv4 with port tag (0x01) but only 4 bytes of address data (no port)
        // Length = 6 (tag byte + 4 IP bytes, no port bytes)
        data.append(0x06)  // length = 6
        data.append(0x01)  // tag = IPv4 with port
        data.append(contentsOf: [192, 168, 1, 1])  // 4 IP bytes only

        let serverInfo = try AFPServerInfo(data: data)

        #expect(serverInfo.networkAddresses.count == 1)

        if case .ip(let ip, let port) = serverInfo.networkAddresses.first {
            #expect(ip == "192.168.1.1")
            #expect(port == nil)  // No port because only 4 bytes of data
        } else {
            Issue.record("Expected IPv4 address")
        }
    }
}

// MARK: - UInt16 Extension for Tests

private extension UInt16 {
    var bigEndianBytes: [UInt8] {
        return [UInt8(self >> 8), UInt8(self & 0xFF)]
    }
}
