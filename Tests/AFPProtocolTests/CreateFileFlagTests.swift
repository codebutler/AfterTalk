// CreateFileFlagTests.swift
// AFPProtocolTests
//
// FPCreateFile's first byte selects soft create (fail if the file exists) or
// hard create (empty the existing file's forks and reuse it). Replacing a file
// depends on the hard-create path: opening an existing fork and writing from
// offset zero leaves the tail of a longer file behind, so a 100-byte file
// "replaced" by a 10-byte one would keep 90 bytes of the old contents.

import Foundation
import Testing

@testable import AFPProtocol

@Suite struct CreateFileFlagTests {

    @Test("A soft create clears the hard-create flag")
    func softCreateFlag() throws {
        let cmd = try AFPCommandBuilder.createFile(
            volumeID: 1, directoryID: 2, name: "File", softCreate: true)
        #expect(cmd[0] == UInt8(AFPCommand.createFile.rawValue))
        #expect(cmd[1] == 0x00)
    }

    @Test("A hard create sets bit 7 of the flag byte")
    func hardCreateFlag() throws {
        let cmd = try AFPCommandBuilder.createFile(
            volumeID: 1, directoryID: 2, name: "File", softCreate: false)
        #expect(cmd[1] == 0x80)
    }

    @Test("The volume and directory follow the flag byte")
    func headerLayout() throws {
        let cmd = try AFPCommandBuilder.createFile(
            volumeID: 0x1234, directoryID: 0x0000_0002, name: "File", softCreate: true)
        #expect(cmd[2] == 0x12 && cmd[3] == 0x34)
        #expect(Array(cmd[4..<8]) == [0x00, 0x00, 0x00, 0x02])
    }
}
