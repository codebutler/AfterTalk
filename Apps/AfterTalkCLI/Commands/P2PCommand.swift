// P2PCommand.swift
// AfterTalkCLI
//
// `aft p2p` command suite for Serverless P2P Trusted Peers over Trystero/Nostr + encrypted UDP.

import ArgumentParser
import Foundation
import Logging
import AFPServer
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter

struct P2PCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "p2p",
        abstract: "Serverless peer-to-peer AppleTalk networking with Trusted Peers",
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
            abstract: "Print your persistent Peer Code, URI, and short fingerprint"
        )

        @OptionGroup var globalOptions: GlobalOptions

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            print("Fingerprint:     \(identity.fingerprint)")
            print("Peer Code:       \(identity.peerCode)")
            print("Peer URI:        \(identity.peerURI)")
            print("Peer ID (hex):   \(identity.peerID)")
            print("Virtual Network: \(identity.defaultVirtualNetwork)")
        }
    }

    // MARK: - aft p2p invite

    struct Invite: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create a single-use auto-approve invite link"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Flag(inversion: .prefixedNo, help: "Allow AppleShare access (default: --apple-share)")
        var appleShare: Bool = true

        @Flag(name: .long, help: "Allow Virtual LaserWriter printing")
        var printing: Bool = false

        @Flag(name: .long, help: "Bridge local AppleTalk Macs to this peer")
        var bridge: Bool = false

        @Option(name: .long, help: "Friendly display name hint embedded in link")
        var name: String?

        @Option(name: .long, help: "Expiration in hours (default 168 = 7 days)")
        var expiresHours: Double = 168

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            let perms = PeerPermissions(
                allowAppleShare: appleShare,
                allowPrinting: printing,
                allowRouterBridge: bridge,
                allowPeerToPeerTransit: false
            )
            let token = store.createOneTimeInvite(permissions: perms, expiresIn: expiresHours * 3600)
            let uri = identity.inviteURI(token: token.token, displayName: name ?? P2PNodeConfig.defaultLocalHostName)
            print("One-Time Invite URI (single-use, expires in \(Int(expiresHours))h):")
            print(uri)
        }
    }

    // MARK: - aft p2p trust

    struct Trust: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Send a signed Trust Request to a Peer Code or Invite URI"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer Code (aft1...) or Invite URI (aftertalk://peer/...)")
        var reference: String

        @Option(name: .long, help: "Optional greeting note")
        var note: String = ""

        @Option(name: .long, help: "Your display name")
        var name: String = P2PNodeConfig.defaultLocalHostName

        @Option(name: .long, help: "Your AppleTalk zone name")
        var zone: String = "AfterTalk"

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            let cfg = P2PNodeConfig(displayName: name, zoneName: zone, visibility: .unlisted)
            let manager = P2PManager(identity: identity, trustStore: store, config: cfg)
            await manager.start()
            try? await Task.sleep(for: .seconds(1))
            let req = try await manager.sendTrustRequest(peerReference: reference, note: note)
            print("Sent Trust Request to \(req.displayName) (\(req.fingerprint)).")
            print("They will receive it even if currently offline.")
            try? await Task.sleep(for: .seconds(1))
            await manager.stop()
        }
    }

    // MARK: - aft p2p approve

    struct Approve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Approve a pending incoming Trust Request by Peer ID or fingerprint prefix"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer ID prefix or fingerprint (e.g. A7F2-91C4)")
        var peerQuery: String

        @Flag(name: .long, help: "Allow printing")
        var printing: Bool = false

        @Flag(name: .long, help: "Bridge local AppleTalk Macs")
        var bridge: Bool = false

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            let query = peerQuery.lowercased()
            guard let match = store.incomingRequests.first(where: {
                $0.peerID.hasPrefix(query) || $0.fingerprint.lowercased() == query
            }) else {
                throw ValidationError("No pending incoming request matching '\(peerQuery)'.")
            }
            let manager = P2PManager(identity: identity, trustStore: store)
            await manager.start()
            try? await Task.sleep(for: .seconds(1))
            let perms = PeerPermissions(allowAppleShare: true, allowPrinting: printing, allowRouterBridge: bridge)
            if let peer = try await manager.approveRequest(peerID: match.peerID, permissions: perms) {
                print("Approved \(peer.displayName) (\(peer.fingerprint)).")
            }
            try? await Task.sleep(for: .seconds(1))
            await manager.stop()
        }
    }

    // MARK: - aft p2p revoke

    struct Revoke: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Revoke a Trusted Peer and immediately notify them"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer ID prefix, fingerprint, or display name")
        var peerQuery: String

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            let query = peerQuery.lowercased()
            guard let match = store.trustedPeers.first(where: {
                $0.peerID.hasPrefix(query)
                    || $0.fingerprint.lowercased() == query
                    || $0.displayName.lowercased() == query
            }) else {
                throw ValidationError("No trusted peer matching '\(peerQuery)'.")
            }
            let manager = P2PManager(identity: identity, trustStore: store)
            await manager.start()
            await manager.revokePeer(peerID: match.peerID)
            print("Revoked trust for \(match.displayName) (\(match.fingerprint)).")
            try? await Task.sleep(for: .milliseconds(500))
            await manager.stop()
        }
    }

    // MARK: - aft p2p block

    struct Block: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Permanently block a peer by Peer ID or fingerprint"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer ID (hex) or prefix matching a known peer")
        var peerQuery: String

        func run() async throws {
            globalOptions.configureLogging()
            let store = TrustStore()
            let query = peerQuery.lowercased()
            let targetID = store.trustedPeers.first(where: { $0.peerID.hasPrefix(query) || $0.fingerprint.lowercased() == query })?.peerID
                ?? store.incomingRequests.first(where: { $0.peerID.hasPrefix(query) || $0.fingerprint.lowercased() == query })?.peerID
                ?? query
            store.blockPeer(peerID: targetID)
            print("Blocked peer \(NodeIdentity.fingerprint(forPeerID: targetID)) (\(targetID.prefix(16))...).")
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
            let query = peerQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let match = store.blockedPeers.first(where: {
                $0.peerID.hasPrefix(query)
                    || $0.fingerprint.lowercased() == query
                    || (!$0.displayName.isEmpty && $0.displayName.lowercased() == query)
            }) else {
                throw ValidationError("No blocked peer matching '\(peerQuery)'.")
            }
            store.unblockPeer(peerID: match.peerID)
            let label = match.displayName.isEmpty ? match.fingerprint : "\(match.displayName) (\(match.fingerprint))"
            print("Unblocked peer \(label).")
        }
    }

    // MARK: - aft p2p ignore / cancel / permissions / share-acl

    struct Ignore: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "ignore",
            abstract: "Ignore/dismiss a pending incoming trust request"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Peer ID prefix, fingerprint, or display name")
        var peerQuery: String

        func run() async throws {
            globalOptions.configureLogging()
            let store = TrustStore()
            let query = peerQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let req = store.incomingRequests.first(where: {
                $0.peerID.hasPrefix(query) || $0.fingerprint.lowercased() == query || $0.displayName.lowercased() == query
            }) else {
                throw ValidationError("No incoming trust request matching '\(peerQuery)'.")
            }
            store.ignoreIncoming(peerID: req.peerID)
            print("Ignored incoming request from \(req.displayName) (\(req.fingerprint)).")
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
            let query = peerQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let req = store.outgoingRequests.first(where: {
                $0.peerID.hasPrefix(query) || $0.fingerprint.lowercased() == query || $0.displayName.lowercased() == query
            }) else {
                throw ValidationError("No outgoing trust request matching '\(peerQuery)'.")
            }
            store.cancelOutgoingRequest(peerID: req.peerID)
            print("Cancelled outgoing request to \(req.displayName) (\(req.fingerprint)).")
        }
    }

    struct Permissions: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "permissions",
            abstract: "Update per-peer permissions (AppleShare, Printing, Bridge, Hub transit) for a Trusted Peer"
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

        @Flag(inversion: .prefixedNo, help: "Allow or disallow peer-to-peer transit (Hub mode)")
        var hub: Bool?

        func run() async throws {
            globalOptions.configureLogging()
            let store = TrustStore()
            let query = peerQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let peer = store.trustedPeers.first(where: {
                $0.peerID.hasPrefix(query) || $0.fingerprint.lowercased() == query || $0.displayName.lowercased() == query
            }) else {
                throw ValidationError("No trusted peer matching '\(peerQuery)'.")
            }
            store.updatePermissions(peerID: peer.peerID) { perms in
                if let v = appleShare { perms.allowAppleShare = v }
                if let v = printing { perms.allowPrinting = v }
                if let v = bridge { perms.allowRouterBridge = v }
                if let v = hub { perms.allowPeerToPeerTransit = v }
            }
            if let updated = store.trustedPeer(for: peer.peerID) {
                print("Updated permissions for \(updated.displayName) (\(updated.fingerprint)): AppleShare=\(updated.permissions.allowAppleShare) Printing=\(updated.permissions.allowPrinting) Bridge=\(updated.permissions.allowRouterBridge) Hub=\(updated.permissions.allowPeerToPeerTransit)")
            }
        }
    }

    struct ShareACL: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "share-acl",
            abstract: "Set a per-folder AppleShare access override (default, hidden, read_only, read_write) for a Trusted Peer"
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
            let query = peerQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let peer = store.trustedPeers.first(where: {
                $0.peerID.hasPrefix(query) || $0.fingerprint.lowercased() == query || $0.displayName.lowercased() == query
            }) else {
                throw ValidationError("No trusted peer matching '\(peerQuery)'.")
            }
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
            print("Set share ACL for \(peer.displayName) (\(peer.fingerprint)) on '\(shareName)' -> \(level?.rawValue ?? "default").")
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
            await manager.start()
            try? await Task.sleep(for: .milliseconds(Int(wait * 1000)))
            let snap = await manager.snapshot()
            await manager.stop()

            print("Directory (\(snap.directoryPeers.count)) · Connected relays: \(snap.connectedRelayCount)")
            if snap.directoryPeers.isEmpty {
                print("  (No public or discoverable peers seen during window.)")
            } else {
                for card in snap.directoryPeers {
                    let mode = card.isPublicOpen ? "Public" : "Approval"
                    let zone = card.zoneName.isEmpty ? "—" : card.zoneName
                    print("  • \(card.displayName) [\(card.fingerprint)]  Zone: \(zone)  Mode: \(mode)")
                    if !card.note.isEmpty {
                        print("    \"\(card.note)\"")
                    }
                }
            }
        }
    }

    // MARK: - aft p2p status

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show local P2P identity, Trusted Peers, Pending Requests, and Blocked Peers"
        )

        @OptionGroup var globalOptions: GlobalOptions

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            print("AfterTalk P2P Identity: \(identity.fingerprint) (Virtual Net \(identity.defaultVirtualNetwork))")
            print("Peer Code: \(identity.peerCode)")
            print("")
            print("Trusted Peers (\(store.trustedPeers.count)):")
            for p in store.trustedPeers {
                var flags: [String] = []
                if p.permissions.allowAppleShare { flags.append("AppleShare") }
                if p.permissions.allowPrinting { flags.append("Printing") }
                if p.permissions.allowRouterBridge { flags.append("Bridge") }
                if p.permissions.allowPeerToPeerTransit { flags.append("Hub") }
                print("  • \(p.displayName) [\(p.fingerprint)]  Zone: \(p.zoneName.isEmpty ? "—" : p.zoneName)  [\(flags.joined(separator: ", "))]")
            }
            print("")
            print("Incoming Requests (\(store.incomingRequests.count)):")
            for r in store.incomingRequests {
                print("  • \(r.displayName) [\(r.fingerprint)]  \"\(r.note)\"")
            }
            print("Outgoing Requests (\(store.outgoingRequests.count)):")
            for r in store.outgoingRequests {
                print("  • \(r.displayName) [\(r.fingerprint)]")
            }
            print("Blocked Peers (\(store.blockedPeers.count)):")
            for b in store.blockedPeers {
                print("  • \(b.displayName.isEmpty ? b.fingerprint : b.displayName) [\(b.fingerprint)]")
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

        @Option(name: .long, help: "Encryption passphrase")
        var passphrase: String

        func run() async throws {
            globalOptions.configureLogging()
            let identity = try NodeIdentity.loadOrCreate()
            let data = try identity.exportEncryptedBackup(passphrase: passphrase)
            try data.write(to: URL(fileURLWithPath: out), options: .atomic)
            print("Exported encrypted identity (\(identity.fingerprint)) to \(out).")
        }
    }

    struct Import: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Restore your P2P identity from an encrypted backup file"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Argument(help: "Backup file path")
        var file: String

        @Option(name: .long, help: "Decryption passphrase")
        var passphrase: String

        func run() async throws {
            globalOptions.configureLogging()
            let data = try Data(contentsOf: URL(fileURLWithPath: file))
            let identity = try NodeIdentity.importEncryptedBackup(data, passphrase: passphrase)
            try identity.save()
            print("Restored identity \(identity.fingerprint) (\(identity.peerCode)).")
        }
    }

    // MARK: - aft p2p run

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run the P2P Trusted Peers daemon (optionally attached to a local AppleTalk router)"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Option(name: .long, help: "Visibility: unlisted, discoverable, or public")
        var visibility: String = "unlisted"

        @Option(name: .long, help: "Display name")
        var name: String = P2PNodeConfig.defaultLocalHostName

        @Option(name: .long, help: "AppleTalk zone name")
        var zone: String = "AfterTalk"

        @Option(name: .long, help: "Optional greeting/note for Directory card")
        var note: String = ""

        @Option(name: .long, help: "Optional custom Nostr relay URLs (repeatable)")
        var relay: [String] = []

        func run() async throws {
            globalOptions.configureLogging()
            let vis = PeerVisibility(rawValue: visibility.lowercased()) ?? .unlisted
            let identity = try NodeIdentity.loadOrCreate()
            let store = TrustStore()
            let cfg = P2PNodeConfig(
                displayName: name,
                zoneName: zone,
                note: note,
                visibility: vis,
                relays: relay.isEmpty ? TrysteroTopics.defaultRelays : relay
            )
            let manager = P2PManager(identity: identity, trustStore: store, config: cfg)
            await manager.start()
            print("AfterTalk P2P running as \"\(name)\" [\(identity.fingerprint)] · Visibility: \(vis.displayLabel)")
            print("Peer Code: \(identity.peerCode)")
            print("Press Ctrl+C to stop.")

            for await event in manager.notifications {
                switch event {
                case .incomingTrustRequest(let req):
                    print("[REQUEST] \(req.displayName) [\(req.fingerprint)] wants to connect: \"\(req.note)\"")
                    print("          Run: aft p2p approve \(req.fingerprint)")
                case .trustAutoApproved(let peer):
                    print("[APPROVED] \(peer.displayName) [\(peer.fingerprint)] auto-approved via one-time invite.")
                case .trustAccepted(let peer):
                    print("[ACCEPTED] \(peer.displayName) [\(peer.fingerprint)] approved your request!")
                case .peerConnected(_, let displayName, let relayed):
                    print("[CONNECTED] \(displayName) (\(relayed ? "Relayed" : "Direct"))")
                case .peerDisconnected(_, let displayName):
                    print("[DISCONNECTED] \(displayName)")
                case .peerRevoked(_, let displayName):
                    print("[REVOKED] \(displayName)")
                case .snapshotChanged:
                    break
                }
            }
        }
    }
}
