// ATPResponseSequenceTests.swift
// AFPProtocolTests
//
// The shape of a multi-packet ATP response.
//
// Inside AppleTalk, Chapter 9: "The maximum size (number of packets) of a TResp
// message is limited to eight packets. The maximum amount of data in an ATP
// packet (request or response) is 578 bytes"; "The packets comprising the TResp
// message are assigned sequence numbers 0-7"; and the responder sets "the EOM
// flag set in the last response packet".
//
// This is wire-visible: a server reads these fields to reassemble an upload, so
// getting the sequence numbers or the EOM placement wrong corrupts a transfer
// in a way only a real client would notice.

import AppleTalkCore
import Foundation
import Testing

@testable import AFPProtocol

/// Collects everything sent, so the packets can be examined.
private final class CapturingIO: AppleTalkDatagramIO, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [Data] = []

    var packets: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return sent
    }

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    func sendDDP(
        destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data
    ) async throws {
        lock.withLock { sent.append(payload) }
    }

    func sendDDPBatch(
        destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]
    ) async throws {
        for payload in payloads {
            try await sendDDP(
                destination: destination, sourceSocket: sourceSocket,
                protocolType: protocolType, payload: payload)
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? { nil }
}

@Suite struct ATPResponseSequenceTests {

    private let destination = AppleTalkAddress(network: 0xFF00, node: 128, socket: 250)

    /// Sends a response of the given size and returns the packets that went out.
    private func send(byteCount: Int) async throws -> [Data] {
        let io = CapturingIO()
        let dispatcher = AppleTalkPacketDispatcher(io: io, sourceSocket: 244)
        let client = ATPClient(dispatcher: dispatcher, sourceSocket: 244)
        let payload = Data((0..<byteCount).map { UInt8($0 % 251) })
        try await client.sendResponsePackets(
            destination: destination, transactionID: 0x1234, userBytes: 0, payload: payload)
        return io.packets
    }

    /// The 8-byte ATP header, then the data.
    private func header(_ packet: Data) -> (control: UInt8, sequence: UInt8, tid: UInt16) {
        let bytes = [UInt8](packet)
        return (bytes[0], bytes[1], UInt16(bytes[2]) << 8 | UInt16(bytes[3]))
    }

    private var eomBit: UInt8 { 0x10 }

    @Test("A response that fits in one packet is one packet, with EOM")
    func singlePacket() async throws {
        let packets = try await send(byteCount: 500)
        #expect(packets.count == 1)
        #expect(packets[0].count == 8 + 500)
        #expect(header(packets[0]).control & eomBit != 0)
    }

    @Test("578 bytes is still one packet — the maximum, not one over")
    func exactlyMaximum() async throws {
        let packets = try await send(byteCount: 578)
        #expect(packets.count == 1)
    }

    @Test("579 bytes becomes two packets")
    func justOverMaximum() async throws {
        let packets = try await send(byteCount: 579)
        #expect(packets.count == 2)
        #expect(packets[0].count == 8 + 578)
        #expect(packets[1].count == 8 + 1)
    }

    @Test("Sequence numbers run from zero, in order")
    func sequenceNumbersStartAtZero() async throws {
        let packets = try await send(byteCount: 4624)
        #expect(packets.count == 8)
        #expect(packets.map { header($0).sequence } == [0, 1, 2, 3, 4, 5, 6, 7])
    }

    @Test("EOM is set on the last packet only")
    func eomOnLastOnly() async throws {
        let packets = try await send(byteCount: 4624)
        let flags = packets.map { header($0).control & self.eomBit != 0 }
        #expect(flags == [false, false, false, false, false, false, false, true])
    }

    @Test("Every packet carries the same transaction ID")
    func transactionIDIsConstant() async throws {
        let packets = try await send(byteCount: 2000)
        #expect(packets.allSatisfy { header($0).tid == 0x1234 })
    }

    @Test("The packets reassemble to the original bytes")
    func reassemblesExactly() async throws {
        let byteCount = 3000
        let packets = try await send(byteCount: byteCount)
        var rebuilt = Data()
        for packet in packets { rebuilt.append(packet.dropFirst(8)) }
        #expect(rebuilt == Data((0..<byteCount).map { UInt8($0 % 251) }))
    }

    @Test("Bitmap filters TResp packets for XO WriteContinue selective retransmissions")
    func bitmapFiltersResponsePackets() async throws {
        // Inside AppleTalk, Ch. 9 pp. 9-6–9-12: when a peer retransmits an XO TReq with a
        // reduced bitmap (e.g. only packets 1 and 7 missing), only those TResp packets are sent.
        let io = CapturingIO()
        let dispatcher = AppleTalkPacketDispatcher(io: io, sourceSocket: 244)
        let client = ATPClient(dispatcher: dispatcher, sourceSocket: 244)
        let payload = Data((0..<4624).map { UInt8($0 % 251) })

        try await client.sendResponsePackets(
            destination: destination,
            transactionID: 0x5678,
            userBytes: 0,
            payload: payload,
            bitmap: 0b1000_0010 // only seq 1 and seq 7 (last packet -> EOM)
        )

        let packets = io.packets
        #expect(packets.count == 2)
        #expect(header(packets[0]).sequence == 1)
        #expect(header(packets[0]).control & eomBit == 0)
        #expect(header(packets[1]).sequence == 7)
        #expect(header(packets[1]).control & eomBit != 0)
        #expect(packets[0].dropFirst(8) == payload[578..<(578 * 2)])
        #expect(packets[1].dropFirst(8) == payload[(578 * 7)..<4624])
    }

    @Test("More than eight packets' worth is refused, not silently truncated")
    func beyondEightPacketsIsRefused() async throws {
        // 8 * 578 = 4624 is the ceiling; one byte more cannot be a TResp.
        await #expect(throws: (any Error).self) {
            _ = try await self.send(byteCount: 4625)
        }
    }
}
