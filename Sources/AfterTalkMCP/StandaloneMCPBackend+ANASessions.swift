// StandaloneMCPBackend+ANASessions.swift
// AfterTalkMCP
//
// Opens, keeps and closes the Network Assistant sessions that the `ana_*` tools use.

#if !os(WASI)
import AfterTalkClient
import AfterTalkDaemon
import AppleNetworkAssistant
import AppleTalkCore
import Foundation

extension StandaloneMCPBackend {
    func closeANASession(id: String) async -> Bool {
        guard let existing = anaSessions.removeValue(forKey: id) else {
            return false
        }
        if let chat = existing.activeChat {
            await chat.close()
        }
        await existing.session.disconnect()
        await eventBus.notifyResourceUpdated("aftertalk://sessions")
        return true
    }

    func closeAllANASessions() async {
        let all = anaSessions
        anaSessions.removeAll()
        for entry in all.values {
            if let chat = entry.activeChat {
                await chat.close()
            }
            await entry.session.disconnect()
        }
    }

    func acquireANASession(
        target: String?,
        anaSessionID: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double,
        keepSession: Bool
    ) async throws -> (managed: ManagedANASession, createdTemporary: Bool, isNew: Bool) {
        if let sid = anaSessionID, !sid.isEmpty {
            guard let existing = anaSessions[sid], await existing.session.connected else {
                anaSessions.removeValue(forKey: sid)
                throw AfterTalkMCPError.invalidArgument("ANA session '\(sid)' not found or closed. Pass 'target' to establish a new session.")
            }
            // Re-fetch after suspension so a concurrent chat mutation or close is not clobbered.
            guard var fresh = anaSessions[sid] else {
                throw AfterTalkMCPError.invalidArgument("ANA session '\(sid)' not found or closed. Pass 'target' to establish a new session.")
            }
            fresh.lastUsed = Date()
            anaSessions[sid] = fresh
            return (fresh, false, false)
        }

        let host = try requireANATarget(target: target, transport: transport)
        let (session, targetLabel, transportLabel) = try await openANASession(
            host: host,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds
        )

        let sid: String
        if keepSession {
            sid = "ana_\(nextANASessionNumber)"
            nextANASessionNumber += 1
        } else {
            sid = "ana_ephemeral"
        }
        let managed = ManagedANASession(
            id: sid,
            session: session,
            target: targetLabel,
            transportType: transportLabel,
            lastUsed: Date()
        )
        if keepSession {
            anaSessions[sid] = managed
            closeIdleSessionsLater()
            await eventBus.notifyResourceUpdated("aftertalk://sessions")
            return (managed, false, true)
        }
        return (managed, true, true)
    }

    /// Connects and signs in to a Mac, over UDP or AppleTalk.
    private func openANASession(
        host: String,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (session: ANASession, target: String, transport: String) {
        let (username, resolvedPassword, _) = credentials?.resolve() ?? (nil, nil, true)
        let effectivePassword: String
        if let pw = resolvedPassword, !pw.isEmpty {
            effectivePassword = pw
        } else if let pw = credentials?.passwordWithoutUsername(), !pw.isEmpty {
            // Classic ANA workstations have a password but no user name.
            effectivePassword = pw
        } else {
            effectivePassword = ANAConstants.defaultClassicPassword
        }
        let effectiveUser = username ?? ""
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 500)

        if isANAUDP(target: host, transport: transport) {
            let (h, port) = parseANAHostPort(host, defaultPort: transport?.port ?? ANAConstants.udpPort)
            let session = try await ANAClient.connectUDP(
                host: h,
                port: port,
                username: effectiveUser,
                password: effectivePassword,
                requestTimeout: timeoutDur
            )
            return (session, "\(h):\(port)", "udp")
        }

        let givenAddress = try? AddressParser.parseAddress(host)
        // A name can belong to a Mac in any zone, as in `ana_discover`.
        let client = try await openClient(
            transport: transport, replySocket: ANAConstants.ddpSocket,
            setup: AppleTalkClientSetup(zones: givenAddress == nil ? .all : .own)
        )
        do {
            let endpoint = try await findANAEndpoint(host, address: givenAddress, client: client, timeout: timeoutDur)
            let session = try await ANAClient.connect(
                to: endpoint,
                over: client.io,
                localAddress: client.address,
                username: effectiveUser,
                password: effectivePassword,
                requestTimeout: timeoutDur,
                closeIOOnTeardown: true
            )
            return (session, endpoint.name, "ethertalk")
        } catch {
            await client.io.close()
            throw error
        }
    }

    /// The Network Assistant client at `address`, or the one on the network whose name is `host`.
    private func findANAEndpoint(
        _ host: String,
        address: AppleTalkAddress?,
        client: AppleTalkClient,
        timeout: Duration
    ) async throws -> ANAClientEndpoint {
        if let address {
            return ANAClientEndpoint(
                name: host,
                nbpType: ANAConstants.primaryNBPType,
                zone: "*",
                address: AppleTalkAddress(
                    network: address.network,
                    node: address.node,
                    socket: address.socket != 0 ? address.socket : ANAConstants.ddpSocket
                ),
                interface: client.interface
            )
        }
        guard let match = try await AppleTalkZoneDiscovery.findHost(
            named: host,
            types: ANAConstants.knownNBPTypes,
            io: client.io,
            localAddress: client.address,
            replySocket: client.socket,
            router: client.router,
            zones: client.discovery.zones, ownZone: client.discovery.myZone,
            interface: client.interface,
            // The rest of a long timeout is for the work itself.
            timeout: min(timeout, .seconds(10))
        ) else {
            throw AfterTalkMCPError.operationFailed("ANA workstation '\(host)' not found via NBP 'MLS 2.0'.")
        }
        return ANAClientEndpoint(entity: match)
    }

    /// Runs `body` with a session to a Mac, while no other call uses that Mac.
    ///
    /// Without `keepSession`, a session that was opened for this call ends with it. One that should stay open ends
    /// only if `body` fails.
    func withANASession<Result: Sendable>(
        target: String?,
        anaSessionID: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double,
        keepSession: Bool,
        _ body: @Sendable (ManagedANASession) async throws -> Result
    ) async throws -> Result {
        let (managed, createdTemporary, isNew) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds,
            keepSession: keepSession
        )
        do {
            let result = try await coordinator.withExclusiveAccess(for: "ana:\(managed.target)") {
                try await body(managed)
            }
            if createdTemporary {
                await managed.session.disconnect()
            }
            return result
        } catch {
            if isNew {
                await endANASession(managed)
            }
            throw error
        }
    }

    /// Closes a session that the failing call had just opened. The caller never learned its ID, so
    /// nobody else could close it, and the Mac would stay under control.
    func endANASession(_ managed: ManagedANASession) async {
        anaSessions[managed.id] = nil
        await managed.session.disconnect()
    }

    func requireANATarget(target: String?, transport: TransportSpec?) throws -> String {
        if let t = target?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return t
        }
        if let h = transport?.host?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty {
            return h
        }
        throw AfterTalkMCPError.invalidArgument("Provide 'target' (IPv4 host[:port], AppleTalk address, or NBP name) or an active 'ana_session_id'.")
    }

    func isANAUDP(target: String, transport: TransportSpec?) -> Bool {
        if let t = transport?.type?.lowercased() {
            if t == "udp" || t == "tcp" || t == "ip" { return true }
            if t == "ethertalk" || t == "appletalk" || t == "ltoudp" || t == "aurp" || t == "tashtalk" { return false }
        }
        if let iface = transport?.interface, !iface.isEmpty { return false }
        if (try? AddressParser.parseAddress(target)) != nil { return false }
        let hostPart = target.split(separator: ":", maxSplits: 1).first.map(String.init) ?? target
        if hostPart == "localhost" || hostPart.contains(".") {
            return true
        }
        return false
    }

    func parseANAHostPort(_ raw: String, defaultPort: UInt16) -> (host: String, port: UInt16) {
        let parts = raw.split(separator: ":", maxSplits: 1)
        if parts.count == 2, let p = UInt16(parts[1]) {
            return (String(parts[0]), p)
        }
        return (raw, defaultPort)
    }
}
#endif
