// P2PSharedCodeTests.swift
// Code that the native and the browser build share. The browser build has no test target of its own.

@testable import AppleTalkP2P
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
        #expect(full.encryptionPublicKey == identity.encryptionPublicKey)
        #expect(full.inviteToken == nil)

        let signingOnly = Bech32.encode(hrp: "aft", data: identity.signingPublicKey)
        for reference in [signingOnly, identity.peerID, identity.peerID.uppercased(), "aftertalk://\(identity.peerID)"] {
            let parsed = try NodeIdentity.parsePeerReference(reference)
            #expect(parsed.peerID == identity.peerID)
            #expect(parsed.encryptionPublicKey == nil)
        }

        let invite = try NodeIdentity.parsePeerReference(identity.inviteURI(token: "tok", displayName: "Eva & Söhne"))
        #expect(invite.peerID == identity.peerID)
        #expect(invite.inviteToken == "tok")
        #expect(invite.displayNameHint == "Eva & Söhne")

        let wrongLength = Bech32.encode(hrp: "aft", data: Data(repeating: 1, count: 33))
        let otherPrefix = Bech32.encode(hrp: "npub", data: identity.signingPublicKey)
        for reference in ["", "  ", "aft1", "aftertalk://", wrongLength, otherPrefix, String(identity.peerID.dropLast())] {
            #expect(throws: P2PIdentityError.self) { try NodeIdentity.parsePeerReference(reference) }
        }
    }
}
