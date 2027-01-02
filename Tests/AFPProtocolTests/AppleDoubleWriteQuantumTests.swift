// AppleDoubleWriteQuantumTests.swift
// AfterTalk Tests
//
// Regression tests verifying AppleDoubleHelper resource-fork writes clamp to
// transport.maximumWriteSize (e.g. 4,624 B ASP quantum) and honor partial
// FPWrite LastWritten offsets returned by Classic Mac OS Personal File Sharing.

import Testing
import Foundation
import ClassicMacFormats
import Utilities
@testable import AFPProtocol

/// Mock AFPTransport advertising an ASP-sized write quantum (4,624 B) and
/// simulating Mac OS 8.1 Personal File Sharing capping each FPWrite at 4,608 B.
private actor ASPQuantumMockTransport: AFPTransport {
    let maximumWriteSize: Int
    let serverMaxPerWrite: Int
    private(set) var writeCallSizes: [Int] = []
    private(set) var writtenBuffer = Data()

    init(maximumWriteSize: Int = 8 * 578, serverMaxPerWrite: Int = 4608) {
        self.maximumWriteSize = maximumWriteSize
        self.serverMaxPerWrite = serverMaxPerWrite
    }

    func connect() async throws {}
    func disconnect() async {}
    func getServerStatus() async throws -> Data {
        MockAFPTransport.defaultServerInfoPayload()
    }
    func openSession() async throws {}

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        guard let cmd = commandData.first else { return Data() }
        switch cmd {
        case AFPCommand.openFork.rawValue:
            // FPOpenFork reply: 2-byte fileBitmap + 2-byte OForkRefNum (1)
            return Data([0x00, 0x00, 0x00, 0x01])
        case AFPCommand.setForkParams.rawValue,
             AFPCommand.flushFork.rawValue,
             AFPCommand.closeFork.rawValue:
            return Data()
        default:
            return Data()
        }
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        writeCallSizes.append(writeData.count)
        // Parse FPWrite offset at bytes 4..7 (Inside AppleTalk, 2nd Ed., Ch. 13, p. 13-116).
        let offset = Int(commandData.readUInt32(at: 4))
        let accepted = min(writeData.count, serverMaxPerWrite)
        let endOffset = offset + accepted
        if writtenBuffer.count < endOffset {
            writtenBuffer.append(Data(repeating: 0, count: endOffset - writtenBuffer.count))
        }
        writtenBuffer.replaceSubrange(offset..<endOffset, with: writeData.prefix(accepted))
        var reply = Data(count: 4)
        let lastWritten = UInt32(endOffset).bigEndian
        withUnsafeBytes(of: lastWritten) { reply.replaceSubrange(0..<4, with: $0) }
        return reply
    }
}

@Suite("AppleDouble Resource Fork ASP Write Quantum")
struct AppleDoubleWriteQuantumTests {

    @Test("writeResourceFork clamps chunks to ASP maximumWriteSize and honors partial LastWritten")
    func writeResourceForkRespectsASPQuantumAndPartialLastWritten() async throws {
        let transport = ASPQuantumMockTransport(maximumWriteSize: 8 * 578, serverMaxPerWrite: 4608)
        let client = AFPClient(transport: transport)
        let helper = AppleDoubleHelper(client: client)

        // 12,000-byte deterministic payload spanning 3 ASP Write quanta (4608 + 4608 + 2784).
        let payload = Data((0..<12_000).map { UInt8(($0 * 37 + 13) & 0xFF) })
        try await helper.writeResourceFork(
            volumeID: 1,
            directoryID: 2,
            filename: "SimpleText",
            data: payload
        )

        let sizes = await transport.writeCallSizes
        let stored = await transport.writtenBuffer

        #expect(sizes.count == 3)
        #expect(sizes.allSatisfy { $0 <= 8 * 578 })
        #expect(stored == payload)
    }
}
