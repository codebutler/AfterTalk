// ATModemResponderTests.swift
// ARAPServerTests
//
// Unit tests for the regex-free ATModemResponder state machine (null-modem
// emulator, raw MNP4 auto-detect, and physical modem RING/ATA/CONNECT answerer).

import Foundation
import Testing
@testable import ARAPServer

@Suite("AT Modem Responder State Machine Tests")
struct ATModemResponderTests {

    @Test("Null-modem emulator handles ATZ, ATE0, ATS0=1, compound AT&F&C1&D2, and ATDT dial")
    func nullModemDialFlow() {
        var modem = ATModemResponder(mode: .nullModemEmulator, advertisedBaudRate: 57_600)
        #expect(modem.state == .command)

        let r1 = modem.feed(Data("ATZ\r".utf8))
        #expect(String(decoding: r1.bytesToSend, as: UTF8.self).contains("OK"))
        #expect(modem.state == .command)

        let r2 = modem.feed(Data("ATE0\r".utf8))
        #expect(modem.echoEnabled == false)
        // Echo was active while "ATE0\r" was typed, so the modem echoes it before disabling echo.
        #expect(String(decoding: r2.bytesToSend, as: UTF8.self) == "ATE0\r\r\nOK\r\n")

        let r3 = modem.feed(Data("AT&F&C1&D2S0=1\r".utf8))
        #expect(modem.s0AutoAnswerRings == 1)
        #expect(String(decoding: r3.bytesToSend, as: UTF8.self) == "\r\nOK\r\n")

        // Dial + immediate trailing MNP4 SYN DLE STX byte in same chunk
        var dialChunk = Data("ATDT 555-0199\r".utf8)
        dialChunk.append(contentsOf: [MNP4Constants.syn, MNP4Constants.dle, MNP4Constants.stx])
        let r4 = modem.feed(dialChunk)

        #expect(r4.enteredDataMode == true)
        #expect(r4.connectSpeed == 57_600)
        #expect(modem.state == .onlineData)
        #expect(modem.lastDialedNumber == "555-0199")
        #expect(String(decoding: r4.bytesToSend, as: UTF8.self) == "\r\nCONNECT 57600\r\n")
        #expect(r4.trailingDataBytes == Data([MNP4Constants.syn, MNP4Constants.dle, MNP4Constants.stx]))
    }

    @Test("Null-modem emulator auto-detects raw MNP4 SYN DLE STX without AT commands")
    func autoDetectRawMNP4() {
        var modem = ATModemResponder(mode: .nullModemEmulator, advertisedBaudRate: 115_200)
        let lrWire = MNP4AsyncFramer.encodeFrame(MNP4LPDU.linkRequest(.arapDefault).encode())

        // Feed 1 byte at a time so SYN, DLE, STX cross chunk boundaries
        var entered = false
        var collectedTrailing = Data()
        for b in lrWire {
            let step = modem.feed(Data([b]))
            if step.enteredDataMode { entered = true }
            collectedTrailing.append(step.trailingDataBytes)
        }

        #expect(entered == true)
        #expect(modem.state == .onlineData)
        #expect(collectedTrailing == lrWire)
    }

    @Test("Physical modem answer mode emits init, answers RING with ATA, and parses CONNECT speed")
    func physicalModemAnswerFlow() {
        var modem = ATModemResponder(mode: .physicalModemAnswer, advertisedBaudRate: 57_600)
        #expect(String(decoding: modem.initialOutboundBytes(), as: UTF8.self) == "ATZ\r")

        let okStep = modem.feed(Data("OK\r\n".utf8))
        #expect(okStep.bytesToSend.isEmpty)
        #expect(modem.state == .command)

        let ringStep = modem.feed(Data("RING\r\n".utf8))
        #expect(String(decoding: ringStep.bytesToSend, as: UTF8.self) == "ATA\r")
        #expect(modem.state == .answering)

        let connStep = modem.feed(Data("CONNECT 33600/ARQ/V34/LAPM\r\n".utf8))
        #expect(connStep.enteredDataMode == true)
        #expect(connStep.connectSpeed == 33_600)
        #expect(modem.state == .onlineData)
    }
}
