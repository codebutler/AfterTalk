// P2PCommand.swift
// AfterTalkCLI
//
// `aft p2p` command suite for Serverless P2P Trusted Peers over Trystero/Nostr + WebRTC DataChannel.

import ArgumentParser
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Logging
import Utilities
import AFPServer
import AfterTalkChat
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter

/// A peer that a command can be told about.
protocol NamedPeer {
    var peerID: String { get }
    var fingerprint: String { get }
    var displayName: String { get }
}

extension TrustedPeerRecord: NamedPeer {}
extension PendingTrustRequest: NamedPeer {}
extension BlockedPeerRecord: NamedPeer {}

/// The first error of work that another task does.
private final class FirstError: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (any Error)?

    var error: (any Error)? { lock.withLock { stored } }
    func record(_ error: any Error) { lock.withLock { stored = stored ?? error } }
}

extension TrustStore {
    /// Throws when the last change is only in memory. It is gone when this command ends, so the command must
    /// not say that it worked.
    func requireSaved() throws {
        if let problem = lastStorageError { throw CLIError.commandFailed("Nothing was changed. \(problem)") }
    }
}

/// The one peer that `query` names: by ID, the start of an ID, fingerprint or display name.
///
/// Peers choose their own display names, so a name or prefix that fits several peers is an error, never
/// a guess. An empty query, such as an unset shell variable, fits none.
func resolvePeer<Peer>(
    _ query: String, in peers: [Peer], called kind: String, as named: (Peer) -> any NamedPeer
) throws -> Peer {
    let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !wanted.isEmpty else { throw ValidationError("Name a \(kind): its ID, fingerprint or display name.") }
    var matches = peers.filter { named($0).peerID.lowercased() == wanted || named($0).fingerprint.lowercased() == wanted }
    if matches.isEmpty {
        matches = peers.filter {
            named($0).peerID.lowercased().hasPrefix(wanted) || named($0).displayName.lowercased() == wanted
        }
    }
    guard let match = matches.first else {
        throw ValidationError("No \(kind) matching '\(query.sanitizedForDisplay())'.")
    }
    guard Set(matches.map { named($0).peerID }).count == 1 else {
        let choices = Set(matches.map { named($0).fingerprint }).sorted().joined(separator: ", ")
        throw ValidationError("'\(query.sanitizedForDisplay())' fits more than one \(kind). Use a fingerprint: \(choices).")
    }
    return match
}

func resolvePeer<Peer: NamedPeer>(_ query: String, in peers: [Peer], called kind: String) throws -> Peer {
    try resolvePeer(query, in: peers, called: kind) { $0 }
}

/// Which incoming Trust Requests `aft p2p run` approves by itself.
///
/// Anyone who knows a peer code can send a trust request through the public relays, so approving every
/// request would make strangers Trusted Peers with AppleShare access. Approving everyone is therefore
/// allowed only while every relay is on this computer (test harnesses), and never together with
/// `--bridge-lan`. Elsewhere the peers must be named in full; a fingerprint is too short to name one safely.
struct AutoApproval: Equatable {
    /// Every request is approved; only with loopback relays.
    let everyone: Bool
    /// Canonical peer IDs (64 lowercase hex digits) whose requests are approved.
    let peerIDs: Set<String>

    var isEnabled: Bool { everyone || !peerIDs.isEmpty }

    init(everyone: Bool, peers: [String], relays: [String], bridgeLAN: Bool) throws {
        var ids: Set<String> = []
        for peer in peers {
            guard let reference = try? NodeIdentity.parsePeerReference(peer) else {
                throw ValidationError("--auto-approve-peer '\(peer.sanitizedForDisplay())' is no peer code (aft1...) or 64-hex Peer ID.")
            }
            ids.insert(reference.peerID.lowercased())
        }
        // A list of peers narrows --auto-approve to them.
        let blanket = everyone && ids.isEmpty
        if blanket {
            let remote = relays.isEmpty ? TrysteroTopics.defaultRelays : relays.filter { !Self.isLoopbackRelay($0) }
            guard remote.isEmpty else {
                throw ValidationError(
                    "--auto-approve would make anyone who reaches \(relays.isEmpty ? "the public relays" : remote.joined(separator: ", ").sanitizedForDisplay()) a Trusted Peer. "
                        + "Name the peers with --auto-approve-peer <Peer Code>, or give them a one-time link from `aft p2p invite`. "
                        + "Approving everyone works only with --relay on this computer (ws://127.0.0.1:...)."
                )
            }
            guard !bridgeLAN else {
                throw ValidationError(
                    "--bridge-lan with --auto-approve would let any peer into your local AppleTalk network. "
                        + "Name the peers with --auto-approve-peer <Peer Code>, or use `aft p2p invite --bridge`."
                )
            }
        }
        self.everyone = blanket
        self.peerIDs = ids
    }

    func approves(peerID: String) -> Bool {
        everyone || peerIDs.contains(peerID.lowercased())
    }

    /// What the operator must know before the first request comes in.
    var warning: String? {
        if everyone {
            return "WARNING: --auto-approve makes every peer that sends a Trust Request a Trusted Peer with AppleShare access. "
                + "Use it only for tests on this computer; to let in people you know, use `aft p2p invite`."
        }
        if !peerIDs.isEmpty {
            let names = peerIDs.sorted().map { NodeIdentity.fingerprint(forPeerID: $0) }.joined(separator: ", ")
            return "WARNING: Trust Requests from \(names) are approved without asking you."
        }
        return nil
    }

    /// True for a `ws://` or `wss://` relay on this computer: `localhost`, `127.0.0.0/8` or `::1`.
    static func isLoopbackRelay(_ relay: String) -> Bool {
        guard let url = URLComponents(string: relay.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
              var host = url.host?.lowercased()
        else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host == "::1" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4,
              octets.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && UInt8($0) != nil })
        else { return false }
        return octets[0] == "127"
    }
}

struct P2PCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "p2p",
        abstract: "Serverless peer-to-peer AppleTalk networking with trusted peers",
        subcommands: [
            ID.self,
            Invite.self,
            Trust.self,
            Approve.self,
            Ignore.self,
            Cancel.self,
            Permissions.self,
            ShareACL.self,
            Revoke.self,
            Block.self,
            Unblock.self,
            Directory.self,
            Status.self,
            Export.self,
            Import.self,
            Run.self,
        ]
    )

    // MARK: - aft p2p id

    struct ID: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print your persistent peer code, its link, and short fingerprint"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Option(name: .long, help: "Print the identity of this 64-hex seed (as given to `aft p2p run --seed-hex`) instead of your own")
        var seedHex: String?

        func run() async throws {
            globalOptions.configureLogging()
            let identity: NodeIdentity
            if let seedHex {
                guard let seed = Data(p2pHexString: seedHex), seed.count == 32 else {
                    throw ValidationError("--seed-hex must be 64 hexadecimal digits.")
                }
                identity = try NodeIdentity(seed: seed)
            } else {
                identity = try NodeIdentity.loadOrCreate()
            }
            printLine("Fingerprint:     \(identity.fingerprint)")
            printLine("Peer Code:       \(identity.peerCode)")
            printLine("Peer URI:        \(identity.peerURI)")
            printLine("Peer ID (hex):   \(identity.peerID)")
            printLine("Virtual Network: \(identity.defaultVirtualNetwork)")
        }
    }

    // MARK: - aft p2p invite

    struct Invite: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create a single-use invite link"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Flag(inversion: .prefixedNo, help: "Allow AppleShare access (default: --apple-share)")
        var appleShare: Bool = true

        @Flag(name: .long, help: "Allow Virtual LaserWriter printing")
        var printing: Bool = false

        @Flag(name: .long, help: "Bridge local AppleTalk Macs to this peer")
        var bridge: Bool = false

        @Option(name: .long, help: "Display name embedded in link")
        var name: String?

        @Option(name: .long, help: "Expiration in hours (default 168 = 7 days)")
        var expiresHours: Double = 168

        func validate() throws {
            guard expiresHours > 0, expiresHours <= 87_600 else {
                throw ValidationError("--expires-hours must be more than 0 and at most 87600 (10 years).")
            }
        }

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            let perms = PeerPermissions(
                allowAppleShare: appleShare,
                allowPrinting: printing,
                allowRouterBridge: bridge
            )
            let token = store.createOneTimeInvite(permissions: perms, expiresIn: expiresHours * 3600)
            try store.requireSaved()
            let uri = identity.inviteURI(token: token.token, displayName: name ?? ComputerName.system)
            printLine("Invite link (single-use, expires in \(expiresHours.formatted())h):")
            print(uri)
        }
    }

    // MARK: - aft p2p trust

    struct Trust: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Send a signed trust request to a peer code or invite link"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer code (aft1...) or invite link (aftertalk://peer/...)")
        var reference: String

        @Option(name: .long, help: "Optional greeting note")
        var note: String = ""

        @Option(name: .long, help: "Name of this computer, for its peers (default: the name of the system)")
        var name: String = ComputerName.system

        @Option(name: .long, help: "Your AppleTalk zone name")
        var zone: String = "AfterTalk"

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            let cfg = P2PNodeConfig(displayName: name, zoneName: zone, visibility: .unlisted)
            let manager = P2PManager(identity: identity, trustStore: store, config: cfg)
            await manager.start(linksToPeers: false)
            try? await Task.sleep(for: .seconds(1))
            let req = try await manager.sendTrustRequest(peerReference: reference, note: note)
            try store.requireSaved()
            // The relays may take a moment to return the peer's keys, without which nothing can be sent.
            for _ in 0..<50 where store.outgoingRequests.first(where: { $0.peerID == req.peerID })?.isWaitingToBeSent == true {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if store.outgoingRequests.first(where: { $0.peerID == req.peerID })?.isWaitingToBeSent == true {
                printLine(store.publicKeys(for: req.peerID) == nil
                    ? "The keys of \(req.displayName) (\(req.fingerprint)) are not on the relays yet."
                    : "No relay has taken the trust request to \(req.displayName) (\(req.fingerprint)) yet.")
                print("The trust request is saved, and sent as soon as possible while `aft p2p run` or AfterTalk runs.")
            } else {
                printLine("Sent a trust request to \(req.displayName) (\(req.fingerprint)).")
                print("They will receive it even if currently offline.")
            }
            try? await Task.sleep(for: .seconds(1))
            let state = await manager.snapshot().connectionStates[req.peerID]
            await manager.stop()
            if case .incompatible(let problem) = state {
                throw P2PIdentityError.incompatibleVersion(problem)
            }
        }
    }

    // MARK: - aft p2p approve

    struct Approve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Trust the computer that sent a trust request, by Peer ID or fingerprint prefix"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer ID prefix, fingerprint (e.g. A7F2-91C4), or display name")
        var peerQuery: String

        @Flag(name: .long, help: "Allow printing")
        var printing: Bool = false

        @Flag(name: .long, help: "Bridge local AppleTalk Macs")
        var bridge: Bool = false

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            let match = try resolvePeer(peerQuery, in: store.incomingRequests, called: "pending incoming request")
            let manager = P2PManager(identity: identity, trustStore: store)
            await manager.start(linksToPeers: false)
            try? await Task.sleep(for: .seconds(1))
            let perms = PeerPermissions(allowAppleShare: true, allowPrinting: printing, allowRouterBridge: bridge)
            let peer = try await manager.approveRequest(peerID: match.peerID, permissions: perms)
            try? await Task.sleep(for: .seconds(1))
            await manager.stop()
            try store.requireSaved()
            if let peer { printLine("Now trusting \(peer.displayName) (\(peer.fingerprint)).") }
        }
    }

    // MARK: - aft p2p revoke

    struct Revoke: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a trusted peer and immediately notify them"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer ID prefix, fingerprint, or display name")
        var peerQuery: String

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            let match = try resolvePeer(peerQuery, in: store.trustedPeers, called: "trusted peer")
            let manager = P2PManager(identity: identity, trustStore: store)
            await manager.start(linksToPeers: false)
            await manager.revokePeer(peerID: match.peerID)
            try? await Task.sleep(for: .milliseconds(500))
            await manager.stop()
            try store.requireSaved()
            printLine("Removed \(match.displayName) (\(match.fingerprint)).")
        }
    }

    // MARK: - aft p2p block

    struct Block: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Permanently block a peer by peer code, Peer ID, fingerprint, or display name"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer code, full Peer ID, or the ID prefix, fingerprint or display name of a known peer")
        var peerQuery: String

        func run() async throws {
            globalOptions.configureLogging()
            let store = TrustStore()
            let targetID: String
            if let reference = try? NodeIdentity.parsePeerReference(peerQuery) {
                // A complete Peer Code or ID, so the peer need not be known here.
                targetID = reference.peerID
            } else {
                let known: [any NamedPeer] = store.trustedPeers + store.incomingRequests + store.outgoingRequests
                targetID = try resolvePeer(peerQuery, in: known, called: "known peer") { $0 }.peerID
            }
            store.blockPeer(peerID: targetID)
            try store.requireSaved()
            printLine("Blocked peer \(NodeIdentity.fingerprint(forPeerID: targetID)) (\(targetID.prefix(16))...).")
        }
    }

    // MARK: - aft p2p unblock

    struct Unblock: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "unblock",
            abstract: "Remove a peer from the blocked list by Peer ID, fingerprint, or display name"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer ID prefix, fingerprint (e.g. A7F2-91C4), or display name")
        var peerQuery: String

        func run() async throws {
            globalOptions.configureLogging()
            let store = TrustStore()
            let match = try resolvePeer(peerQuery, in: store.blockedPeers, called: "blocked peer")
            store.unblockPeer(peerID: match.peerID)
            try store.requireSaved()
            let label = match.displayName.isEmpty ? match.fingerprint : "\(match.displayName) (\(match.fingerprint))"
            printLine("Unblocked peer \(label).")
        }
    }

    // MARK: - aft p2p ignore / cancel / permissions / share-acl

    struct Ignore: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "ignore",
            abstract: "Decline a trust request"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer ID prefix, fingerprint, or display name")
        var peerQuery: String

        func run() async throws {
            globalOptions.configureLogging()
            let store = TrustStore()
            let req = try resolvePeer(peerQuery, in: store.incomingRequests, called: "incoming trust request")
            store.ignoreIncoming(peerID: req.peerID)
            try store.requireSaved()
            printLine("Declined the trust request from \(req.displayName) (\(req.fingerprint)).")
        }
    }

    struct Cancel: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "cancel",
            abstract: "Cancel a pending outgoing trust request"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer ID prefix, fingerprint, or display name")
        var peerQuery: String

        func run() async throws {
            globalOptions.configureLogging()
            let store = TrustStore()
            let req = try resolvePeer(peerQuery, in: store.outgoingRequests, called: "outgoing trust request")
            store.cancelOutgoingRequest(peerID: req.peerID)
            try store.requireSaved()
            printLine("Cancelled outgoing request to \(req.displayName) (\(req.fingerprint)).")
        }
    }

    struct Permissions: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "permissions",
            abstract: "Update per-peer permissions (AppleShare, Printing, Bridge) for a trusted peer"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Trusted peer ID prefix, fingerprint, or display name")
        var peerQuery: String

        @Flag(inversion: .prefixedNo, help: "Allow or disallow AppleShare access")
        var appleShare: Bool?

        @Flag(inversion: .prefixedNo, help: "Allow or disallow Virtual Printer access")
        var printing: Bool?

        @Flag(inversion: .prefixedNo, help: "Allow or disallow bridging local AppleTalk Macs")
        var bridge: Bool?

        func run() async throws {
            globalOptions.configureLogging()
            let store = TrustStore()
            let peer = try resolvePeer(peerQuery, in: store.trustedPeers, called: "trusted peer")
            store.updatePermissions(peerID: peer.peerID) { perms in
                if let v = appleShare { perms.allowAppleShare = v }
                if let v = printing { perms.allowPrinting = v }
                if let v = bridge { perms.allowRouterBridge = v }
            }
            try store.requireSaved()
            if let updated = store.trustedPeer(for: peer.peerID) {
                printLine("Updated permissions for \(updated.displayName) (\(updated.fingerprint)): AppleShare=\(updated.permissions.allowAppleShare) Printing=\(updated.permissions.allowPrinting) Bridge=\(updated.permissions.allowRouterBridge)")
            }
        }
    }

    struct ShareACL: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "share-acl",
            abstract: "Set a per-folder AppleShare access override (default, hidden, read_only, read_write) for a trusted peer"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Trusted peer ID prefix, fingerprint, or display name")
        var peerQuery: String

        @Argument(help: "Shared folder / volume name")
        var shareName: String

        @Argument(help: "Access level: default, hidden, read_only, or read_write")
        var accessLevel: String

        func run() async throws {
            globalOptions.configureLogging()
            let store = TrustStore()
            let peer = try resolvePeer(peerQuery, in: store.trustedPeers, called: "trusted peer")
            let level: AFPShareAccessLevel?
            switch accessLevel.lowercased() {
            case "default": level = nil
            case "hidden": level = .hidden
            case "read_only", "readonly", "ro": level = .readOnly
            case "read_write", "readwrite", "rw": level = .readWrite
            default:
                throw ValidationError("Invalid access level '\(accessLevel)'. Expected default, hidden, read_only, or read_write.")
            }
            store.setShareOverride(peerID: peer.peerID, shareName: shareName, level: level)
            try store.requireSaved()
            printLine("Set share ACL for \(peer.displayName) (\(peer.fingerprint)) on '\(shareName)' -> \(level?.rawValue ?? "default").")
        }
    }

    // MARK: - aft p2p directory

    struct Directory: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Browse live online peers advertising on the public AfterTalk Directory"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Option(name: .long, help: "Seconds to listen for presence cards (default 4)")
        var wait: Double = 4

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            let manager = P2PManager(identity: identity, trustStore: store)
            await manager.start(linksToPeers: false)
            try? await Task.sleep(for: .option(seconds: wait))
            let snap = await manager.snapshot()
            await manager.stop()

            printLine("Directory (\(snap.directoryPeers.count)) · Connected relays: \(snap.connectedRelayCount)")
            if snap.directoryPeers.isEmpty {
                print("  (No public or discoverable peers seen during window.)")
            } else {
                for card in snap.directoryPeers {
                    let mode = card.isPublicOpen ? "Public" : "Approval"
                    let zone = card.zoneName.isEmpty ? "—" : card.zoneName
                    printLine("  • \(card.displayName) [\(card.fingerprint)]  Zone: \(zone)  Mode: \(mode)")
                    if !card.note.isEmpty {
                        printLine("    \"\(card.note)\"")
                    }
                    if let problem = card.versionProblem {
                        printLine("    Incompatible: \(problem.message)")
                    }
                }
            }
        }
    }

    // MARK: - aft p2p status

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show local P2P identity, trusted peers, trust requests, and blocked peers"
        )

        @OptionGroup var globalOptions: GlobalOptions

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            printLine("AfterTalk P2P Identity: \(identity.fingerprint) (Virtual Net \(identity.defaultVirtualNetwork))")
            printLine("Peer Code: \(identity.peerCode)")
            print("")
            printLine("Trusted Peers (\(store.trustedPeers.count)):")
            var bridgedCount = 0
            for p in store.trustedPeers {
                var flags: [String] = []
                if p.permissions.allowAppleShare { flags.append("AppleShare") }
                if p.permissions.allowPrinting { flags.append("Printing") }
                if p.permissions.allowRouterBridge {
                    flags.append("Bridge")
                    bridgedCount += 1
                }
                printLine("  • \(p.displayName) [\(p.fingerprint)]  Zone: \(p.zoneName.isEmpty ? "—" : p.zoneName)  [\(flags.joined(separator: ", "))]")
            }
            if bridgedCount > 0 {
                let defaultIfaces = P2PAutoLANBridgeBuilder.defaultLocalInterfaces()
                let ifaceNote = defaultIfaces.isEmpty ? "none detected" : defaultIfaces.joined(separator: ", ")
                printLine("Auto LAN Bridge: enabled by default (soft-seed, local interfaces: \(ifaceNote), opt out with --no-auto-lan-bridge)")
            }
            print("")
            printLine("Incoming Requests (\(store.incomingRequests.count)):")
            for r in store.incomingRequests {
                printLine("  • \(r.displayName) [\(r.fingerprint)]  \"\(r.note)\"")
            }
            printLine("Outgoing Requests (\(store.outgoingRequests.count)):")
            for r in store.outgoingRequests {
                printLine("  • \(r.displayName) [\(r.fingerprint)]\(r.isWaitingToBeSent ? "  not sent yet" : "")")
            }
            printLine("Blocked Peers (\(store.blockedPeers.count)):")
            for b in store.blockedPeers {
                printLine("  • \(b.displayName.isEmpty ? b.fingerprint : b.displayName) [\(b.fingerprint)]")
            }
        }
    }

    // MARK: - aft p2p export / import

    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Export an encrypted passphrase-protected backup of your P2P identity"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Option(name: .long, help: "Destination backup file path")
        var out: String

        @Flag(name: .long, help: "Read the passphrase from stdin (or set AFTERTALK_P2P_PASSPHRASE)")
        var passphraseStdin: Bool = false

        func run() async throws {
            globalOptions.configureLogging()
            let passphrase = try await resolveIdentityPassphrase(fromStdin: passphraseStdin, confirm: true)
            let identity = try NodeIdentity.loadOrCreate()
            let data = try identity.exportEncryptedBackup(passphrase: passphrase)
            try data.write(to: URL(fileURLWithPath: out), options: .atomic)
            printLine("Exported encrypted identity (\(identity.fingerprint)) to \(out).")
        }
    }

    struct Import: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Restore your P2P identity from an encrypted backup file"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Backup file path")
        var file: String

        @Flag(name: .long, help: "Read the passphrase from stdin (or set AFTERTALK_P2P_PASSPHRASE)")
        var passphraseStdin: Bool = false

        func run() async throws {
            globalOptions.configureLogging()
            let passphrase = try await resolveIdentityPassphrase(fromStdin: passphraseStdin, confirm: false)
            let data = try Data(contentsOf: URL(fileURLWithPath: file))
            let identity = try NodeIdentity.importEncryptedBackup(data, passphrase: passphrase)
            try identity.save()
            printLine("Restored identity \(identity.fingerprint) (\(identity.peerCode)).")
        }
    }

    // MARK: - aft p2p run

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run Peer Sharing (optionally attached to a local AppleTalk router)"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Option(name: .long, help: "Visibility: unlisted, discoverable, or public")
        var visibility: String = "unlisted"

        @Option(name: .long, help: "Name of this computer. Peers see it, and strangers too in the Lobby and the directory (default: the name of the system)")
        var name: String = ComputerName.system

        @Option(name: .long, help: "AppleTalk zone name")
        var zone: String = "AfterTalk"

        @Option(name: .long, help: "Optional greeting/note for Directory card")
        var note: String = ""

        @Option(name: .long, help: "Optional custom Nostr relay URLs (repeatable)")
        var relay: [String] = []

        @Option(name: .long, help: "TURN relay for connections that cannot be direct (host or host:port; its password comes from AFTERTALK_TURN_PASSWORD)")
        var turnServer: String?

        @Option(name: .long, help: "User name for the TURN relay")
        var turnUsername: String?

        @Flag(name: .long, help: "Connect to peers only through the TURN relay")
        var relayOnly: Bool = false

        @Option(name: .long, help: "Optional local directory to share over AppleTalk AFP P2P (path or Name=path, repeatable)")
        var share: [String] = []

        @Option(name: .long, help: "Optional ephemeral 64-hex identity seed (skips ~/.config/aftertalk persistence)")
        var seedHex: String?

        @Option(name: .long, help: "Optional NIP-13 PoW difficulty (default: 12)")
        var pow: Int = 12

        @Flag(name: .long, help: "Disable external STUN probes (for offline/localhost testing)")
        var noStun: Bool = false

        @Flag(name: .long, help: "Trust everyone who sends a trust request. Only with loopback --relay test relays; otherwise name the peers with --auto-approve-peer, or use `aft p2p invite`")
        var autoApprove: Bool = false

        @Option(name: .long, help: "Trust this peer when it sends a trust request (peer code or 64-hex Peer ID, repeatable)")
        var autoApprovePeer: [String] = []

        @Flag(inversion: .prefixedNo, help: "Automatically attach a safe soft-seed local AppleTalk LAN bridge when bridged peers are configured (default: --auto-lan-bridge)")
        var autoLanBridge: Bool = true

        @Option(name: .long, help: "Local AppleTalk interface(s) for the Lobby and for automatic soft-seed LAN bridging (e.g. en0, ltoudp, tashtalk@/dev/...; repeatable). Default: all")
        var interface: [String] = []

        @Flag(name: .long, help: "Grant Local LAN Bridge permission to peers approved by --auto-approve-peer")
        var bridgeLan: Bool = false

        @Option(name: .long, help: "Optional peer code (aft1...) or invite link to send a trust request to on startup (repeatable)")
        var trust: [String] = []

        @Flag(inversion: .prefixedNo, help: "Take part in the chat Lobby that peers share: pass on what its people say, and let Macs with GlobalTalk Chat in (default: --lobby)")
        var lobby: Bool = true

        @Flag(name: .long, help: "Enter the Lobby under the name of this computer: shows what people say, and sends each line you type ('/me waves' tells what you do, '/msg Anna Hello' writes to the person at the computer Anna alone, '/send Anna ~/Read Me' offers a file to a trusted peer, '/save Anna' saves one from there in Downloads, or in the folder that follows, '/stop Anna' declines or stops it (with the name of the file, if there are several), '/trust Anna' makes that computer a trusted peer once the person there agrees, '/block Anna' and '/unblock Anna' hide and show what comes from there. Put a name with spaces in quotes)")
        var joinLobby: Bool = false

        @Flag(inversion: .prefixedNo, help: "Accept messages to you alone from people in the Lobby who are no peers of yours (default: --lobby-messages-from-anyone)")
        var lobbyMessagesFromAnyone: Bool = true

        @Flag(name: .long, help: "Emit newline-delimited JSON status events on stdout")
        var statusJson: Bool = false

        func validate() throws {
            _ = try AutoApproval(everyone: autoApprove, peers: autoApprovePeer, relays: relay, bridgeLAN: bridgeLan)
            if joinLobby, !lobby { throw ValidationError("--join-lobby needs the Lobby. Leave out --no-lobby.") }
        }

        func run() async throws {
            globalOptions.configureLogging()
            let autoApproval = try AutoApproval(everyone: autoApprove, peers: autoApprovePeer, relays: relay, bridgeLAN: bridgeLan)
            if let warning = autoApproval.warning {
                FileHandle.standardError.write(Data((warning + "\n").utf8))
            }
            guard let vis = PeerVisibility(rawValue: visibility.lowercased()) else {
                let choices = PeerVisibility.allCases.map(\.rawValue).joined(separator: ", ")
                throw ValidationError("Invalid --visibility '\(visibility)'. Use one of: \(choices).")
            }
            // Other users of this computer can read the arguments of a program.
            if let turnServer, TURNServerConfig.parseAddress(turnServer)?.password != nil {
                throw ValidationError("Put the TURN password in AFTERTALK_TURN_PASSWORD instead of --turn-server.")
            }
            var turn = TURNServerConfig()
            do {
                try turn.update(
                    server: turnServer,
                    username: turnUsername,
                    password: ProcessInfo.processInfo.environment["AFTERTALK_TURN_PASSWORD"],
                    relayOnly: relayOnly
                )
            } catch {
                throw ValidationError("--turn-server must be an address such as turn.example.com:3478.")
            }
            guard turn.isConfigured || !relayOnly else {
                throw ValidationError("--relay-only needs a --turn-server.")
            }
            let identity: NodeIdentity
            let store: TrustStore
            if let hex = seedHex {
                guard let seedData = Data(p2pHexString: hex), seedData.count == 32 else {
                    throw ValidationError("--seed-hex must be 64 hexadecimal digits.")
                }
                identity = try NodeIdentity(seed: seedData)
                store = TrustStore(storageURL: nil)
            } else {
                identity = try NodeIdentity.loadOrCreate()
                store = TrustStore()
            }
            let cfg = P2PNodeConfig(
                displayName: name,
                zoneName: zone,
                note: note,
                visibility: vis,
                relays: relay.isEmpty ? TrysteroTopics.defaultRelays : relay,
                turnServer: turn,
                powDifficulty: pow,
                autoLANBridge: P2PAutoLANBridgeConfig(
                    enabled: autoLanBridge,
                    interfaces: interface,
                    fallbackZoneName: zone
                ),
                lobbyEnabled: lobby,
                lobbyMessagesFromAnyone: lobbyMessagesFromAnyone
            )
            let manager = P2PManager(
                identity: identity,
                trustStore: store,
                config: cfg,
                enableSTUN: !noStun
            )

            let shutdown = ShutdownSignal()
            // Optionally host real AFPServerCore volumes on this node's own AppleTalk address.
            var afpServer: AFPServerCore?
            if !share.isEmpty {
                var volumes: [LocalFilesystemVolume] = []
                var volumeMeta: [UInt16: (name: String, audience: AFPP2PAudience)] = [:]
                let audience: AFPP2PAudience = (vis == .publicOpen) ? .publicReadOnly : .trustedReadWrite
                for (idx, spec) in share.enumerated() {
                    let volID = UInt16(idx + 1)
                    let parts = spec.split(separator: "=", maxSplits: 1).map(String.init)
                    let volName: String
                    let dirPath: String
                    if parts.count == 2 {
                        volName = parts[0]
                        dirPath = parts[1]
                    } else {
                        dirPath = spec
                        volName = URL(fileURLWithPath: spec).lastPathComponent
                    }
                    // A Mac opens a volume by its name (*Inside AppleTalk, 2nd Ed.*, Ch. 13, FPOpenVol), so it
                    // could never open the second of two.
                    guard !volumes.contains(where: { MacRomanFastRelString.equal($0.name, volName) }) else {
                        throw ValidationError("Two shared folders are named '\(volName)'. Give each its own name with --share Name=path.")
                    }
                    let vol = LocalFilesystemVolume(
                        name: volName,
                        volumeID: volID,
                        rootPath: try existingFolder(dirPath, option: "--share"),
                        readOnly: (vis == .publicOpen)
                    )
                    volumes.append(vol)
                    volumeMeta[volID] = (volName, audience)
                }
                let metaSnap = volumeMeta
                var afpConfig = AFPServerConfig(
                    serverName: name,
                    interface: "p2p",
                    localNode: identity.defaultVirtualNode,
                    network: identity.defaultVirtualNetwork,
                    enableAppleTalk: true,
                    enableTCP: false,
                    allowGuest: true
                )
                afpConfig.volumeStateDirectory = AFPVolumeStateStore.defaultDirectory
                afpConfig.dynamicAccessResolver = manager.makeAFPAccessResolver { vid in
                    guard let m = metaSnap[vid] else { return nil }
                    return (m.name, m.audience, m.audience == .publicReadOnly)
                }
                manager.addPeerChecks(to: &afpConfig)
                let node = try await manager.startAppleTalkNode()
                let socket = try node.openSocket(P2PManager.afpSocket)
                let server = try await AFPServerCore(
                    config: afpConfig,
                    volumes: volumes,
                    ioFactory: { socket }
                )
                await manager.attachAFPServer(server)
                let failure = FirstError()
                let run = Task {
                    do {
                        try await server.start()
                    } catch {
                        failure.record(error)
                        await server.stop()
                    }
                }
                guard await server.waitUntilListening() else {
                    await run.value
                    throw failure.error ?? CancellationError()
                }
                afpServer = server
            }
            let lobbyNetworks = try globalOptions.networks(interfaces: interface)
            await manager.start()

            @Sendable func emitJSON(_ dict: [String: Any]) {
                guard statusJson,
                      let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
                      let line = String(data: data, encoding: .utf8) else {
                    return
                }
                // Not with `fflush(nil)`, which waits for a thread that reads what someone types.
                printAtOnce(line)
            }

            if !trust.isEmpty {
                // Allow signaling relay connection(s) to complete before publishing sealed Trust Request(s)
                for _ in 0..<40 {
                    if await manager.snapshot().connectedRelayCount > 0 { break }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                for (index, ref) in trust.enumerated() {
                    do {
                        let req = try await manager.sendTrustRequest(peerReference: ref, note: note)
                        if !statusJson {
                            printAtOnce(req.isWaitingToBeSent
                                ? "[TRUST] The trust request to \(req.displayName) [\(req.fingerprint)] is sent as soon as its keys and a relay are found."
                                : "[TRUST] Sent a trust request to \(req.displayName) [\(req.fingerprint)].")
                        }
                    } catch {
                        // Never the reference itself: an invite link in it is a one-time secret.
                        var failure: [String: Any] = [
                            "event": "trust_request_failed", "index": index, "message": error.localizedDescription,
                        ]
                        failure["peer"] = (try? NodeIdentity.parsePeerReference(ref))?.peerID
                        emitJSON(failure)
                        if !statusJson {
                            printAtOnce("[TRUST ERROR] Could not send the trust request: \(error.localizedDescription)")
                        }
                    }
                }
            }

            let initialSnap = await manager.snapshot()
            let bridgeStatus = initialSnap.autoLANBridgeStatus
            if statusJson {
                var readyPayload: [String: Any] = [
                    "event": "ready",
                    "peerID": identity.peerID,
                    "peerCode": identity.peerCode,
                    "fingerprint": identity.fingerprint,
                    "virtualNetwork": Int(identity.defaultVirtualNetwork),
                    "virtualNode": Int(identity.defaultVirtualNode),
                    "displayName": name,
                    "zoneName": zone,
                    "visibility": vis.rawValue,
                    "autoLANBridge": [
                        "enabled": bridgeStatus.autoEnabled,
                        "state": bridgeStatus.state.rawValue,
                        "bridgedInterfaces": bridgeStatus.bridgedInterfaces,
                        "joinedExistingRouter": bridgeStatus.joinedExistingRouter,
                        "summary": bridgeStatus.summaryText,
                    ] as [String: Any],
                ]
                if let detail = bridgeStatus.detail {
                    readyPayload["autoLANBridgeDetail"] = detail
                }
                emitJSON(readyPayload)
            } else {
                printAtOnce("AfterTalk P2P running as \"\(name)\" [\(identity.fingerprint)], Visibility: \(vis.displayLabel)")
                printAtOnce("Peer Code: \(identity.peerCode)")
                printAtOnce("Local LAN Bridge: \(bridgeStatus.summaryText)")
                print("Press Ctrl+C to stop.")
            }

            let events = Task {
                var lastDirIDs: Set<String> = []
                var lastConnectedIDs: Set<String> = []
                var lastBridgeStatus = bridgeStatus
                for await event in manager.notifications {
                    let snap = await manager.snapshot()
                    if snap.autoLANBridgeStatus != lastBridgeStatus {
                        lastBridgeStatus = snap.autoLANBridgeStatus
                        if statusJson {
                            emitJSON([
                                "event": "auto_lan_bridge_changed",
                                "enabled": lastBridgeStatus.autoEnabled,
                                "state": lastBridgeStatus.state.rawValue,
                                "bridgedInterfaces": lastBridgeStatus.bridgedInterfaces,
                                "joinedExistingRouter": lastBridgeStatus.joinedExistingRouter,
                                "summary": lastBridgeStatus.summaryText,
                            ])
                        } else {
                            printAtOnce("[LAN BRIDGE] \(lastBridgeStatus.summaryText)")
                        }
                    }
                    if statusJson {
                        let curDirIDs = Set(snap.directoryPeers.map(\.peerID))
                        for card in snap.directoryPeers where !lastDirIDs.contains(card.peerID) {
                            emitJSON([
                                "event": "directory_peer",
                                "peerID": card.peerID,
                                "displayName": card.displayName,
                                "zoneName": card.zoneName,
                                "accessMode": card.accessMode,
                                "fingerprint": card.fingerprint,
                                "protocolVersion": card.protocolVersion,
                            ])
                        }
                        lastDirIDs = curDirIDs

                        for (pid, st) in snap.connectionStates where st.isConnected && !lastConnectedIDs.contains(pid) {
                            lastConnectedIDs.insert(pid)
                            emitJSON([
                                "event": "peer_state_connected",
                                "peerID": pid,
                                "state": st.displayLabel,
                            ])
                        }
                    }

                    switch event {
                    case .incomingTrustRequest(let req):
                        emitJSON([
                            "event": "trust_request",
                            "peerID": req.peerID,
                            "displayName": req.displayName,
                            "note": req.note,
                        ])
                        if !statusJson {
                            printAtOnce("[REQUEST] \(req.displayName) [\(req.fingerprint)] wants to be a trusted peer: \"\(req.note)\"")
                            printAtOnce("          Run: aft p2p approve \(req.fingerprint)")
                        }
                        if autoApproval.approves(peerID: req.peerID) {
                            let perms = PeerPermissions(
                                allowAppleShare: true,
                                allowPrinting: false,
                                allowRouterBridge: bridgeLan
                            )
                            _ = try? await manager.approveRequest(peerID: req.peerID, permissions: perms)
                        } else if autoApproval.isEnabled, !statusJson {
                            printAtOnce("          Not on the --auto-approve-peer list, so it waits for you.")
                        }
                    case .trustAutoApproved(let peer):
                        emitJSON(["event": "trust_approved", "peerID": peer.peerID, "displayName": peer.displayName])
                        if !statusJson {
                            printAtOnce("[APPROVED] \(peer.displayName) [\(peer.fingerprint)] is now a trusted peer, by invite link.")
                        }
                    case .trustAccepted(let peer):
                        emitJSON(["event": "trust_accepted", "peerID": peer.peerID, "displayName": peer.displayName])
                        if !statusJson {
                            printAtOnce("[ACCEPTED] \(peer.displayName) [\(peer.fingerprint)] trusts this computer now.")
                        }
                    case .peerConnected(let pid, let displayName, let relayed):
                        emitJSON(["event": "peer_connected", "peerID": pid, "displayName": displayName, "relayed": relayed])
                        if !statusJson {
                            printAtOnce("[CONNECTED] \(displayName) (\(relayed ? "Relayed" : "Direct"))")
                        }
                    case .peerDisconnected(let pid, let displayName):
                        lastConnectedIDs.remove(pid)
                        emitJSON(["event": "peer_disconnected", "peerID": pid, "displayName": displayName])
                        if !statusJson {
                            printAtOnce("[DISCONNECTED] \(displayName)")
                        }
                    case .peerRevoked(let pid, let displayName):
                        lastConnectedIDs.remove(pid)
                        emitJSON(["event": "peer_revoked", "peerID": pid, "displayName": displayName])
                        if !statusJson {
                            printAtOnce("[REVOKED] \(displayName)")
                        }
                    case .peerIncompatible(let pid, let displayName, let problem):
                        emitJSON([
                            "event": "peer_incompatible",
                            "peerID": pid,
                            "displayName": displayName,
                            "message": problem.message,
                        ])
                        if !statusJson {
                            printAtOnce("[INCOMPATIBLE] \(displayName): \(problem.message)")
                        }
                    case .snapshotChanged:
                        break
                    }
                }
            }
            let chat = try await enterLobby(of: manager, on: lobbyNetworks, emitJSON: emitJSON)
            await CLIServerTelemetry.withHeartbeat {
                await shutdown.wait()
            }

            for task in chat { task.cancel() }
            // The file server goes first, while its clients can still hear it say goodbye.
            events.cancel()
            await afpServer?.stop()
            await manager.stop()
        }

        /// Shows the conversation in the Lobby and sends what the person types, if they want to be there.
        private func enterLobby(
            of manager: P2PManager, on networks: AppleTalkNetworks, emitJSON: @escaping @Sendable ([String: Any]) -> Void
        ) async throws -> [Task<Void, Never>] {
            guard lobby else { return [] }
            let room = await manager.openLobbyRoom(on: networks)
            guard joinLobby else { return [] }
            let lobby = manager.lobby
            let statusJson = statusJson
            @Sendable func show(_ line: LobbyLine) {
                if statusJson {
                    emitJSON([
                        "event": "lobby_line", "name": line.person.name, "node": line.node, "text": line.text,
                        "kind": line.kind.rawValue, "about": line.about?.text ?? "", "isOwn": line.isOwn,
                    ])
                } else {
                    let time = line.date.formatted(date: .omitted, time: .shortened)
                    let name = line.person.isUser(of: line.node) ? line.node : "\(line.person.name)/\(line.node)"
                    printAtOnce("[\(time)] " + line.kind.summary(of: line.text, by: name, about: line.about))
                }
            }
            @Sendable func showMessage(_ message: LobbyMessageToOne) async {
                guard message.guest == nil else { return }
                let isPeer = await manager.isLobbyPeer(message.correspondent.node)
                if statusJson {
                    emitJSON([
                        "event": "lobby_message", "name": message.name, "node": message.node, "text": message.text,
                        "kind": message.kind.rawValue, "about": message.about?.text ?? "", "isOwn": message.isOwn,
                        "isPeer": isPeer, "file": message.transfer.map { ["state": $0.step.rawValue, "path": $0.path ?? ""] } ?? [:],
                    ])
                } else {
                    let time = message.date.formatted(date: .omitted, time: .shortened)
                    let person = LobbyPerson(name: message.name).isUser(of: message.node) ? message.node : "\(message.name)/\(message.node)"
                    let writer = message.isOwn ? "You" : person
                    printAtOnce(
                        "[\(time)] (\(message.isOwn ? "only to \(person)\(isPeer ? "" : ", not a peer")" : "only to you")) "
                            + (message.file.map { "\(writer): \(Self.fileLine($0, message))" }
                                ?? message.kind.summary(of: message.text, by: writer, about: message.about))
                    )
                }
            }
            try await room.enter()
            if !statusJson {
                printAtOnce("You are in the Lobby as \(ChatServerConfiguration.nickname(forComputer: await lobby.nodeName)). People beyond your own peers can see you and read what you write.")
            }
            let updates = await lobby.updates()
            for line in await lobby.lines.suffix(20) { show(line) }
            let mail = await manager.lobbyMail.updates()
            for message in await manager.lobbyMail.messages.suffix(20) { await showMessage(message) }
            return [
                Task {
                    var steps: [LobbyStamp: LobbyTransfer.Step] = [:]
                    for await update in mail {
                        switch update {
                        case .message(let message): await showMessage(message)
                        case .file(let id):
                            // It also comes for each piece.
                            guard let message = await manager.lobbyMail.message(id), let step = message.transfer?.step,
                                  steps.updateValue(step, forKey: id) != step else { continue }
                            await showMessage(message)
                        case .typing, .blocked: break
                        }
                    }
                },
                Task {
                    for await update in updates {
                        switch update {
                        case .line(let line): show(line)
                        case .sealed: break
                        case .people:
                            let nodes = await lobby.nodes
                            emitJSON([
                                "event": "lobby_people",
                                "nodes": nodes.map { ["name": $0.name, "people": $0.people.map(\.name)] as [String: Any] },
                            ])
                        }
                    }
                },
                Task {
                    while let line = await TerminalHelpers.readLineAsync() {
                        do {
                            try await Self.lobbyCommand(line, manager, room) { event, text in
                                if statusJson { emitJSON(event) } else { printAtOnce(text) }
                            }
                        } catch { complain(error) }
                    }
                },
            ]
        }

        private static func url(_ path: String) -> URL { URL(fileURLWithPath: NSString(string: path).expandingTildeInPath) }

        /// A file in the messages, and what can be done with it.
        private static func fileLine(_ file: LobbyFile, _ message: LobbyMessageToOne) -> String {
            let computer = message.node.contains(" ") ? "\"\(message.node)\"" : message.node
            let state = switch message.transfer?.step {
            case .offered where !message.isOwn: "type \"/save \(computer)\" to get it, or \"/stop \(computer) \(message.text)\" to decline"
            case .offered, nil: "offered"
            case .accepted: "on its way"
            case .arrived: message.isOwn ? "delivered" : "saved as \(message.transfer?.path ?? "")"
            case .ended:
                switch message.transfer?.reason {
                case .declined: "declined"
                case .gone: "the file is not there any more, or has changed"
                case .notSaved: "could not be saved"
                case .withdrawn: message.isOwn ? "taken back" : "taken back by the sender"
                case .stopped, nil: "stopped"
                }
            }
            return "File \"\(message.text)\", \(SizeFormatter.formatLong(file.total)), \(state)"
        }

        /// Sends what was typed in the Lobby, or carries out a command that begins with a slash.
        private static func lobbyCommand(
            _ line: String, _ manager: P2PManager, _ room: LobbyRoom,
            report: @Sendable (_ event: [String: Any], _ text: String) -> Void
        ) async throws {
            let words = LobbyCommand(line)
            switch words.name {
            case "trust":
                let name = try await manager.requestLink(toLobbyNodeNamed: words.computer)
                report(
                    ["event": "lobby_trust_requested", "node": name],
                    "\(name) becomes a trusted peer once the person there agrees."
                )
            case "msg":
                try await manager.sendLobbyMessage(words.text, toNodeNamed: words.computer)
            case "send":
                guard !words.text.isEmpty else { throw ValidationError("Use /send with a computer and a file, such as /send Studio ~/Read Me") }
                try await manager.sendLobbyFile(Self.url(words.text), toNodeNamed: words.computer)
            case "save":
                _ = try await manager.saveLobbyFile(
                    fromNodeNamed: words.computer, in: words.text.isEmpty ? PeerFiles.downloads : Self.url(words.text)
                )
            case "stop":
                _ = try await manager.stopLobbyFile(named: words.text.isEmpty ? nil : words.text, ofNodeNamed: words.computer)
            case "block", "unblock":
                let isBlocked = words.name == "block"
                let name = try await manager.setLobbyBlocked(isBlocked, nodeNamed: words.computer)
                report(
                    ["event": "lobby_blocked", "node": name, "isBlocked": isBlocked],
                    isBlocked ? "You no longer see what comes from \(name)." : "You see what comes from \(name) again."
                )
            case "picture":
                try await room.post(ChatPicture(path: NSString(string: words.computer).expandingTildeInPath))
            case "", "me":
                try await room.post(line.trimmingCharacters(in: .whitespaces))
            default:
                // A mistyped "/msg" must not go to everybody.
                throw ValidationError("There is no command \"/\(words.name)\" in the Lobby. Use /me, /picture, /msg, /send, /save, /stop, /trust, /block or /unblock.")
            }
        }
    }
}

/// A command typed in the Lobby: `/name computer text`. A computer with spaces in its name is in quotes.
struct LobbyCommand {
    /// Empty for a line that is no command, such as a path ("/etc/hosts is a file").
    var name = ""
    var computer = ""
    var text = ""

    init(_ line: String) {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("/") else { return }
        let parts = line.dropFirst().split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isWhitespace)
        let word = parts.first ?? ""
        guard !word.isEmpty, word.allSatisfy(\.isLetter) else { return }
        name = word.lowercased()
        guard parts.count == 2 else { return }
        let rest = parts[1].drop(while: \.isWhitespace)
        if rest.first == "\"", let end = rest.dropFirst().firstIndex(of: "\"") {
            computer = String(rest[rest.index(after: rest.startIndex)..<end])
            text = String(rest[rest.index(after: end)...].drop(while: \.isWhitespace))
        } else if ["msg", "send", "save", "stop"].contains(name) {
            let words = rest.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            computer = words.first.map(String.init) ?? ""
            text = words.count == 2 ? String(words[1].drop(while: \.isWhitespace)) : ""
        } else {
            // The whole line is the name.
            computer = String(rest)
        }
    }
}

/// Passphrase of an identity backup: standard input, `AFTERTALK_P2P_PASSPHRASE` or a prompt. It is
/// not a command-line option, which other local users can read.
private func resolveIdentityPassphrase(fromStdin: Bool, confirm: Bool) async throws -> String {
    let passphrase: String?
    if fromStdin {
        passphrase = await TerminalHelpers.readPasswordFromStdinAsync()
    } else if let value = ProcessInfo.processInfo.environment["AFTERTALK_P2P_PASSPHRASE"] {
        passphrase = value
    } else {
        FileHandle.standardOutput.write(Data("Passphrase: ".utf8))
        passphrase = await TerminalHelpers.readPasswordAsync()
        if confirm, passphrase != nil {
            FileHandle.standardOutput.write(Data("Verify passphrase: ".utf8))
            guard await TerminalHelpers.readPasswordAsync() == passphrase else {
                throw ValidationError("The passphrases do not match.")
            }
        }
    }
    guard let passphrase, !passphrase.isEmpty else {
        throw ValidationError("Provide a non-empty passphrase with --passphrase-stdin, AFTERTALK_P2P_PASSPHRASE or the prompt.")
    }
    return passphrase
}
