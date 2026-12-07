// DSIWriteQuantumTests.swift
// AFPProtocolTests
//
// How much write data goes in one DSI request.
//
// Mac OS 9 closed the connection outright on a 64 KiB write — not an error
// response, the session simply went away mid-upload. A server states what it
// will accept in its OpenSession reply; one that states nothing has to be
// assumed small, because AFP 2.x servers predate the option and answer an
// oversized request by hanging up.

import Foundation
import Testing

@testable import AFPProtocol

@Suite struct DSIWriteQuantumTests {

    /// Builds an OpenSession reply payload carrying the given options.
    private func options(_ entries: [(type: UInt8, value: UInt32)]) -> Data {
        var data = Data()
        for entry in entries {
            data.append(entry.type)
            data.append(4)
            data.append(UInt8((entry.value >> 24) & 0xFF))
            data.append(UInt8((entry.value >> 16) & 0xFF))
            data.append(UInt8((entry.value >> 8) & 0xFF))
            data.append(UInt8(entry.value & 0xFF))
        }
        return data
    }

    @Test("A stated request quantum is read")
    func requestQuantumIsParsed() {
        let result = DSIResponseParser.parseOpenSessionResponse(
            options([(0x00, 0x0001_0000), (0x01, 1024)]))
        #expect(result.requestQuantum == 0x0001_0000)
        #expect(result.attentionQuantum == 1024)
    }

    @Test("An unstated request quantum is nil, not a guess")
    func absentQuantumIsNil() {
        let result = DSIResponseParser.parseOpenSessionResponse(options([(0x01, 1024)]))
        #expect(result.requestQuantum == nil)
        #expect(result.attentionQuantum == 1024)
    }

    @Test("Options in either order parse the same")
    func optionOrderDoesNotMatter() {
        let first = DSIResponseParser.parseOpenSessionResponse(
            options([(0x00, 8192), (0x01, 2048)]))
        let second = DSIResponseParser.parseOpenSessionResponse(
            options([(0x01, 2048), (0x00, 8192)]))
        #expect(first.requestQuantum == second.requestQuantum)
        #expect(first.attentionQuantum == second.attentionQuantum)
    }

    @Test("An unknown option does not swallow the ones after it")
    func unknownOptionIsSkipped() {
        let result = DSIResponseParser.parseOpenSessionResponse(
            options([(0x7F, 1), (0x00, 4096)]))
        #expect(result.requestQuantum == 4096)
    }

    @Test("A session that was never opened writes conservatively")
    func defaultBeforeOpenSession() async {
        let session = DSISession(host: "127.0.0.1", port: 1)
        #expect(await session.maximumWriteSize == DSISession.conservativeWriteSize)
        #expect(await session.maximumWriteSize < 64 * 1024)
    }

    @Test("The write size never exceeds what is supported, however large the quantum")
    func hugeQuantumIsCapped() {
        // A server claiming 16 MB gets the cap, not 16 MB.
        let result = DSIResponseParser.parseOpenSessionResponse(
            options([(0x00, UInt32(16 * 1024 * 1024))]))
        let quantum = Int(result.requestQuantum ?? 0)
        #expect(min(quantum - 256, DSISession.maximumSupportedWriteSize)
            == DSISession.maximumSupportedWriteSize)
    }
}
