// WASIMCPBridge+Sessions.swift
// AfterTalkGUI
//
// Finds targets and keeps the open AFP and Network Assistant sessions of tool calls.

#if os(WASI)

import Foundation
import AfterTalkClient
import AFPProtocol
import AFPSession
import AppleNetworkAssistant
import AppleScriptEngine
import AppleTalkCore
import PPCToolbox
import Shared
import Utilities

extension WASIMCPBridge {
    // MARK: - Resolution & Session Helpers

    func resolveAppleTalkTarget(
        _ raw: String,
        defaultType: String
    ) async throws -> (name: String, type: String, zone: String, address: AppleTalkAddress) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WASIMCPError.invalidArgument("Target cannot be empty.")
        }

        // 1. Numeric AppleTalk address (`net.node` or `net.node.socket`)
        let dotParts = trimmed.split(separator: ".")
        if (dotParts.count == 2 || dotParts.count == 3),
           let net = UInt16(dotParts[0]),
           let node = UInt8(dotParts[1])
        {
            let defaultSock: UInt8 = defaultType == ANAConstants.primaryNBPType ? ANAConstants.ddpSocket : 250
            let sock = dotParts.count == 3 ? (UInt8(dotParts[2]) ?? defaultSock) : defaultSock
            return (trimmed, defaultType, "*", AppleTalkAddress(network: net, node: node, socket: sock))
        }

        // 2. Parse optional `object:type@zone` NBP syntax
        var objQuery = trimmed
        var typeQuery = defaultType
        var zoneQuery = "*"
        if let atIdx = objQuery.firstIndex(of: "@") {
            zoneQuery = String(objQuery[objQuery.index(after: atIdx)...])
            objQuery = String(objQuery[..<atIdx])
        }
        if let colonIdx = objQuery.firstIndex(of: ":") {
            typeQuery = String(objQuery[objQuery.index(after: colonIdx)...])
            objQuery = String(objQuery[..<colonIdx])
        }

        // 2b. Fast self-resolution for AfterTalk's own hosted AFP server (`AfterTalk` / `localhost`)
        let hosted = WASIVirtualEnvironment.shared.hostedServerName
        if (AppleTalkNameCodec.equalsCaseInsensitive(objQuery, hosted)
            || objQuery.caseInsensitiveCompare("localhost") == .orderedSame),
           (typeQuery == "=" || typeQuery.caseInsensitiveCompare("AFPServer") == .orderedSame),
           let localAddr = WASIVirtualEnvironment.node.address
        {
            let sock = WASIVirtualEnvironment.shared.activeServerSocketNumber
            return (
                hosted,
                "AFPServer",
                "*",
                AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: sock)
            )
        }

        // 3. Check cached NBP entries first (instant resolution for already-discovered Macs)
        if let entries = boundAppState?.discovery.nbp.allEntries {
            if let hit = entries.first(where: {
                AppleTalkNameCodec.equalsCaseInsensitive($0.object, objQuery)
                    && (typeQuery == "=" || AppleTalkNameCodec.equalsCaseInsensitive($0.type, typeQuery))
            }) {
                return (
                    hit.object,
                    hit.type,
                    hit.zone,
                    AppleTalkAddress(network: hit.network, node: hit.node, socket: hit.socket)
                )
            }
        }

        // 4. Live EtherTalk Phase 2 NBP lookup on WASIVirtualEnvironment.node
        let node = WASIVirtualEnvironment.node
        _ = try await node.start()
        let tuples = try await node.lookup(
            object: objQuery,
            type: typeQuery,
            zone: zoneQuery,
            timeout: .milliseconds(1800),
            interval: .milliseconds(400),
            limit: 16
        )
        if let first = tuples.first {
            return (
                first.object,
                first.type,
                first.zone,
                AppleTalkAddress(network: first.network, node: first.node, socket: first.socket)
            )
        }

        throw WASIMCPError.notFound("Could not resolve AppleTalk target '\(raw)' via NBP (\(objQuery):\(typeQuery)@\(zoneQuery)).")
    }

    func resolveAFPSessionAndPath(
        args: [String: WASIJSONValue]
    ) async throws -> (managed: ManagedAFPSession, volume: String, path: String, ephemeral: Bool) {
        let targetObj = args["target"]?.objectValue
        let sid = targetObj?["session_id"]?.stringValue ?? args["session_id"]?.stringValue
        let requestedVolume = targetObj?["volume"]?.stringValue ?? args["volume"]?.stringValue
        let path = targetObj?["path"]?.stringValue ?? args["path"]?.stringValue ?? "/"

        if let sid, !sid.isEmpty {
            guard let managed = afpSessions[sid] else {
                throw WASIMCPError.sessionNotFound(sid)
            }
            let volName: String
            if let v = requestedVolume, !v.isEmpty {
                try await ensureVolumeOpen(v, sessionID: sid)
                volName = v
            } else if let current = await managed.session.volumeName {
                volName = current
            } else if let existing = managed.openedVolumes.last {
                try await ensureVolumeOpen(existing, sessionID: sid)
                volName = existing
            } else {
                let vols = try await managed.session.listVolumes()
                guard let first = vols.first else {
                    throw WASIMCPError.notFound("No AFP volumes available on '\(managed.serverName)'.")
                }
                try await ensureVolumeOpen(first.name, sessionID: sid)
                volName = first.name
            }
            guard let fresh = afpSessions[sid] else {
                throw WASIMCPError.sessionNotFound(sid)
            }
            return (fresh, volName, path, false)
        }

        // Convenience shorthand: allow `server` + optional `volume` + optional `credentials` without manual `afp_connect`.
        if let serverName = args["server"]?.stringValue ?? args["saved_server"]?.stringValue, !serverName.isEmpty {
            let resolved = try await resolveAppleTalkTarget(serverName, defaultType: "AFPServer")
            let creds = args["credentials"]?.objectValue
            let username = creds?["username"]?.stringValue
            let password = creds?["password"]?.stringValue
            let explicitMode = creds?["mode"]?.stringValue?.lowercased()
            let useRegisteredLogin = (explicitMode != "guest") && (username?.isEmpty == false)
            let transport = WASIVirtualEnvironment.shared.makeAFPTransport(to: resolved.address)
            let config = AFPSessionConfig(
                transport: .etherTalk(interface: "wasm0"),
                username: useRegisteredLogin ? username : nil,
                password: useRegisteredLogin ? password : nil,
                initialVolume: requestedVolume,
                readOnly: true
            )
            let session = AFPSession(config: config, transport: transport)
            do {
                try await session.connect()
                if useRegisteredLogin, let u = username, !u.isEmpty {
                    try await session.login(
                        username: u, password: password ?? "",
                        allowCleartext: creds?["allow_cleartext_password"]?.boolValue ?? false
                    )
                } else {
                    try await session.loginGuest()
                }
                let vols = try await session.listVolumes()
                let volName = requestedVolume ?? vols.first?.name ?? ""
                guard !volName.isEmpty else {
                    throw WASIMCPError.notFound("No AFP volumes available on '\(resolved.name)'.")
                }
                try await session.openVolume(volName)
                let managed = ManagedAFPSession(
                    id: "ephemeral",
                    serverName: resolved.name,
                    address: resolved.address,
                    session: session,
                    readOnly: true,
                    openedVolumes: [volName]
                )
                return (managed, volName, path, true)
            } catch {
                await session.disconnect()
                throw error
            }
        }

        throw WASIMCPError.invalidArgument("Provide 'session_id' (from afp_connect), 'target', or 'server'.")
    }

    /// Makes `volumeName` the session's current volume, which every file operation of `AFPSession` acts
    /// on. A volume that was opened earlier is opened again when another one became current since.
    func ensureVolumeOpen(_ volumeName: String, sessionID: String) async throws {
        guard let managed = afpSessions[sessionID] else {
            throw WASIMCPError.sessionNotFound(sessionID)
        }
        let current = await managed.session.volumeName
        if current?.caseInsensitiveCompare(volumeName) != .orderedSame {
            // Under the name it was opened with, so that `afp_volumes` closes the same volume.
            let knownName = managed.openedVolumes.first { $0.caseInsensitiveCompare(volumeName) == .orderedSame }
            try await managed.session.openVolume(knownName ?? volumeName)
            guard var fresh = afpSessions[sessionID] else {
                throw WASIMCPError.sessionNotFound(sessionID)
            }
            if !fresh.openedVolumes.contains(where: { $0.caseInsensitiveCompare(volumeName) == .orderedSame }) {
                fresh.openedVolumes.append(volumeName)
                afpSessions[sessionID] = fresh
            }
        }
    }

    func acquireANASession(
        target: String?,
        anaSessionID: String?,
        credentials: [String: WASIJSONValue]?,
        timeoutSeconds: Double,
        keepSession: Bool
    ) async throws -> (managed: ManagedANASession, isTemporary: Bool) {
        if let id = anaSessionID, !id.isEmpty {
            guard let existing = anaSessions[id] else {
                throw WASIMCPError.sessionNotFound(id)
            }
            return (existing, false)
        }

        guard let target, !target.isEmpty else {
            throw WASIMCPError.invalidArgument("Provide 'target' (NBP 'MLS 2.0' name or AppleTalk address) or 'ana_session_id'.")
        }

        let resolved = try await resolveAppleTalkTarget(target, defaultType: ANAConstants.primaryNBPType)
        let endpoint = ANAClientEndpoint(
            name: resolved.name,
            nbpType: resolved.type,
            zone: resolved.zone,
            address: resolved.address,
            interface: "wasm0"
        )
        let username = credentials?["username"]?.stringValue ?? ""
        let password = credentials?["password"]?.stringValue ?? ANAConstants.defaultClassicPassword
        let session = try await ANAClient.connect(
            to: endpoint,
            using: WASIVirtualEnvironment.node,
            username: username,
            password: password,
            adminName: "AfterTalk WebMCP",
            requestTimeout: .milliseconds(Int((timeoutSeconds * 1000.0).rounded()))
        )

        if keepSession {
            let sid = "ana-\(nextANASessionNum)"
            nextANASessionNum += 1
            let managed = ManagedANASession(id: sid, target: resolved.name, endpoint: endpoint, session: session)
            anaSessions[sid] = managed
            return (managed, false)
        } else {
            let managed = ManagedANASession(id: "ana-tmp", target: resolved.name, endpoint: endpoint, session: session)
            return (managed, true)
        }
    }
}

#endif
