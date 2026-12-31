import Foundation
import Testing

@testable import AppleTalkCore

/// The responder's part of *Inside AppleTalk*, 2nd Ed., Ch. 9 pp. 9-24 to 9-25.
@Suite("ATP responder")
struct ATPResponderTests {
    private let start = ContinuousClock.now

    private func datagram(
        _ payload: Data, node: UInt8 = 10, socket: UInt8 = 200, type: UInt8 = DDPConstants.protocolATP
    ) -> AppleTalkDatagram {
        AppleTalkDatagram(
            sourceNet: 1, sourceNode: node, sourceSocket: socket,
            destinationNet: 1, destinationNode: 5, destinationSocket: 9,
            protocolType: type, payload: payload
        )
    }

    private func request(
        _ id: UInt16, exactlyOnce: Bool = true, bitmap: UInt8 = 0xFF, timer: UInt8 = 0, node: UInt8 = 10, socket: UInt8 = 200
    ) -> AppleTalkDatagram {
        var packet = ATPPacketBuilder.requestPacket(
            transactionID: id, userBytes: 7, payload: Data([1, 2]), exactlyOnce: exactlyOnce, bitmap: bitmap
        )
        packet[0] |= timer
        return datagram(packet, node: node, socket: socket)
    }

    /// The new request in a datagram. Fails the test if it is anything else.
    private func new(_ event: ATPResponder.Event?) throws -> ATPRequest {
        guard case .request(let request) = event else {
            throw AppleTalkIOError.deviceClosed
        }
        return request
    }

    private func isRepeat(_ event: ATPResponder.Event?) -> Bool {
        if case .repeated = event { return true }
        return false
    }

    @Test("a server can keep the replies to at-least-once requests too")
    func atLeastOnceRepeats() throws {
        var responder = ATPResponder(atLeastOnceHold: .seconds(30))
        let first = try new(responder.receive(request(1, exactlyOnce: false), now: start))
        // Without a TRel nobody knows when it is done, so a repeat is not dropped.
        _ = try new(responder.receive(request(1, exactlyOnce: false), now: start))
        let packets = responder.reply(to: first, userBytes: 0, payload: Data(count: 579), now: start)
        #expect(responder.receive(request(1, exactlyOnce: false, bitmap: 0b10), now: start) == .repeated(
            ATPRequest(
                packet: try #require(ATPHeader(data: request(1, exactlyOnce: false, bitmap: 0b10).payload)), requester: first.requester
            ), packets: [packets[1]]
        ))
        // The same transaction ID with other data is another request.
        let other = ATPPacketBuilder.requestPacket(transactionID: 1, userBytes: 7, payload: Data([3]), exactlyOnce: false)
        _ = try new(responder.receive(datagram(other), now: start))
        _ = try new(responder.receive(request(1, exactlyOnce: false), now: start + .seconds(31)))
    }

    @Test("replies to at-least-once requests do not push out the ones of exactly-once requests")
    func separateLimits() throws {
        var responder = ATPResponder(limit: 2, atLeastOnceHold: .seconds(30))
        responder.reply(to: try new(responder.receive(request(1), now: start)), packets: [Data([1])], now: start)
        for id in 2...9 as ClosedRange<UInt16> {
            let poll = try new(responder.receive(request(id, exactlyOnce: false), now: start + .seconds(1)))
            responder.reply(to: poll, packets: [Data([2])], now: start + .seconds(1))
        }
        #expect(responder.keptReplyCount == 3)
        #expect(isRepeat(responder.receive(request(1), now: start + .seconds(2))))
    }

    @Test("a repeat gets the kept packets that it asks for, until the TRel")
    func repeatsAndRelease() throws {
        var responder = ATPResponder()
        let first = try new(responder.receive(request(1), now: start))
        #expect(first.packet.userBytes == 7)
        #expect(first.requester == AppleTalkAddress(network: 1, node: 10, socket: 200))
        // Still being carried out: the repeat is dropped.
        #expect(responder.receive(request(1), now: start) == nil)

        let packets = responder.reply(to: first, userBytes: 5, payload: Data(count: 578 * 2 + 1), now: start)
        let parsed = try packets.map { try #require(ATPHeader(data: $0)) }
        #expect(parsed.map(\.bitmapOrSeq) == [0, 1, 2])
        #expect(parsed.map(\.payload.count) == [578, 578, 1])
        #expect(parsed.map(\.userBytes) == [5, 0, 0])
        #expect(parsed.map(\.isEndOfMessage) == [false, false, true])

        for (bitmap, wanted) in [(0b111, packets), (0b010, [packets[1]]), (0b1000, packets)] as [(UInt8, [Data])] {
            guard case .repeated(_, let again) = responder.receive(request(1, bitmap: bitmap), now: start) else {
                Issue.record("not answered from the kept reply")
                return
            }
            #expect(again == wanted)
        }

        // Only the requester's own TRel frees it.
        let release = ATPPacketBuilder.releasePacket(transactionID: 1)
        #expect(responder.receive(datagram(release, node: 11), now: start) == nil)
        #expect(responder.keptReplyCount == 1)
        #expect(responder.receive(datagram(release), now: start) == nil)
        #expect(responder.keptReplyCount == 0)
        _ = try new(responder.receive(request(1), now: start))
    }

    @Test("at-least-once requests are handed over each time, also beside a kept reply with the same ID")
    func atLeastOnce() throws {
        var responder = ATPResponder()
        responder.reply(to: try new(responder.receive(request(1), now: start)), packets: [Data([1])], now: start)
        for _ in 0..<2 {
            let again = try new(responder.receive(request(1, exactlyOnce: false), now: start))
            #expect(responder.reply(to: again, packets: [Data([2])], now: start) == [Data([2])])
        }
        guard case .repeated(_, let packets) = responder.receive(request(1), now: start) else {
            Issue.record("the kept reply is gone")
            return
        }
        #expect(packets == [Data([1])])
    }

    @Test("the same ID from another node or socket is another transaction")
    func keys() throws {
        var responder = ATPResponder()
        _ = try new(responder.receive(request(1), now: start))
        _ = try new(responder.receive(request(1, node: 11), now: start))
        _ = try new(responder.receive(request(1, socket: 201), now: start))
        _ = try new(responder.receive(request(2), now: start))
    }

    @Test("a reply is kept for the time in the request, counted from its last repeat")
    func releaseTimer() throws {
        var responder = ATPResponder(extraHold: .seconds(10))
        responder.reply(to: try new(responder.receive(request(1, timer: 1), now: start)), packets: [Data([1])], now: start)
        #expect(isRepeat(responder.receive(request(1, timer: 1), now: start + .seconds(69))))
        responder.removeExpired(now: start + .seconds(138))
        #expect(isRepeat(responder.receive(request(1, timer: 1), now: start + .seconds(138))))
        // The last repeat was at 138 seconds, so it runs out at 208.
        _ = try new(responder.receive(request(1, timer: 1), now: start + .seconds(208)))
    }

    @Test("a full table drops what expired, or else the oldest reply")
    func limit() throws {
        var responder = ATPResponder(limit: 2)
        for id in 1...3 as ClosedRange<UInt16> {
            let now = start + .seconds(Int(id))
            responder.reply(to: try new(responder.receive(request(id), now: now)), packets: [Data([1])], now: now)
        }
        #expect(responder.keptReplyCount == 2)
        _ = try new(responder.receive(request(1), now: start + .seconds(4)))
        #expect(isRepeat(responder.receive(request(3), now: start + .seconds(4))))
    }

    @Test("an abandoned request can be asked again, and forget only touches one request")
    func abandonAndForget() throws {
        var responder = ATPResponder()
        responder.abandon(try new(responder.receive(request(1), now: start)))
        _ = try new(responder.receive(request(1), now: start))

        responder.reply(to: try new(responder.receive(request(2), now: start)), packets: [Data()], now: start)
        responder.reply(to: try new(responder.receive(request(2, node: 11), now: start)), packets: [Data()], now: start)
        for transaction in [UInt16(1), 2] {
            var other = ATPResponder()
            responder.forget(try new(other.receive(request(transaction), now: start)).id)
        }
        #expect(responder.keptReplyCount == 1)
        _ = try new(responder.receive(request(1), now: start))
        _ = try new(responder.receive(request(2), now: start))
    }

    @Test("responses, other protocols and short packets are not requests")
    func otherPackets() {
        var responder = ATPResponder()
        let response = ATPPacketBuilder.responsePacket(transactionID: 1, sequenceNumber: 0, userBytes: 0, payload: Data())
        #expect(responder.receive(datagram(response), now: start) == nil)
        #expect(responder.receive(datagram(Data([0x60, 1, 0])), now: start) == nil)
        #expect(responder.receive(datagram(request(1).payload, type: 2), now: start) == nil)
    }
}
