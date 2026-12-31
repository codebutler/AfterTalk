// WASIMCPBridge+AFP.swift
// AfterTalkGUI
//
// `afp_*` tools: connect, list, read, write and manage files on AppleShare servers.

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
    // MARK: - AFP Client Tools (`afp_*`)

    func handleAFPConnect(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let targetSpec = args["saved_server"]?.stringValue
            ?? args["server"]?.stringValue
            ?? args["target"]?.stringValue
            ?? args["transport"]?.objectValue?["host"]?.stringValue
            ?? WASIVirtualEnvironment.shared.hostedServerName
        let displayServerOverride = args["server_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        let resolved = try await resolveAppleTalkTarget(targetSpec, defaultType: "AFPServer")
        let effectiveServerName = (displayServerOverride?.isEmpty == false) ? displayServerOverride! : resolved.name
        let readOnly = args["read_only"]?.boolValue ?? (boundAppState?.mcpService.readOnly ?? false)
        let requestedVolume = args["volume"]?.stringValue
        let openInGUI = args["open_in_gui"]?.boolValue ?? false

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
            readOnly: readOnly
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

            let volumes = try await session.listVolumes()
            var openedVolumes: [String] = []
            if let vol = requestedVolume, !vol.isEmpty {
                try await session.openVolume(vol)
                openedVolumes.append(vol)
            }

            let sid = "afp-\(nextAFPSessionNum)"
            nextAFPSessionNum += 1
            afpSessions[sid] = ManagedAFPSession(
                id: sid,
                serverName: effectiveServerName,
                address: resolved.address,
                session: session,
                readOnly: readOnly,
                openedVolumes: openedVolumes
            )

            var openedInGUI = false
            if openInGUI, let appState = boundAppState, let vol = requestedVolume ?? volumes.first?.name {
                let guiTransport = WASIVirtualEnvironment.shared.makeAFPTransport(to: resolved.address)
                let guiClient = AFPClient(transport: guiTransport)
                do {
                    try await guiClient.connect()
                    if useRegisteredLogin, let u = username, !u.isEmpty {
                        try await guiClient.login(
                            username: u, password: password ?? "",
                            allowCleartext: creds?["allow_cleartext_password"]?.boolValue ?? false
                        )
                    } else {
                        try await guiClient.loginGuest()
                    }
                    let vid = try await guiClient.openVolume(name: vol)
                    let browser = BrowserSession(
                        client: guiClient,
                        volumeID: vid,
                        volumeName: vol,
                        serverName: resolved.name,
                        ownsVolume: true,
                        isReadOnly: readOnly
                    )
                    browser.onError = { [weak appState] msg in
                        appState?.showError(title: "Error", message: msg)
                    }
                    appState.browserSessions.append(browser)
                    browser.refresh()
                    openedInGUI = true
                } catch {
                    await guiClient.disconnect()
                }
            }

            return .successJSON(.object([
                "session_id": .string(sid),
                "server_name": .string(effectiveServerName),
                "address": .string("\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"),
                "read_only": .bool(readOnly),
                "volumes": .array(volumes.map { v in
                    .object(["name": .string(v.name), "has_password": .bool(v.hasPassword)])
                }),
                "opened_volume": openedVolumes.first.map(WASIJSONValue.string) ?? .null,
                "opened_in_gui": .bool(openedInGUI),
            ]))
        } catch {
            await session.disconnect()
            throw error
        }
    }

    func handleAFPDisconnect(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let sid = try reqString(args, "session_id")
        guard let managed = afpSessions.removeValue(forKey: sid) else {
            throw WASIMCPError.sessionNotFound(sid)
        }
        await managed.session.disconnect()
        return .successJSON(.object([
            "session_id": .string(sid),
            "disconnected": true,
        ]))
    }

    func handleAFPVolumes(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let sid = try reqString(args, "session_id")
        let action = (try reqString(args, "action")).lowercased()
        guard let managed = afpSessions[sid] else {
            throw WASIMCPError.sessionNotFound(sid)
        }

        switch action {
        case "list":
            let vols = try await managed.session.listVolumes()
            return .successJSON(.object([
                "session_id": .string(sid),
                "volumes": .array(vols.map { v in
                    .object(["name": .string(v.name), "has_password": .bool(v.hasPassword)])
                }),
            ]))

        case "open":
            let vol = try reqString(args, "volume")
            try await managed.session.openVolume(vol)
            if var fresh = afpSessions[sid],
               !fresh.openedVolumes.contains(where: { $0.caseInsensitiveCompare(vol) == .orderedSame }) {
                fresh.openedVolumes.append(vol)
                afpSessions[sid] = fresh
            }
            return .successJSON(.object([
                "session_id": .string(sid),
                "volume": .string(vol),
                "opened": true,
            ]))

        case "close":
            let vol = try reqString(args, "volume")
            try await managed.session.closeVolume(vol)
            if var fresh = afpSessions[sid] {
                fresh.openedVolumes.removeAll { $0.caseInsensitiveCompare(vol) == .orderedSame }
                afpSessions[sid] = fresh
            }
            return .successJSON(.object([
                "session_id": .string(sid),
                "volume": .string(vol),
                "closed": true,
            ]))

        case "stats":
            let vol = args["volume"]?.stringValue
            let stats = try await managed.session.getVolumeStats(vol)
            return .successJSON(.object([
                "session_id": .string(sid),
                "volume": .string(stats.name.isEmpty ? (vol ?? managed.openedVolumes.first ?? "") : stats.name),
                "total_bytes": .int(Int(clamping: stats.totalBytes)),
                "free_bytes": .int(Int(clamping: stats.freeBytes)),
                "block_size": .number(stats.blockSize),
                "read_only": .bool(stats.attributes.contains(.readOnly)),
            ]))

        default:
            throw WASIMCPError.invalidArgument("Unsupported afp_volumes action '\(action)'. Expected list, open, close, or stats.")
        }
    }

    func handleAFPLs(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let (managed, volume, path, ephemeral) = try await resolveAFPSessionAndPath(args: args)
        defer {
            if ephemeral {
                let s = managed.session
                Task { await s.disconnect() }
            }
        }

        let includeHidden = args["include_hidden"]?.boolValue ?? false
        let normalizedPath = Self.normalizeAFPPath(path)
        let (folder, name) = try await managed.session.locate(AFPPath("/" + normalizedPath))
        let listing = try await managed.session.listDirectory(name, in: folder)
        let filtered = listing.items.filter { item in
            if includeHidden { return true }
            return !item.isSystemFolder && !(item.finderInfo?.finderFlags.contains(.isInvisible) ?? false)
        }

        return .successJSON(.object([
            "session_id": ephemeral ? .null : .string(managed.id),
            "server_name": .string(managed.serverName),
            "volume": .string(volume),
            "path": .string(normalizedPath.isEmpty ? "/" : normalizedPath),
            "directory_id": .number(listing.directoryID),
            "count": .int(filtered.count),
            "entries": .array(filtered.map(Self.encodeAFPFileInfo)),
        ]))
    }

    func handleAFPStat(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let (managed, volume, path, ephemeral) = try await resolveAFPSessionAndPath(args: args)
        defer {
            if ephemeral {
                let s = managed.session
                Task { await s.disconnect() }
            }
        }

        let normalizedPath = Self.normalizeAFPPath(path)
        let (folder, name) = try await managed.session.locate(AFPPath("/" + normalizedPath))
        let info = try await managed.session.getFileInfo(name, in: folder)
        return .successJSON(.object([
            "session_id": ephemeral ? .null : .string(managed.id),
            "server_name": .string(managed.serverName),
            "volume": .string(volume),
            "path": .string(normalizedPath.isEmpty ? "/" : normalizedPath),
            "entry": Self.encodeAFPFileInfo(info),
        ]))
    }

    func handleAFPReadFile(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let (managed, volume, path, ephemeral) = try await resolveAFPSessionAndPath(args: args)
        defer {
            if ephemeral {
                let s = managed.session
                Task { await s.disconnect() }
            }
        }

        let normalizedPath = Self.normalizeAFPPath(path)
        let (folder, name) = try await managed.session.locate(AFPPath("/" + normalizedPath))
        guard !name.isEmpty else {
            throw WASIMCPError.invalidArgument("Provide a file path to read.")
        }

        let fork = (args["fork"]?.stringValue ?? "data").lowercased()
        let encoding = (args["encoding"]?.stringValue ?? "auto").lowercased()
        let offset = max(0, args["offset"]?.intValue ?? 0)
        let requestedLen = args["length"]?.intValue

        let info = try await managed.session.getFileInfo(name, in: folder)
        let rawBytes: Data
        if fork == "resource" {
            rawBytes = try await managed.session.downloadResourceFork(name, in: folder)
        } else {
            let downloaded = try await managed.session.download(name, in: folder)
            rawBytes = downloaded.dataFork
        }

        let sliced: Data
        if offset < rawBytes.count {
            let maxLen = min(requestedLen ?? (rawBytes.count - offset), 512 * 1024)
            let end = min(rawBytes.count, offset + max(0, maxLen))
            sliced = rawBytes.subdata(in: offset..<end)
        } else {
            sliced = Data()
        }

        let fileType = info.finderInfo?.fileType.stringValue ?? ""
        let resolvedEncoding: String
        let contentText: String

        if encoding == "base64" || (encoding == "auto" && fork == "resource") {
            resolvedEncoding = "base64"
            contentText = sliced.base64EncodedString()
        } else if encoding == "utf8" {
            resolvedEncoding = "utf8"
            contentText = String(decoding: sliced, as: UTF8.self)
        } else if encoding == "macroman" || (encoding == "auto" && (fileType == "TEXT" || Self.looksLikeText(sliced))) {
            resolvedEncoding = "macroman"
            contentText = (MacRomanCodec.decode(sliced) ?? String(decoding: sliced, as: UTF8.self))
                .replacingOccurrences(of: "\r", with: "\n")
        } else {
            resolvedEncoding = "base64"
            contentText = sliced.base64EncodedString()
        }

        return .successJSON(.object([
            "server_name": .string(managed.serverName),
            "volume": .string(volume),
            "path": .string(normalizedPath),
            "fork": .string(fork),
            "encoding": .string(resolvedEncoding),
            "total_bytes": .int(rawBytes.count),
            "bytes_returned": .int(sliced.count),
            "file_type": .string(fileType),
            "creator": .string(info.finderInfo?.creator.stringValue ?? ""),
            "content": .string(contentText),
        ]))
    }

    func handleAFPWriteFile(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let sid = try reqString(args, "session_id")
        let path = Self.normalizeAFPPath(try reqString(args, "path"))
        let content = try reqString(args, "content")
        let encoding = (args["encoding"]?.stringValue ?? "macroman").lowercased()
        let fileType = args["file_type"]?.stringValue
        let creator = args["creator"]?.stringValue
        let overwrite = args["overwrite"]?.boolValue ?? false
        let createParents = args["create_parents"]?.boolValue ?? false

        guard let managed = afpSessions[sid] else {
            throw WASIMCPError.sessionNotFound(sid)
        }
        if managed.readOnly {
            throw WASIMCPError.readOnlyMode("afp_write_file")
        }
        if let vol = args["volume"]?.stringValue, !vol.isEmpty {
            try await ensureVolumeOpen(vol, sessionID: sid)
        }

        let payloadData: Data
        switch encoding {
        case "base64":
            guard let decoded = Data(base64Encoded: content) else {
                throw WASIMCPError.invalidArgument("Invalid base64 payload in 'content'.")
            }
            payloadData = decoded
        case "utf8":
            payloadData = Data(content.utf8)
        default:
            let macText = content.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
            payloadData = MacRomanCodec.encodeWithReplacement(macText)
        }

        let session = managed.session
        let location = AFPPath("/" + path)
        if createParents {
            var parent = AFPPath("/")
            for component in location.parent.components {
                let (folder, _) = try await session.locate(AFPPath(components: parent.components + [component], isAbsolute: true))
                if (try? await session.getFileInfo(component, in: folder)) == nil {
                    try await session.createDirectory(component, in: folder)
                }
                parent = AFPPath(components: parent.components + [component], isAbsolute: true)
            }
        }

        let (folder, name) = try await session.locate(location)
        guard !name.isEmpty else {
            throw WASIMCPError.invalidArgument("The path must specify a file name.")
        }
        if overwrite {
            try await session.replaceFile(name, in: folder) { try await session.upload(payloadData, to: $0, in: folder) }
        } else {
            try await session.upload(payloadData, to: name, in: folder)
        }
        if let ft = fileType, ft.count == 4, let cr = creator, cr.count == 4 {
            try await session.setTypeCreator(name, in: folder, type: ft, creator: cr)
        }

        return .successJSON(.object([
            "session_id": .string(sid),
            "path": .string(path),
            "bytes_written": .int(payloadData.count),
            "encoding": .string(encoding),
        ]))
    }

    func handleAFPManageEntry(args: [String: WASIJSONValue]) async throws -> WASIMCPCallResult {
        let sid = try reqString(args, "session_id")
        let action = (try reqString(args, "action")).lowercased()
        let path = Self.normalizeAFPPath(try reqString(args, "path"))

        guard let managed = afpSessions[sid] else {
            throw WASIMCPError.sessionNotFound(sid)
        }
        if managed.readOnly {
            throw WASIMCPError.readOnlyMode("afp_manage_entry")
        }
        if let vol = args["volume"]?.stringValue, !vol.isEmpty {
            try await ensureVolumeOpen(vol, sessionID: sid)
        }

        let (folder, name) = try await managed.session.locate(AFPPath("/" + path))
        guard !name.isEmpty else {
            throw WASIMCPError.invalidArgument("The path must specify a file or folder name.")
        }

        switch action {
        case "mkdir":
            try await managed.session.createDirectory(name, in: folder)
            return .successJSON(.object(["session_id": .string(sid), "action": "mkdir", "path": .string(path), "ok": true]))
        case "rename":
            let dst = try reqString(args, "destination")
            let newNames = AFPPath.names(inTyped: dst)
            guard newNames.count == 1 else {
                throw WASIMCPError.invalidArgument("The destination of a rename must be a new name, without a folder.")
            }
            try await managed.session.rename(from: name, to: newNames[0], in: folder)
            return .successJSON(.object(["session_id": .string(sid), "action": "rename", "path": .string(path), "destination": .string(dst), "ok": true]))
        case "delete":
            try await managed.session.delete(name, in: folder)
            return .successJSON(.object(["session_id": .string(sid), "action": "delete", "path": .string(path), "ok": true]))
        default:
            throw WASIMCPError.invalidArgument("Unsupported afp_manage_entry action '\(action)'. Expected mkdir, rename, or delete.")
        }
    }
}

#endif
