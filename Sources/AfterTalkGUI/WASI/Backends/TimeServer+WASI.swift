// TimeServer+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly backend for `TimeServerService` backed by
// `TimeLordServer` on `WASIVirtualEnvironment.node` (`wasm0`) and
// RFC 4330 SNTP over `WASIVNetUDPSocket` (`10.0.2.1:123`).

#if os(WASI)

import Foundation
import AppleTalkCore
import TimeServer

// MARK: - TimeServerService WASI Backend (TimeLord DDP + SNTP Virtual UDP :123)

/// Answers SNTP requests (RFC 4330) on the virtual network, and counts them.
@MainActor
private final class WASISNTPResponder {
    private(set) var requests: UInt64 = 0
    private(set) var recentSyncs: [UnifiedTimeSyncRow] = []

    func answer(_ datagram: WASIVNetUDPDatagram, on socket: WASIVNetUDPSocket) {
        let now = Date()
        guard let request = SNTPPacket.parse(datagram.data),
              let reply = SNTPPacket.makeServerReply(to: request, receiveTime: now, transmitTime: now)
        else { return }
        socket.send(to: datagram.sourceHost, port: datagram.sourcePort, data: reply.encode())
        requests &+= 1
        recentSyncs.insert(
            UnifiedTimeSyncRow(
                id: "sntp-\(requests)",
                protocolLabel: "SNTP",
                clientLabel: datagram.sourceHost.isEmpty ? "10.0.2.x" : datagram.sourceHost,
                detailLabel: "NTPv\(request.version), UDP",
                timestamp: now
            ),
            at: 0
        )
        if recentSyncs.count > 50 { recentSyncs.removeLast() }
    }
}

extension TimeServerService {
    /// Used for TimeLord when the list of interfaces is empty.
    static let fallbackInterface: String? = "wasm0"

    static func problem(withInterface interface: String) -> String? {
        interface == "wasm0" ? nil : "Network Time Server on \(interface) requires the native desktop app."
    }

    /// Runs the enabled servers until the service is stopped: the AppleTalk ATP `TimeLordServer`
    /// (`<name>:TimeLord@<zone>`) on `WASIVirtualEnvironment.node` (`wasm0`) and the RFC 4330
    /// SNTP/NTP responder on `10.0.2.1:<port>` (*Inside AppleTalk, 2nd Ed.* Ch. 7 & Ch. 9; RFC 4330).
    /// One that cannot start leaves a warning, and the other one runs alone.
    func serve(
        _ run: ServiceRunner.Run,
        configuration: TimeServerServiceConfiguration,
        interface: String,
        useXPC: Bool
    ) async throws {
        // Runs last, when the names of this server are gone.
        run.onStop { WASIVirtualEnvironment.shared.triggerNBPRefresh() }

        var timeLord: TimeLordServer?
        if configuration.enableTimeLord {
            do {
                _ = try await WASIVirtualEnvironment.node.start()
                let server = TimeLordServer(
                    node: WASIVirtualEnvironment.node,
                    configuration: configuration.buildTimeLordConfiguration()
                )
                run.onStop { await server.stop() }
                let address = try await server.start()
                try run.checkWanted()
                timeLord = server
                showTimeLord(server, address: address, interface: interface)
                WASIVirtualEnvironment.shared.triggerNBPRefresh()
            } catch {
                try run.checkWanted()
                timeLordWarning = PlatinumForm.friendlyError(error)
            }
        }

        let responder = WASISNTPResponder()
        if configuration.enableSNTP {
            // The virtual network has no free port to choose from.
            let port = configuration.sntpPort == 0
                ? TimeServerServiceConfiguration.Defaults.sntpPort
                : configuration.sntpPort
            do {
                let socket = try WASIVNetUDPSocket.open(port: port)
                let answering = Task { @MainActor in
                    for await datagram in socket.incoming {
                        responder.answer(datagram, on: socket)
                    }
                }
                run.onStop {
                    answering.cancel()
                    socket.close()
                }
                showSNTP(port: port)
            } catch {
                sntpWarning = PlatinumForm.friendlyError(error)
            }
        }

        guard showStarted() else { return }
        await run.poll {
            await timeLord?.snapshot()
        } show: { snapshot in
            showActivity(timeLord: snapshot, sntpRequests: responder.requests, sntpSyncs: responder.recentSyncs)
        }
    }
}

#endif
