// RouteAdvertisementTests.swift
// AppleTalkP2PTests

import Testing
@testable import AppleTalkP2P

@Suite("Networks that a peer advertises")
struct RouteAdvertisementTests {
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 4, p. 4-6: a cable has a network number from 1 to 0xFEFF.
    @Test("Only ranges that a cable can have are used", arguments: [
        (0x0001, 0x0001, true), (0xFEF0, 0xFEFF, true), (0xFEF0, 0xFF00, false), (0xFF00, 0xFFFE, false),
        (0, 0, false), (0xFFFF, 0xFFFF, false),
    ])
    func ranges(start: Int, end: Int, isUsed: Bool) {
        let advert = P2PRouteAdvertisement(networkStart: UInt16(start), networkEnd: UInt16(end), distance: 1, zones: ["Lab"])
        #expect(P2PNetworkOwnership.usableAdvertisements([advert]).isEmpty != isUsed)
    }
}
