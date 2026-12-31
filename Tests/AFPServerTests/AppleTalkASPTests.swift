import Foundation
import Testing
@testable import AFPProtocol
import AppleTalkCore

@Suite(.serialized) struct AppleTalkASPTests {

    // MARK: - ASP Open Session Tests

    @Test func aspUserBytesOpenSession() {
        let userBytes = ASPPacketBuilder.openSessionUserBytes(wssSocket: 0x20)
        #expect(userBytes >> 24 == UInt32(ASPPacketBuilder.FunctionCode.openSession.rawValue))
    }

    @Test func aspOpenSessionUserBytesFormat() {
        // Format: function (1 byte) | wssSocket (1 byte) | version (2 bytes)
        let userBytes = ASPPacketBuilder.openSessionUserBytes(wssSocket: 0xAB)
        let function = UInt8(userBytes >> 24)
        let wssSocket = UInt8((userBytes >> 16) & 0xFF)
        let version = UInt16(userBytes & 0xFFFF)

        #expect(function == ASPPacketBuilder.FunctionCode.openSession.rawValue)
        #expect(wssSocket == 0xAB)
        #expect(version == ASPPacketBuilder.version)
    }

    @Test func aspOpenSessionSocketZero() {
        let userBytes = ASPPacketBuilder.openSessionUserBytes(wssSocket: 0)
        let wssSocket = UInt8((userBytes >> 16) & 0xFF)
        #expect(wssSocket == 0)
    }

    @Test func aspOpenSessionMaxSocket() {
        let userBytes = ASPPacketBuilder.openSessionUserBytes(wssSocket: 255)
        let wssSocket = UInt8((userBytes >> 16) & 0xFF)
        #expect(wssSocket == 255)
    }

    // MARK: - ASP Command Tests

    @Test func aspCommandUserBytesFormat() {
        // Format: function (1 byte) | sessionID (1 byte) | sequence (2 bytes)
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .command, sessionID: 0x42, sequence: 0x1234)
        let function = UInt8(userBytes >> 24)
        let sessionID = UInt8((userBytes >> 16) & 0xFF)
        let sequence = UInt16(userBytes & 0xFFFF)

        #expect(function == ASPPacketBuilder.FunctionCode.command.rawValue)
        #expect(sessionID == 0x42)
        #expect(sequence == 0x1234)
    }

    @Test func aspCommandUserBytesClose() {
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .closeSession, sessionID: 1, sequence: 0)
        let function = UInt8(userBytes >> 24)
        #expect(function == ASPPacketBuilder.FunctionCode.closeSession.rawValue)
    }

    @Test func aspCommandUserBytesWrite() {
        let userBytes = ASPPacketBuilder.commandUserBytes(function: .write, sessionID: 5, sequence: 100)
        let function = UInt8(userBytes >> 24)
        #expect(function == ASPPacketBuilder.FunctionCode.write.rawValue)
    }

    // MARK: - ASP GetStatus Tests

    @Test func aspGetStatusUserBytes() {
        let userBytes = ASPPacketBuilder.getStatusUserBytes()
        let function = UInt8(userBytes >> 24)
        let rest = userBytes & 0x00FFFFFF
        #expect(function == ASPPacketBuilder.FunctionCode.getStatus.rawValue)
        #expect(rest == 0)
    }

    // MARK: - ASP Tickle Tests

    @Test func aspTickleUserBytesFormat() {
        let userBytes = ASPPacketBuilder.tickleUserBytes(sessionID: 0x55)
        let function = UInt8(userBytes >> 24)
        let sessionID = UInt8((userBytes >> 16) & 0xFF)
        let unused = UInt16(userBytes & 0xFFFF)

        #expect(function == ASPPacketBuilder.FunctionCode.tickle.rawValue)
        #expect(sessionID == 0x55)
        #expect(unused == 0)
    }

    @Test func aspTickleSessionIDZero() {
        let userBytes = ASPPacketBuilder.tickleUserBytes(sessionID: 0)
        let sessionID = UInt8((userBytes >> 16) & 0xFF)
        #expect(sessionID == 0)
    }

    // MARK: - ASP Function Constants Tests

    @Test func aspFunctionConstants() {
        #expect(ASPPacketBuilder.FunctionCode.closeSession.rawValue == 1)
        #expect(ASPPacketBuilder.FunctionCode.command.rawValue == 2)
        #expect(ASPPacketBuilder.FunctionCode.getStatus.rawValue == 3)
        #expect(ASPPacketBuilder.FunctionCode.openSession.rawValue == 4)
        #expect(ASPPacketBuilder.FunctionCode.tickle.rawValue == 5)
        #expect(ASPPacketBuilder.FunctionCode.write.rawValue == 6)
        #expect(ASPPacketBuilder.FunctionCode.writeContinue.rawValue == 7)
    }

    @Test func aspVersionConstant() {
        #expect(ASPPacketBuilder.version == 0x0100)
    }

    // MARK: - ATP Control Tests

    @Test func atpControlBits() {
        let control = ATPPacketBuilder.requestControlByte(exactlyOnce: true)
        #expect(ATPPacketBuilder.functionType(from: control) == .request)
        #expect(ATPPacketBuilder.isExactlyOnce(control))
    }

    @Test func atpControlBitsWithoutExactlyOnce() {
        let control = ATPPacketBuilder.requestControlByte(exactlyOnce: false)
        #expect(ATPPacketBuilder.functionType(from: control) == .request)
        #expect(!ATPPacketBuilder.isExactlyOnce(control))
    }

    // MARK: - ATP Constants Tests

    @Test func atpControlConstants() {
        // Test via function type detection
        #expect(ATPPacketBuilder.functionType(from: 0x40) == .request)
        #expect(ATPPacketBuilder.functionType(from: 0x80) == .response)
        #expect(ATPPacketBuilder.functionType(from: 0xC0) == .release)
    }

    @Test func atpFlagConstants() {
        // Test via flag detection functions
        #expect(ATPPacketBuilder.isExactlyOnce(0x60)) // 0x40 | 0x20
        #expect(!ATPPacketBuilder.isExactlyOnce(0x40))
        #expect(ATPPacketBuilder.isEndOfMessage(0x90)) // 0x80 | 0x10
        #expect(!ATPPacketBuilder.isEndOfMessage(0x80))
    }

    @Test func atpBitmapConstants() {
        #expect(ATPPacketBuilder.bitmapSingle == 0x01)
        #expect(ATPPacketBuilder.bitmapAll == 0xFF)
    }

    @Test func atpProtocolType() {
        #expect(DDPConstants.protocolATP == 0x03)
    }

    @Test func atpHeaderSize() {
        #expect(ATPPacketBuilder.headerSize == 8)
    }

    @Test func atpMaxUserData() {
        #expect(ATPPacketBuilder.maxUserData == 578)
    }
}
