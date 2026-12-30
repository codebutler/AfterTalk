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

private final class ARAPWASIState {
    var server: WASIARAPServer?
}

extension ARAPSharingService {
    private var wasiState: ARAPWASIState {
        if let existing = platformRuntime as? ARAPWASIState { return existing }
        let created = ARAPWASIState()
        platformRuntime = created
        return created
    }

    private var wasiServer: WASIARAPServer? {
        get { wasiState.server }
        set { wasiState.server = newValue }
    }

    func start(attachedRouter: AppleTalkRouter? = nil, allowEphemeralPort: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let mode = selectedProtocolMode
        if mode == .ppp {
            errorMessage = WASIWebSerialError.pppUnsupportedInBrowser.localizedDescription
            return
        }
        guard enableSerial || enableTCP else {
            errorMessage = "Enable Async Serial / Modem Port and/or TCP Listener before starting."
            return
        }
        if enableSerial && !WASIWebSerialBridge.isSupported {
            errorMessage = WASIWebSerialBridge.unsupportedBrowserMessage
            statusMessage = "Dial-In Server is off."
            appendLog(
                event: "Error",
                clientLabel: "WebSerial",
                detail: WASIWebSerialBridge.unsupportedBrowserMessage,
                isError: true
            )
            return
        }

        var effectiveTCPPort: UInt16? = nil
        if enableTCP {
            if let port = parsedTCPPort {
                effectiveTCPPort = port
            } else if allowEphemeralPort && tcpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                effectiveTCPPort = ARAPServerConfiguration.Defaults.tcpPort
            } else {
                errorMessage = "Enter a valid TCP port (1–65535)."
                return
            }
        }

        guard let net = parsedNetwork else {
            errorMessage = "Enter a valid AppleTalk network number (1–65279)."
            return
        }

        let trimmedUser = registeredUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        var accounts: [ARAPUserAccount] = trimmedUser.isEmpty
            ? []
            : [ARAPUserAccount(username: trimmedUser, password: registeredPassword)]
        accounts.append(contentsOf: additionalUsers)
        guard allowGuest || !accounts.isEmpty else {
            errorMessage = Self.noAccessMessage
            return
        }
        if let message = missingPasswordMessage {
            errorMessage = message
            return
        }

        let effectiveSerialPath: String?
        if enableSerial {
            let trimmed = serialDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
            effectiveSerialPath = trimmed.isEmpty ? WASIWebSerialBridge.virtualPortPath : trimmed
        } else {
            effectiveSerialPath = nil
        }
        let resolvedModemMode: ATModemMode = modemModeOverride
            ?? (physicalModemAnswer ? .physicalModemAnswer : .nullModemEmulator)

        let serverCfg: ARAPServerConfiguration
        do {
            serverCfg = try ARAPServerConfiguration.build(
                protocolMode: mode,
                serialDevicePath: effectiveSerialPath,
                serialBaudRate: selectedBaudRate,
                serialHardwareFlowControl: hardwareFlowControl,
                tcpBindHost: "10.0.2.1",
                enableTCP: enableTCP,
                tcpPort: effectiveTCPPort,
                modemMode: resolvedModemMode,
                physicalModemInit: physicalModemInit,
                network: net,
                zone: zoneName,
                serverName: serverName,
                banner: banner,
                allowGuest: allowGuest,
                users: accounts,
                maxConnectTimeSeconds: maxConnectTimeSeconds,
                pppSubnetCIDR: pppSubnetCIDR,
                pppGatewayIP: pppGatewayIP,
                pppPoolStart: pppPoolStart,
                pppPoolEnd: pppPoolEnd,
                pppPrimaryDNS: pppPrimaryDNS,
                pppSecondaryDNS: pppSecondaryDNS,
                pppAuthMode: pppAuthMode,
                pppMRU: pppMRU,
                pppEnableICMPProxy: pppEnableICMPProxy
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        persistConfig()
        isStarting = true
        statusMessage = enableSerial
            ? "Waiting for WebSerial port selection..."
            : "Starting Dial-In TCP listener on 10.0.2.1:\(effectiveTCPPort ?? ARAPServerConfiguration.Defaults.tcpPort)..."
        let transportLabel = enableTCP && !enableSerial ? "Virtual TCP" : "WebSerial"

        let server = WASIARAPServer(
            configuration: serverCfg,
            router: attachedRouter,
            onUpdate: { [weak self] snap in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning else { return }
                    self.applySnapshot(snap)
                }
            },
            onPortClosed: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.wasiServer = nil
                    self.isStarting = false
                    self.isRunning = false
                    self.snapshot = .stopped
                    self.statusMessage = "Dial-In Server is off."
                    self.appendLog(
                        event: "Stopped",
                        clientLabel: transportLabel,
                        detail: "Dial-In transport closed."
                    )
                }
            }
        )
        self.wasiServer = server

        serviceTask = Task { @MainActor [weak self] in
            do {
                try await server.start()
                let snap = await server.snapshot()
                guard let self, self.wasiServer === server else {
                    await server.stop()
                    return
                }
                self.isStarting = false
                self.isRunning = true
                self.applySnapshot(snap)
                self.appendLog(
                    event: "Started",
                    clientLabel: transportLabel,
                    detail: self.statusMessage
                )
            } catch is CancellationError {
                await server.stop()
            } catch {
                guard let self, self.wasiServer === server else { return }
                self.isStarting = false
                self.isRunning = false
                self.wasiServer = nil
                self.snapshot = .stopped
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Dial-In Server is off."
                self.appendLog(
                    event: "Error",
                    clientLabel: transportLabel,
                    detail: error.localizedDescription,
                    isError: true
                )
            }
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        let wasRunning = isRunning || isStarting
        serviceTask?.cancel()
        serviceTask = nil
        let running = wasiServer
        wasiServer = nil
        isStarting = false
        isRunning = false
        snapshot = .stopped
        lastClientPhases.removeAll()
        lastClientLabels.removeAll()
        selectedClientIndex = -1
        statusMessage = "Dial-In Server is off."
        if wasRunning {
            appendLog(event: "Stopped", clientLabel: "WebSerial", detail: "Dial-In Server stopped.")
        }
        if let running {
            Task { await running.stop() }
        }
    }

    func disconnectClient(id: String, message: String = "Disconnected by administrator.") async -> Bool {
        guard let running = wasiServer else { return false }
        return await running.disconnectClient(id: id, message: message)
    }
}

#endif
