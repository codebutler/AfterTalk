// RetroProxyService+MCP.swift
// AfterTalkGUI

import AfterTalkDaemon
import AfterTalkMCP
import MCP
import RetroProxy

extension RetroProxyService: MCPService {
    var mcpName: String { "retro_proxy" }
    var mcpKind: String { "retro_proxy" }

    /// Assistants start the HTTP proxy only, so the TLS bridge alone doesn't count.
    var isOnForMCP: Bool { isHTTPRunning }
    var errorMessage: String { httpErrorMessage.isEmpty ? tlsErrorMessage : httpErrorMessage }
    func startForMCP(in app: AppState) {
        if !isHTTPRunning && !isHTTPStarting { startHTTPProxy() }
    }

    func stopForMCP(graceSeconds: Int?, message: String?) async -> Bool {
        await stopAllAndWait()
        return true
    }

    func mcpStatus() async -> DaemonValue? {
        var http: (config: RetroHTTPProxyConfiguration, stats: RetroHTTPProxyStats)?
        if let server = httpServer { http = (await server.configuration, await server.stats()) }
        return DaemonServiceSnapshots.encodeRetroProxySnapshot(
            http: http,
            tls: await tlsServer?.stats(),
            log: logBuffer.snapshot(),
            serviceID: mcpID
        )
    }

    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value? {
        switch call.action {
        case "list_presets":
            return try await call.performStandalone()
        case "update_config":
            try await updateConfig(call.params)
            return try await call.status()
        case "clear_log":
            await clearLog()
            return ["service_id": .string(call.serviceID), "action": "clear_log", "ok": true]
        case "get_logs":
            let limit = min(200, max(1, call.params["limit"]?.intValue ?? 50))
            let entries = await logBufferSnapshot(limit: limit).map(DaemonServiceSnapshots.encodeRetroLogEntry)
            let answer: DaemonValue = [
                "service_id": .string(call.serviceID), "count": .int(entries.count), "logs": .array(entries),
            ]
            return answer.toMCPValue()
        default:
            return nil
        }
    }

    private nonisolated func updateConfig(_ params: [String: MCP.Value]) async throws {
        let parsed = try MCPServiceConfigParser.parseRetroProxy(params).httpConfig
        let hasMode = params["mode"] != nil || params["transform_mode"] != nil
        try await updateLiveHTTPConfiguration(
            mode: hasMode ? parsed.transformMode : nil,
            upgradeHTTPToHTTPS: params["upgrade_http_to_https"]?.boolValue,
            transcodeModernImages: params["transcode_modern_images"]?.boolValue,
            maxImageWidth: params["max_image_width"]?.intValue,
            waybackDate: params["wayback_date"] != nil ? parsed.waybackDate : nil,
            allowInsecureUpstreamTLS: params["allow_insecure_upstream_tls"]?.boolValue,
            maxBodyBytes: params["max_body_bytes"]?.intValue,
            connectTimeoutSeconds: params["connect_timeout_seconds"]?.intValue,
            waybackBaseURL: params["wayback_base_url"] != nil ? parsed.waybackBaseURL : nil
        )
    }
}
