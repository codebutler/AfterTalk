// P2PWireAuditTests.swift
// Targeted regression tests for AppleTalkP2P NetworkNumberRemapper and TrysteroSignaling audit fixes.

import Testing
import Foundation
import AppleTalkCore
@testable import AppleTalkP2P

@Suite("P2P Protocol Wire Audit Regression Tests")
struct P2PWireAuditTests {

    @Test("NetworkNumberRemapper applies at most one alias per hop (no double-mapping when alias output overlaps another input)")
    func networkNumberRemapperNoDoubleMapping() {
        let remapper = NetworkNumberRemapper()
        let occupied = [AppleTalkNetworkRange(start: 100, end: 105)]
        let remoteRanges = [
            AppleTalkNetworkRange(start: 100, end: 105),
            AppleTalkNetworkRange(start: 40000, end: 40005),
        ]
        let aliases = remapper.updateMappings(remoteRanges: remoteRanges, occupiedRanges: occupied)
        #expect(aliases.count == 2)

        let alias1 = aliases.first { $0.remoteRange == AppleTalkNetworkRange(start: 100, end: 105) }!
        let alias2 = aliases.first { $0.remoteRange == AppleTalkNetworkRange(start: 40000, end: 40005) }!
        #expect(alias1.localAliasRange == AppleTalkNetworkRange(start: 40000, end: 40005))
        #expect(alias2.localAliasRange == AppleTalkNetworkRange(start: 40006, end: 40011))

        // Ingress from remote net 100 MUST map once to 40000 (NOT chain-map 100 -> 40000 -> 40006!).
        let ingressPkt = DDPDatagram(
            source: AppleTalkAddress(network: 100, node: 5, socket: 130),
            destination: AppleTalkAddress(network: 200, node: 1, socket: 250),
            protocolType: 3,
            payload: Data([0x01, 0x02])
        )
        let rewrittenIn = remapper.rewriteIngress(ingressPkt)
        #expect(rewrittenIn.source.network == 40000, "Ingress must map 100 -> 40000 once, without chaining through alias 2")

        // Egress to local alias 40006 MUST map once to 40000 (NOT chain-map 40006 -> 40000 -> 100!).
        let egressPkt = DDPDatagram(
            source: AppleTalkAddress(network: 200, node: 1, socket: 250),
            destination: AppleTalkAddress(network: 40006, node: 7, socket: 130),
            protocolType: 3,
            payload: Data([0x03, 0x04])
        )
        let rewrittenOut = remapper.rewriteEgress(egressPkt)
        #expect(rewrittenOut.destination.network == 40000, "Egress must map 40006 -> 40000 once, without chaining through alias 1")
    }

    @Test("A timestamp of Int64.min from the network does not overflow")
    func extremeTimestamps() {
        #expect(!P2PClock.isAcceptable(.min))
        #expect(!P2PClock.isAcceptable(.max))
        #expect(P2PClock.isAcceptable(Int64(Date().timeIntervalSince1970)))
    }
}
