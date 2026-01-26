import Foundation
import Testing
@testable import AFPProtocol

@Suite(.serialized) struct AppleTalkASPTests {

    // MARK: - ASP Open Session Tests

    @Test func aspUserBytesOpenSession() {
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 0x20, version: 0x0100)
        #expect(userBytes >> 24 == UInt32(ASPConstants.functionOpen))
    }

    @Test func aspOpenSessionUserBytesFormat() {
        // Format: function (1 byte) | wssSocket (1 byte) | version (2 bytes)
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 0xAB, version: 0x0100)
        let function = UInt8(userBytes >> 24)
        let wssSocket = UInt8((userBytes >> 16) & 0xFF)
        let version = UInt16(userBytes & 0xFFFF)

        #expect(function == ASPConstants.functionOpen)
        #expect(wssSocket == 0xAB)
        #expect(version == 0x0100)
    }

    @Test func aspOpenSessionSocketZero() {
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 0, version: 0x0100)
        let wssSocket = UInt8((userBytes >> 16) & 0xFF)
        #expect(wssSocket == 0)
    }

    @Test func aspOpenSessionMaxSocket() {
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 255, version: 0x0100)
        let wssSocket = UInt8((userBytes >> 16) & 0xFF)
        #expect(wssSocket == 255)
    }

    // MARK: - ASP Command Tests

    @Test func aspCommandUserBytesFormat() {
        // Format: function (1 byte) | sessionID (1 byte) | sequence (2 bytes)
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionCommand, sessionID: 0x42, sequence: 0x1234)
        let function = UInt8(userBytes >> 24)
        let sessionID = UInt8((userBytes >> 16) & 0xFF)
        let sequence = UInt16(userBytes & 0xFFFF)

        #expect(function == ASPConstants.functionCommand)
        #expect(sessionID == 0x42)
        #expect(sequence == 0x1234)
    }

    @Test func aspCommandUserBytesClose() {
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionClose, sessionID: 1, sequence: 0)
        let function = UInt8(userBytes >> 24)
        #expect(function == ASPConstants.functionClose)
    }

    @Test func aspCommandUserBytesWrite() {
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionWrite, sessionID: 5, sequence: 100)
        let function = UInt8(userBytes >> 24)
        #expect(function == ASPConstants.functionWrite)
    }

    // MARK: - ASP GetStatus Tests

    @Test func aspGetStatusUserBytes() {
        let userBytes = ASPConstants.getStatusUserBytes()
        let function = UInt8(userBytes >> 24)
        let rest = userBytes & 0x00FFFFFF
        #expect(function == ASPConstants.functionGetStatus)
        #expect(rest == 0)
    }

    // MARK: - ASP Tickle Tests

    @Test func aspTickleUserBytesFormat() {
        let userBytes = ASPConstants.tickleUserBytes(sessionID: 0x55)
        let function = UInt8(userBytes >> 24)
        let sessionID = UInt8((userBytes >> 16) & 0xFF)
        let unused = UInt16(userBytes & 0xFFFF)

        #expect(function == ASPConstants.functionTickle)
        #expect(sessionID == 0x55)
        #expect(unused == 0)
    }

    @Test func aspTickleSessionIDZero() {
        let userBytes = ASPConstants.tickleUserBytes(sessionID: 0)
        let sessionID = UInt8((userBytes >> 16) & 0xFF)
        #expect(sessionID == 0)
    }

    // MARK: - ASP Function Constants Tests

    @Test func aspFunctionConstants() {
        #expect(ASPConstants.functionClose == 1)
        #expect(ASPConstants.functionCommand == 2)
        #expect(ASPConstants.functionGetStatus == 3)
        #expect(ASPConstants.functionOpen == 4)
        #expect(ASPConstants.functionTickle == 5)
        #expect(ASPConstants.functionWrite == 6)
        #expect(ASPConstants.functionWriteContinue == 7)
    }

    @Test func aspVersionConstant() {
        #expect(ASPConstants.version == 0x0100)
    }

    // MARK: - ATP Control Tests

    @Test func atpControlBits() {
        let control = ATPConstants.requestControl(exactlyOnce: true)
        #expect(control & ATPConstants.controlMask == ATPConstants.requestControl)
        #expect((control & ATPConstants.exactlyOnceBit) != 0)
    }

    @Test func atpControlBitsWithoutExactlyOnce() {
        let control = ATPConstants.requestControl(exactlyOnce: false)
        #expect(control & ATPConstants.controlMask == ATPConstants.requestControl)
        #expect((control & ATPConstants.exactlyOnceBit) == 0)
    }

    // MARK: - ATP Constants Tests

    @Test func atpControlConstants() {
        #expect(ATPConstants.requestControl == 0x40)
        #expect(ATPConstants.responseControl == 0x80)
        #expect(ATPConstants.releaseControl == 0xC0)
        #expect(ATPConstants.controlMask == 0xC0)
    }

    @Test func atpFlagConstants() {
        #expect(ATPConstants.exactlyOnceBit == 0x20)
        #expect(ATPConstants.endOfMessageBit == 0x10)
    }

    @Test func atpBitmapConstants() {
        #expect(ATPConstants.bitmapSingle == 0x01)
        #expect(ATPConstants.bitmapAll == 0xFF)
    }

    @Test func atpProtocolType() {
        #expect(ATPConstants.protocolType == 0x03)
    }

    @Test func atpHeaderSize() {
        #expect(ATPConstants.headerSize == 8)
    }

    @Test func atpMaxUserData() {
        #expect(ATPConstants.maxUserData == 578)
    }
}
