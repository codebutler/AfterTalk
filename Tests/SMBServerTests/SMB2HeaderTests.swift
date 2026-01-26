// SMB2HeaderTests.swift
// Tests
//
// Unit tests for SMB2 header structures and enums

import Foundation
import Testing
@testable import SMBServer

@Suite(.serialized) struct SMB2HeaderTests {

    // MARK: - Protocol ID Constants

    @Test func smb1ProtocolID() {
        // 0xFF 'S' 'M' 'B' in little-endian = 0x424D53FF
        #expect(SMB1_PROTOCOL_ID == 0x424D53FF)
    }

    @Test func smb2ProtocolID() {
        // 0xFE 'S' 'M' 'B' in little-endian = 0x424D53FE
        #expect(SMB2_PROTOCOL_ID == 0x424D53FE)
    }

    @Test func smb2HeaderSize() {
        #expect(SMB2_HEADER_SIZE == 64)
    }

    // MARK: - SMB2Command Tests

    @Test func smb2CommandValues() {
        #expect(SMB2Command.negotiate.rawValue == 0x0000)
        #expect(SMB2Command.sessionSetup.rawValue == 0x0001)
        #expect(SMB2Command.logoff.rawValue == 0x0002)
        #expect(SMB2Command.treeConnect.rawValue == 0x0003)
        #expect(SMB2Command.treeDisconnect.rawValue == 0x0004)
        #expect(SMB2Command.create.rawValue == 0x0005)
        #expect(SMB2Command.close.rawValue == 0x0006)
        #expect(SMB2Command.flush.rawValue == 0x0007)
        #expect(SMB2Command.read.rawValue == 0x0008)
        #expect(SMB2Command.write.rawValue == 0x0009)
        #expect(SMB2Command.lock.rawValue == 0x000A)
        #expect(SMB2Command.ioctl.rawValue == 0x000B)
        #expect(SMB2Command.cancel.rawValue == 0x000C)
        #expect(SMB2Command.echo.rawValue == 0x000D)
        #expect(SMB2Command.queryDirectory.rawValue == 0x000E)
        #expect(SMB2Command.changeNotify.rawValue == 0x000F)
        #expect(SMB2Command.queryInfo.rawValue == 0x0010)
        #expect(SMB2Command.setInfo.rawValue == 0x0011)
        #expect(SMB2Command.oplockBreak.rawValue == 0x0012)
        #expect(SMB2Command.serverToClientNotification.rawValue == 0x0013)
    }

    // MARK: - SMB2Flags Tests

    @Test func smb2FlagsValues() {
        #expect(SMB2Flags.serverToRedir.rawValue == 0x00000001)
        #expect(SMB2Flags.asyncCommand.rawValue == 0x00000002)
        #expect(SMB2Flags.relatedOperations.rawValue == 0x00000004)
        #expect(SMB2Flags.signed.rawValue == 0x00000008)
        #expect(SMB2Flags.priorityMask.rawValue == 0x00000070)
        #expect(SMB2Flags.dfsOperations.rawValue == 0x10000000)
        #expect(SMB2Flags.replayOperation.rawValue == 0x20000000)
    }

    @Test func smb2FlagsOptionSet() {
        let flags: SMB2Flags = [.serverToRedir, .signed]
        #expect(flags.contains(.serverToRedir))
        #expect(flags.contains(.signed))
        #expect(!flags.contains(.asyncCommand))
        #expect(flags.rawValue == 0x00000009)
    }

    @Test func smb2FlagsEmpty() {
        let flags: SMB2Flags = []
        #expect(flags.rawValue == 0)
        #expect(!flags.contains(.serverToRedir))
    }

    // MARK: - SMB2Header Tests

    @Test func smb2HeaderDefaultInit() {
        let header = SMB2Header(command: .negotiate)

        #expect(header.protocolId == SMB2_PROTOCOL_ID)
        #expect(header.structureSize == 64)
        #expect(header.creditCharge == 0)
        #expect(header.status == 0)
        #expect(header.command == .negotiate)
        #expect(header.credits == 0)
        #expect(header.flags.rawValue == 0)
        #expect(header.nextCommand == 0)
        #expect(header.messageId == 0)
        #expect(header.reserved == 0)
        #expect(header.treeId == 0)
        #expect(header.sessionId == 0)
    }

    @Test func smb2HeaderFullInit() {
        let header = SMB2Header(
            protocolId: SMB2_PROTOCOL_ID,
            structureSize: 64,
            creditCharge: 1,
            status: 0x12345678,
            command: .read,
            credits: 10,
            flags: [.serverToRedir, .signed],
            nextCommand: 128,
            messageId: 999,
            reserved: 0,
            treeId: 42,
            sessionId: 12345,
            signature: (0xAAAABBBBCCCCDDDD, 0x1111222233334444)
        )

        #expect(header.creditCharge == 1)
        #expect(header.status == 0x12345678)
        #expect(header.command == .read)
        #expect(header.credits == 10)
        #expect(header.flags.contains(.serverToRedir))
        #expect(header.flags.contains(.signed))
        #expect(header.nextCommand == 128)
        #expect(header.messageId == 999)
        #expect(header.treeId == 42)
        #expect(header.sessionId == 12345)
        #expect(header.signature.0 == 0xAAAABBBBCCCCDDDD)
        #expect(header.signature.1 == 0x1111222233334444)
    }

    @Test func smb2HeaderResponse() {
        var request = SMB2Header(command: .read)
        request.messageId = 100
        request.sessionId = 200
        request.treeId = 300

        let response = SMB2Header.response(to: request)

        #expect(response.command == .read)
        #expect(response.status == NTStatus.success.rawValue)
        #expect(response.flags.contains(.serverToRedir))
        #expect(response.messageId == 100)
        #expect(response.sessionId == 200)
        #expect(response.treeId == 300)
        #expect(response.credits == 1)
    }

    @Test func smb2HeaderResponseWithError() {
        let request = SMB2Header(command: .create)
        let response = SMB2Header.response(to: request, status: .accessDenied)

        #expect(response.status == NTStatus.accessDenied.rawValue)
    }

    // MARK: - SMB2Dialect Tests

    @Test func smb2DialectValues() {
        #expect(SMB2Dialect.smb202.rawValue == 0x0202)
        #expect(SMB2Dialect.smb210.rawValue == 0x0210)
        #expect(SMB2Dialect.smb300.rawValue == 0x0300)
        #expect(SMB2Dialect.smb302.rawValue == 0x0302)
        #expect(SMB2Dialect.smb311.rawValue == 0x0311)
        #expect(SMB2Dialect.wildcard.rawValue == 0x02FF)
    }

    @Test func smb2DialectDescriptions() {
        #expect(SMB2Dialect.smb202.description == "SMB 2.0.2")
        #expect(SMB2Dialect.smb210.description == "SMB 2.1")
        #expect(SMB2Dialect.smb300.description == "SMB 3.0")
        #expect(SMB2Dialect.smb302.description == "SMB 3.0.2")
        #expect(SMB2Dialect.smb311.description == "SMB 3.1.1")
        #expect(SMB2Dialect.wildcard.description == "SMB 2.???")
    }

    @Test func smb2DialectCaseIterable() {
        // All cases should be iterable
        let allCases = SMB2Dialect.allCases
        #expect(allCases.count == 6)
        #expect(allCases.contains(.smb202))
        #expect(allCases.contains(.smb311))
    }

    // MARK: - SMB2SecurityMode Tests

    @Test func smb2SecurityModeValues() {
        #expect(SMB2SecurityMode.signingEnabled.rawValue == 0x0001)
        #expect(SMB2SecurityMode.signingRequired.rawValue == 0x0002)
    }

    @Test func smb2SecurityModeOptionSet() {
        let mode: SMB2SecurityMode = [.signingEnabled, .signingRequired]
        #expect(mode.contains(.signingEnabled))
        #expect(mode.contains(.signingRequired))
        #expect(mode.rawValue == 0x0003)
    }

    // MARK: - SMB2Capabilities Tests

    @Test func smb2CapabilitiesValues() {
        #expect(SMB2Capabilities.dfs.rawValue == 0x00000001)
        #expect(SMB2Capabilities.leasing.rawValue == 0x00000002)
        #expect(SMB2Capabilities.largeMTU.rawValue == 0x00000004)
        #expect(SMB2Capabilities.multiChannel.rawValue == 0x00000008)
        #expect(SMB2Capabilities.persistentHandles.rawValue == 0x00000010)
        #expect(SMB2Capabilities.directoryLeasing.rawValue == 0x00000020)
        #expect(SMB2Capabilities.encryption.rawValue == 0x00000040)
        #expect(SMB2Capabilities.notifications.rawValue == 0x00000080)
    }

    @Test func smb2CapabilitiesOptionSet() {
        let caps: SMB2Capabilities = [.dfs, .leasing, .largeMTU]
        #expect(caps.contains(.dfs))
        #expect(caps.contains(.leasing))
        #expect(caps.contains(.largeMTU))
        #expect(!caps.contains(.encryption))
        #expect(caps.rawValue == 0x00000007)
    }

    // MARK: - SMB2SessionFlags Tests

    @Test func smb2SessionFlagsValues() {
        #expect(SMB2SessionFlags.isGuest.rawValue == 0x0001)
        #expect(SMB2SessionFlags.isNull.rawValue == 0x0002)
        #expect(SMB2SessionFlags.encryptData.rawValue == 0x0004)
    }

    // MARK: - SMB2ShareType Tests

    @Test func smb2ShareTypeValues() {
        #expect(SMB2ShareType.disk.rawValue == 0x01)
        #expect(SMB2ShareType.pipe.rawValue == 0x02)
        #expect(SMB2ShareType.print.rawValue == 0x03)
    }

    // MARK: - SMB2ShareFlags Tests

    @Test func smb2ShareFlagsValues() {
        #expect(SMB2ShareFlags.manualCaching.rawValue == 0x00000000)
        #expect(SMB2ShareFlags.autoCaching.rawValue == 0x00000010)
        #expect(SMB2ShareFlags.vdoCaching.rawValue == 0x00000020)
        #expect(SMB2ShareFlags.noCaching.rawValue == 0x00000030)
        #expect(SMB2ShareFlags.dfs.rawValue == 0x00000001)
        #expect(SMB2ShareFlags.dfsRoot.rawValue == 0x00000002)
        #expect(SMB2ShareFlags.restrictExclusiveOpens.rawValue == 0x00000100)
        #expect(SMB2ShareFlags.forceSharedDelete.rawValue == 0x00000200)
        #expect(SMB2ShareFlags.allowNamespaceCaching.rawValue == 0x00000400)
        #expect(SMB2ShareFlags.accessBasedDirectoryEnum.rawValue == 0x00000800)
        #expect(SMB2ShareFlags.forceLevelIIOplock.rawValue == 0x00001000)
        #expect(SMB2ShareFlags.enableHashV1.rawValue == 0x00002000)
        #expect(SMB2ShareFlags.enableHashV2.rawValue == 0x00004000)
        #expect(SMB2ShareFlags.encryptData.rawValue == 0x00008000)
    }

    // MARK: - SMB2ShareCapabilities Tests

    @Test func smb2ShareCapabilitiesValues() {
        #expect(SMB2ShareCapabilities.dfs.rawValue == 0x00000008)
        #expect(SMB2ShareCapabilities.continuousAvailability.rawValue == 0x00000010)
        #expect(SMB2ShareCapabilities.scaleout.rawValue == 0x00000020)
        #expect(SMB2ShareCapabilities.cluster.rawValue == 0x00000040)
        #expect(SMB2ShareCapabilities.asymmetric.rawValue == 0x00000080)
        #expect(SMB2ShareCapabilities.redirectToOwner.rawValue == 0x00000100)
    }

    // MARK: - SMB2FileId Tests

    @Test func smb2FileIdInit() {
        let fileId = SMB2FileId(persistent: 0x1234, volatile: 0x5678)
        #expect(fileId.persistent == 0x1234)
        #expect(fileId.volatile == 0x5678)
    }

    @Test func smb2FileIdDefaultInit() {
        let fileId = SMB2FileId()
        #expect(fileId.persistent == 0)
        #expect(fileId.volatile == 0)
    }

    @Test func smb2FileIdInvalid() {
        let invalid = SMB2FileId.invalid
        #expect(invalid.persistent == 0xFFFFFFFFFFFFFFFF)
        #expect(invalid.volatile == 0xFFFFFFFFFFFFFFFF)
    }

    @Test func smb2FileIdHashable() {
        let id1 = SMB2FileId(persistent: 100, volatile: 200)
        let id2 = SMB2FileId(persistent: 100, volatile: 200)
        let id3 = SMB2FileId(persistent: 100, volatile: 300)

        #expect(id1 == id2)
        #expect(id1 != id3)

        // Test in Set
        var set = Set<SMB2FileId>()
        set.insert(id1)
        set.insert(id2)  // Duplicate
        set.insert(id3)
        #expect(set.count == 2)
    }

    // MARK: - SMB2Header Sendable Tests

    @Test func smb2HeaderSendable() {
        // Verify header can be sent across actors
        let header = SMB2Header(command: .negotiate)
        Task {
            let _ = header  // Use in async context
        }
    }

    @Test func smb2FlagsSendable() {
        let flags: SMB2Flags = [.serverToRedir]
        Task {
            let _ = flags
        }
    }

    @Test func smb2FileIdSendable() {
        let fileId = SMB2FileId(persistent: 1, volatile: 2)
        Task {
            let _ = fileId
        }
    }
}
