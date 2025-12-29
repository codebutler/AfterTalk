// AFPCommandsTests.swift
// Tests
//
// Unit tests for AFP command building

import XCTest
@testable import AFPProtocol

final class AFPCommandsTests: XCTestCase {

    func testLoginGuestCommand() {
        let cmd = AFPCommandBuilder.loginGuest(afpVersion: "AFP2.2")

        // Should start with command byte (18 = FPLogin)
        XCTAssertEqual(cmd[0], 18)

        // Should contain version string
        let cmdString = String(data: cmd, encoding: .utf8) ?? ""
        XCTAssertTrue(cmdString.contains("AFP2.2"))
        XCTAssertTrue(cmdString.contains("No User Authent"))
    }

    func testLoginCleartextCommand() {
        let cmd = AFPCommandBuilder.loginCleartext(
            afpVersion: "AFP2.2",
            username: "test",
            password: "pass"
        )

        XCTAssertEqual(cmd[0], 18)  // FPLogin command

        let cmdString = String(data: cmd, encoding: .utf8) ?? ""
        XCTAssertTrue(cmdString.contains("Cleartxt Passwrd"))
        XCTAssertTrue(cmdString.contains("test"))
    }

    func testGetServerParamsCommand() {
        let cmd = AFPCommandBuilder.getServerParams()

        XCTAssertEqual(cmd[0], 16)  // FPGetSrvrParms command
        XCTAssertEqual(cmd[1], 0)   // Padding byte
        XCTAssertEqual(cmd.count, 2)
    }

    func testOpenVolumeCommand() {
        let cmd = AFPCommandBuilder.openVolume(name: "TestVol")

        XCTAssertEqual(cmd[0], 24)  // FPOpenVol command
    }

    func testCloseVolumeCommand() {
        let cmd = AFPCommandBuilder.closeVolume(volumeID: 0x1234)

        XCTAssertEqual(cmd[0], 2)   // FPCloseVol command
        XCTAssertEqual(cmd[1], 0)   // Padding
        XCTAssertEqual(cmd[2], 0x12) // Volume ID high byte
        XCTAssertEqual(cmd[3], 0x34) // Volume ID low byte
    }

    func testReadCommand() {
        let cmd = AFPCommandBuilder.read(
            forkRefNum: 0x0102,
            offset: 0x1000,
            length: 0x0800
        )

        XCTAssertEqual(cmd[0], 27)  // FPRead command
        XCTAssertEqual(cmd[1], 0)   // Padding

        // Fork ref num
        XCTAssertEqual(cmd[2], 0x01)
        XCTAssertEqual(cmd[3], 0x02)

        // Offset (big endian)
        XCTAssertEqual(cmd[4], 0x00)
        XCTAssertEqual(cmd[5], 0x00)
        XCTAssertEqual(cmd[6], 0x10)
        XCTAssertEqual(cmd[7], 0x00)

        // Length (big endian)
        XCTAssertEqual(cmd[8], 0x00)
        XCTAssertEqual(cmd[9], 0x00)
        XCTAssertEqual(cmd[10], 0x08)
        XCTAssertEqual(cmd[11], 0x00)
    }

    func testWriteCommand() {
        let cmd = AFPCommandBuilder.write(
            forkRefNum: 0x0102,
            offset: 0,
            length: 100
        )

        XCTAssertEqual(cmd[0], 33)  // FPWrite command
    }

    func testCreateFileCommand() {
        let cmd = AFPCommandBuilder.createFile(
            volumeID: 1,
            directoryID: 2,
            name: "NewFile"
        )

        XCTAssertEqual(cmd[0], 4)  // FPCreateFile command
    }

    func testDeleteCommand() {
        let cmd = AFPCommandBuilder.delete(
            volumeID: 1,
            directoryID: 2,
            path: "OldFile"
        )

        XCTAssertEqual(cmd[0], 8)  // FPDelete command
    }

    func testEnumerateCommand() {
        let cmd = AFPCommandBuilder.enumerate(
            volumeID: 1,
            directoryID: 2,
            fileBitmap: .basicFile,
            directoryBitmap: .basicDirectory
        )

        XCTAssertEqual(cmd[0], 9)  // FPEnumerate command
    }
}
