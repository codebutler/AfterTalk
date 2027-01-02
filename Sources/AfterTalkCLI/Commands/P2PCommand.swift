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
