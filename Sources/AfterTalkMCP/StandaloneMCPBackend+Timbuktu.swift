// StandaloneMCPBackend+Timbuktu.swift
// AfterTalkMCP
//
// Farallon / Netopia Timbuktu Pro MCP tools (`timbuktu_discover`, `timbuktu_info`,
// `timbuktu_screenshot`, `timbuktu_input`, `timbuktu_flashnote`) supporting both
// native AppleTalk (ATP + ADSP over EtherTalk / rootless `udp://` / LToUDP / TashTalk / AURP)
// and TCP/IP (UDP 407 + dynamic TCP streams).

#if !os(WASI)
public import AfterTalkDaemon
public import Foundation
public import MCP
import AppleTalkCore
public import TimbuktuProtocol
import Shared
import Utilities

extension StandaloneMCPBackend {

    // MARK: - Timbuktu Discovery (`timbuktu_discover`)

    public func timbuktuDiscover(
        transport: TransportSpec?,
        zone: String?,
        timeoutSeconds: Double
    ) async throws -> Value {
        let tx = try resolveAppleTalkTransport(transport)
        let effectiveZone = (zone?.isEmpty == false) ? zone! : "*"
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 300)

        if case .etherTalk(let iface) = tx {
            let device = try await PlatformFactory.createRawEthernetDeviceAsync(
                interface: iface,
                promiscuous: true,
                enableSNAPFilter: true
            )
            let mac = try PlatformFactory.macAddress(for: iface)
            let node = AppleTalkNode(device: device, mac: mac)
            defer {
                node.close()
                device.close()
            }
            _ = try await node.start()
            let endpoints = try await TimbuktuClient.discoverHosts(
                on: node,
                zone: effectiveZone,
                interface: iface,
                timeout: timeoutDur
            )
            return encodeTimbuktuDiscovery(endpoints, interface: iface, zone: effectiveZone)
        }

        let replySocket = UInt8.random(in: 140...240)
        let opened = try await openDatagramIO(transport: tx, replySocket: replySocket)
        defer { Task { await opened.io.close() } }
        let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: opened.interface,
            io: opened.io,
            replySocket: replySocket,
            fetchZoneList: effectiveZone == "*",
            probeTimeout: .milliseconds(350)
        )
        let endpoints = try await TimbuktuClient.discoverHosts(
            io: opened.io,
            localAddress: AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: replySocket),
            replySocket: replySocket,
            router: discovery.router,
            zones: discovery.zones,
            targetZone: effectiveZone == "*" ? nil : effectiveZone,
            interface: opened.interface,
            timeout: timeoutDur
        )
        return encodeTimbuktuDiscovery(endpoints, interface: opened.interface, zone: effectiveZone)
    }

    // MARK: - Timbuktu Info Query (`timbuktu_info`)

    public func timbuktuInfo(
        target: String,
        service: String?,
        transport: TransportSpec?,
        timeoutSeconds: Double
    ) async throws -> Value {
        let svc = try parseTimbuktuService(service ?? "observe")
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 500)
        let (provider, cleanup) = try await openTimbuktuProvider(target: target, transport: transport, timeout: timeoutDur)
        defer { Task { await cleanup() } }
        let info = try await TimbuktuClient.queryHostInfo(provider: provider, service: svc, timeout: timeoutDur)
        return Self.encodeTimbuktuHostInfo(info, target: provider.endpointDescription)
    }

    // MARK: - Timbuktu Service 4 Clipboard (`timbuktu_clipboard_get` / `timbuktu_clipboard_set`)

    public func timbuktuClipboardGet(
        target: String,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?) {
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 1000)
        let creds = resolveTimbuktuCredentials(credentials)
        let (provider, cleanup) = try await openTimbuktuProvider(target: target, transport: transport, timeout: timeoutDur)
        defer { Task { await cleanup() } }
        return try await Self.executeTimbuktuClipboardGet(
            provider: provider,
            credentials: creds,
            timeout: timeoutDur
        )
    }

    public func timbuktuClipboardSet(
        target: String,
        text: String?,
        imagePath: String?,
        imageBase64: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 1000)
        let creds = resolveTimbuktuCredentials(credentials)
        let (provider, cleanup) = try await openTimbuktuProvider(target: target, transport: transport, timeout: timeoutDur)
        defer { Task { await cleanup() } }
        return try await Self.executeTimbuktuClipboardSet(
            provider: provider,
            text: text,
            imagePath: try imagePath.map(resolveLocalPath),
            imageBase64: imageBase64,
            credentials: creds,
            timeout: timeoutDur
        )
    }

    /// Pure testable helper executing Timbuktu Pro Service 4 clipboard pull against any
    /// ``TimbuktuTransportProvider``.
    public static func executeTimbuktuClipboardGet(
        provider: any TimbuktuTransportProvider,
        credentials: TimbuktuCredentials = .guest,
        timeout: Duration = .seconds(15)
    ) async throws -> (payload: Value, pngData: Data?) {
        let content = try await Self.explainingReadablePassword {
            try await TimbuktuClient.pullClipboard(
                provider: provider,
                credentials: credentials,
                timeout: timeout
            )
        }
        return encodeClipboardPayload(content, target: provider.endpointDescription, protocolName: "timbuktu")
    }

    /// Pure testable helper executing Timbuktu Pro Service 4 clipboard push against any
    /// ``TimbuktuTransportProvider``.
    public static func executeTimbuktuClipboardSet(
        provider: any TimbuktuTransportProvider,
        text: String? = nil,
        imagePath: String? = nil,
        imageBase64: String? = nil,
        credentials: TimbuktuCredentials = .guest,
        timeout: Duration = .seconds(15)
    ) async throws -> Value {
        let content = try buildMCPClipboardContent(text: text, imagePath: imagePath, imageBase64: imageBase64)
        try await Self.explainingReadablePassword {
            try await TimbuktuClient.pushClipboard(
                content,
                provider: provider,
                credentials: credentials,
                timeout: timeout
            )
        }
        return .object([
            "ok": .bool(true),
            "target": .string(provider.endpointDescription),
            "protocol": .string("timbuktu"),
            "summary": .string(content.summaryDescription),
            "has_text": .bool(content.hasText),
            "has_image": .bool(content.hasImage),
        ])
    }

    // MARK: - Timbuktu Observe Screenshot (`timbuktu_screenshot`)

    public func timbuktuScreenshot(
        target: String,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        settleMilliseconds: Int?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data) {
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 1000)
        let settleDur = Duration.milliseconds(max(50, settleMilliseconds ?? 600))
        let creds = resolveTimbuktuCredentials(credentials)
        let (provider, cleanup) = try await openTimbuktuProvider(target: target, transport: transport, timeout: timeoutDur)
        defer { Task { await cleanup() } }
        let frame = try await Self.explainingReadablePassword {
            try await TimbuktuClient.captureScreenshot(
                provider: provider,
                credentials: creds,
                timeout: timeoutDur,
                settleDuration: settleDur
            )
        }
        return Self.encodeTimbuktuFrame(frame, target: provider.endpointDescription)
    }

    // MARK: - Timbuktu Control Input (`timbuktu_input`)

    public func timbuktuInput(
        target: String,
        action: String,
        x: Int?,
        y: Int?,
        key: String? = nil,
        text: String?,
        modifiers: [String]?,
        captureScreenshot: Bool,
        settleMilliseconds: Int?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> (payload: Value, pngData: Data?) {
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 1000)
        let creds = resolveTimbuktuCredentials(credentials)
        let (provider, cleanup) = try await openTimbuktuProvider(target: target, transport: transport, timeout: timeoutDur)
        defer { Task { await cleanup() } }
        return try await Self.executeTimbuktuInput(
            provider: provider,
            action: action,
            x: x,
            y: y,
            key: key,
            text: text,
            modifiers: modifiers,
            captureScreenshot: captureScreenshot,
            settleMilliseconds: settleMilliseconds,
            credentials: creds,
            timeout: timeoutDur
        )
    }

    // MARK: - Timbuktu FlashNote (`timbuktu_flashnote`)

    public func timbuktuFlashNote(
        target: String,
        message: String,
        attachments: [String]?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        let timeoutDur = MCPArgument.duration(seconds: timeoutSeconds, minimumMilliseconds: 1000)
        let creds = resolveTimbuktuCredentials(credentials)
        var files: [TimbuktuFileAttachment] = []
        for path in attachments ?? [] {
            let url = URL(fileURLWithPath: try resolveLocalPath(path))
            let data = try Data(contentsOf: url)
            files.append(TimbuktuFileAttachment(filename: url.lastPathComponent, dataFork: data))
        }
        let (provider, cleanup) = try await openTimbuktuProvider(target: target, transport: transport, timeout: timeoutDur)
        defer { Task { await cleanup() } }
        try await Self.explainingReadablePassword {
            try await TimbuktuClient.sendFlashNote(
                provider: provider,
                note: TimbuktuFlashNote(message: message, attachments: files),
                credentials: creds,
                timeout: timeoutDur
            )
        }
        return .object([
            "target": .string(provider.endpointDescription),
            "delivered": .bool(true),
            "attachment_count": .int(files.count),
        ])
    }

    // MARK: - Shared Pure Helpers

    public static func encodeTimbuktuHostInfo(_ info: TimbuktuHostInfo, target: String) -> Value {
        .object([
            "target": .string(target),
            "host_name": .string(info.hostName),
            "machine_info": .string(info.machineInfo),
            "protocol_version": .string(String(format: "0x%04X", info.protocolVersion)),
            "platform": .string(info.hostPlatform == .macintosh ? "macintosh" : "windows_or_non_mac"),
            "auth_method": .string(info.authMethod == .desChallengeResponse ? "des" : "scrambled"),
            "service": .string(info.queriedService.displayName),
            "service_version": .int(Int(info.serviceVersion)),
            "guest_allowed": .bool(info.guestAllowed),
            "registered_user_allowed": .bool(info.registeredUserAllowed),
            "old_guest_allowed": .bool(info.oldGuestAllowed),
            "auth_required": .bool(info.authRequired),
        ])
    }

    public static func encodeTimbuktuFrame(_ frame: TimbuktuFrame, target: String) -> (payload: Value, pngData: Data) {
        let png = frame.toPNG()
        let payload: Value = .object([
            "target": .string(target),
            "width": .int(frame.width),
            "height": .int(frame.height),
            "pixel_depth": .int(frame.pixelDepth),
            "sequence_number": .int(Int(frame.sequenceNumber)),
            "png_bytes": .int(png.count),
        ])
        return (payload, png)
    }

    public static func executeTimbuktuInput(
        provider: any TimbuktuTransportProvider,
        action: String,
        x: Int?,
        y: Int?,
        key: String? = nil,
        text: String?,
        modifiers: [String]?,
        captureScreenshot: Bool,
        settleMilliseconds: Int?,
        credentials: TimbuktuCredentials,
        timeout: Duration
    ) async throws -> (payload: Value, pngData: Data?) {
        let mods = parseTimbuktuModifiers(modifiers)
        let session = try await Self.explainingReadablePassword {
            try await TimbuktuClient.openScreenSession(
                provider: provider,
                mode: .control,
                credentials: credentials,
                timeout: timeout
            )
        }
        defer { Task { await session.close() } }

        // Wait for initial frame before injecting input.
        _ = try await session.waitForFrame(afterSequence: 0, timeout: timeout)

        var frameObj: [String: Value] = [
            "target": .string(provider.endpointDescription),
            "ok": .bool(true),
        ]

        let lower = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        frameObj["action"] = .string(lower)
        switch lower {
        case "move":
            guard let x, let y else { throw AfterTalkMCPError.invalidArgument("'x' and 'y' are required for action 'move'.") }
            try await session.moveMouse(x: Int16(clamping: x), y: Int16(clamping: y))
        case "click":
            guard let x, let y else { throw AfterTalkMCPError.invalidArgument("'x' and 'y' are required for action 'click'.") }
            try await session.click(x: Int16(clamping: x), y: Int16(clamping: y), modifiers: mods)
        case "double_click":
            guard let x, let y else { throw AfterTalkMCPError.invalidArgument("'x' and 'y' are required for action 'double_click'.") }
            try await session.doubleClick(x: Int16(clamping: x), y: Int16(clamping: y), modifiers: mods)
        case "key":
            guard let key, !key.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("'key' is required for action 'key' (e.g. 'cmd+shift+3', 'cmd+opt+esc', 'cmd+power', 'cmd+tab', 'f1'-'f15', 'help', 'clear', 'del', 'return').")
            }
            let sent = try await session.sendKeyCombo(key: key, modifiers: mods)
            frameObj["key"] = .string(key)
            frameObj["adb_key_code"] = .int(Int(sent.adbKeyCode))
            frameObj["mac_roman_char"] = .int(Int(sent.character))
            frameObj["modifiers_raw"] = .int(Int(sent.modifiers.rawValue))
        case "type":
            guard let text, !text.isEmpty else { throw AfterTalkMCPError.invalidArgument("'text' is required for action 'type'.") }
            try await session.typeText(text)
        default:
            throw AfterTalkMCPError.invalidArgument("Unsupported Timbuktu input action '\(action)'. Use move, click, double_click, key, or type.")
        }

        var pngData: Data? = nil
        if captureScreenshot {
            let settle = Duration.milliseconds(max(50, settleMilliseconds ?? 400))
            try await Task.sleep(for: settle)
            let snap = await session.latestFrame()
            let png = snap.toPNG()
            pngData = png
            frameObj["width"] = .int(snap.width)
            frameObj["height"] = .int(snap.height)
            frameObj["pixel_depth"] = .int(snap.pixelDepth)
            frameObj["png_bytes"] = .int(png.count)
        }
        return (.object(frameObj), pngData)
    }

    // MARK: - Private Transport & Argument Helpers

    private func encodeTimbuktuDiscovery(_ endpoints: [TimbuktuEndpoint], interface: String, zone: String) -> Value {
        let rows: [Value] = endpoints.map { ep in
            .object([
                "name": .string(ep.name),
                "nbp_type": .string(ep.nbpType),
                "zone": .string(ep.zone),
                "address": .string(ep.address.displayString),
                "interface": .string(ep.interface),
            ])
        }
        return .object([
            "interface": .string(interface),
            "zone": .string(zone),
            "count": .int(rows.count),
            "hosts": .array(rows),
        ])
    }

    private func parseTimbuktuService(_ raw: String) throws -> TimbuktuServiceID {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "control": return .control
        case "observe": return .observe
        case "send", "flashnote": return .send
        case "exchange": return .exchange
        default:
            throw AfterTalkMCPError.invalidArgument("Unknown Timbuktu service '\(raw)'. Use control, observe, send, or exchange.")
        }
    }

    private static func parseTimbuktuModifiers(_ raw: [String]?) -> TimbuktuModifiers {
        var mods: TimbuktuModifiers = []
        for item in raw ?? [] {
            switch item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "command", "cmd", "meta": mods.insert(.command)
            case "shift": mods.insert(.shift)
            case "option", "alt": mods.insert(.option)
            case "control", "ctrl": mods.insert(.control)
            case "capslock": mods.insert(.capsLock)
            default: break
            }
        }
        return mods
    }

    private func resolveTimbuktuCredentials(_ ref: CredentialRef?) -> TimbuktuCredentials {
        let (username, password, isGuest) = ref?.resolve() ?? (nil, nil, true)
        if !isGuest, let user = username?.trimmingCharacters(in: .whitespacesAndNewlines), !user.isEmpty {
            let pw = password ?? ""
            return .registeredUser(username: user, password: pw, allowReversible: ref?.allowCleartextPassword ?? false)
        }
        return .guest
    }

    /// Runs a Timbuktu login. When the host needs a password others on the network can read, the error also
    /// says which argument allows it. Nothing is retried: sending the password is the person's decision.
    private static func explainingReadablePassword<Result>(_ login: () async throws -> Result) async throws -> Result {
        do {
            return try await login()
        } catch TimbuktuError.reversiblePasswordRequired {
            throw AfterTalkMCPError.accessDenied(
                "\(TimbuktuError.reversiblePasswordRequired.localizedDescription). To send it anyway, repeat the call with credentials.allow_cleartext_password."
            )
        }
    }

    private func openTimbuktuProvider(
        target: String,
        transport: TransportSpec?,
        timeout: Duration
    ) async throws -> (any TimbuktuTransportProvider, @Sendable () async -> Void) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerType = transport?.type?.lowercased()
        let isTCP = (lowerType == "tcp" || lowerType == "udp" || lowerType == "ip" || trimmed.lowercased().hasPrefix("timbuktu://"))
        if isTCP {
            var host = trimmed
            if host.lowercased().hasPrefix("timbuktu://") {
                host = String(host.dropFirst("timbuktu://".count))
            }
            var port = transport?.port ?? TimbuktuConstants.defaultUDPPort
            if host.filter({ $0 == ":" }).count == 1, let idx = host.lastIndex(of: ":") {
                let pPart = String(host[host.index(after: idx)...])
                if let p = UInt16(pPart) {
                    port = p
                    host = String(host[..<idx])
                }
            }
            return (TimbuktuTCPIPTransportProvider(host: host, udpPort: port), {})
        }

        let tx = try resolveAppleTalkTransport(transport)
        let directAddr = parseDottedAppleTalk(trimmed)
        if case .etherTalk(let iface) = tx {
            let device = try await PlatformFactory.createRawEthernetDeviceAsync(
                interface: iface,
                promiscuous: true,
                enableSNAPFilter: true
            )
            let mac = try PlatformFactory.macAddress(for: iface)
            let node = AppleTalkNode(device: device, mac: mac)
            do {
                _ = try await node.start()
                let resolvedAddr: AppleTalkAddress
                if let directAddr {
                    resolvedAddr = directAddr
                } else {
                    let hosts = try await TimbuktuClient.discoverHosts(on: node, timeout: min(timeout, .seconds(3)))
                    guard let match = hosts.first(where: { $0.name.lowercased() == trimmed.lowercased() }),
                          case .appleTalk(let addr) = match.address else {
                        throw AfterTalkMCPError.invalidArgument("Timbuktu host '\(trimmed)' not found via NBP.")
                    }
                    resolvedAddr = addr
                }
                let provider = TimbuktuAppleTalkTransportProvider(node: node, hostAddress: resolvedAddr)
                return (provider, {
                    node.close()
                    device.close()
                })
            } catch {
                node.close()
                device.close()
                throw error
            }
        }

        let replySocket = UInt8.random(in: 140...240)
        let opened = try await openDatagramIO(transport: tx, replySocket: replySocket)
        do {
            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: opened.interface,
                io: opened.io,
                replySocket: replySocket,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )
            let resolvedAddr: AppleTalkAddress
            if let directAddr {
                resolvedAddr = directAddr
            } else {
                let hosts = try await TimbuktuClient.discoverHosts(
                    io: opened.io,
                    localAddress: AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: replySocket),
                    replySocket: replySocket,
                    router: discovery.router,
                    interface: opened.interface,
                    timeout: min(timeout, .seconds(3))
                )
                guard let match = hosts.first(where: { $0.name.lowercased() == trimmed.lowercased() }),
                      case .appleTalk(let addr) = match.address else {
                    throw AfterTalkMCPError.invalidArgument("Timbuktu host '\(trimmed)' not found via NBP.")
                }
                resolvedAddr = addr
            }
            let provider = TimbuktuAppleTalkIOTransportProvider(
                io: opened.io,
                localSocket: replySocket,
                hostAddress: resolvedAddr
            )
            return (provider, { await opened.io.close() })
        } catch {
            await opened.io.close()
            throw error
        }
    }

    private func parseDottedAppleTalk(_ raw: String) -> AppleTalkAddress? {
        let parts = raw.split(separator: ".")
        guard parts.count == 3,
              let net = UInt16(parts[0]),
              let node = UInt8(parts[1]),
              let sock = UInt8(parts[2]) else {
            return nil
        }
        return AppleTalkAddress(network: net, node: node, socket: sock)
    }
}

#endif // !os(WASI)
import AFPSession
