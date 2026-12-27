// CLIServerTelemetry.swift
// AfterTalkCLI
//
// Thin CLI adapter over `AfterTalkClient.TelemetryClient` for long-running
// headless `aft` server and daemon subcommands.

import AfterTalkClient

/// Shared telemetry helper for long-running headless `aft` server/daemon commands.
///
/// Only long-running servers (`afp serve`, `router start`, `print serve`, `proxy`,
/// `talk arap`/`dialin`, `macip start`, `p2p run`, `time serve`, `netboot serve`,
/// standalone `mcp`, and Linux FUSE `afp mount`) invoke this helper. Short-lived
/// one-shot CLI commands never emit telemetry.
///
/// Sends a single anonymous launch ping (`TelemetryDeck.Session.started`) and one
/// periodic heartbeat (`app.heartbeat`) every 24 hours with `surface: "cli-server"`,
/// respecting every opt-out and environment policy guard in ``TelemetryEnvironmentPolicy``.
enum CLIServerTelemetry {
    /// Runs a long-lived server operation alongside a non-blocking launch ping and
    /// 24-hour TelemetryDeck heartbeat, stopping both cleanly when `operation` exits.
    static func withHeartbeat<T>(
        interval: Duration = TelemetryClient.defaultHeartbeatInterval,
        operation: () async throws -> T
    ) async rethrows -> T {
        let client = TelemetryClient(surface: .cliServer)
        return try await client.withHeartbeat(
            interval: interval,
            surface: .cliServer,
            operation: operation
        )
    }
}
