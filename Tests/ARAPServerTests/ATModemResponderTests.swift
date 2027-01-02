// ATModemResponderTests.swift
// ARAPServerTests
//
// Unit tests for the regex-free ATModemResponder state machine:
// - Null-modem emulator with stock Classic Mac Apple CCL commands
// - Multi-part ATD...; dialing returning OK\r\n (61x in stock Apple CCLs)
// - Extended AT modifiers (=, @, >, *, +, &, \, %, -) and bare %C0
// - Raw Apple OTLib$AR2 SOH ESC STX (0x01 0x1B 0x02) auto-detection
// - Physical modem RING / ATA / CONNECT answerer flow.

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

        // Dial + immediate trailing Apple AR2 SOH ESC STX bytes in same chunk
        var dialChunk = Data("ATDT 555-0199\r".utf8)
        dialChunk.append(contentsOf: [MNP4Constants.soh, MNP4Constants.esc, MNP4Constants.stx])
        let r4 = modem.feed(dialChunk)

        #expect(r4.enteredDataMode == true)
        #expect(r4.connectSpeed == 57_600)
        #expect(modem.state == .onlineData)
        #expect(modem.lastDialedNumber == "555-0199")
        #expect(String(decoding: r4.bytesToSend, as: UTF8.self) == "\r\nCONNECT 57600\r\n")
        #expect(r4.trailingDataBytes == Data([MNP4Constants.soh, MNP4Constants.esc, MNP4Constants.stx]))
    }

    @Test("Multi-part ATD...; commands return OK and remain in command state (61x in stock Apple CCLs)")
    func multiPartDialingWithSemicolon() {
        var modem = ATModemResponder(mode: .nullModemEmulator, advertisedBaudRate: 28_800)
        _ = modem.feed(Data("ATE0\r".utf8))

        // First segment ends with `;` — must return OK and stay in command mode.
        let seg1 = modem.feed(Data("ATDT 1-800-555;\r".utf8))
        #expect(seg1.enteredDataMode == false)
        #expect(modem.state == .command)
        #expect(String(decoding: seg1.bytesToSend, as: UTF8.self) == "\r\nOK\r\n")
        #expect(modem.lastDialedNumber == "1-800-555")

        // Second segment also ends with `;` (calling card pause).
        let seg2 = modem.feed(Data("ATD9,,;\r".utf8))
        #expect(seg2.enteredDataMode == false)
        #expect(modem.state == .command)
        #expect(String(decoding: seg2.bytesToSend, as: UTF8.self) == "\r\nOK\r\n")

        // Final segment has NO trailing `;` -> enters onlineData and emits CONNECT.
        let seg3 = modem.feed(Data("ATDT 0142\r".utf8))
        #expect(seg3.enteredDataMode == true)
        #expect(seg3.connectSpeed == 28_800)
        #expect(modem.state == .onlineData)
        #expect(String(decoding: seg3.bytesToSend, as: UTF8.self) == "\r\nCONNECT 28800\r\n")
    }

    @Test("Accepts stock Apple CCL extended AT modifiers (=, @, >, *, +, &, \\, %) and bare %C0")
    func stockAppleCCLExtendedModifiers() {
        var modem = ATModemResponder(mode: .nullModemEmulator, advertisedBaudRate: 57_600)
        _ = modem.feed(Data("ATE0\r".utf8))

        let cclCommands = [
            "AT%A2=95\r",
            "AT%A4=0\r",
            "AT@B0=2\r",
            "at>vdl\r",
            "AT&Q6\r",
            "AT\\N0\r",
            "AT&K0\r",
            "AT*NC10\r",
            "AT+MS=V34,1,2400,33600\r",
            "AT%A2=95S0=2\r",
            "%C0\r", // Bare `%C0` without `AT` prefix (`Apple Personal Modem` line 91)
        ]

        for cmd in cclCommands {
            let step = modem.feed(Data(cmd.utf8))
            let reply = String(decoding: step.bytesToSend, as: UTF8.self)
            #expect(reply == "\r\nOK\r\n", "Expected OK for CCL command '\(cmd.trimmingCharacters(in: .whitespacesAndNewlines))', got '\(reply)'")
            #expect(modem.state == .command)
        }
        // Verify concatenated S0=2 after %A2=95 was actually parsed rather than swallowed!
        #expect(modem.s0AutoAnswerRings == 2)
    }

    @Test("Null-modem emulator auto-detects raw Apple AR2 SOH ESC STX (0x01 0x1B 0x02) without AT commands")
    func autoDetectRawAppleAR2() {
        var modem = ATModemResponder(mode: .nullModemEmulator, advertisedBaudRate: 115_200)
        let lrWire = MNP4AsyncFramer.encodeFrame(MNP4LPDU.linkRequest(.arapDefault).encode())

        // Verify wire starts with authentic SOH ESC STX
        #expect(lrWire.prefix(3) == Data([0x01, 0x1B, 0x02]))

        // Feed 1 byte at a time so SOH, ESC, STX cross chunk boundaries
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

    @Test("Noise on the cable before the first byte does not hide a call", arguments: [
        // A single byte from a Mac that opens its port, and the rest of a call that someone cut off
        [0x00], [0x21, 0x45, 0x00, 0x10, 0x7E], Array("half a wo".utf8),
    ] as [[UInt8]], [[0x01, 0x1B, 0x02], [0x7E, 0xFF, 0x7D, 0x23], [0x7E, 0x7D, 0xDF, 0x7D, 0x23]] as [[UInt8]])
    func noiseBeforeCall(noise: [UInt8], start: [UInt8]) {
        var modem = ATModemResponder(mode: .nullModemEmulator)
        var sent = Data()
        for byte in noise + start where modem.state == .command { sent += modem.feed(Data([byte])).trailingDataBytes }
        #expect(modem.state == .onlineData)
        // Of the noise, nothing is taken for the start of a call of the other kind.
        #expect(sent.first == start[0])
    }

    @Test("A tilde in a command is not a PPP call")
    func tildeInCommand() {
        var modem = ATModemResponder(mode: .nullModemEmulator)
        #expect(!modem.feed(Data("ATDT~5".utf8)).enteredDataMode)
        #expect(modem.feed(Data("\r".utf8)).enteredDataMode)
        #expect(modem.lastDialedNumber == "~5")
    }
}
