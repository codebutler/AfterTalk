// P2PSharedCodeTests.swift
// Code that the native and the browser build share. The browser build has no test target of its own.

@testable import AppleTalkP2P
import AFPServer
import AppleTalkRouter
import Crypto
import Foundation
import Testing

@Suite("P2P code shared with the browser build")
struct P2PSharedCodeTests {
    /// Covers every padding case: a block is 64 bytes, and the length field needs 9 of them.
    @Test func pureSwiftSHA256MatchesCrypto() {
        for count in 0...200 {
            let data = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ count) })
            #expect(pureSwiftSHA256(data) == Array(SHA256.hash(data: data)), "\(count) bytes")
        }
    }

    @Test func parsesEveryKindOfPeerReference() throws {
        let identity = try NodeIdentity(seed: Data(repeating: 7, count: 32))
        let full = try NodeIdentity.parsePeerReference("  \(identity.peerCode)\n")
        #expect(full.peerID == identity.peerID)
        #expect(full.isPeerCode)
        #expect(full.inviteToken == nil)

        // An ID alone is not enough to reach a peer that is not in the Directory.
        for reference in [identity.peerID, identity.peerID.uppercased(), "aftertalk://\(identity.peerID)"] {
            let parsed = try NodeIdentity.parsePeerReference(reference)
            #expect(parsed.peerID == identity.peerID)
            #expect(!parsed.isPeerCode)
        }

        let invite = try NodeIdentity.parsePeerReference(identity.inviteURI(token: "tok", displayName: "Eva & Söhne"))
        #expect(invite.peerID == identity.peerID)
        #expect(invite.inviteToken == "tok")
        #expect(invite.displayNameHint == "Eva & Söhne")

        // Codes from before version 4 hold one or two public keys, 32 or 64 bytes.
        let codes = [Data(repeating: 1, count: 32), Data(repeating: 1, count: 64), Data([2]) + Data(repeating: 1, count: 32)]
            .map { Bech32.encode(hrp: "aft", data: $0) }
        let otherPrefix = Bech32.encode(hrp: "npub", data: Data([1]) + Data(repeating: 1, count: 32))
        for reference in codes + ["", "  ", "aft1", "aftertalk://", otherPrefix, String(identity.peerID.dropLast())] {
            #expect(throws: P2PIdentityError.self) { try NodeIdentity.parsePeerReference(reference) }
        }
    }

    @Test("White space around a zone name is ignored, also a line end of CR and LF, and a blank one is the name of the computer", arguments: [
        ("\r\n Studio\t\r\n", "Studio"), (" \r\n", "Mac"),
    ])
    func trimsZoneName(typed: String, zone: String) async throws {
        let manager = P2PManager(
            identity: try NodeIdentity(seed: Data(repeating: 7, count: 32)),
            trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(displayName: "Mac", zoneName: typed, relays: [])
        )
        #expect(await manager.currentConfig().zoneName == zone)
    }

    @Test("The zone follows the name of the computer until one is chosen")
    func zoneFollowsName() {
        var config = P2PNodeConfig(displayName: "Alice's Mac")
        #expect(config.zoneName == "Alice's Mac")
        config.displayName = "Studio"
        #expect(config.zoneName == "Studio")
        config.zoneName = "Lab"
        config.displayName = "Attic"
        #expect(config.zoneName == "Lab")
        config.zoneName = ""
        #expect(config.zoneName == "Attic")
    }

    @Test("A share that is renamed keeps its access levels, for peers and for unused invites")
    func shareOverridesFollowTheName() {
        let store = TrustStore(storageURL: nil)
        let peer = String(repeating: "a", count: 64)
        _ = store.recordIncomingRequest(
            peerID: peer, displayName: "Ann", zoneName: "", note: "", inviteToken: nil, privacyPolicy: .directoryAndCodes
        )
        _ = store.approveIncoming(peerID: peer, shareOverrides: ["Tax": .hidden, "New": .readWrite, "Other": .readOnly])
        _ = store.createOneTimeInvite(shareOverrides: ["New": .readWrite])

        // "New" was the name of an earlier share. What was set for it must not open the renamed one.
        store.copyShareOverrides(from: "Tax", to: "New")
        #expect(store.trustedPeers[0].shareOverrides == ["Tax": .hidden, "New": .hidden, "Other": .readOnly])
        #expect(store.activeInviteTokens[0].presetShareOverrides.isEmpty)
        store.removeShareOverrides(shareName: "Tax")
        #expect(store.trustedPeers[0].shareOverrides == ["New": .hidden, "Other": .readOnly])
    }
}
