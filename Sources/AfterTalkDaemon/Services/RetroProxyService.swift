// RetroProxyService.swift
// AfterTalkDaemon

#if !os(WASI)

import RetroProxy

/// The web proxy for old browsers, and the TLS bridge for old mail and chat programs.
final class RetroProxyService: ManagedService {
    static let kind = DaemonServiceKind.retroProxy

    let id: String
    /// The ports in the settings that the service was started with.
    private let configuredPorts: [UInt16]
    private let http: RetroHTTPProxyServer?
    private let tls: RetroTLSBridgeServer?
    private let log: RetroProxyLogBuffer

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let parsed = try DaemonServiceConfigParser.parseRetroProxy(start.config)
        let log = RetroProxyLogBuffer(capacity: RetroProxyDefaults.logBufferCapacity)
        id = start.id
        configuredPorts = Self.macPorts(in: start.config)
        self.log = log
        if parsed.enableHTTP {
            let server = RetroHTTPProxyServer(configuration: parsed.httpConfig, logBuffer: log)
            parts.add { await server.stop() }
            _ = try await server.start()
            http = server
        } else {
            http = nil
        }
        if parsed.enableTLS {
            let server = RetroTLSBridgeServer(logBuffer: log)
            parts.add { await server.stop() }
            _ = try await server.start(rules: parsed.tlsRules)
            tls = server
        } else {
            tls = nil
        }
    }

    static func macPorts(in config: [String: DaemonValue]) -> [UInt16] {
        guard let parsed = try? DaemonServiceConfigParser.parseRetroProxy(config) else { return [] }
        return (parsed.enableHTTP ? [parsed.httpConfig.port] : [])
            + (parsed.enableTLS ? parsed.tlsRules.map(\.localPort) : [])
    }

    var macPorts: [UInt16] { get async { configuredPorts } }

    func status() async -> DaemonValue {
        var httpStatus: (config: RetroHTTPProxyConfiguration, stats: RetroHTTPProxyStats)?
        if let http { httpStatus = (await http.configuration, await http.stats()) }
        return DaemonServiceSnapshots.encodeRetroProxySnapshot(
            http: httpStatus, tls: await tls?.stats(), log: log.snapshot(), serviceID: id
        )
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        switch action.name {
        case "clear_log":
            log.clear()
            return answer(["action": "clear_log", "ok": true])
        case "get_logs":
            let limit = min(200, max(1, action.params["limit"]?.intValue ?? 50))
            let entries = log.snapshot().suffix(limit).map(DaemonServiceSnapshots.encodeRetroLogEntry)
            return answer(["count": .int(entries.count), "logs": .array(entries)])
        case "update_config":
            try await updateConfig(action.params)
            return await status()
        default:
            return nil
        }
    }

    private func updateConfig(_ params: [String: DaemonValue]) async throws {
        guard let http else {
            throw DaemonError.operationFailed("HTTP proxy is not running on service '\(id)'.")
        }
        let current = await http.configuration
        let new = try DaemonServiceConfigParser.parseRetroProxy(params).httpConfig
        try await http.updateConfiguration(RetroHTTPProxyConfiguration(
            bindHost: current.bindHost,
            port: current.port,
            transformMode: params["mode"] != nil || params["transform_mode"] != nil ? new.transformMode : current.transformMode,
            upgradeHTTPToHTTPS: params["upgrade_http_to_https"]?.boolValue ?? current.upgradeHTTPToHTTPS,
            waybackDate: params["wayback_date"] != nil ? new.waybackDate : current.waybackDate,
            transcodeModernImages: params["transcode_modern_images"]?.boolValue ?? current.transcodeModernImages,
            maxImageWidth: params["max_image_width"]?.intValue ?? current.maxImageWidth,
            allowInsecureUpstreamTLS: params["allow_insecure_upstream_tls"]?.boolValue ?? current.allowInsecureUpstreamTLS,
            maxBodyBytes: params["max_body_bytes"]?.intValue ?? current.maxBodyBytes,
            connectTimeoutSeconds: params["connect_timeout_seconds"]?.intValue ?? current.connectTimeoutSeconds,
            waybackBaseURL: params["wayback_base_url"] != nil ? new.waybackBaseURL : current.waybackBaseURL
        ))
    }

    static func performWithoutService(_ action: ServiceAction) async throws -> DaemonValue? {
        guard action.name == "list_presets" else { return nil }
        return .object(["presets": .array(TLSBridgePreset.allCases.map { preset in
            let rule = preset.makeRule()
            return .object([
                "id": .string(preset.rawValue),
                "display_name": .string(preset.displayName),
                "local_port": .int(Int(rule.localPort)),
                "remote_host": .string(rule.remoteHost),
                "remote_port": .int(Int(rule.remotePort)),
                "starttls": .string(rule.startTLS.rawValue),
            ])
        })])
    }
}

#endif
