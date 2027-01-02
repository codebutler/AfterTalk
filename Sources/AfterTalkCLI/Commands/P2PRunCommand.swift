// P2PRunCommand.swift
// AfterTalkCLI
//
// `aft p2p run`: the connection to trusted peers while the command runs.

import AFPServer
import AppleTalkCore
import AppleTalkP2P
import ArgumentParser
import Foundation
import Utilities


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

extension P2PCommand {
    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run Peer Sharing (optionally attached to a local AppleTalk router)"
        )

        @OptionGroup var globalOptions: GlobalOptions

        @Option(name: .long, help: "Visibility: unlisted, discoverable, or public")
        var visibility: String = "unlisted"

        @Option(name: .long, help: "Name of this computer. Peers see it, and strangers too in the Lobby and the directory (default: the name of the system)")
        var name: String = ComputerName.system

        @Option(name: .long, help: "AppleTalk zone of this computer and of the network it bridges, if that has no router (default: --name)")
        var zone: String = ""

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
            let config = try nodeConfig()
            let (identity, trustStore) = try identityAndTrustStore()
            let manager = P2PManager(identity: identity, trustStore: trustStore, config: config, enableSTUN: !noStun)

            let shutdown = ShutdownSignal()
            let fileServer = share.isEmpty ? nil : try await startFileServer(
                for: manager, identity: identity, isPublic: config.visibility == .publicOpen
            )
            let lobbyNetworks = try globalOptions.networks(interfaces: interface)
            await manager.start()

            let output = P2PRunOutput(isJSON: statusJson)
            await sendTrustRequests(from: manager, output)
            let bridgeStatus = await manager.snapshot().autoLANBridgeStatus
            reportReady(identity: identity, visibility: config.visibility, bridgeStatus: bridgeStatus, output)
            let events = Task {
                var reporter = PeerEventReporter(
                    manager: manager, output: output, autoApproval: autoApproval,
                    bridgesApprovedPeers: bridgeLan, bridgeStatus: bridgeStatus
                )
                for await event in manager.notifications {
                    await reporter.report(event)
                }
            }
            var lobbyTasks: [Task<Void, Never>] = []
            if lobby {
                let room = await manager.openLobbyRoom(on: lobbyNetworks)
                if joinLobby { lobbyTasks = try await LobbyTerminal(manager: manager, room: room, output: output).enter() }
            }
            await CLIServerTelemetry.withHeartbeat {
                await shutdown.wait()
            }

            for task in lobbyTasks { task.cancel() }
            // The file server goes first, while its clients can still hear it say goodbye.
            events.cancel()
            await fileServer?.stop()
            await manager.stop()
        }

        /// The settings of this node, from the options.
        private func nodeConfig() throws -> P2PNodeConfig {
            guard let visibility = PeerVisibility(rawValue: visibility.lowercased()) else {
                let choices = PeerVisibility.allCases.map(\.rawValue).joined(separator: ", ")
                throw ValidationError("Invalid --visibility '\(visibility)'. Use one of: \(choices).")
            }
            return P2PNodeConfig(
                displayName: name,
                zoneName: zone,
                note: note,
                visibility: visibility,
                relays: relay.isEmpty ? TrysteroTopics.defaultRelays : relay,
                turnServer: try turnServerConfig(),
                powDifficulty: pow,
                autoLANBridge: P2PAutoLANBridgeConfig(
                    enabled: autoLanBridge,
                    interfaces: interface
                ),
                lobbyEnabled: lobby,
                lobbyMessagesFromAnyone: lobbyMessagesFromAnyone
            )
        }

        private func turnServerConfig() throws -> TURNServerConfig {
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
            return turn
        }

        /// This computer's own, or with `--seed-hex` ones that are only in memory.
        private func identityAndTrustStore() throws -> (NodeIdentity, TrustStore) {
            guard let seedHex else { return (try NodeIdentity.loadOrCreate(), TrustStore()) }
            guard let seed = Data(p2pHexString: seedHex), seed.count == 32 else {
                throw ValidationError("--seed-hex must be 64 hexadecimal digits.")
            }
            return (try NodeIdentity(seed: seed), TrustStore(storageURL: nil))
        }

        // MARK: Shared folders

        /// Shares the folders of `--share` with peers, at this node's own AppleTalk address.
        private func startFileServer(
            for manager: P2PManager, identity: NodeIdentity, isPublic: Bool
        ) async throws -> AFPServerCore {
            let volumes = try sharedVolumes(readOnly: isPublic)
            var config = AFPServerConfig(
                serverName: name,
                interface: "p2p",
                localNode: identity.defaultVirtualNode,
                network: identity.defaultVirtualNetwork,
                enableAppleTalk: true,
                enableTCP: false,
                allowGuest: true
            )
            config.volumeStateDirectory = AFPVolumeStateStore.defaultDirectory
            let names = Dictionary(uniqueKeysWithValues: volumes.map { ($0.volumeID, $0.name) })
            config.dynamicAccessResolver = manager.makeAFPAccessResolver { volumeID in
                names[volumeID].map { ($0, isPublic ? .publicReadOnly : .trustedReadWrite, isPublic) }
            }
            manager.addPeerChecks(to: &config)
            let node = try await manager.startAppleTalkNode()
            let socket = try node.openSocket(P2PManager.afpSocket)
            let server = try await AFPServerCore(config: config, volumes: volumes, ioFactory: { socket })
            await manager.attachAFPServer(server)
            let run = Task { () -> (any Error)? in
                do {
                    try await server.start()
                    return nil
                } catch {
                    await server.stop()
                    return error
                }
            }
            guard await server.waitUntilListening() else { throw await run.value ?? CancellationError() }
            return server
        }

        /// The folders of `--share`, each as `path` or `Name=path`.
        private func sharedVolumes(readOnly: Bool) throws -> [LocalFilesystemVolume] {
            var volumes: [LocalFilesystemVolume] = []
            for (index, spec) in share.enumerated() {
                let parts = spec.split(separator: "=", maxSplits: 1).map(String.init)
                let (volumeName, path) = parts.count == 2
                    ? (parts[0], parts[1])
                    : (URL(fileURLWithPath: spec).lastPathComponent, spec)
                // A Mac opens a volume by its name (*Inside AppleTalk, 2nd Ed.*, Ch. 13, FPOpenVol), so it
                // could never open the second of two.
                guard !volumes.contains(where: { MacRomanFastRelString.equal($0.name, volumeName) }) else {
                    throw ValidationError("Two shared folders are named '\(volumeName)'. Give each its own name with --share Name=path.")
                }
                volumes.append(LocalFilesystemVolume(
                    name: volumeName,
                    volumeID: UInt16(index + 1),
                    rootPath: try existingFolder(path, option: "--share"),
                    readOnly: readOnly
                ))
            }
            return volumes
        }

        // MARK: Start

        /// Sends the trust requests of `--trust`.
        private func sendTrustRequests(from manager: P2PManager, _ output: P2PRunOutput) async {
            guard !trust.isEmpty else { return }
            // Allow signaling relay connection(s) to complete before publishing sealed Trust Request(s)
            for _ in 0..<40 {
                if await manager.snapshot().connectedRelayCount > 0 { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            for (index, reference) in trust.enumerated() {
                do {
                    let request = try await manager.sendTrustRequest(peerReference: reference, note: note)
                    output.line(request.isWaitingToBeSent
                        ? "[TRUST] The trust request to \(request.displayName) [\(request.fingerprint)] is sent as soon as its keys and a relay are found."
                        : "[TRUST] Sent a trust request to \(request.displayName) [\(request.fingerprint)].")
                } catch {
                    // Never the reference itself: an invite link in it is a one-time secret.
                    var failure: [String: Any] = ["index": index, "message": error.localizedDescription]
                    failure["peer"] = (try? NodeIdentity.parsePeerReference(reference))?.peerID
                    output.event("trust_request_failed", failure)
                    output.line("[TRUST ERROR] Could not send the trust request: \(error.localizedDescription)")
                }
            }
        }

        private func reportReady(
            identity: NodeIdentity, visibility: PeerVisibility, bridgeStatus: P2PAutoLANBridgeStatus, _ output: P2PRunOutput
        ) {
            var ready: [String: Any] = [
                "peerID": identity.peerID,
                "peerCode": identity.peerCode,
                "fingerprint": identity.fingerprint,
                "virtualNetwork": Int(identity.defaultVirtualNetwork),
                "virtualNode": Int(identity.defaultVirtualNode),
                "displayName": name,
                "zoneName": P2PNodeConfig(displayName: name, zoneName: zone).zoneName,
                "visibility": visibility.rawValue,
                "autoLANBridge": P2PRunOutput.fields(of: bridgeStatus),
            ]
            ready["autoLANBridgeDetail"] = bridgeStatus.detail
            output.event("ready", ready)
            output.line("AfterTalk P2P running as \"\(name)\" [\(identity.fingerprint)], Visibility: \(visibility.displayLabel)")
            output.line("Peer Code: \(identity.peerCode)")
            output.line("Local LAN Bridge: \(bridgeStatus.summaryText)")
            output.line("Press Ctrl+C to stop.")
        }
    }
}
