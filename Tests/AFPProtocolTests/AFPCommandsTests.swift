// AFPCommandsTests.swift
// Tests
//
// Unit tests for AFP command building

import Foundation
import Testing
@testable import AFPProtocol
@testable import Utilities

@Suite(.serialized) struct AFPCommandsTests {

    // MARK: - AFPCommand Enum Tests

    @Test func afpCommandSessionCodes() {
        #expect(AFPCommand.login.rawValue == 18)
        #expect(AFPCommand.loginCont.rawValue == 19)
        #expect(AFPCommand.logout.rawValue == 20)
        #expect(AFPCommand.getServerParams.rawValue == 16)
        #expect(AFPCommand.getServerInfo.rawValue == 15)
        #expect(AFPCommand.changePassword.rawValue == 36)
    }

    @Test func afpCommandVolumeCodes() {
        #expect(AFPCommand.openVol.rawValue == 24)
        #expect(AFPCommand.closeVol.rawValue == 2)
        #expect(AFPCommand.getVolParams.rawValue == 17)
        #expect(AFPCommand.setVolParams.rawValue == 32)
    }

    @Test func afpCommandDirectoryCodes() {
        #expect(AFPCommand.openDir.rawValue == 25)
        #expect(AFPCommand.closeDir.rawValue == 3)
        #expect(AFPCommand.enumerate.rawValue == 9)
        #expect(AFPCommand.createDir.rawValue == 6)
        #expect(AFPCommand.getFileDirParams.rawValue == 34)
        #expect(AFPCommand.setFileDirParams.rawValue == 35)
        #expect(AFPCommand.setDirParams.rawValue == 29)
    }

    @Test func afpCommandFileCodes() {
        #expect(AFPCommand.createFile.rawValue == 7)
        #expect(AFPCommand.delete.rawValue == 8)
        #expect(AFPCommand.rename.rawValue == 28)
        #expect(AFPCommand.moveAndRename.rawValue == 23)
        #expect(AFPCommand.copyFile.rawValue == 5)
        #expect(AFPCommand.setFileParams.rawValue == 30)
    }

    @Test func afpCommandForkCodes() {
        #expect(AFPCommand.openFork.rawValue == 26)
        #expect(AFPCommand.closeFork.rawValue == 4)
        #expect(AFPCommand.read.rawValue == 27)
        #expect(AFPCommand.write.rawValue == 33)
        #expect(AFPCommand.flushFork.rawValue == 11)
        #expect(AFPCommand.getForkParams.rawValue == 14)
        #expect(AFPCommand.setForkParams.rawValue == 31)
    }

    @Test func afpCommandMiscCodes() {
        #expect(AFPCommand.byteRangeLock.rawValue == 1)
        #expect(AFPCommand.flush.rawValue == 10)
        #expect(AFPCommand.mapID.rawValue == 21)
        #expect(AFPCommand.mapName.rawValue == 22)
    }

    @Test func afpCommandDesktopDatabaseCodes() {
        #expect(AFPCommand.openDT.rawValue == 48)
        #expect(AFPCommand.closeDT.rawValue == 49)
        #expect(AFPCommand.getIcon.rawValue == 51)
        #expect(AFPCommand.getIconInfo.rawValue == 52)
    }

    // MARK: - AFPCommandBuilder Initialization Tests

    @Test func commandBuilderInitWithPadding() {
        // Tests the init(command:) which adds padding byte
        let cmd = AFPCommandBuilder.getServerParams()

        #expect(cmd[0] == 16)  // FPGetSrvrParms command
        #expect(cmd[1] == 0)   // Padding byte
        #expect(cmd.count == 2)
    }

    @Test func commandBuilderInitWithoutPadding() {
        // Tests the init(commandRaw:) which does NOT add padding
        let cmd = AFPCommandBuilder.loginGuest(afpVersion: "AFP2.2")

        #expect(cmd[0] == 18)  // FPLogin command
        // Next byte should be version string length, not padding
        #expect(cmd[1] == 6)   // Length of "AFP2.2"
    }

    // MARK: - Session Commands Tests

    @Test func loginGuestCommand() {
        let cmd = AFPCommandBuilder.loginGuest(afpVersion: "AFP2.2")

        // Should start with command byte (18 = FPLogin)
        #expect(cmd[0] == 18)

        // Should contain version string
        let cmdString = String(data: cmd, encoding: .utf8) ?? ""
        #expect(cmdString.contains("AFP2.2"))
        #expect(cmdString.contains("No User Authent"))
    }

    @Test func loginGuestCommandWithCustomVersion() {
        let cmd = AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1")

        #expect(cmd[0] == 18)
        let cmdString = String(data: cmd, encoding: .macOSRoman) ?? ""
        #expect(cmdString.contains("AFPVersion 2.1"))
    }

    @Test func loginCleartextCommand() {
        let cmd = AFPCommandBuilder.loginCleartext(
            afpVersion: "AFP2.2",
            username: "test",
            password: "pass"
        )

        #expect(cmd[0] == 18)  // FPLogin command

        let cmdString = String(data: cmd, encoding: .utf8) ?? ""
        #expect(cmdString.contains("Cleartxt Passwrd"))
        #expect(cmdString.contains("test"))
    }

    @Test func loginCleartextCommandWithCustomUAM() {
        let cmd = AFPCommandBuilder.loginCleartext(
            afpVersion: "AFP2.2",
            uamName: "Custom UAM",
            username: "user",
            password: "secret"
        )

        #expect(cmd[0] == 18)
        let cmdString = String(data: cmd, encoding: .macOSRoman) ?? ""
        #expect(cmdString.contains("Custom UAM"))
    }

    @Test func loginRandNumStage1Command() {
        let cmd = AFPCommandBuilder.loginRandNumStage1(
            afpVersion: "AFP2.2",
            username: "testuser"
        )

        #expect(cmd[0] == 18)  // FPLogin
        let cmdString = String(data: cmd, encoding: .macOSRoman) ?? ""
        #expect(cmdString.contains("AFP2.2"))
        #expect(cmdString.contains("Randnum Exchange"))
        #expect(cmdString.contains("testuser"))
    }

    @Test func loginRandNumStage1CommandWithCustomUAM() {
        let cmd = AFPCommandBuilder.loginRandNumStage1(
            afpVersion: "AFPVersion 2.1",
            uamName: "Custom Randnum",
            username: "admin"
        )

        #expect(cmd[0] == 18)
        let cmdString = String(data: cmd, encoding: .macOSRoman) ?? ""
        #expect(cmdString.contains("Custom Randnum"))
    }

    @Test func loginRandNumStage2Command() {
        let encryptedChallenge = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let cmd = AFPCommandBuilder.loginRandNumStage2(encryptedChallenge: encryptedChallenge)

        #expect(cmd[0] == 19)  // FPLoginCont
        #expect(cmd[1] == 0)   // Padding byte

        // ID field (bytes 2-3) should be 0
        #expect(cmd[2] == 0)
        #expect(cmd[3] == 0)

        // Encrypted challenge starts at byte 4
        #expect(cmd[4] == 0x01)
        #expect(cmd[5] == 0x02)
    }

    @Test func loginRandNumStage2CommandWithContID() {
        let encryptedChallenge = Data([0xAB, 0xCD])
        let cmd = AFPCommandBuilder.loginRandNumStage2(encryptedChallenge: encryptedChallenge, contID: 0x1234)

        #expect(cmd[0] == 19)  // FPLoginCont

        // ID field should be 0x1234 in big endian
        #expect(cmd[2] == 0x12)
        #expect(cmd[3] == 0x34)
    }

    @Test func loginTwoWayRandNumStage1Command() {
        let cmd = AFPCommandBuilder.loginTwoWayRandNumStage1(
            afpVersion: "AFP2.2",
            username: "twowaytester"
        )

        #expect(cmd[0] == 18)  // FPLogin
        let cmdString = String(data: cmd, encoding: .macOSRoman) ?? ""
        #expect(cmdString.contains("2-Way Randnum exchange"))
        #expect(cmdString.contains("twowaytester"))
    }

    @Test func loginTwoWayRandNumStage1CommandWithCustomUAM() {
        let cmd = AFPCommandBuilder.loginTwoWayRandNumStage1(
            afpVersion: "AFPVersion 2.2",
            uamName: "Custom 2-Way",
            username: "user"
        )

        #expect(cmd[0] == 18)
        let cmdString = String(data: cmd, encoding: .macOSRoman) ?? ""
        #expect(cmdString.contains("Custom 2-Way"))
    }

    @Test func loginTwoWayRandNumStage2Command() {
        let encryptedServerChallenge = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
        let clientChallenge = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x00, 0x11])

        let cmd = AFPCommandBuilder.loginTwoWayRandNumStage2(
            encryptedServerChallenge: encryptedServerChallenge,
            clientChallenge: clientChallenge
        )

        #expect(cmd[0] == 19)  // FPLoginCont
        #expect(cmd[1] == 0)   // Padding

        // ID field (default 0)
        #expect(cmd[2] == 0)
        #expect(cmd[3] == 0)

        // Encrypted server challenge (8 bytes starting at offset 4)
        #expect(cmd[4] == 0x11)
        #expect(cmd[11] == 0x88)

        // Client challenge (8 bytes starting at offset 12)
        #expect(cmd[12] == 0xAA)
        #expect(cmd[19] == 0x11)
    }

    @Test func loginTwoWayRandNumStage2CommandWithContID() {
        let encryptedServerChallenge = Data(repeating: 0x00, count: 8)
        let clientChallenge = Data(repeating: 0xFF, count: 8)

        let cmd = AFPCommandBuilder.loginTwoWayRandNumStage2(
            encryptedServerChallenge: encryptedServerChallenge,
            clientChallenge: clientChallenge,
            contID: 0xABCD
        )

        #expect(cmd[0] == 19)

        // ID field should be 0xABCD in big endian
        #expect(cmd[2] == 0xAB)
        #expect(cmd[3] == 0xCD)
    }

    @Test func logoutCommand() {
        let cmd = AFPCommandBuilder.logout()

        #expect(cmd[0] == 20)  // FPLogout
        #expect(cmd[1] == 0)   // Padding
        #expect(cmd.count == 2)
    }

    @Test func getServerParamsCommand() {
        let cmd = AFPCommandBuilder.getServerParams()

        #expect(cmd[0] == 16)  // FPGetSrvrParms command
        #expect(cmd[1] == 0)   // Padding byte
        #expect(cmd.count == 2)
    }

    // MARK: - Volume Commands Tests

    @Test func openVolumeCommand() {
        let cmd = AFPCommandBuilder.openVolume(name: "TestVol")

        #expect(cmd[0] == 24)  // FPOpenVol command
    }

    @Test func openVolumeCommandWithBitmap() {
        let cmd = AFPCommandBuilder.openVolume(name: "MyVolume", bitmap: .full)

        #expect(cmd[0] == 24)  // FPOpenVol

        // Bitmap is at bytes 2-3 (after command + padding)
        let bitmapValue = UInt16(cmd[2]) << 8 | UInt16(cmd[3])
        #expect(bitmapValue == VolumeBitmap.full.rawValue)
    }

    @Test func openVolumeCommandWithPassword() {
        let cmd = AFPCommandBuilder.openVolume(name: "Secure", bitmap: .basic, password: "pass")

        #expect(cmd[0] == 24)

        // Password should be written as 8 bytes, null-padded
        // After command(1) + pad(1) + bitmap(2) + name length(1) + "Secure"(6) + possible pad
        // The password field should exist
        #expect(cmd.count >= 18)  // At least: 1+1+2+1+6+padding+8
    }

    @Test func closeVolumeCommand() {
        let cmd = AFPCommandBuilder.closeVolume(volumeID: 0x1234)

        #expect(cmd[0] == 2)   // FPCloseVol command
        #expect(cmd[1] == 0)   // Padding
        #expect(cmd[2] == 0x12) // Volume ID high byte
        #expect(cmd[3] == 0x34) // Volume ID low byte
    }

    @Test func getVolumeParamsCommand() {
        let cmd = AFPCommandBuilder.getVolumeParams(volumeID: 0xABCD)

        #expect(cmd[0] == 17)  // FPGetVolParms

        // Volume ID at bytes 2-3
        #expect(cmd[2] == 0xAB)
        #expect(cmd[3] == 0xCD)

        // Default bitmap is .full
        let bitmapValue = UInt16(cmd[4]) << 8 | UInt16(cmd[5])
        #expect(bitmapValue == VolumeBitmap.full.rawValue)
    }

    @Test func getVolumeParamsCommandWithCustomBitmap() {
        let cmd = AFPCommandBuilder.getVolumeParams(volumeID: 1, bitmap: .basic)

        #expect(cmd[0] == 17)

        let bitmapValue = UInt16(cmd[4]) << 8 | UInt16(cmd[5])
        #expect(bitmapValue == VolumeBitmap.basic.rawValue)
    }

    // MARK: - Directory Commands Tests

    @Test func enumerateCommand() {
        let cmd = AFPCommandBuilder.enumerate(
            volumeID: 1,
            directoryID: 2,
            fileBitmap: .basicFile,
            directoryBitmap: .basicDirectory
        )

        #expect(cmd[0] == 9)  // FPEnumerate command
    }

    @Test func enumerateCommandWithAllParams() {
        let cmd = AFPCommandBuilder.enumerate(
            volumeID: 0x0102,
            directoryID: 0x03040506,
            fileBitmap: .classicFile,
            directoryBitmap: .classicDirectory,
            reqCount: 50,
            startIndex: 10,
            path: "SubFolder"
        )

        #expect(cmd[0] == 9)  // FPEnumerate

        // Volume ID at bytes 2-3
        #expect(cmd[2] == 0x01)
        #expect(cmd[3] == 0x02)

        // Directory ID at bytes 4-7
        #expect(cmd[4] == 0x03)
        #expect(cmd[5] == 0x04)
        #expect(cmd[6] == 0x05)
        #expect(cmd[7] == 0x06)
    }

    @Test func createDirectoryCommand() {
        let cmd = AFPCommandBuilder.createDirectory(
            volumeID: 0x0001,
            directoryID: 0x00000002,
            name: "NewFolder"
        )

        #expect(cmd[0] == 6)  // FPCreateDir
        #expect(cmd[1] == 0)  // Padding

        // Volume ID
        #expect(cmd[2] == 0x00)
        #expect(cmd[3] == 0x01)

        // Directory ID
        #expect(cmd[4] == 0x00)
        #expect(cmd[5] == 0x00)
        #expect(cmd[6] == 0x00)
        #expect(cmd[7] == 0x02)
    }

    @Test func getFileDirParamsCommand() {
        let cmd = AFPCommandBuilder.getFileDirParams(
            volumeID: 0x1234,
            directoryID: 0x56789ABC,
            fileBitmap: .basicFile,
            directoryBitmap: .basicDirectory,
            path: "TestFile.txt"
        )

        #expect(cmd[0] == 34)  // FPGetFileDirParms
        #expect(cmd[1] == 0)   // Padding

        // Volume ID
        #expect(cmd[2] == 0x12)
        #expect(cmd[3] == 0x34)

        // Directory ID
        #expect(cmd[4] == 0x56)
        #expect(cmd[5] == 0x78)
        #expect(cmd[6] == 0x9A)
        #expect(cmd[7] == 0xBC)
    }

    // MARK: - File Commands Tests

    @Test func createFileCommand() {
        let cmd = AFPCommandBuilder.createFile(
            volumeID: 1,
            directoryID: 2,
            name: "NewFile"
        )

        #expect(cmd[0] == 7)  // FPCreateFile command
    }

    @Test func createFileCommandSoftCreate() {
        let cmd = AFPCommandBuilder.createFile(
            volumeID: 1,
            directoryID: 2,
            name: "File.txt",
            softCreate: true
        )

        #expect(cmd[0] == 7)  // FPCreateFile
        #expect(cmd[1] == 0x00)  // Flag: soft create
    }

    @Test func createFileCommandHardCreate() {
        let cmd = AFPCommandBuilder.createFile(
            volumeID: 1,
            directoryID: 2,
            name: "File.txt",
            softCreate: false
        )

        #expect(cmd[0] == 7)  // FPCreateFile
        #expect(cmd[1] == 0x80)  // Flag: hard create
    }

    @Test func deleteCommand() {
        let cmd = AFPCommandBuilder.delete(
            volumeID: 1,
            directoryID: 2,
            path: "OldFile"
        )

        #expect(cmd[0] == 8)  // FPDelete command
    }

    @Test func renameCommand() {
        let cmd = AFPCommandBuilder.rename(
            volumeID: 0x0001,
            directoryID: 0x00000002,
            oldPath: "OldName.txt",
            newName: "NewName.txt"
        )

        #expect(cmd[0] == 28)  // FPRename
        #expect(cmd[1] == 0)   // Padding

        // Volume ID
        #expect(cmd[2] == 0x00)
        #expect(cmd[3] == 0x01)

        // Directory ID
        #expect(cmd[4] == 0x00)
        #expect(cmd[5] == 0x00)
        #expect(cmd[6] == 0x00)
        #expect(cmd[7] == 0x02)
    }

    @Test func setFileDirParamsCommandWithCreationDate() {
        let testDate = Date(timeIntervalSince1970: 1000000000)  // Sept 9, 2001

        let cmd = AFPCommandBuilder.setFileDirParams(
            volumeID: 1,
            directoryID: 2,
            path: "test.txt",
            bitmap: .creationDate,
            creationDate: testDate
        )

        #expect(cmd[0] == 35)  // FPSetFileDirParms
    }

    @Test func setFileDirParamsCommandWithModificationDate() {
        let testDate = Date(timeIntervalSince1970: 1100000000)

        let cmd = AFPCommandBuilder.setFileDirParams(
            volumeID: 1,
            directoryID: 2,
            path: "test.txt",
            bitmap: .modificationDate,
            modificationDate: testDate
        )

        #expect(cmd[0] == 35)  // FPSetFileDirParms
    }

    @Test func setFileDirParamsCommandWithBackupDate() {
        let testDate = Date(timeIntervalSince1970: 1200000000)

        let cmd = AFPCommandBuilder.setFileDirParams(
            volumeID: 1,
            directoryID: 2,
            path: "test.txt",
            bitmap: .backupDate,
            backupDate: testDate
        )

        #expect(cmd[0] == 35)  // FPSetFileDirParms
    }

    @Test func setFileDirParamsCommandWithFinderInfo() {
        let finderInfo = Data(repeating: 0x42, count: 32)

        let cmd = AFPCommandBuilder.setFileDirParams(
            volumeID: 1,
            directoryID: 2,
            path: "test.txt",
            bitmap: .finderInfo,
            finderInfo: finderInfo
        )

        #expect(cmd[0] == 35)  // FPSetFileDirParms
    }

    @Test func setFileDirParamsCommandWithMultipleDates() {
        let createDate = Date(timeIntervalSince1970: 1000000000)
        let modDate = Date(timeIntervalSince1970: 1100000000)
        let backupDate = Date(timeIntervalSince1970: 1200000000)

        let bitmap: FileBitmap = [.creationDate, .modificationDate, .backupDate]
        let cmd = AFPCommandBuilder.setFileDirParams(
            volumeID: 1,
            directoryID: 2,
            path: "test.txt",
            bitmap: bitmap,
            creationDate: createDate,
            modificationDate: modDate,
            backupDate: backupDate
        )

        #expect(cmd[0] == 35)  // FPSetFileDirParms
    }

    // MARK: - Fork Commands Tests

    @Test func openForkCommandDataForkRead() {
        let cmd = AFPCommandBuilder.openFork(
            volumeID: 1,
            directoryID: 2,
            path: "test.txt",
            resourceFork: false,
            accessMode: .read
        )

        #expect(cmd[0] == 26)  // FPOpenFork
        #expect(cmd[1] == 0x00)  // Flag: data fork (not resource)
    }

    @Test func openForkCommandResourceFork() {
        let cmd = AFPCommandBuilder.openFork(
            volumeID: 1,
            directoryID: 2,
            path: "test.txt",
            resourceFork: true,
            accessMode: .read
        )

        #expect(cmd[0] == 26)  // FPOpenFork
        #expect(cmd[1] == 0x80)  // Flag: resource fork
    }

    @Test func openForkCommandReadWrite() {
        let cmd = AFPCommandBuilder.openFork(
            volumeID: 1,
            directoryID: 2,
            path: "test.txt",
            resourceFork: false,
            accessMode: .readWrite
        )

        #expect(cmd[0] == 26)  // FPOpenFork

        // Access mode should be .readWrite (0x0003)
        // After: command(1) + flag(1) + volumeID(2) + dirID(4) + forkBitmap(2) = offset 10
        let accessModeValue = UInt16(cmd[10]) << 8 | UInt16(cmd[11])
        #expect(accessModeValue == ForkAccessMode.readWrite.rawValue)
    }

    @Test func closeForkCommand() {
        let cmd = AFPCommandBuilder.closeFork(forkRefNum: 0xABCD)

        #expect(cmd[0] == 4)   // FPCloseFork
        #expect(cmd[1] == 0)   // Padding
        #expect(cmd[2] == 0xAB)
        #expect(cmd[3] == 0xCD)
    }

    @Test func readCommand() {
        let cmd = AFPCommandBuilder.read(
            forkRefNum: 0x0102,
            offset: 0x1000,
            length: 0x0800
        )

        #expect(cmd[0] == 27)  // FPRead command
        #expect(cmd[1] == 0)   // Padding

        // Fork ref num
        #expect(cmd[2] == 0x01)
        #expect(cmd[3] == 0x02)

        // Offset (big endian)
        #expect(cmd[4] == 0x00)
        #expect(cmd[5] == 0x00)
        #expect(cmd[6] == 0x10)
        #expect(cmd[7] == 0x00)

        // Length (big endian)
        #expect(cmd[8] == 0x00)
        #expect(cmd[9] == 0x00)
        #expect(cmd[10] == 0x08)
        #expect(cmd[11] == 0x00)
    }

    @Test func readCommandWithNewLineParams() {
        let cmd = AFPCommandBuilder.read(
            forkRefNum: 1,
            offset: 0,
            length: 100,
            newLineMask: 0xFF,
            newLineChar: 0x0A  // Newline
        )

        #expect(cmd[0] == 27)  // FPRead

        // NewLineMask and NewLineChar are at the end
        #expect(cmd[12] == 0xFF)  // NewLineMask
        #expect(cmd[13] == 0x0A)  // NewLineChar
    }

    @Test func writeCommand() {
        let cmd = AFPCommandBuilder.write(
            forkRefNum: 0x0102,
            offset: 0,
            length: 100
        )

        #expect(cmd[0] == 33)  // FPWrite command
    }

    @Test func writeCommandWithFlag() {
        let cmd = AFPCommandBuilder.write(
            forkRefNum: 0x0102,
            offset: 0,
            length: 100,
            flag: 0x80  // Offset relative to end of fork
        )

        #expect(cmd[0] == 33)  // FPWrite
        #expect(cmd[1] == 0x80)  // Flag byte
    }

    @Test func writeCommandStructure() {
        let cmd = AFPCommandBuilder.write(
            forkRefNum: 0xABCD,
            offset: 0x12345678,
            length: 0x00001000
        )

        #expect(cmd[0] == 33)  // FPWrite
        #expect(cmd[1] == 0)   // Default flag

        // Fork ref num
        #expect(cmd[2] == 0xAB)
        #expect(cmd[3] == 0xCD)

        // Offset (32-bit big endian)
        #expect(cmd[4] == 0x12)
        #expect(cmd[5] == 0x34)
        #expect(cmd[6] == 0x56)
        #expect(cmd[7] == 0x78)

        // Length (32-bit big endian)
        #expect(cmd[8] == 0x00)
        #expect(cmd[9] == 0x00)
        #expect(cmd[10] == 0x10)
        #expect(cmd[11] == 0x00)
    }

    @Test func flushForkCommand() {
        let cmd = AFPCommandBuilder.flushFork(forkRefNum: 0x1234)

        #expect(cmd[0] == 11)  // FPFlushFork
        #expect(cmd[1] == 0)   // Padding
        #expect(cmd[2] == 0x12)
        #expect(cmd[3] == 0x34)
        #expect(cmd.count == 4)
    }

    @Test func setForkParamsCommand32Bit() {
        // Test with a length that fits in 32 bits
        let cmd = AFPCommandBuilder.setForkParams(forkRefNum: 0x1234, dataForkLength: 1000)

        #expect(cmd[0] == 31)  // FPSetForkParms
        #expect(cmd[1] == 0)   // Padding

        // Fork ref num
        #expect(cmd[2] == 0x12)
        #expect(cmd[3] == 0x34)

        // Bitmap should be 0x0200 (32-bit DataForkLen)
        #expect(cmd[4] == 0x02)
        #expect(cmd[5] == 0x00)

        // Length should be 4 bytes (32-bit)
        // 1000 = 0x000003E8
        #expect(cmd[6] == 0x00)
        #expect(cmd[7] == 0x00)
        #expect(cmd[8] == 0x03)
        #expect(cmd[9] == 0xE8)
    }

    @Test func setForkParamsCommand64Bit() {
        // Test with a length that exceeds 32-bit max
        let largeLength = Int64(Int32.max) + 1

        let cmd = AFPCommandBuilder.setForkParams(forkRefNum: 0x5678, dataForkLength: largeLength)

        #expect(cmd[0] == 31)  // FPSetForkParms

        // Fork ref num
        #expect(cmd[2] == 0x56)
        #expect(cmd[3] == 0x78)

        // Bitmap should be 0x0800 (64-bit ExtDataForkLen)
        #expect(cmd[4] == 0x08)
        #expect(cmd[5] == 0x00)

        // Length should be 8 bytes (64-bit)
        #expect(cmd.count == 14)  // 1+1+2+2+8
    }

    // MARK: - Byte Range Lock Tests

    @Test func byteRangeLockCommand() {
        let cmd = AFPCommandBuilder.byteRangeLock(
            forkRefNum: 0x1234,
            offset: 100,
            length: 200
        )

        #expect(cmd[0] == 1)   // FPByteRangeLock
        #expect(cmd[1] == 0)   // Default flags

        // Fork ref num
        #expect(cmd[2] == 0x12)
        #expect(cmd[3] == 0x34)
    }

    @Test func byteRangeLockCommandWithFlags() {
        let cmd = AFPCommandBuilder.byteRangeLock(
            forkRefNum: 0x1234,
            offset: 0,
            length: 100,
            flags: 0x81  // Start from end + unlock
        )

        #expect(cmd[0] == 1)   // FPByteRangeLock
        #expect(cmd[1] == 0x81)  // Flags
    }

    // MARK: - Desktop Database Commands Tests

    @Test func openDTCommand() {
        let cmd = AFPCommandBuilder.openDT(volumeID: 0xABCD)

        #expect(cmd[0] == 48)  // FPOpenDT
        #expect(cmd[1] == 0)   // Padding
        #expect(cmd[2] == 0xAB)
        #expect(cmd[3] == 0xCD)
        #expect(cmd.count == 4)
    }

    @Test func closeDTCommand() {
        let cmd = AFPCommandBuilder.closeDT(dtRefNum: 0x1234)

        #expect(cmd[0] == 49)  // FPCloseDT
        #expect(cmd[1] == 0)   // Padding
        #expect(cmd[2] == 0x12)
        #expect(cmd[3] == 0x34)
        #expect(cmd.count == 4)
    }

    @Test func getIconCommand() {
        let creator = FourCharCode("ttxt")
        let fileType = FourCharCode("TEXT")

        let cmd = AFPCommandBuilder.getIcon(
            dtRefNum: 0x0001,
            creator: creator,
            fileType: fileType,
            iconType: 1,  // ICN#
            length: 256
        )

        #expect(cmd[0] == 51)  // FPGetIcon
        #expect(cmd[1] == 0)   // Padding

        // dtRefNum
        #expect(cmd[2] == 0x00)
        #expect(cmd[3] == 0x01)

        // Creator code "ttxt" (bytes 4-7)
        #expect(cmd[4] == 0x74)  // 't'
        #expect(cmd[5] == 0x74)  // 't'
        #expect(cmd[6] == 0x78)  // 'x'
        #expect(cmd[7] == 0x74)  // 't'

        // File type "TEXT" (bytes 8-11)
        #expect(cmd[8] == 0x54)   // 'T'
        #expect(cmd[9] == 0x45)   // 'E'
        #expect(cmd[10] == 0x58)  // 'X'
        #expect(cmd[11] == 0x54)  // 'T'

        // Icon type
        #expect(cmd[12] == 1)

        // Pad
        #expect(cmd[13] == 0)

        // Length (256 = 0x0100)
        #expect(cmd[14] == 0x01)
        #expect(cmd[15] == 0x00)
    }

    @Test func getIconInfoCommand() {
        let creator = FourCharCode("MACS")

        let cmd = AFPCommandBuilder.getIconInfo(
            dtRefNum: 0x0002,
            creator: creator,
            iconIndex: 1
        )

        #expect(cmd[0] == 52)  // FPGetIconInfo
        #expect(cmd[1] == 0)   // Padding

        // dtRefNum
        #expect(cmd[2] == 0x00)
        #expect(cmd[3] == 0x02)

        // Creator code "MACS" (bytes 4-7)
        #expect(cmd[4] == 0x4D)  // 'M'
        #expect(cmd[5] == 0x41)  // 'A'
        #expect(cmd[6] == 0x43)  // 'C'
        #expect(cmd[7] == 0x53)  // 'S'

        // Icon index
        #expect(cmd[8] == 0x00)
        #expect(cmd[9] == 0x01)
    }

    // MARK: - Response Parser Tests

    @Test func parseServerParamsResponse() throws {
        var data = Data()

        // Server time (AFP timestamp: seconds since 2000-01-01)
        // Use 0 for epoch
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        // Volume count
        data.append(0x02)

        // Volume 1: no password
        data.append(0x00)  // flags
        data.append(0x04)  // name length
        data.append(contentsOf: "Vol1".data(using: .macOSRoman)!)

        // Volume 2: has password
        data.append(0x01)  // flags (hasPassword)
        data.append(0x04)  // name length
        data.append(contentsOf: "Vol2".data(using: .macOSRoman)!)

        let result = try AFPCommandBuilder.parseServerParams(data: data)

        #expect(result.volumes.count == 2)
        #expect(result.volumes[0].name == "Vol1")
        #expect(result.volumes[0].hasPassword == false)
        #expect(result.volumes[1].name == "Vol2")
        #expect(result.volumes[1].hasPassword == true)
    }

    @Test func parseServerParamsResponseEmpty() throws {
        var data = Data()

        // Server time
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        // Volume count = 0
        data.append(0x00)

        let result = try AFPCommandBuilder.parseServerParams(data: data)

        #expect(result.volumes.isEmpty)
    }

    @Test func parseOpenVolumeResponse() throws {
        var data = Data()

        // Returned bitmap (volumeID only = 0x0020)
        data.append(contentsOf: [0x00, 0x20])

        // Volume ID
        data.append(contentsOf: [0x00, 0x01])

        let bitmap: VolumeBitmap = .volumeID
        let result = try AFPCommandBuilder.parseOpenVolume(data: data, bitmap: bitmap)

        #expect(result.volumeID == 1)
    }

    @Test func parseOpenVolumeResponseWithAttributes() throws {
        var data = Data()

        // Returned bitmap (attributes + volumeID = 0x0021)
        data.append(contentsOf: [0x00, 0x21])

        // Attributes (readOnly = 0x0001)
        data.append(contentsOf: [0x00, 0x01])

        // Volume ID
        data.append(contentsOf: [0x00, 0x02])

        let bitmap: VolumeBitmap = [.attributes, .volumeID]
        let result = try AFPCommandBuilder.parseOpenVolume(data: data, bitmap: bitmap)

        #expect(result.volumeID == 2)
        #expect(result.attributes.contains(.readOnly))
    }

    @Test func parseOpenVolumeResponseWithSignature() throws {
        var data = Data()

        // Returned bitmap (signature = 0x0002)
        data.append(contentsOf: [0x00, 0x02])

        // Signature
        data.append(contentsOf: [0x00, 0x01])  // Fixed volume

        let bitmap: VolumeBitmap = .signature
        let result = try AFPCommandBuilder.parseOpenVolume(data: data, bitmap: bitmap)

        #expect(result.signature == 1)
    }

    @Test func parseOpenVolumeResponseWithDates() throws {
        var data = Data()

        // Returned bitmap (creationDate + modificationDate + backupDate = 0x001C)
        data.append(contentsOf: [0x00, 0x1C])

        // Creation date (AFP timestamp = 0)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        // Modification date
        data.append(contentsOf: [0x00, 0x01, 0x51, 0x80])  // 86400 seconds = 1 day

        // Backup date
        data.append(contentsOf: [0x00, 0x02, 0xA3, 0x00])  // 172800 seconds = 2 days

        let bitmap: VolumeBitmap = [.creationDate, .modificationDate, .backupDate]
        let result = try AFPCommandBuilder.parseOpenVolume(data: data, bitmap: bitmap)

        #expect(result.creationDate != nil)
        #expect(result.modificationDate != nil)
        #expect(result.backupDate != nil)
    }

    @Test func parseOpenVolumeResponseWithBytes() throws {
        var data = Data()

        // Returned bitmap (bytesFree + bytesTotal = 0x00C0)
        data.append(contentsOf: [0x00, 0xC0])

        // Bytes free (1000000 = 0x000F4240)
        data.append(contentsOf: [0x00, 0x0F, 0x42, 0x40])

        // Bytes total (2000000 = 0x001E8480)
        data.append(contentsOf: [0x00, 0x1E, 0x84, 0x80])

        let bitmap: VolumeBitmap = [.bytesFree, .bytesTotal]
        let result = try AFPCommandBuilder.parseOpenVolume(data: data, bitmap: bitmap)

        #expect(result.freeBytes == 1000000)
        #expect(result.totalBytes == 2000000)
    }

    @Test func parseOpenVolumeResponseWithBlockSize() throws {
        var data = Data()

        // Returned bitmap (blockSize = 0x0800)
        data.append(contentsOf: [0x08, 0x00])

        // Block size (4096 = 0x1000)
        data.append(contentsOf: [0x00, 0x00, 0x10, 0x00])

        let bitmap: VolumeBitmap = .blockSize
        let result = try AFPCommandBuilder.parseOpenVolume(data: data, bitmap: bitmap)

        #expect(result.blockSize == 4096)
    }

    @Test func parseOpenVolumeResponseWithName() throws {
        var data = Data()

        // Returned bitmap (name = 0x0100)
        data.append(contentsOf: [0x01, 0x00])

        // Name offset (points to position 4, which is right after this offset field)
        data.append(contentsOf: [0x00, 0x02])  // Offset relative to params start (byte 2)

        // Volume name (Pascal string)
        data.append(0x07)  // length
        data.append(contentsOf: "TestVol".data(using: .macOSRoman)!)

        let bitmap: VolumeBitmap = .name
        let result = try AFPCommandBuilder.parseOpenVolume(data: data, bitmap: bitmap)

        #expect(result.name == "TestVol")
    }

    @Test func parseOpenForkResponse() throws {
        var data = Data()

        // Bitmap (no extra params requested = 0)
        data.append(contentsOf: [0x00, 0x00])

        // Fork ref num
        data.append(contentsOf: [0x00, 0x05])

        let result = try AFPCommandBuilder.parseOpenFork(data: data)

        #expect(result.forkRefNum == 5)
        #expect(result.forkLength == 0)
    }

    @Test func parseOpenForkResponseWithLength() throws {
        var data = Data()

        // Bitmap (data fork length = 0x0001)
        data.append(contentsOf: [0x00, 0x01])

        // Fork ref num
        data.append(contentsOf: [0x00, 0x10])

        // Fork length (1000 bytes)
        data.append(contentsOf: [0x00, 0x00, 0x03, 0xE8])

        let result = try AFPCommandBuilder.parseOpenFork(data: data)

        #expect(result.forkRefNum == 16)
        #expect(result.forkLength == 1000)
    }

    @Test func parseOpenDTResponse() throws {
        var data = Data()

        // DT ref num
        data.append(contentsOf: [0x00, 0x42])

        let result = try AFPCommandBuilder.parseOpenDT(data: data)

        #expect(result == 0x0042)
    }

    @Test func parseGetIconResponse() throws {
        // Icon data is returned directly
        let iconData = Data(repeating: 0xAB, count: 256)

        let result = try AFPCommandBuilder.parseGetIcon(data: iconData)

        #expect(result == iconData)
        #expect(result.count == 256)
    }

    @Test func parseGetIconInfoResponse() throws {
        var data = Data()

        // Icon tag
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x01])

        // File type "TEXT"
        data.append(contentsOf: [0x54, 0x45, 0x58, 0x54])

        // Icon type
        data.append(0x01)

        // Pad
        data.append(0x00)

        // Size
        data.append(contentsOf: [0x01, 0x00])  // 256 bytes

        let result = try AFPCommandBuilder.parseGetIconInfo(data: data)

        #expect(result.iconTag == 1)
        #expect(result.fileType.stringValue == "TEXT")
        #expect(result.iconType == 1)
        #expect(result.iconSize == 256)
    }

    // MARK: - Write Primitive Tests

    @Test func writeShortNameEmpty() {
        // Test that empty pathname writes just a zero length byte
        let cmd = AFPCommandBuilder.getFileDirParams(
            volumeID: 1,
            directoryID: 2,
            fileBitmap: .basicFile,
            directoryBitmap: .basicDirectory,
            path: ""
        )

        #expect(cmd[0] == 34)  // FPGetFileDirParms

        // After command(1) + pad(1) + volumeID(2) + dirID(4) + fileBitmap(2) + dirBitmap(2) = 12
        // Then pathname type (1 byte) + length (1 byte)
        // Type byte should be 2 (longName)
        #expect(cmd[12] == 2)

        // For empty path, length should be 0
        #expect(cmd[13] == 0)
    }

    @Test func writePathnameShortName() {
        // Short name path type
        let cmd = AFPCommandBuilder.enumerate(
            volumeID: 1,
            directoryID: 2,
            fileBitmap: .basicFile,
            directoryBitmap: .basicDirectory,
            reqCount: 100,
            startIndex: 1,
            path: ""  // Empty path
        )

        #expect(cmd[0] == 9)  // FPEnumerate
    }

    @Test func padToEvenOddCount() {
        // Test that padding works when count is odd
        // Create a command with odd-length name to test padding
        let cmd = AFPCommandBuilder.createDirectory(
            volumeID: 1,
            directoryID: 2,
            name: "Abc"  // 3 chars = odd
        )

        // Command should be padded to even length
        #expect(cmd.count % 2 == 0)
    }

    @Test func padToEvenEvenCount() {
        // Test that padding doesn't add when count is already even
        let cmd = AFPCommandBuilder.createDirectory(
            volumeID: 1,
            directoryID: 2,
            name: "Test"  // 4 chars = even
        )

        // Command should still be even
        #expect(cmd.count % 2 == 0)
    }

    // MARK: - Password Handling Tests

    @Test func writePasswordExact8Chars() {
        let cmd = AFPCommandBuilder.loginCleartext(
            afpVersion: "AFP2.2",
            username: "user",
            password: "12345678"  // Exactly 8 chars
        )

        #expect(cmd[0] == 18)  // FPLogin
    }

    @Test func writePasswordLongerThan8Chars() {
        let cmd = AFPCommandBuilder.loginCleartext(
            afpVersion: "AFP2.2",
            username: "user",
            password: "verylongpassword"  // More than 8 chars - should be truncated
        )

        #expect(cmd[0] == 18)  // FPLogin
    }

    @Test func writePasswordShorterThan8Chars() {
        let cmd = AFPCommandBuilder.loginCleartext(
            afpVersion: "AFP2.2",
            username: "user",
            password: "abc"  // Less than 8 chars - should be null-padded
        )

        #expect(cmd[0] == 18)  // FPLogin
    }

    // MARK: - Count Property Test

    @Test func commandBuilderCountProperty() {
        let cmd = AFPCommandBuilder.logout()

        #expect(cmd.count == 2)  // command byte + padding byte
    }

    // MARK: - ParseOpenVolume Edge Cases

    @Test func parseOpenVolumeResponseFull() throws {
        var data = Data()

        // Returned bitmap with multiple fields
        // attributes(0x0001) + signature(0x0002) + volumeID(0x0020) + name(0x0100) = 0x0123
        data.append(contentsOf: [0x01, 0x23])

        // Attributes
        data.append(contentsOf: [0x00, 0x03])  // readOnly + hasVolumePassword

        // Signature
        data.append(contentsOf: [0x00, 0x02])

        // Volume ID
        data.append(contentsOf: [0x00, 0x05])

        // Name offset (relative to params start at byte 2)
        data.append(contentsOf: [0x00, 0x08])  // Offset 8 from params start

        // Volume name at offset 10 (2 + 8)
        data.append(0x06)  // length
        data.append(contentsOf: "MyVol!".data(using: .macOSRoman)!)

        let bitmap: VolumeBitmap = [.attributes, .signature, .volumeID, .name]
        let result = try AFPCommandBuilder.parseOpenVolume(data: data, bitmap: bitmap)

        #expect(result.volumeID == 5)
        #expect(result.signature == 2)
        #expect(result.attributes.contains(.readOnly))
        #expect(result.attributes.contains(.hasVolumePassword))
        #expect(result.name == "MyVol!")
    }

    // MARK: - Special Character Handling in Filenames

    @Test func createFileWithSpecialChars() {
        // Test filename with characters that need sanitization
        let cmd = AFPCommandBuilder.createFile(
            volumeID: 1,
            directoryID: 2,
            name: "file:name"  // Colon is invalid in HFS
        )

        #expect(cmd[0] == 7)  // FPCreateFile
        // The colon should be replaced with dash by asMacFilename
    }

    // MARK: - Negative Number Tests

    @Test func readCommandWithNegativeOffset() {
        // AFP uses signed 32-bit values for offset
        let cmd = AFPCommandBuilder.read(
            forkRefNum: 1,
            offset: -100,  // Negative offset
            length: 50
        )

        #expect(cmd[0] == 27)  // FPRead

        // Offset should be encoded as signed 32-bit big-endian
        // -100 = 0xFFFFFF9C
        #expect(cmd[4] == 0xFF)
        #expect(cmd[5] == 0xFF)
        #expect(cmd[6] == 0xFF)
        #expect(cmd[7] == 0x9C)
    }

    @Test func writeCommandWithNegativeValues() {
        let cmd = AFPCommandBuilder.write(
            forkRefNum: 1,
            offset: -1,  // Signed -1
            length: -1   // Signed -1
        )

        #expect(cmd[0] == 33)  // FPWrite

        // Both should be 0xFFFFFFFF in big endian
        #expect(cmd[4] == 0xFF)
        #expect(cmd[5] == 0xFF)
        #expect(cmd[6] == 0xFF)
        #expect(cmd[7] == 0xFF)

        #expect(cmd[8] == 0xFF)
        #expect(cmd[9] == 0xFF)
        #expect(cmd[10] == 0xFF)
        #expect(cmd[11] == 0xFF)
    }

    @Test func byteRangeLockWithNegativeValues() {
        let cmd = AFPCommandBuilder.byteRangeLock(
            forkRefNum: 1,
            offset: Int32.min,
            length: Int32.max
        )

        #expect(cmd[0] == 1)  // FPByteRangeLock

        // Int32.min = 0x80000000
        #expect(cmd[4] == 0x80)
        #expect(cmd[5] == 0x00)
        #expect(cmd[6] == 0x00)
        #expect(cmd[7] == 0x00)

        // Int32.max = 0x7FFFFFFF
        #expect(cmd[8] == 0x7F)
        #expect(cmd[9] == 0xFF)
        #expect(cmd[10] == 0xFF)
        #expect(cmd[11] == 0xFF)
    }

    // MARK: - Long Filename Truncation Tests

    @Test func createFileWithLongName() {
        // Test filename longer than 31 chars (HFS limit)
        let longName = String(repeating: "a", count: 50)
        let cmd = AFPCommandBuilder.createFile(
            volumeID: 1,
            directoryID: 2,
            name: longName
        )

        #expect(cmd[0] == 7)  // FPCreateFile
        // Name should be truncated to 31 chars maximum for shortName
    }

    // MARK: - SetForkParams Boundary Tests

    @Test func setForkParamsAtBoundary() {
        // Test at exact Int32.max boundary
        let cmd = AFPCommandBuilder.setForkParams(
            forkRefNum: 1,
            dataForkLength: Int64(Int32.max)
        )

        #expect(cmd[0] == 31)  // FPSetForkParms

        // Should use 32-bit format
        #expect(cmd[4] == 0x02)  // Bitmap for 32-bit
        #expect(cmd[5] == 0x00)
    }

    @Test func setForkParamsZeroLength() {
        let cmd = AFPCommandBuilder.setForkParams(forkRefNum: 1, dataForkLength: 0)

        #expect(cmd[0] == 31)  // FPSetForkParms

        // Length should be 0
        #expect(cmd[6] == 0x00)
        #expect(cmd[7] == 0x00)
        #expect(cmd[8] == 0x00)
        #expect(cmd[9] == 0x00)
    }

    // MARK: - Icon Command Tests with Different Types

    @Test func getIconCommandAllIconTypes() {
        let creator = FourCharCode("test")
        let fileType = FourCharCode("TYPE")

        // Test all 6 icon types
        for iconType: UInt8 in 1...6 {
            let cmd = AFPCommandBuilder.getIcon(
                dtRefNum: 1,
                creator: creator,
                fileType: fileType,
                iconType: iconType,
                length: 256
            )

            #expect(cmd[0] == 51)  // FPGetIcon
            #expect(cmd[12] == iconType)
        }
    }

    @Test func getIconInfoCommandMultipleIndices() {
        let creator = FourCharCode("APPL")

        for index: UInt16 in 1...10 {
            let cmd = AFPCommandBuilder.getIconInfo(
                dtRefNum: 1,
                creator: creator,
                iconIndex: index
            )

            #expect(cmd[0] == 52)  // FPGetIconInfo

            // Verify index is encoded correctly
            let encodedIndex = UInt16(cmd[8]) << 8 | UInt16(cmd[9])
            #expect(encodedIndex == index)
        }
    }

    // MARK: - Additional Coverage Tests

    @Test func parseOpenVolumeResponseNameOffsetZero() throws {
        // Test name offset == 0 case - name follows immediately at current position
        var data = Data()

        // Returned bitmap (name only = 0x0100)
        data.append(contentsOf: [0x01, 0x00])

        // Name offset = 0 (indicates name is at current position)
        data.append(contentsOf: [0x00, 0x00])

        // Volume name (Pascal string) immediately following
        data.append(0x04)  // length
        data.append(contentsOf: "Test".data(using: .macOSRoman)!)

        let bitmap: VolumeBitmap = .name
        let result = try AFPCommandBuilder.parseOpenVolume(data: data, bitmap: bitmap)

        #expect(result.name == "Test")
    }

    @Test func parseOpenVolumeResponseNameOffsetFFFF() throws {
        // Test name offset == 0xFFFF case - special case meaning name at current position
        var data = Data()

        // Returned bitmap (name only = 0x0100)
        data.append(contentsOf: [0x01, 0x00])

        // Name offset = 0xFFFF (special value meaning name at current position)
        data.append(contentsOf: [0xFF, 0xFF])

        // Volume name (Pascal string) immediately following
        data.append(0x05)  // length
        data.append(contentsOf: "Test2".data(using: .macOSRoman)!)

        let bitmap: VolumeBitmap = .name
        let result = try AFPCommandBuilder.parseOpenVolume(data: data, bitmap: bitmap)

        #expect(result.name == "Test2")
    }

    @Test func parseOpenForkResponseBitmapSetNoLength() throws {
        // Test bitmap indicates length but insufficient data
        var data = Data()

        // Bitmap (data fork length = 0x0001) - claims to have length
        data.append(contentsOf: [0x00, 0x01])

        // Fork ref num
        data.append(contentsOf: [0x00, 0x20])

        // No length data - tests the `input.count >= 4` condition

        let result = try AFPCommandBuilder.parseOpenFork(data: data)

        #expect(result.forkRefNum == 32)
        #expect(result.forkLength == 0)  // Should be 0 since no data
    }

    @Test func writePascalStringTruncation() {
        // Test that strings longer than 255 chars are truncated
        let longString = String(repeating: "x", count: 300)
        let cmd = AFPCommandBuilder.loginGuest(afpVersion: longString)

        // Command byte + version string (truncated to 255)
        #expect(cmd[0] == 18)  // FPLogin
        #expect(cmd[1] == 255)  // Length byte should be 255 (max for Pascal string)
    }

    @Test func setForkParamsAt64BitBoundary() {
        // Test with Int64(Int32.max) + 100 to ensure 64-bit path is taken
        let largeLength = Int64(Int32.max) + 100

        let cmd = AFPCommandBuilder.setForkParams(forkRefNum: 0x9999, dataForkLength: largeLength)

        #expect(cmd[0] == 31)  // FPSetForkParms

        // Fork ref num
        #expect(cmd[2] == 0x99)
        #expect(cmd[3] == 0x99)

        // Bitmap should be 0x0800 (64-bit ExtDataForkLen)
        #expect(cmd[4] == 0x08)
        #expect(cmd[5] == 0x00)

        // Length is 64-bit - 0x0000000080000063 (Int32.max + 100)
        #expect(cmd[6] == 0x00)
        #expect(cmd[7] == 0x00)
        #expect(cmd[8] == 0x00)
        #expect(cmd[9] == 0x00)
        #expect(cmd[10] == 0x80)
        #expect(cmd[11] == 0x00)
        #expect(cmd[12] == 0x00)
        #expect(cmd[13] == 0x63)
    }

    @Test func setForkParamsNegativeLength() {
        // Test negative length (treated as large positive in 64-bit context)
        let cmd = AFPCommandBuilder.setForkParams(forkRefNum: 1, dataForkLength: -1)

        #expect(cmd[0] == 31)  // FPSetForkParms

        // -1 as Int64 is 0xFFFFFFFFFFFFFFFF, which is > Int32.max
        // So it should use 64-bit format
        #expect(cmd[4] == 0x08)  // 64-bit bitmap
        #expect(cmd[5] == 0x00)

        // All bytes should be 0xFF for -1
        #expect(cmd[6] == 0xFF)
        #expect(cmd[7] == 0xFF)
        #expect(cmd[8] == 0xFF)
        #expect(cmd[9] == 0xFF)
        #expect(cmd[10] == 0xFF)
        #expect(cmd[11] == 0xFF)
        #expect(cmd[12] == 0xFF)
        #expect(cmd[13] == 0xFF)
    }

    @Test func openVolumeWithEmptyPassword() {
        // Test with empty password string
        let cmd = AFPCommandBuilder.openVolume(name: "Vol", bitmap: .basic, password: "")

        #expect(cmd[0] == 24)  // FPOpenVol

        // Password should still be 8 bytes, all zeros
        let cmdWithoutPassword = AFPCommandBuilder.openVolume(name: "Vol", bitmap: .basic, password: nil)
        #expect(cmd.count > cmdWithoutPassword.count)
    }

    @Test func openVolumePasswordPadding() {
        // Test password padding when name results in odd byte count
        let cmd = AFPCommandBuilder.openVolume(name: "ABC", bitmap: .basic, password: "test")

        #expect(cmd[0] == 24)  // FPOpenVol
        // The command should be properly aligned with even padding before password
        #expect(cmd.count % 2 == 0)
    }

    @Test func setFileDirParamsWithAllParams() {
        // Test with ALL optional parameters to ensure all bitmap paths are covered
        let createDate = Date(timeIntervalSince1970: 1000000000)
        let modDate = Date(timeIntervalSince1970: 1100000000)
        let backupDate = Date(timeIntervalSince1970: 1200000000)
        let finderInfo = Data(repeating: 0xAB, count: 32)

        let bitmap: FileBitmap = [.creationDate, .modificationDate, .backupDate, .finderInfo]
        let cmd = AFPCommandBuilder.setFileDirParams(
            volumeID: 0x1234,
            directoryID: 0x56789ABC,
            path: "allparams.txt",
            bitmap: bitmap,
            creationDate: createDate,
            modificationDate: modDate,
            backupDate: backupDate,
            finderInfo: finderInfo
        )

        #expect(cmd[0] == 35)  // FPSetFileDirParms

        // Volume ID
        #expect(cmd[2] == 0x12)
        #expect(cmd[3] == 0x34)

        // Directory ID
        #expect(cmd[4] == 0x56)
        #expect(cmd[5] == 0x78)
        #expect(cmd[6] == 0x9A)
        #expect(cmd[7] == 0xBC)
    }

    @Test func setFileDirParamsWithEmptyBitmap() {
        // Test with empty bitmap (no parameters to set)
        let cmd = AFPCommandBuilder.setFileDirParams(
            volumeID: 1,
            directoryID: 2,
            path: "empty.txt",
            bitmap: []
        )

        #expect(cmd[0] == 35)  // FPSetFileDirParms

        // Bitmap should be 0
        #expect(cmd[8] == 0x00)
        #expect(cmd[9] == 0x00)
    }

    @Test func openForkCommandWriteOnly() {
        let cmd = AFPCommandBuilder.openFork(
            volumeID: 1,
            directoryID: 2,
            path: "test.txt",
            resourceFork: false,
            accessMode: .write
        )

        #expect(cmd[0] == 26)  // FPOpenFork

        // Access mode should be .write (0x0002)
        let accessModeValue = UInt16(cmd[10]) << 8 | UInt16(cmd[11])
        #expect(accessModeValue == ForkAccessMode.write.rawValue)
    }

    @Test func openForkCommandDenyRead() {
        let cmd = AFPCommandBuilder.openFork(
            volumeID: 1,
            directoryID: 2,
            path: "test.txt",
            resourceFork: false,
            accessMode: .denyRead
        )

        #expect(cmd[0] == 26)  // FPOpenFork

        // Access mode should be .denyRead (0x0010)
        let accessModeValue = UInt16(cmd[10]) << 8 | UInt16(cmd[11])
        #expect(accessModeValue == ForkAccessMode.denyRead.rawValue)
    }

    @Test func openForkCommandDenyWrite() {
        let cmd = AFPCommandBuilder.openFork(
            volumeID: 1,
            directoryID: 2,
            path: "test.txt",
            resourceFork: false,
            accessMode: .denyWrite
        )

        #expect(cmd[0] == 26)  // FPOpenFork

        // Access mode should be .denyWrite (0x0020)
        let accessModeValue = UInt16(cmd[10]) << 8 | UInt16(cmd[11])
        #expect(accessModeValue == ForkAccessMode.denyWrite.rawValue)
    }

    @Test func byteRangeLockUnlockFlag() {
        // Test unlock flag (0x80)
        let cmd = AFPCommandBuilder.byteRangeLock(
            forkRefNum: 1,
            offset: 0,
            length: 100,
            flags: 0x80  // Unlock
        )

        #expect(cmd[0] == 1)   // FPByteRangeLock
        #expect(cmd[1] == 0x80)  // Unlock flag
    }

    @Test func byteRangeLockStartFromEnd() {
        // Test start from end flag (0x01)
        let cmd = AFPCommandBuilder.byteRangeLock(
            forkRefNum: 1,
            offset: -50,  // Negative offset from end
            length: 50,
            flags: 0x01  // Start from end
        )

        #expect(cmd[0] == 1)   // FPByteRangeLock
        #expect(cmd[1] == 0x01)  // Start from end flag
    }

    @Test func parseServerParamsWithManyVolumes() throws {
        var data = Data()

        // Server time
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x01])  // 1 second since 2000

        // Volume count = 5
        data.append(0x05)

        // 5 volumes with alternating password flags
        for i in 0..<5 {
            data.append(UInt8(i % 2))  // flags: 0, 1, 0, 1, 0
            let name = "Vol\(i)"
            data.append(UInt8(name.count))
            data.append(contentsOf: name.data(using: .macOSRoman)!)
        }

        let result = try AFPCommandBuilder.parseServerParams(data: data)

        #expect(result.volumes.count == 5)
        #expect(result.volumes[0].hasPassword == false)
        #expect(result.volumes[1].hasPassword == true)
        #expect(result.volumes[2].hasPassword == false)
        #expect(result.volumes[3].hasPassword == true)
        #expect(result.volumes[4].hasPassword == false)
    }

    @Test func parseOpenVolumeResponseAllFieldsCombined() throws {
        var data = Data()

        // All fixed fields bitmap:
        // attributes(0x0001) + signature(0x0002) + creationDate(0x0004) +
        // modificationDate(0x0008) + backupDate(0x0010) + volumeID(0x0020) +
        // bytesFree(0x0040) + bytesTotal(0x0080) + blockSize(0x0800) + name(0x0100)
        // = 0x09FF
        data.append(contentsOf: [0x09, 0xFF])

        // Attributes
        data.append(contentsOf: [0x00, 0x05])  // readOnly + hasPassword

        // Signature
        data.append(contentsOf: [0x00, 0x03])

        // Creation date
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])

        // Modification date
        data.append(contentsOf: [0x00, 0x00, 0x01, 0x00])

        // Backup date
        data.append(contentsOf: [0x00, 0x00, 0x02, 0x00])

        // Volume ID
        data.append(contentsOf: [0x00, 0x42])

        // Bytes free
        data.append(contentsOf: [0x00, 0x10, 0x00, 0x00])

        // Bytes total
        data.append(contentsOf: [0x00, 0x20, 0x00, 0x00])

        // Block size
        data.append(contentsOf: [0x00, 0x00, 0x10, 0x00])  // 4096

        // Name offset (relative to params start, which is byte 2)
        data.append(contentsOf: [0x00, 0x1A])

        // Volume name at current position
        data.append(0x08)  // length
        data.append(contentsOf: "FullTest".data(using: .macOSRoman)!)

        let bitmap: VolumeBitmap = [.attributes, .signature, .creationDate, .modificationDate,
                                     .backupDate, .volumeID, .bytesFree, .bytesTotal, .blockSize, .name]
        let result = try AFPCommandBuilder.parseOpenVolume(data: data, bitmap: bitmap)

        #expect(result.volumeID == 0x42)
        #expect(result.signature == 3)
        #expect(result.blockSize == 4096)
        #expect(result.freeBytes == 0x100000)
        #expect(result.totalBytes == 0x200000)
        #expect(result.name == "FullTest")
        #expect(result.attributes.contains(.readOnly))
    }

    @Test func getIconCommandMaxLength() {
        let creator = FourCharCode("test")
        let fileType = FourCharCode("TYPE")

        // Test with maximum icon length (icl8 = 1024 bytes)
        let cmd = AFPCommandBuilder.getIcon(
            dtRefNum: 1,
            creator: creator,
            fileType: fileType,
            iconType: 3,  // icl8
            length: 1024
        )

        #expect(cmd[0] == 51)  // FPGetIcon

        // Length should be 1024 = 0x0400
        #expect(cmd[14] == 0x04)
        #expect(cmd[15] == 0x00)
    }

    @Test func parseGetIconInfoWithDifferentTypes() throws {
        var data = Data()

        // Icon tag
        data.append(contentsOf: [0x12, 0x34, 0x56, 0x78])

        // File type "APPL"
        data.append(contentsOf: [0x41, 0x50, 0x50, 0x4C])  // "APPL"

        // Icon type 6 (ics8)
        data.append(0x06)

        // Pad
        data.append(0x00)

        // Size 64 bytes
        data.append(contentsOf: [0x00, 0x40])

        let result = try AFPCommandBuilder.parseGetIconInfo(data: data)

        #expect(result.iconTag == 0x12345678)
        #expect(result.fileType.stringValue == "APPL")
        #expect(result.iconType == 6)
        #expect(result.iconSize == 64)
    }

    @Test func parseGetIconEmptyData() throws {
        let iconData = Data()

        let result = try AFPCommandBuilder.parseGetIcon(data: iconData)

        #expect(result.isEmpty)
    }
}
