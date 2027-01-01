// AURPDatagramSourceFilterTests.swift
// AppleTalkCoreTests
//
// Which senders' datagrams an AURP link accepts (`AURPDatagramSourceFilter`, used by the
// WASI virtual-network AURP link).

import Testing
import Foundation
@testable import AppleTalkCore

@Suite("AURP datagram source filter")
struct AURPDatagramSourceFilterTests {
    /// Holds the filter by reference, since `#expect` cannot call a mutating method.
    private final class Link {
        var filter: AURPDatagramSourceFilter
        init(_ peerHost: String) { filter = AURPDatagramSourceFilter(peerHost: peerHost) }
        var mode: AURPDatagramSourceFilter.Mode { filter.mode }
        var learnedHost: String? { filter.learnedPeer?.host }
        func admits(sourceHost: String, sourcePort: UInt16, data: Data) -> Bool {
            filter.admits(sourceHost: sourceHost, sourcePort: sourcePort, data: data)
        }
        func release() { filter.release() }
    }

    private func packet(_ command: AURPCommand, connectionID: UInt16 = 5) -> Data {
        AURPPacket.routing(
            destinationDI: .ipv4(10, 0, 2, 1), sourceDI: .ipv4(203, 0, 113, 7), connectionID: connectionID,
            sequenceNumber: 0, flags: [], command: command
        ).encode()
    }

    private var openReq: Data { packet(.openReq(version: 1, options: [])) }
    private var openRsp: Data { packet(.openRsp(updateRateOrError: 3, options: [])) }
    private var tickle: Data { packet(.tickle) }

    @Test("A host name peer drops datagrams until a sender opens the tunnel, then accepts only that sender")
    func hostNamePinsFirstOpener() {
        let filter = Link("router.example.net")
        #expect(filter.mode == .hostName)
        #expect(!filter.admits(sourceHost: "198.51.100.9", sourcePort: 387, data: tickle))
        #expect(filter.admits(sourceHost: "203.0.113.7", sourcePort: 387, data: openReq))
        #expect(filter.admits(sourceHost: "203.0.113.7", sourcePort: 387, data: tickle))
        #expect(!filter.admits(sourceHost: "198.51.100.9", sourcePort: 387, data: tickle))
        #expect(!filter.admits(sourceHost: "198.51.100.9", sourcePort: 387, data: openReq))
        #expect(!filter.admits(sourceHost: "203.0.113.7", sourcePort: 388, data: tickle))
    }

    @Test("A host name peer may be introduced by its Open-Rsp, but not by an error or zero-ID one")
    func hostNameLearnsFromOpenResponse() {
        let rejected = Link("router.example.net")
        #expect(!rejected.admits(sourceHost: "203.0.113.7", sourcePort: 387, data: packet(.openRsp(updateRateOrError: -1, options: []))))
        #expect(!rejected.admits(sourceHost: "203.0.113.7", sourcePort: 387, data: packet(.openRsp(updateRateOrError: 3, options: []), connectionID: 0)))

        let filter = Link("router.example.net")
        #expect(filter.admits(sourceHost: "203.0.113.7", sourcePort: 387, data: openRsp))
        #expect(!filter.admits(sourceHost: "198.51.100.9", sourcePort: 387, data: openReq))
    }

    @Test("Replies that carry the peer's own host name are accepted, and nobody else can introduce themselves then")
    func hostNameRepliesThroughRelay() {
        let filter = Link("Router.example.net")
        #expect(filter.admits(sourceHost: "router.example.net", sourcePort: 387, data: openRsp))
        #expect(filter.admits(sourceHost: "router.example.net", sourcePort: 387, data: tickle))
        #expect(!filter.admits(sourceHost: "198.51.100.9", sourcePort: 387, data: openReq))
        #expect(!filter.admits(sourceHost: "other.example.net", sourcePort: 387, data: openReq))
    }

    @Test("Senders that are not IPv4 literals are dropped for every kind of peer")
    func unparseableSourceDropped() {
        for host in ["router.example.net", "203.0.113.7", "listen"] {
            let filter = Link(host)
            for source in ["", "evil.example", "::1", "203.0.113"] {
                #expect(!filter.admits(sourceHost: source, sourcePort: 387, data: openReq))
            }
        }
    }

    @Test("An IPv4 literal peer accepts only its address, from any port")
    func literalPeer() {
        let filter = Link("203.0.113.7")
        #expect(filter.mode == .literal(.ipv4(203, 0, 113, 7)))
        #expect(filter.admits(sourceHost: "203.0.113.7", sourcePort: 387, data: tickle))
        #expect(filter.admits(sourceHost: "203.0.113.7", sourcePort: 40000, data: tickle))
        #expect(!filter.admits(sourceHost: "198.51.100.9", sourcePort: 387, data: openReq))
    }

    @Test("A listen link is introduced only by an Open-Req, and release lets another peer in")
    func passiveLearnsAndReleases() {
        let filter = Link("listen")
        #expect(filter.mode == .passive)
        #expect(!filter.admits(sourceHost: "203.0.113.7", sourcePort: 387, data: openRsp))
        #expect(!filter.admits(sourceHost: "203.0.113.7", sourcePort: 0, data: openReq))
        #expect(filter.admits(sourceHost: "203.0.113.7", sourcePort: 387, data: openReq))
        #expect(filter.learnedHost == "203.0.113.7")
        #expect(!filter.admits(sourceHost: "198.51.100.9", sourcePort: 387, data: openReq))
        filter.release()
        #expect(filter.admits(sourceHost: "198.51.100.9", sourcePort: 387, data: openReq))
    }
}
