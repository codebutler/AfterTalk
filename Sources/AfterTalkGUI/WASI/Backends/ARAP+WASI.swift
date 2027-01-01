// ARAP+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly backend for `ARAPSharingService` backed by
// `WASIARAPServer` (WebSerial + Virtual TCP dial-in).

#if os(WASI)

import Foundation
import ARAPServer
import AppleTalkRouter

// MARK: - ARAPSharingService WASI Backend (WebSerial)

extension ARAPSharingService {
    /// The browser only opens a serial port after a click.
    static let startsAgainAtLaunch = false

    /// Who the activity log names for events of the server itself.
    var logLabel: String { enableTCP && !enableSerial ? "Virtual TCP" : "WebSerial" }

    /// Where the server listens. Throws a message for the user when the browser can't do it.
    func linkForStart() throws -> (serialDevicePath: String?, tcpBindHost: String, ephemeralTCPPort: UInt16) {
        guard selectedProtocolMode != .ppp else { throw WASIWebSerialError.pppUnsupportedInBrowser }
        var device: String?
        if enableSerial {
            guard WASIWebSerialBridge.isSupported else {
                let message = WASIWebSerialBridge.unsupportedBrowserMessage
                appendLog(event: "Error", clientLabel: "WebSerial", detail: message, isError: true)
                throw StartProblem(message)
            }
            let entered = serialDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
            device = entered.isEmpty ? WASIWebSerialBridge.virtualPortPath : entered
        }
        // The virtual network has no free port to choose from.
        return (device, "10.0.2.1", ARAPServerConfiguration.Defaults.tcpPort)
    }

    func startingStatus(_ configuration: ARAPServerConfiguration) -> String {
        enableSerial
            ? "Waiting for WebSerial port selection..."
            : "Starting Dial-In TCP listener on 10.0.2.1:\(configuration.tcpPort ?? ARAPServerConfiguration.Defaults.tcpPort)..."
    }

    /// Runs the server until the service is stopped or the serial port is closed.
    func serve(
        _ run: ServiceRunner.Run,
        configuration: ARAPServerConfiguration,
        router: AppleTalkRouter?
    ) async throws {
        let server = WASIARAPServer(
            configuration: configuration,
            router: router,
            onUpdate: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    guard let self, run.isWanted, self.isRunning else { return }
                    self.applySnapshot(snapshot)
                }
            },
            onPortClosed: {
                Task { @MainActor in run.end() }
            }
        )
        run.onStop { await server.stop() }
        try await server.start()
        let snapshot = await server.snapshot()
        try run.checkWanted()
        platformRuntime = server
        showStarted(snapshot)
        await run.untilStopped()
    }

    /// The browser's server stays with the router it was started with.
    func moveServer(to router: AppleTalkRouter?) async {}

    func disconnectClient(id: String, message: String = "Disconnected by administrator.") async -> Bool {
        await (platformRuntime as? WASIARAPServer)?.disconnectClient(id: id, message: message) ?? false
    }
}

#endif
