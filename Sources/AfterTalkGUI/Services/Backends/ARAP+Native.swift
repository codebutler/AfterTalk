// ARAP+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `ARAPSharingService` (matched by `WASI/Backends/ARAP+WASI.swift`).

#if !os(WASI)

import Foundation
import ARAPServer
import AppleTalkRouter
import Logging

// MARK: - ARAPSharingService Native Backend

extension ARAPSharingService {
    static let startsAgainAtLaunch = true

    /// The server while it runs.
    var activeServer: ARAPServer? { platformRuntime as? ARAPServer }

    /// Who the activity log names for events of the server itself.
    var logLabel: String { "Server" }

    /// Where the server listens. Throws a message for the user when a setting is missing.
    func linkForStart() throws -> (serialDevicePath: String?, tcpBindHost: String, ephemeralTCPPort: UInt16) {
        let device = serialDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if enableSerial && device.isEmpty {
            throw StartProblem("Select or enter a serial device path.")
        }
        return (enableSerial ? device : nil, tcpBindHost, 0)
    }

    func startingStatus(_ configuration: ARAPServerConfiguration) -> String {
        "Starting Dial-In Server..."
    }

    /// Runs the server until the service is stopped.
    func serve(
        _ run: ServiceRunner.Run,
        configuration: ARAPServerConfiguration,
        router: AppleTalkRouter?
    ) async throws {
        let server = ARAPServer(
            configuration: configuration,
            router: router,
            onUpdate: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    guard run.isWanted else { return }
                    self?.applySnapshot(snapshot)
                }
            }
        )
        run.onStop { await server.stop() }
        try await server.start()
        let snapshot = await server.snapshot()
        try run.checkWanted()
        platformRuntime = server
        showStarted(snapshot)
        // The router may have started or stopped since.
        followRouter()
        await run.untilStopped()
    }

    func moveServer(to router: AppleTalkRouter?) async {
        await activeServer?.attachRouter(router)
    }

    func disconnectClient(id: String, message: String = "Disconnected by administrator.") async -> Bool {
        await activeServer?.disconnectClient(id: id, message: message) ?? false
    }
}

#endif
