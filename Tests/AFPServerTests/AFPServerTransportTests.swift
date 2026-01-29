// AFPServerTransportTests.swift
// Tests for AFP server transport types

import Testing
import Foundation
@testable import AFPServer

@Suite("AFP Server Transport Tests")
struct AFPServerTransportTests {
    @Test("AFPIncomingCommand initialization")
    func testIncomingCommand() {
        let payload = Data([0x12, 0x00, 0x00, 0x00])  // FPLogin command
        let writeData = Data([0x01, 0x02, 0x03])

        let command = AFPIncomingCommand(
            commandCode: 0x12,
            payload: payload,
            writeData: writeData
        )

        #expect(command.commandCode == 0x12)
        #expect(command.payload == payload)
        #expect(command.writeData == writeData)
    }

    @Test("AFPIncomingCommand without write data")
    func testIncomingCommandNoWriteData() {
        let command = AFPIncomingCommand(
            commandCode: 0x10,
            payload: Data()
        )

        #expect(command.commandCode == 0x10)
        #expect(command.payload.isEmpty)
        #expect(command.writeData == nil)
    }

    @Test("AFPServerResponse success with payload")
    func testResponseSuccess() {
        let payload = Data([0x00, 0x01, 0x02])
        let response = AFPServerResponse.success(payload)

        #expect(response.errorCode == 0)
        #expect(response.payload == payload)
    }

    @Test("AFPServerResponse success without payload")
    func testResponseSuccessEmpty() {
        let response = AFPServerResponse.success()

        #expect(response.errorCode == 0)
        #expect(response.payload.isEmpty)
    }

    @Test("AFPServerResponse error")
    func testResponseError() {
        let response = AFPServerResponse.error(AFPServerResultCode.accessDenied.rawValue)

        #expect(response.errorCode == -5000)
        #expect(response.payload.isEmpty)
    }

    @Test("AFPServerResponse custom error code")
    func testResponseCustomError() {
        let response = AFPServerResponse(errorCode: -1234, payload: Data([0xFF]))

        #expect(response.errorCode == -1234)
        #expect(response.payload == Data([0xFF]))
    }
}

@Suite("AFP Server Result Codes")
struct AFPServerResultCodeTests {
    @Test("Result code values match AFP spec")
    func testResultCodes() {
        #expect(AFPServerResultCode.noError.rawValue == 0)
        #expect(AFPServerResultCode.accessDenied.rawValue == -5000)
        #expect(AFPServerResultCode.authContinue.rawValue == -5001)
        #expect(AFPServerResultCode.badUAM.rawValue == -5002)
        #expect(AFPServerResultCode.badVersNum.rawValue == -5003)
        #expect(AFPServerResultCode.objectNotFound.rawValue == -5018)
        #expect(AFPServerResultCode.userNotAuth.rawValue == -5023)
        #expect(AFPServerResultCode.callNotSupported.rawValue == -5024)
    }
}
