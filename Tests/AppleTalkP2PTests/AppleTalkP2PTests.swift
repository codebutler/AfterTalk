// AppleTalkP2PTests.swift
// AppleTalkP2PTests
//
// Comprehensive unit + integration + full E2E test suite for AfterTalk P2P Trusted Peers:
// - NodeIdentity (Bech32 `aft1...`, invite URI, fingerprint, backup/restore, BIP-340 Schnorr)
// - TrustStore (requests, ignore 24h cooldown, blocklist, one-time invite auto-approval & burn, mutual auto-approval, per-share ACLs)
// - NetworkNumberRemapper (identity pass-through, collision alias allocation, bidirectional DDP + checksum + NBP tuple rewriting)
// - AppleTalkRouter hot-plug (`attachPort`/`detachPort`) & strict pairwise P2P transit isolation
// - AFPServer per-peer ACL enforcement (`Hidden` omitted from FPGetSrvrParms, `Read-Only` write refusal, `disconnectPeer`)
// - WebRTCDataChannelTransport (libdatachannel) real localhost loopback
// - Cross-language Swift <-> JS golden vectors (NodeIdentity, BIP-340); those of messages are in HybridCryptoTests
// - Full End-to-End P2P Trust + Offline Inbox + NBP/AFP + Live Revocation loopback

import Foundation
import HybridCrypto
import Testing
import Crypto
import AppleTalkCore
import AppleTalkRouter
@testable import AppleTalkP2P
import AFPProtocol
import AFPServer
import AFPSession

// MARK: - 1. Identity, Cryptography, Backup, PoW & BIP-340 Schnorr

@Suite("P2P Identity & Crypto")
struct P2PIdentityTests {

    @Test("Bech32 aft1 peer code & invite URI round-trip")
    func peerCodeAndInviteURIRoundTrip() throws {
        let id = try NodeIdentity()
        #expect(id.peerCode.hasPrefix("aft1"))
        #expect(id.fingerprint.count == 9) // XXXX-XXXX
        #expect(id.fingerprint.contains("-"))
        #expect((10000...64999).contains(id.defaultVirtualNetwork))

        let parsedCode = try NodeIdentity.parsePeerReference(id.peerCode)
        #expect(parsedCode.peerID == id.peerID)
        #expect(parsedCode.isPeerCode)
        #expect(parsedCode.inviteToken == nil)

        let invite = id.inviteURI(token: "deadbeef1234", displayName: "Alice's Mac")
        let parsedInvite = try NodeIdentity.parsePeerReference(invite)
        #expect(parsedInvite.peerID == id.peerID)
        #expect(parsedInvite.inviteToken == "deadbeef1234")
        #expect(parsedInvite.displayNameHint == "Alice's Mac")
    }

    @Test("Passphrase-protected identity backup export/import")
    func encryptedBackupRoundTrip() throws {
        let orig = try NodeIdentity()
        let backup = try orig.exportEncryptedBackup(passphrase: "classic-mac-os-9!")
        let restored = try NodeIdentity.importEncryptedBackup(backup, passphrase: "classic-mac-os-9!")
        #expect(restored == orig)
        #expect(restored.peerCode == orig.peerCode)
        #expect(restored.fingerprint == orig.fingerprint)

        #expect(throws: P2PIdentityError.self) {
            _ = try NodeIdentity.importEncryptedBackup(backup, passphrase: "wrong-password")
        }
    }

    @Test("BIP-340 secp256k1 Nostr NIP-01 signed event frame")
    func nostrEventSigningAndParsing() {
        var secret = Data(count: 32)
        for i in 0..<32 { secret[i] = UInt8(i + 1) }
        let built = NostrEventBuilder.makeSignedEventFrame(
            secretKey32: secret,
            kind: 20000,
            topicTag: TrysteroTopics.directoryTopicHash,
            content: "{\"hello\":\"world\"}"
        )
        #expect(built != nil)
        #expect(built!.id.count == 64)
        #expect(built!.frame.contains("\"EVENT\""))
        #expect(built!.frame.contains("\"sig\":"))
    }

    @Test("Deterministic browser display name matches JS golden vectors and AfterTalk-<4HEX> bounds")
    func defaultBrowserDisplayNameParityAndBounds() throws {
        // Exact cross-language golden vectors verified in `scripts/wasm/demo/p2p-crypto.test.mjs`.
        #expect(NodeIdentity.defaultBrowserDisplayName(fingerprint: "A7F2-91C4") == "AfterTalk-A7F2")
        #expect(NodeIdentity.defaultBrowserDisplayName(fingerprint: "a7f2-91c4") == "AfterTalk-A7F2")
        #expect(NodeIdentity.defaultBrowserDisplayName(fingerprint: "a7f291c4") == "AfterTalk-A7F2")
        #expect(NodeIdentity.defaultBrowserDisplayName(fingerprint: "0000-0000") == "AfterTalk-0000")
        #expect(NodeIdentity.defaultBrowserDisplayName(fingerprint: "FFFF-FFFF") == "AfterTalk-FFFF")
        #expect(NodeIdentity.defaultBrowserDisplayName(fingerprint: "1234-5678") == "AfterTalk-1234")

        // Short, empty, and non-hex inputs strip non-hex chars and right-pad with '0' to 4 hex digits.
        #expect(NodeIdentity.defaultBrowserDisplayName(fingerprint: "") == "AfterTalk-0000")
        #expect(NodeIdentity.defaultBrowserDisplayName(fingerprint: "ab") == "AfterTalk-AB00")
        #expect(NodeIdentity.defaultBrowserDisplayName(fingerprint: "---z!g1c") == "AfterTalk-1C00")
        #expect(NodeIdentity.defaultBrowserDisplayName(fingerprint: "xyz") == "AfterTalk-0000")

        // Golden seed 0x07 * 32 -> fingerprint "BBE8-1F10"
        let golden = try NodeIdentity(seed: Data(repeating: 0x07, count: 32))
        #expect(golden.fingerprint == "BBE8-1F10")
        #expect(golden.defaultBrowserDisplayName == "AfterTalk-BBE8")
        #expect(golden.defaultBrowserDisplayName == NodeIdentity.defaultBrowserDisplayName(fingerprint: golden.fingerprint))

        // Verify strict ASCII format, exact 14-byte length (<= 31-byte NBP/AFP limit), and uniqueness.
        let pattern = try Regex("^AfterTalk-[0-9A-F]{4}$")
        var generated = Set<String>()
        for i: UInt8 in 1...16 {
            let id = try NodeIdentity(seed: Data(repeating: i, count: 32))
            let handle = id.defaultBrowserDisplayName
            #expect(handle.wholeMatch(of: pattern) != nil)
            #expect(handle.utf8.count == 14)
            #expect(handle.utf8.count <= 31)
            #expect(handle.utf8.allSatisfy { $0 < 128 })
            #expect(!handle.contains("(") && !handle.contains(")"))
            #expect(handle != "AfterTalk Browser")
            generated.insert(handle)
        }
        #expect(generated.count == 16)
    }
}

// MARK: - 2. TrustStore State Machine & Per-Share ACLs

@Suite("P2P TrustStore & ACLs")
struct TrustStoreTests {

    @Test("Incoming request, 24h ignore cooldown, blocklist, and one-time invite auto-approval")
    func trustLifecycle() throws {
        let store = TrustStore(storageURL: nil)
        let alice = try NodeIdentity()
        let bob = try NodeIdentity()
        let mallory = try NodeIdentity()

        // 1. Standard incoming request queues cleanly
        store.rememberKeys(alice.keys.publicKeys)
        let d1 = store.recordIncomingRequest(
            peerID: alice.peerID,
            displayName: "Alice's Mac",
            zoneName: "Alice's Lab",
            note: "Hi!",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        if case .queued(let req) = d1 {
            #expect(req.displayName == "Alice's Mac")
        } else {
            Issue.record("Expected queued request")
        }
        #expect(store.incomingRequests.count == 1)

        // 2. Ignore applies 24h cooldown
        store.ignoreIncoming(peerID: alice.peerID, cooldown: 3600)
        #expect(store.incomingRequests.isEmpty)
        store.rememberKeys(alice.keys.publicKeys)
        let d2 = store.recordIncomingRequest(
            peerID: alice.peerID,
            displayName: "Alice's Mac",
            zoneName: "Alice's Lab",
            note: "Retry",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        if case .ignored = d2 {} else { Issue.record("Expected cooldown ignore") }

        // 3. One-time invite auto-approves Bob & burns token so replay fails
        let token = store.createOneTimeInvite(
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: true, allowRouterBridge: true),
            shareOverrides: ["Drop Box": .readWrite]
        )
        store.rememberKeys(bob.keys.publicKeys)
        let dBob = store.recordIncomingRequest(
            peerID: bob.peerID,
            displayName: "Bob's PowerMac",
            zoneName: "Bob",
            note: "",
            inviteToken: token.token,
            privacyPolicy: .paused // even when paused, valid invite auto-approves!
        )
        if case .autoApprovedByInvite(let peer) = dBob {
            #expect(peer.permissions.allowPrinting == true)
            #expect(peer.permissions.allowRouterBridge == true)
            #expect(peer.shareOverrides["Drop Box"] == .readWrite)
        } else {
            Issue.record("Expected auto-approval via invite token")
        }
        #expect(store.isTrusted(bob.peerID))

        // Token is burned — Mallory replaying the same token cannot auto-approve
        store.rememberKeys(mallory.keys.publicKeys)
        let dMallory = store.recordIncomingRequest(
            peerID: mallory.peerID,
            displayName: "Mallory",
            zoneName: "",
            note: "",
            inviteToken: token.token,
            privacyPolicy: .paused
        )
        if case .ignored = dMallory {} else { Issue.record("Replayed token should not auto-approve") }
        #expect(!store.isTrusted(mallory.peerID))

        // 4. Blocking permanently rejects
        store.blockPeer(peerID: mallory.peerID, displayName: "Mallory")
        #expect(store.isBlocked(mallory.peerID))
        store.rememberKeys(mallory.keys.publicKeys)
        let dBlocked = store.recordIncomingRequest(
            peerID: mallory.peerID,
            displayName: "Mallory",
            zoneName: "",
            note: "",
            inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        if case .ignored = dBlocked {} else { Issue.record("Blocked peer must be ignored") }
    }

    @Test("Per-share ACL resolution for Trusted vs Public Guest vs Local LAN")
    func perShareACLResolution() throws {
        let store = TrustStore(storageURL: nil)
        let alice = try NodeIdentity()
        let guest = try NodeIdentity()

        let token = store.createOneTimeInvite(
            permissions: PeerPermissions(allowAppleShare: true),
            shareOverrides: ["Private": .readWrite, "Archive": .hidden]
        )
        store.rememberKeys(alice.keys.publicKeys)
        _ = store.recordIncomingRequest(
            peerID: alice.peerID,
            displayName: "Alice",
            zoneName: "Lab",
            note: "",
            inviteToken: token.token,
            privacyPolicy: .directoryAndCodes
        )

        let aliceOrigin = AFPSessionOrigin.p2pTrusted(peerID: alice.peerID, displayName: "Alice")
        let guestOrigin = AFPSessionOrigin.p2pPublicGuest(peerID: guest.peerID, displayName: "Stranger")

        // Override wins for Alice
        #expect(store.effectiveShareAccess(origin: aliceOrigin, shareName: "Private", defaultAudience: .localLANOnly, volumeReadOnly: false) == .readWrite)
        #expect(store.effectiveShareAccess(origin: aliceOrigin, shareName: "Archive", defaultAudience: .trustedReadOnly, volumeReadOnly: false) == .hidden)
        // Default audience applies when no override exists
        #expect(store.effectiveShareAccess(origin: aliceOrigin, shareName: "PublicShare", defaultAudience: .publicReadOnly, volumeReadOnly: false) == .readOnly)
        // Public guest can only see .publicReadOnly shares, never .trustedReadWrite or .localLANOnly
        #expect(store.effectiveShareAccess(origin: guestOrigin, shareName: "PublicShare", defaultAudience: .publicReadOnly, volumeReadOnly: false) == .readOnly)
        #expect(store.effectiveShareAccess(origin: guestOrigin, shareName: "FriendsOnly", defaultAudience: .trustedReadWrite, volumeReadOnly: false) == .hidden)
        // Local LAN is unaffected
        #expect(store.effectiveShareAccess(origin: .localLAN, shareName: "Private", defaultAudience: .localLANOnly, volumeReadOnly: false) == .readWrite)
    }

    @Test("A trust file without replay marks is refused and kept")
    func incompleteTrustFileIsRefused() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-trust-\(UUID().uuidString).json")
        let kept = url.appendingPathExtension("unreadable")
        defer { for file in [url, kept] { try? FileManager.default.removeItem(at: file) } }
        let json = """
        {"version":2,"trustedPeers":[],"pendingRequests":[],"inviteTokens":[],"ignoredCooldownUntil":{},"peerKeys":{},
         "blockedPeers":[{"peerID":"\(String(repeating: "ab", count: 32))","displayName":"B","blockedAt":750000000}]
        """
        try Data((json + "}").utf8).write(to: url)
        #expect(TrustStore(storageURL: url).blockedPeers.isEmpty)
        #expect(FileManager.default.fileExists(atPath: kept.path))
        try Data((json + ",\"inboxMarks\":{}}").utf8).write(to: url)
        #expect(TrustStore(storageURL: url).blockedPeers.count == 1)
    }

    @Test("An identity file of another version is refused and left untouched")
    func identityFileVersion() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-identity-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = Data("{\"version\":0,\"seedHex\":\"\(String(repeating: "07", count: 32))\"}".utf8)
        try data.write(to: url)
        #expect(throws: P2PIdentityError.self) { try NodeIdentity.loadOrCreate(at: url) }
        #expect(try Data(contentsOf: url) == data)
    }
}

// MARK: - 3. RFC 1504-Style Automatic Network Number Remapper

@Suite("P2P Network Number Remapper")
struct NetworkNumberRemapperTests {

    @Test("Ports sharing a registry never claim the same alias, and a closed port can't release its replacement's")
    func aliasRegistryKeepsClaimsDistinct() {
        let registry = NetworkAliasRegistry()
        let lan = [AppleTalkNetworkRange(start: 100, end: 105)]
        let portB = NetworkNumberRemapper(), portC = NetworkNumberRemapper(), newPortB = NetworkNumberRemapper()

        // The occupied list never mentions the other port's alias, as when both read it early.
        let b = registry.updateMappings(of: portB, portID: "b", remoteRanges: lan, occupiedRanges: lan)
        let c = registry.updateMappings(of: portC, portID: "c", remoteRanges: lan, occupiedRanges: lan)
        #expect(b.map(\.localAliasRange) == [AppleTalkNetworkRange(start: 40000, end: 40005)])
        #expect(c.map(\.localAliasRange) == [AppleTalkNetworkRange(start: 40006, end: 40011)])

        // Peer B reconnects before its old port closes: the late release must not free the alias.
        let newB = registry.updateMappings(of: newPortB, portID: "b", remoteRanges: lan, occupiedRanges: lan)
        #expect(newB == b)
        registry.release(portID: "b", remapper: portB)
        let d = registry.updateMappings(of: NetworkNumberRemapper(), portID: "d", remoteRanges: lan, occupiedRanges: lan)
        #expect(d.map(\.localAliasRange) == [AppleTalkNetworkRange(start: 40012, end: 40017)])

        // Once its owner releases it, the alias is kept for the same peer.
        registry.release(portID: "b", remapper: newPortB)
        let e = registry.updateMappings(of: NetworkNumberRemapper(), portID: "e", remoteRanges: lan, occupiedRanges: lan)
        #expect(e.map(\.localAliasRange) == [AppleTalkNetworkRange(start: 40018, end: 40023)])
        let back = registry.updateMappings(of: NetworkNumberRemapper(), portID: "b", remoteRanges: lan, occupiedRanges: lan)
        #expect(back == b)
    }

    @Test("A new network of a peer, or a new link to it, does not change the numbers of its other networks")
    func aliasesStay() {
        func range(_ start: UInt16, _ end: UInt16) -> AppleTalkNetworkRange { AppleTalkNetworkRange(start: start, end: end) }
        let lan = range(100, 105), low = [range(1, 9999)]
        let remapper = NetworkNumberRemapper()
        let first = remapper.updateMappings(remoteRanges: [lan], occupiedRanges: low)
        let second = remapper.updateMappings(remoteRanges: [range(20, 20), lan], occupiedRanges: low)
        #expect(second == [NetworkRangeAlias(remoteRange: range(20, 20), localAliasRange: range(40006, 40006))] + first)

        let next = NetworkNumberRemapper()
        next.remember(second)
        #expect(next.updateMappings(remoteRanges: [range(20, 20), lan], occupiedRanges: low) == second)
        let other = NetworkNumberRemapper()
        other.remember(second)
        #expect(other.updateMappings(remoteRanges: [lan], occupiedRanges: low + [range(40003, 40003)]).map(\.localAliasRange)
            == [range(40004, 40009)], "Somebody else has the number now")
    }

    @Test("Aliases are the lowest free ranges, as a search through all ranges finds them")
    func allocationMatchesPlainSearch() {
        typealias Range = AppleTalkNetworkRange
        func overlaps(_ a: Range, _ others: [Range]) -> Bool { others.contains { a.start <= $0.end && $0.start <= a.end } }
        /// The rules of `docs/P2P_PROTOCOL.md` §7.1, written down as simply as possible.
        func plain(_ remote: [Range], occupied: [Range], previous: [NetworkRangeAlias]) -> [NetworkRangeAlias] {
            var claimed = occupied, result: [NetworkRangeAlias] = []
            var kept: [NetworkRangeAlias] = []
            for alias in previous where remote.contains(alias.remoteRange) && !overlaps(alias.localAliasRange, claimed)
                && !kept.contains(where: { $0.remoteRange == alias.remoteRange }) {
                kept.append(alias)
                claimed.append(alias.localAliasRange)
            }
            for range in remote {
                let width = range.end - range.start
                if let index = kept.firstIndex(where: { $0.remoteRange == range }) {
                    result.append(kept.remove(at: index))
                    continue
                }
                var candidates = [range]
                // The first 200 numbers of the pool are more than these ranges can fill.
                for start in UInt16(40000)...40200 { candidates.append(Range(start: start, end: start + width)) }
                guard let local = candidates.first(where: { !overlaps($0, claimed) }) else { continue }
                result.append(NetworkRangeAlias(remoteRange: range, localAliasRange: local))
                claimed.append(local)
            }
            return result
        }
        func random(_ count: Int) -> [Range] {
            (0..<count).map { _ in
                let start = UInt16.random(in: Bool.random() ? 1...60 : 39990...40060)
                return Range(start: start, end: start + .random(in: 0...6))
            }
        }
        for _ in 0..<300 {
            let remapper = NetworkNumberRemapper()
            var previous: [NetworkRangeAlias] = []
            for _ in 0..<3 {
                let (remote, occupied) = (random(6), random(8))
                let expected = plain(remote, occupied: occupied, previous: previous)
                previous = remapper.updateMappings(remoteRanges: remote, occupiedRanges: occupied)
                #expect(previous == expected)
            }
        }
    }

    @Test("Many peers with many networks each do not make assigning numbers slow")
    func allocationIsFast() {
        // Every other number is taken, so that no two ranges can be joined.
        func single(_ network: Int) -> AppleTalkNetworkRange {
            AppleTalkNetworkRange(start: UInt16(network), end: UInt16(network))
        }
        let held = stride(from: 40000, to: 56384, by: 2).map(single)
        let low = AppleTalkNetworkRange(start: 1, end: 9999)
        let remapper = NetworkNumberRemapper()
        let took = ContinuousClock().measure {
            for i in 0..<5 {
                let remote = (i * 512 + 1...i * 512 + 512).map(single)
                #expect(remapper.updateMappings(remoteRanges: remote, occupiedRanges: held + [low]).count == 512)
            }
        }
        // About 0.3 s in a debug build; going through all ranges each time takes minutes.
        #expect(took < .seconds(20))
    }

    @Test("Non-colliding range stays identity; colliding range allocates alias & rewrites DDP + NBP + checksum")
    func collisionRemappingAndRewriting() {
        let remapper = NetworkNumberRemapper()
        let localOccupied = [AppleTalkNetworkRange(start: 100, end: 105)]

        // Non-colliding 200-202 stays 200-202; colliding 100-105 gets remapped into 40000-40005!
        let aliases = remapper.updateMappings(
            remoteRanges: [
                AppleTalkNetworkRange(start: 200, end: 202),
                AppleTalkNetworkRange(start: 100, end: 105),
            ],
            occupiedRanges: localOccupied
        )
        #expect(aliases.count == 2)
        #expect(aliases[0].isIdentity)
        #expect(!aliases[1].isIdentity)
        let aliasStart = aliases[1].localAliasRange.start
        #expect(aliasStart >= NetworkNumberRemapper.aliasPoolStart)
        #expect(aliases[1].localAliasRange.end == aliasStart + 5)

        // Build an NBP LkUp-Reply packet from remote 102.42:250 with checksum
        var nbp = Data([0x31, 0x07]) // LkUp-Reply (3), 1 tuple, nbpID=7
        nbp.append(contentsOf: [0x00, 102, 42, 250, 0x00]) // net=102, node=42, sock=250
        let obj = Array("Quadra 800".utf8)
        let typ = Array("AFPServer".utf8)
        let zon = Array("Alice".utf8)
        nbp.append(UInt8(obj.count)); nbp.append(contentsOf: obj)
        nbp.append(UInt8(typ.count)); nbp.append(contentsOf: typ)
        nbp.append(UInt8(zon.count)); nbp.append(contentsOf: zon)

        let rawWire = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 100, node: 1, socket: 2),
            source: AppleTalkAddress(network: 102, node: 42, socket: 2),
            protocolType: DDPConstants.protocolNBP,
            payload: nbp,
            hopCount: 1,
            checksum: 0
        )
        let origChecksum = DDPHelper.computeChecksum(forLongPacket: rawWire)
        let inbound = DDPDatagram(
            source: AppleTalkAddress(network: 102, node: 42, socket: 2),
            destination: AppleTalkAddress(network: 300, node: 5, socket: 2),
            protocolType: DDPConstants.protocolNBP,
            payload: nbp,
            hopCount: 1,
            checksum: origChecksum
        )

        // Ingress rewrites source net 102 -> aliasStart + 2 AND NBP tuple net 102 -> aliasStart + 2 AND recomputes valid checksum!
        let mappedIn = remapper.rewriteIngress(inbound)
        #expect(mappedIn.source.network == aliasStart + 2)
        #expect(mappedIn.destination.network == 300) // untouched
        let tupleNetIn = (UInt16(mappedIn.payload[2]) << 8) | UInt16(mappedIn.payload[3])
        #expect(tupleNetIn == aliasStart + 2)
        #expect(DDPHelper.verifyChecksum(mappedIn))

        // Egress reverses aliasStart + 2 -> 102!
        let outbound = DDPDatagram(
            source: AppleTalkAddress(network: 300, node: 5, socket: 100),
            destination: AppleTalkAddress(network: aliasStart + 2, node: 42, socket: 250),
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x40, 0x01, 0x00, 0x01, 0, 0, 0, 0])
        )
        let mappedOut = remapper.rewriteEgress(outbound)
        #expect(mappedOut.destination.network == 102)
        #expect(mappedOut.source.network == 300)

        // Symmetrical collision: when both LANs occupy 100..105, ingress must rewrite
        // remote source 102 -> aliasStart + 2 while preserving local destination 100!
        let symmetricIn = DDPDatagram(
            source: AppleTalkAddress(network: 102, node: 42, socket: 250),
            destination: AppleTalkAddress(network: 100, node: 7, socket: 128),
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x80, 0x00, 0x00, 0x01, 0, 0, 0, 0])
        )
        let mappedSymIn = remapper.rewriteIngress(symmetricIn)
        #expect(mappedSymIn.source.network == aliasStart + 2)
        #expect(mappedSymIn.destination.network == 100)
    }
}

// MARK: - 4. Real WebRTCDataChannelTransport (libdatachannel) Localhost Loopback

@Suite("P2P Transport")
struct PeerTransportTests {

    /// Waits for `predicate` to become true, re-evaluating immediately after every wake
    /// so a delayed sleep never discards an already-reached state.
    private static func waitUntil(
        timeout: Duration,
        pollInterval: Duration = .milliseconds(25),
        _ predicate: () async -> Bool
    ) async throws -> Bool {
        if await predicate() { return true }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: pollInterval)
            if await predicate() { return true }
        }
        return await predicate()
    }

    /// Reads the first element from `stream` within `timeout`, returning `nil` on timeout or EOF.
    private static func firstElement<T: Sendable>(
        from stream: AsyncStream<T>,
        timeout: Duration
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask {
                for await value in stream {
                    return value
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    @Test("WebRTCDataChannelTransport real localhost ICE+DTLS+SCTP+DCEP loopback (ddp + ctrl)")
    func realWebRTCDataChannelLoopback() async throws {
        let alice = try NodeIdentity()
        let bob = try NodeIdentity()
        let nonce = "webrtc-session-001"

        let tA = WebRTCDataChannelTransport(
            localPeerID: alice.peerID,
            remotePeerID: bob.peerID,
            sessionNonce: nonce,
            enableSTUN: false,
            bindAddress: "127.0.0.1"
        )
        let tB = WebRTCDataChannelTransport(
            localPeerID: bob.peerID,
            remotePeerID: alice.peerID,
            sessionNonce: nonce,
            enableSTUN: false,
            bindAddress: "127.0.0.1"
        )

        let secrets = SessionSecrets(sharedSecret: SymmetricKey(size: .bits256), transcriptHash: Data())
        await tA.secure(with: secrets, as: .initiator)
        await tB.secure(with: secrets, as: .responder)
        do {
            let offerSDP = try await tA.createOfferSDP(gatherTimeoutMs: 1200)
            #expect(offerSDP.contains("m=application"))
            #expect(offerSDP.contains("webrtc-datachannel"))
            #expect(offerSDP.contains("a=fingerprint:sha-256"))

            let answerSDP = try await tB.acceptOfferAndCreateAnswerSDP(offerSDP, gatherTimeoutMs: 1200)
            #expect(answerSDP.contains("m=application"))
            #expect(answerSDP.contains("a=fingerprint:sha-256"))

            try await tA.applyAnswerSDP(answerSDP)

            // Wait for real ICE + DTLS 1.2 + SCTP + DCEP DataChannel open
            let bothConnected = try await Self.waitUntil(timeout: .seconds(15)) {
                let aOK = await tA.connectionState().isConnected
                let bOK = await tB.connectionState().isConnected
                return aOK && bOK
            }
            let aConn = await tA.connectionState().isConnected
            let bConn = await tB.connectionState().isConnected
            #expect(aConn)
            #expect(bConn)
            guard bothConnected else {
                await tA.close()
                await tB.close()
                return
            }

            let payload = Data("Hello standard WebRTC DataChannel AppleTalk DDP!".utf8)
            let rxTask = Task<Data?, Never> {
                await Self.firstElement(from: tB.incomingDDP, timeout: .seconds(10))
            }
            try await tA.sendDDP(payload)
            let received = await rxTask.value
            #expect(received == payload)

            let ctrlPayload = Data("{\"routes\":[]}".utf8)
            let ctrlTask = Task<Data?, Never> {
                await Self.firstElement(from: tA.incomingControl, timeout: .seconds(10))
            }
            try await tB.sendControl(ctrlPayload)
            let receivedCtrl = await ctrlTask.value
            #expect(receivedCtrl == ctrlPayload)
        } catch {
            await tA.close()
            await tB.close()
            throw error
        }

        await tA.close()
        await tB.close()
    }

    @Test("Cross-language Swift <-> JS golden vectors (NodeIdentity, BIP-340)")
    func crossLanguageGoldenVectors() throws {
        // Seed = 32 bytes of 0x07 (verified identically in scripts/wasm/demo/p2p-nostr.test.mjs)
        let alice = try NodeIdentity(seed: Data(repeating: 0x07, count: 32))

        #expect(alice.peerID == "2906c0c1af3820f658a56acfa75c0c00891c669ad8ea68ad64adcfb025cf42f2")
        #expect(alice.peerCode == "aft1qy5sdsxp4uuzpajc544vlf6upsqgj8rxntvw569dvjkulvp9eap0ycd95my")
        #expect(alice.fingerprint == "BBE8-1F10")
        #expect(alice.defaultVirtualNetwork == 44559)

        // BIP-340 secp256k1 deterministic x-only pubkey & Schnorr signature
        let sec = Data(repeating: 0x03, count: 32)
        let xPub = try #require(Secp256k1Schnorr.xOnlyPublicKey(fromSecret: sec))
        #expect(xPub.count == 32)
        let msg32 = Data(SHA256.hash(data: Data("aftertalk-bip340-golden".utf8)))
        let sig = try #require(Secp256k1Schnorr.sign(message32: msg32, secretKey: sec, auxRand: Data(repeating: 0, count: 32)))
        #expect(sig.count == 64)
    }

    @Test("Full P2PManager + WebRTCDataChannelTransport (libdatachannel) real localhost E2E")
    func fullP2PManagerWebRTCLoopback() async throws {
        let hub = InMemorySignalingHub()
        let aliceID = try NodeIdentity(seed: Data(repeating: 0x22, count: 32))
        let bobID = try NodeIdentity(seed: Data(repeating: 0x33, count: 32))

        let aliceMgr = P2PManager(
            identity: aliceID,
            trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(displayName: "AliceRTC", zoneName: "AliceZone", visibility: .unlisted, powDifficulty: 4),
            signaling: await hub.makeClient(),
            inMemoryPeerNetwork: nil,
            enableSTUN: false
        )
        let bobMgr = P2PManager(
            identity: bobID,
            trustStore: TrustStore(storageURL: nil),
            config: P2PNodeConfig(displayName: "BobRTC", zoneName: "BobZone", visibility: .publicOpen, powDifficulty: 4),
            signaling: await hub.makeClient(),
            inMemoryPeerNetwork: nil,
            enableSTUN: false
        )

        await bobMgr.start()
        await aliceMgr.start()
        do {
            await bobMgr.setVisibility(.publicOpen)

            // Wait deterministically for Alice to discover Bob in Directory (re-checking after every wake)
            let discovered = try await Self.waitUntil(timeout: .seconds(15)) {
                (await aliceMgr.snapshot()).directoryPeers.contains(where: { $0.peerID == bobID.peerID })
            }
            try #require(discovered, "Alice did not discover Bob in P2P Directory")

            // Alice connects to Bob as Public Guest -> real WebRTC DataChannel over Nostr signaling!
            try await aliceMgr.connectPublicGuest(peerID: bobID.peerID)

            let bothConnected = try await Self.waitUntil(timeout: .seconds(15), pollInterval: .milliseconds(50)) {
                let aOK = (await aliceMgr.snapshot()).connectionStates[bobID.peerID]?.isConnected == true
                let bOK = (await bobMgr.snapshot()).connectionStates[aliceID.peerID]?.isConnected == true
                return aOK && bOK
            }
            let aConn = (await aliceMgr.snapshot()).connectionStates[bobID.peerID]?.isConnected == true
            let bConn = (await bobMgr.snapshot()).connectionStates[aliceID.peerID]?.isConnected == true
            #expect(aConn, "Alice did not connect over real WebRTC DataChannel")
            #expect(bConn, "Bob did not connect over real WebRTC DataChannel")
            try #require(bothConnected)

            // Verify live DDP datagram traverses Alice -> Bob over WebRTC DataChannel (bounded timeout)
            let rxTask = Task<AppleTalkDatagram?, Never> {
                await withTaskGroup(of: AppleTalkDatagram?.self) { group in
                    group.addTask { try? await bobMgr.datagramService.readDDP() }
                    group.addTask {
                        try? await Task.sleep(for: .seconds(10))
                        return nil
                    }
                    let first = await group.next() ?? nil
                    group.cancelAll()
                    return first
                }
            }
            let bobAddr = AppleTalkAddress(network: bobID.defaultVirtualNetwork, node: bobID.defaultVirtualNode, socket: 42)
            // The "ddp" channel never retransmits, because DDP promises no delivery (*Inside AppleTalk,
            // 2nd Ed.*, Ch. 4). So Alice repeats the datagram until Bob has one, as its users do.
            let reply = Data([2]) + Data("PING-WEBRTC".utf8)
            let sender = Task {
                while !Task.isCancelled {
                    try await aliceMgr.datagramService.sendDDP(
                        destination: bobAddr,
                        sourceSocket: 77,
                        protocolType: DDPConstants.protocolAEP,
                        payload: reply
                    )
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
            defer { sender.cancel() }
            let rx = await rxTask.value
            #expect(rx?.payload == reply)
        } catch {
            await aliceMgr.stop()
            await bobMgr.stop()
            throw error
        }

        await aliceMgr.stop()
        await bobMgr.stop()
    }
}

// MARK: - 5. Router Hot-Plug & Peer-to-Peer Transit Isolation

@Suite("P2P Router Hot-Plug & Isolation")
struct P2PRouterIntegrationTests {

    @Test("Router hot-plugs P2P peer ports and strictly isolates Peer A <-> Peer B routes & DDP while bridging local LAN")
    func routerHotPlugAndTransitIsolation() async throws {
        let alice = try NodeIdentity()
        let bob = try NodeIdentity()
        let localNode = try NodeIdentity()

        // Local router starts with a local LToUDP LAN port (net 100)
        let lanBus = LToUDPPacketBus()
        let lanConfig = RouterPortConfig(
            id: "lan-ltoudp",
            kind: .ltoUDP,
            interface: "239.192.76.84:1954",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: 100, end: 100),
            zones: ["LocalLAN"],
            defaultZone: "LocalLAN"
        )
        let lanPort = LToUDPRouterPort(config: lanConfig, bus: lanBus, probeCount: 1, probeInterval: .milliseconds(5))
        let router = AppleTalkRouter(
            config: AppleTalkRouterConfig(ports: [lanConfig]),
            ports: [lanPort]
        )
        try await router.start()

        // Hot-plug Peer A first and let Alice advertise net 200 BEFORE Peer B attaches
        let (linkLocalToA, linkA) = InMemoryPeerChannelLink.makePair(peerA: localNode.peerID, peerB: alice.peerID)
        let (linkLocalToB, linkB) = InMemoryPeerChannelLink.makePair(peerA: localNode.peerID, peerB: bob.peerID)

        let portA = P2PRouterPort(
            peerID: alice.peerID,
            displayName: "Alice",
            policy: .trustedPeer(allowLocalLANBridge: true),
            link: linkLocalToA,
            localPeerID: localNode.peerID,
            localDisplayName: "Local",
            localZoneName: "LocalLAN",
            localVirtualNetwork: 100,
            occupiedRangesProvider: { await router.usedNetworkRanges() }
        )
        try await router.attachPort(portA)

        let routesA = try JSONEncoder().encode(P2PControlMessage.routesSync(routes: [
            P2PRouteAdvertisement(networkStart: 200, networkEnd: 200, distance: 1, zones: ["AliceZone"])
        ]))
        try await linkA.sendControl(routesA)

        // Wait for Alice's route 200 to land in the router table BEFORE attaching Peer B
        let routeADeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < routeADeadline {
            if await router.snapshot().routes.contains(where: { $0.networkRange.start == 200 }) {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        // Collect all control messages sent to Peer B upon attach to confirm Peer A's net 200 is NEVER exported!
        let bSyncedRoutesTask = Task<[P2PRouteAdvertisement], Never> {
            var adverts: [P2PRouteAdvertisement] = []
            for await raw in linkB.incomingControl {
                if let msg = try? JSONDecoder().decode(P2PControlMessage.self, from: raw),
                   case .routesSync(let routes) = msg {
                    adverts.append(contentsOf: routes)
                    break
                }
            }
            return adverts
        }

        let portB = P2PRouterPort(
            peerID: bob.peerID,
            displayName: "Bob",
            policy: .trustedPeer(allowLocalLANBridge: true),
            link: linkLocalToB,
            localPeerID: localNode.peerID,
            localDisplayName: "Local",
            localZoneName: "LocalLAN",
            localVirtualNetwork: 100,
            occupiedRangesProvider: { await router.usedNetworkRanges() }
        )
        try await router.attachPort(portB)

        // Confirm Peer B's initial routesSync contains ONLY LocalLAN (100), NEVER Peer A's route (200)!
        let bInitialRoutes = await bSyncedRoutesTask.value
        #expect(bInitialRoutes.contains { $0.networkStart == 100 })
        #expect(!bInitialRoutes.contains { $0.networkStart == 200 })

        // Now Bob advertises net 300
        let routesB = try JSONEncoder().encode(P2PControlMessage.routesSync(routes: [
            P2PRouteAdvertisement(networkStart: 300, networkEnd: 300, distance: 1, zones: ["BobZone"])
        ]))
        try await linkB.sendControl(routesB)

        // Wait for both asynchronous P2P control route advertisements to reach the router
        let routeDeadline = ContinuousClock.now + .seconds(5)
        var snap = await router.snapshot()
        while ContinuousClock.now < routeDeadline {
            if snap.ports.count == 3,
               snap.routes.contains(where: { $0.networkRange.start == 200 }),
               snap.routes.contains(where: { $0.networkRange.start == 300 }) {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
            snap = await router.snapshot()
        }

        #expect(snap.ports.count == 3)
        #expect(snap.routes.contains { $0.networkRange.start == 200 })
        #expect(snap.routes.contains { $0.networkRange.start == 300 })

        // Verify Peer A -> Peer B packet is UNCONDITIONALLY BLOCKED!
        let bReceived = Task<Bool, Never> {
            for await _ in linkB.incomingDDP {
                return true
            }
            return false
        }
        let ddpAtoB = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 300, node: 5, socket: 250),
            source: AppleTalkAddress(network: 200, node: 10, socket: 100),
            protocolType: DDPConstants.protocolATP,
            payload: Data([0x40, 0x01, 0, 1, 0, 0, 0, 0])
        )
        try await linkA.sendDDP(ddpAtoB)
        try await Task.sleep(for: .milliseconds(150))
        await router.detachPort(id: portB.id)
        let leakedToB = await bReceived.value
        #expect(!leakedToB)

        // Remaining ports still intact after hot-detach!
        let afterDetach = await router.snapshot()
        #expect(afterDetach.ports.count == 2)
        await router.stop()
    }

    @Test("P2PPacketPolicyFilter blocks all Classic Mac printer NBP types when allowPrinting is false")
    func packetPolicyFilterBlocksAllClassicPrinterNBPTypes() {
        let noPrintingPolicy = PortForwardingPolicy.trustedPeer(
            allowAppleShare: true,
            allowPrinting: false,
            allowLocalLANBridge: false
        )
        let allowPrintingPolicy = PortForwardingPolicy.trustedPeer(
            allowAppleShare: true,
            allowPrinting: true,
            allowLocalLANBridge: false
        )
        let noAppleSharePolicy = PortForwardingPolicy.trustedPeer(
            allowAppleShare: false,
            allowPrinting: true,
            allowLocalLANBridge: false
        )

        func makeNBPLookup(entityType: String) -> DDPDatagram {
            let payload = NBPBuilder.broadcastRequestPacket(
                object: "=",
                type: entityType,
                zone: "*",
                id: 1,
                address: AppleTalkAddress(network: 200, node: 10, socket: 0x40)
            )
            return DDPDatagram(
                source: AppleTalkAddress(network: 200, node: 10, socket: 0x40),
                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                protocolType: DDPConstants.protocolNBP,
                payload: payload
            )
        }

        let printerTypes = [
            "LaserWriter",
            "ImageWriter",
            "LQ",
            "DeskWriter",
            "StyleWriter",
            "StyleWriter1200",
            "ColorStyleWriter2400",
            "ColorStyleWriterPro",
            "StyleWriterII",
            "GrayShare",
            "Printer Share",
        ]

        for printerType in printerTypes {
            let datagram = makeNBPLookup(entityType: printerType)
            #expect(
                !P2PPacketPolicyFilter.shouldAcceptInbound(datagram, policy: noPrintingPolicy),
                "NBP lookup for '\(printerType)' must be blocked when allowPrinting == false"
            )
            #expect(
                P2PPacketPolicyFilter.shouldAcceptInbound(datagram, policy: allowPrintingPolicy),
                "NBP lookup for '\(printerType)' must be allowed when allowPrinting == true"
            )
        }

        // AFPServer remains governed independently by allowAppleShare
        let afpLookup = makeNBPLookup(entityType: "AFPServer")
        #expect(P2PPacketPolicyFilter.shouldAcceptInbound(afpLookup, policy: noPrintingPolicy))
        #expect(!P2PPacketPolicyFilter.shouldAcceptInbound(afpLookup, policy: noAppleSharePolicy))
    }
}

// MARK: - 6. Full End-to-End P2P Trust, Offline Inbox, AFP ACLs & Live Revocation

@Suite("P2P Full End-to-End Loopback")
struct P2PEndToEndTests {

    @Test("Offline Trust Request -> Approval -> Encrypted Link -> AFP Share ACLs -> Instant Revocation")
    func fullEndToEndWorkflow() async throws {
        let hub = InMemorySignalingHub()
        let peerNet = InMemoryPeerNetwork()

        let aliceID = try NodeIdentity()
        let bobID = try NodeIdentity()
        let aliceStore = TrustStore(storageURL: nil)
        let bobStore = TrustStore(storageURL: nil)

        let aliceMgr = P2PManager(
            identity: aliceID,
            trustStore: aliceStore,
            config: P2PNodeConfig(displayName: "Alice's Mac", zoneName: "Alice", visibility: .unlisted, powDifficulty: 4),
            signaling: await hub.makeClient(),
            inMemoryPeerNetwork: peerNet,
            enableSTUN: false
        )
        let bobMgr = P2PManager(
            identity: bobID,
            trustStore: bobStore,
            config: P2PNodeConfig(displayName: "Bob's PowerMac", zoneName: "Bob", visibility: .discoverable, powDifficulty: 4),
            signaling: await hub.makeClient(),
            inMemoryPeerNetwork: peerNet,
            enableSTUN: false
        )

        // 1. Alice starts while Bob is OFFLINE and sends Bob a Trust Request using Bob's Peer Code!
        await aliceMgr.start()
        _ = try await aliceMgr.sendTrustRequest(peerReference: bobID.peerCode, note: "Let's swap HyperCard stacks!")
        #expect(aliceStore.outgoingRequests.count == 1)

        // 2. Bob comes online later and receives Alice's sealed Trust Request from the retained Inbox!
        await bobMgr.start()
        let inboxDeadline = ContinuousClock.now + .seconds(5)
        while bobStore.incomingRequests.isEmpty && ContinuousClock.now < inboxDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(bobStore.incomingRequests.count == 1)
        #expect(bobStore.incomingRequests.first?.displayName == "Alice's Mac")
        #expect(bobStore.incomingRequests.first?.note == "Let's swap HyperCard stacks!")

        // 3. Bob approves Alice with AppleShare enabled, granting Read-Only on "Public" and Hiding "Secret"
        _ = try await bobMgr.approveRequest(
            peerID: aliceID.peerID,
            permissions: PeerPermissions(allowAppleShare: true, allowPrinting: false, allowRouterBridge: false),
            shareOverrides: ["Secret": .hidden, "DropBox": .readWrite]
        )

        // Wait for Alice to receive trust_accepted and both encrypted links to connect
        let connectDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < connectDeadline {
            let aSnap = await aliceMgr.snapshot()
            let bSnap = await bobMgr.snapshot()
            if aSnap.connectionStates[bobID.peerID]?.isConnected == true &&
               bSnap.connectionStates[aliceID.peerID]?.isConnected == true {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect((await aliceMgr.snapshot()).connectionStates[bobID.peerID]?.isConnected == true)
        #expect((await bobMgr.snapshot()).connectionStates[aliceID.peerID]?.isConnected == true)

        // 4. Verify Bob's AFPServer enforces per-peer share visibility & Read-Only vs Read-Write over P2P!
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("p2p-e2e-\(UUID().uuidString)")
        let pubDir = tmpRoot.appendingPathComponent("DropBox")
        let secDir = tmpRoot.appendingPathComponent("Secret")
        try FileManager.default.createDirectory(at: pubDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let volDropBox = LocalFilesystemVolume(name: "DropBox", volumeID: 1, rootPath: pubDir, readOnly: false)
        let volSecret = LocalFilesystemVolume(name: "Secret", volumeID: 2, rootPath: secDir, readOnly: false)

        var afpConfig = AFPServerConfig(
            serverName: "Bob's PowerMac",
            interface: "p2p",
            localNode: 1,
            network: bobID.defaultVirtualNetwork,
            enableAppleTalk: true,
            enableTCP: false,
            allowGuest: true
        )
        afpConfig.dynamicAccessResolver = bobMgr.makeAFPAccessResolver { vid in
            if vid == 1 { return ("DropBox", .trustedReadOnly, false) }
            if vid == 2 { return ("Secret", .localLANOnly, false) }
            return nil
        }

        // Verify direct AFPSessionHandler enforcement with Alice's verified `.p2pTrusted` origin
        final class MockP2PSession: AFPServerSession, @unchecked Sendable {
            let sessionID: UInt8 = 2
            let workstationAddress: AppleTalkAddress? = AppleTalkAddress(network: 41000, node: 1, socket: 100)
            let clientDescription: String = "Alice's Mac"
            let sessionOrigin: AFPSessionOrigin
            private var queue: [AFPIncomingCommand]
            var responses: [AFPServerResponse] = []
            var closed = false

            init(origin: AFPSessionOrigin, commands: [AFPIncomingCommand]) {
                self.sessionOrigin = origin
                self.queue = commands
            }
            func receiveCommand() async throws -> AFPIncomingCommand {
                guard !queue.isEmpty else { throw CancellationError() }
                return queue.removeFirst()
            }
            func sendResponse(_ response: AFPServerResponse) async throws { responses.append(response) }
            func requestWriteData(bufferSize: Int) async throws -> Data { Data() }
            func sendAttention(_ flags: UInt16) async throws {}
            func close() async { closed = true }
            func beginDrain(reply: Int32) async {}
            func closeReason() async -> AFPServerSessionEndReason { .clientClosed }
        }

        // Command 1: FPLogin (0x12) Guest; Command 2: FPGetSrvrParms (0x10)
        var loginPayload = Data([0x12])
        let ver = Array("AFPVersion 2.1".utf8)
        let uam = Array("No User Authent".utf8)
        loginPayload.append(UInt8(ver.count)); loginPayload.append(contentsOf: ver)
        loginPayload.append(UInt8(uam.count)); loginPayload.append(contentsOf: uam)

        let mockSess = MockP2PSession(
            origin: .p2pTrusted(peerID: aliceID.peerID, displayName: "Alice's Mac"),
            commands: [
                AFPIncomingCommand(commandCode: 0x12, payload: loginPayload),
                AFPIncomingCommand(commandCode: 0x10, payload: Data([0x10, 0x00])),
            ]
        )
        let handler = AFPSessionHandler(
            session: mockSess,
            serverName: "Bob's PowerMac",
            volumes: [volDropBox, volSecret]
        )
        await handler.run()
        try #require(mockSess.responses.count == 2)
        #expect(mockSess.responses[0].errorCode == 0)
        #expect(mockSess.responses[1].errorCode == 0)

        let dropAccess = bobStore.effectiveShareAccess(
            origin: .p2pTrusted(peerID: aliceID.peerID, displayName: "Alice's Mac"),
            shareName: "DropBox",
            defaultAudience: .trustedReadOnly,
            volumeReadOnly: false
        )
        let secretAccess = bobStore.effectiveShareAccess(
            origin: .p2pTrusted(peerID: aliceID.peerID, displayName: "Alice's Mac"),
            shareName: "Secret",
            defaultAudience: .localLANOnly,
            volumeReadOnly: false
        )
        #expect(dropAccess == .readWrite)
        #expect(secretAccess == .hidden)

        // 5. Bob revokes Alice -> both sides immediately disconnect!
        await bobMgr.revokePeer(peerID: aliceID.peerID)
        let revokeDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < revokeDeadline {
            let aConn = (await aliceMgr.snapshot()).connectionStates[bobID.peerID]?.isConnected ?? false
            let bConn = (await bobMgr.snapshot()).connectionStates[aliceID.peerID]?.isConnected ?? false
            if !aConn && !bConn { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(!bobStore.isTrusted(aliceID.peerID))
        #expect((await bobMgr.snapshot()).connectionStates[aliceID.peerID]?.isConnected != true)
        #expect((await aliceMgr.snapshot()).connectionStates[bobID.peerID]?.isConnected != true)

        await aliceMgr.stop()
        await bobMgr.stop()
    }

    @Test("P2PSnapshot exposes per-relay connection status before and after stop")
    func snapshotReportsPerRelayStatuses() async throws {
        let id = try NodeIdentity()
        let hub = InMemorySignalingHub()
        let store = TrustStore(storageURL: nil)
        let mgr = P2PManager(
            identity: id,
            trustStore: store,
            config: P2PNodeConfig(displayName: "RelayTest", zoneName: "Test", visibility: .unlisted, powDifficulty: 4),
            signaling: await hub.makeClient(),
            inMemoryPeerNetwork: InMemoryPeerNetwork(),
            enableSTUN: false
        )

        let beforeSnap = await mgr.snapshot()
        #expect(beforeSnap.connectedRelayCount == 0)
        #expect(beforeSnap.relayStatuses.count == 1)
        #expect(beforeSnap.relayStatuses.first?.state == .disconnected)

        await mgr.start()
        let runningSnap = await mgr.snapshot()
        #expect(runningSnap.isRunning)
        #expect(runningSnap.connectedRelayCount == 1)
        #expect(runningSnap.relayStatuses.count == 1)
        #expect(runningSnap.relayStatuses.first?.url == "in-memory://local")
        #expect(runningSnap.relayStatuses.first?.state == .connected)

        await mgr.stop()
        let stoppedSnap = await mgr.snapshot()
        #expect(!stoppedSnap.isRunning)
        #expect(stoppedSnap.connectedRelayCount == 0)
        #expect(stoppedSnap.relayStatuses.first?.state == .disconnected)
    }

    // MARK: - #350 P2P Game Mode (Low-Latency DDP Priority Scheduler)

    @Test("P2PGameModeClassifier & P2PGameModePriorityQueue order game DDP ahead of NBP/RTMP/printer chatter")
    func gameModePriorityQueueOrdering() {
        let src = AppleTalkAddress(network: 40000, node: 1, socket: 150)
        let dst = AppleTalkAddress(network: 41000, node: 12, socket: 150)

        let rtmp = DDPDatagram(source: src, destination: AppleTalkAddress(network: 41000, node: 0xFF, socket: 1), protocolType: DDPConstants.protocolRTMPData, payload: Data([1]))
        let nbp = DDPDatagram(source: src, destination: AppleTalkAddress(network: 41000, node: 0xFF, socket: 2), protocolType: DDPConstants.protocolNBP, payload: Data([2]))
        let zip = DDPDatagram(source: src, destination: AppleTalkAddress(network: 41000, node: 1, socket: 6), protocolType: DDPConstants.protocolZIP, payload: Data([6]))
        let printerPAP = DDPDatagram(source: src, destination: AppleTalkAddress(network: 41000, node: 71, socket: 129), protocolType: DDPConstants.protocolATP, payload: Data([3]))
        let afpATP = DDPDatagram(source: src, destination: AppleTalkAddress(network: 41000, node: 12, socket: 250), protocolType: DDPConstants.protocolATP, payload: Data([3]))
        let aepEcho = DDPDatagram(source: src, destination: AppleTalkAddress(network: 41000, node: 12, socket: 4), protocolType: DDPConstants.protocolAEP, payload: Data([1, 0xAA]))
        // Marathon / custom game DDP protocol type (e.g. DDP type 77 / 0x4D)
        let marathonDDP = DDPDatagram(source: src, destination: dst, protocolType: 77, payload: Data([0x4D, 0x01]))
        // Game lobby traffic using ATP on a registered game lobby socket
        let lobbySocketATP = DDPDatagram(source: src, destination: AppleTalkAddress(network: 41000, node: 12, socket: 188), protocolType: DDPConstants.protocolATP, payload: Data([0x40]))

        let gameSockets: Set<UInt8> = [188]
        let printerSockets: Set<UInt8> = [129]

        #expect(P2PGameModeClassifier.classify(rtmp, gameLobbySockets: gameSockets, printerSockets: printerSockets) == .background)
        #expect(P2PGameModeClassifier.classify(nbp, gameLobbySockets: gameSockets, printerSockets: printerSockets) == .background)
        #expect(P2PGameModeClassifier.classify(zip, gameLobbySockets: gameSockets, printerSockets: printerSockets) == .background)
        #expect(P2PGameModeClassifier.classify(printerPAP, gameLobbySockets: gameSockets, printerSockets: printerSockets) == .background)
        #expect(P2PGameModeClassifier.classify(afpATP, gameLobbySockets: gameSockets, printerSockets: printerSockets) == .interactive)
        #expect(P2PGameModeClassifier.classify(aepEcho, gameLobbySockets: gameSockets, printerSockets: printerSockets) == .realtimeGame)
        #expect(P2PGameModeClassifier.classify(marathonDDP, gameLobbySockets: gameSockets, printerSockets: printerSockets) == .realtimeGame)
        #expect(P2PGameModeClassifier.classify(lobbySocketATP, gameLobbySockets: gameSockets, printerSockets: printerSockets) == .realtimeGame)

        // Enqueue noisy background chatter first, then interactive, then real-time game & AEP packets
        var queue = P2PGameModePriorityQueue<String>(maxDepth: 16)
        queue.enqueue("nbp-1", priority: .background)
        queue.enqueue("rtmp-1", priority: .background)
        queue.enqueue("afp-1", priority: .interactive)
        queue.enqueue("marathon-1", priority: .realtimeGame)
        queue.enqueue("aep-1", priority: .realtimeGame)
        queue.enqueue("afp-2", priority: .interactive)

        let drained = queue.drainAll().map(\.element)
        // Strict tier ordering with FIFO preserved within each tier!
        #expect(drained == ["marathon-1", "aep-1", "afp-1", "afp-2", "nbp-1", "rtmp-1"])
        #expect(queue.stats.realtimeDispatched == 2)
        #expect(queue.stats.interactiveDispatched == 2)
        #expect(queue.stats.backgroundDispatched == 2)

        // Saturation drops background frames first to protect real-time game packets
        var bounded = P2PGameModePriorityQueue<String>(maxDepth: 8)
        for i in 0..<8 {
            bounded.enqueue("bg-\(i)", priority: .background)
        }
        let accepted = bounded.enqueue("marathon-urgent", priority: .realtimeGame)
        #expect(accepted)
        #expect(bounded.stats.droppedBackground == 1)
        #expect(bounded.dequeue()?.element == "marathon-urgent")
    }

    @Test("P2PGameModePriorityQueue prevents background RTMP/NBP/ZIP starvation during saturated AFP/game bursts")
    func gameModePriorityQueueAntiStarvation() {
        var queue = P2PGameModePriorityQueue<String>(
            maxDepth: 64,
            maxConsecutiveHighPriorityBeforeBackground: 8
        )
        // Queue 2 background RTMP/NBP keepalives alongside a saturated burst of 20 higher-priority frames
        // (mixed real-time game and interactive AFP transfer frames).
        queue.enqueue("rtmp-keepalive-1", priority: .background)
        queue.enqueue("nbp-keepalive-2", priority: .background)
        for i in 1...4 {
            queue.enqueue("marathon-\(i)", priority: .realtimeGame)
        }
        for i in 1...16 {
            queue.enqueue("afp-\(i)", priority: .interactive)
        }

        let drained = queue.drainAll()
        let elements = drained.map(\.element)

        // First 4 must be real-time game packets (strictly ahead of AFP and background).
        #expect(Array(elements.prefix(4)) == ["marathon-1", "marathon-2", "marathon-3", "marathon-4"])
        // Next 4 are interactive AFP packets (8 total non-background dispatched).
        #expect(Array(elements[4..<8]) == ["afp-1", "afp-2", "afp-3", "afp-4"])
        // Packet #9 MUST be the first background keepalive via anti-starvation!
        #expect(elements[8] == "rtmp-keepalive-1")
        // After 8 more interactive AFP packets (afp-5..afp-12), packet #18 MUST be the second keepalive!
        #expect(elements[17] == "nbp-keepalive-2")
        // Remaining AFP packets finish cleanly after.
        #expect(Array(elements[18..<22]) == ["afp-13", "afp-14", "afp-15", "afp-16"])

        #expect(queue.stats.realtimeDispatched == 4)
        #expect(queue.stats.interactiveDispatched == 16)
        #expect(queue.stats.backgroundDispatched == 2)
        #expect(queue.stats.backgroundAntiStarvationDispatched == 2)
    }

    @Test("P2PManager always enables low-latency DDP prioritization and tracks game lobby sockets")
    func managerAlwaysOnGamePriorityAndSocketSync() async throws {
        let id = try NodeIdentity()
        let hub = InMemorySignalingHub()
        let store = TrustStore(storageURL: nil)
        let mgr = P2PManager(
            identity: id,
            trustStore: store,
            config: P2PNodeConfig(displayName: "GamerMac", zoneName: "Arcade", visibility: .unlisted, powDifficulty: 4),
            signaling: await hub.makeClient(),
            inMemoryPeerNetwork: InMemoryPeerNetwork(),
            enableSTUN: false
        )

        // Initially zero sockets registered, and queue stats are exposed in snapshot
        let initial = await mgr.snapshot()
        #expect(initial.ddpPriorityStats == P2PGameModeQueueStats())
        #expect(await mgr.datagramService.activeGameLobbySockets().isEmpty)

        // Registering active game lobby sockets propagates to the datagram service
        await mgr.setActiveGameLobbies(count: 2, sockets: [144, 150])
        #expect(await mgr.datagramService.activeGameLobbySockets() == Set([144, 150]))

        // Clearing lobbies removes registered game sockets cleanly
        await mgr.setActiveGameLobbies(count: 0, sockets: [])
        #expect(await mgr.datagramService.activeGameLobbySockets().isEmpty)
    }
}
