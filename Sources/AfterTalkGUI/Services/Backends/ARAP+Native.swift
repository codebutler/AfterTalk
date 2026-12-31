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

private final class ARAPNativeState {
    var server: ARAPServer?
    /// Shutdown still in progress. A new server waits for it, because the old one may hold the TCP
    /// port or serial device until then.
    var stoppingTask: Task<Void, Never>?
}

extension ARAPSharingService {
    private var nativeState: ARAPNativeState {
        if let existing = platformRuntime as? ARAPNativeState { return existing }
        let created = ARAPNativeState()
        platformRuntime = created
        return created
    }

    var server: ARAPServer? {
        get { nativeState.server }
        set { nativeState.server = newValue }
    }

    var activeServer: ARAPServer? {
        server
    }

    func start(attachedRouter: AppleTalkRouter? = nil, allowEphemeralPort: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let mode = selectedProtocolMode
        let trimmedSerial = serialDevicePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enableSerial || enableTCP else {
            errorMessage = "Enable a serial port and/or TCP listener before starting."
            return
        }
        if enableSerial && trimmedSerial.isEmpty {
            errorMessage = "Select or enter a serial device path."
            return
        }
        var effectiveTCPPort: UInt16? = nil
        if enableTCP {
            if let port = parsedTCPPort {
                effectiveTCPPort = port
            } else if allowEphemeralPort && tcpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                effectiveTCPPort = 0
            } else {
                errorMessage = "Enter a valid TCP port (1–65535)."
                return
            }
        }
        let net = parsedNetwork ?? ARAPServerConfiguration.Defaults.network
        if mode != .ppp && parsedNetwork == nil {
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

        let resolvedModemMode: ATModemMode = modemModeOverride
            ?? (physicalModemAnswer ? .physicalModemAnswer : .nullModemEmulator)
        let serverCfg: ARAPServerConfiguration
        do {
            serverCfg = try ARAPServerConfiguration.build(
                protocolMode: mode,
                serialDevicePath: enableSerial ? trimmedSerial : nil,
                serialBaudRate: selectedBaudRate,
                serialHardwareFlowControl: hardwareFlowControl,
                tcpBindHost: tcpBindHost,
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
                pppEnableICMPProxy: pppEnableICMPProxy,
                pppAdditionalHostPorts: hostPortsProvider?() ?? []
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()
        runToken &+= 1
        let myToken = runToken
        isStarting = true
        statusMessage = "Starting Dial-In Server..."

        let arapServer = ARAPServer(
            configuration: serverCfg,
            router: attachedRouter,
            onUpdate: { [weak self] snap in
                Task { @MainActor [weak self] in
                    guard let self, self.runToken == myToken else { return }
                    self.applySnapshot(snap)
                }
            }
        )
        self.server = arapServer

        let previousStop = nativeState.stoppingTask
        serviceTask = Task { [weak self] in
            await previousStop?.value
            do {
                try Task.checkCancellation()
                try await arapServer.start()
                let stillActive = await MainActor.run { [weak self] in
                    guard let self else { return false }
                    return self.runToken == myToken && !Task.isCancelled
                }
                guard stillActive else {
                    await arapServer.stop()
                    return
                }
                let snap = await arapServer.snapshot()
                await MainActor.run {
                    guard let self, self.runToken == myToken, !Task.isCancelled else { return }
                    self.isStarting = false
                    self.isRunning = true
                    self.applySnapshot(snap)
                    self.appendLog(
                        event: "Started",
                        clientLabel: "Server",
                        detail: self.statusMessage
                    )
                }
            } catch {
                await arapServer.stop()
                await MainActor.run {
                    guard let self, self.runToken == myToken else { return }
                    self.isStarting = false
                    self.isRunning = false
                    self.server = nil
                    if !(error is CancellationError) {
                        self.errorMessage = error.localizedDescription
                        self.statusMessage = "Dial-In Server failed to start."
                        self.appendLog(
                            event: "Error",
                            clientLabel: "Server",
                            detail: error.localizedDescription,
                            isError: true
                        )
                    }
                }
            }
        }
    }

    func stop(persistStop: Bool = true) {
        runToken &+= 1
        if persistStop {
            autoStart = false
            persistConfig()
        }
        let wasRunning = isRunning || isStarting
        serviceTask?.cancel()
        serviceTask = nil
        let running = server
        server = nil
        isStarting = false
        isRunning = false
        snapshot = .stopped
        selectedClientIndex = -1
        lastClientPhases.removeAll()
        lastClientLabels.removeAll()
        statusMessage = "Dial-In Server is off."
        if wasRunning {
            appendLog(event: "Stopped", clientLabel: "Server", detail: "Dial-In Server stopped.")
        }

        if let running {
            let previousStop = nativeState.stoppingTask
            nativeState.stoppingTask = Task {
                await previousStop?.value
                await running.stop()
            }
        }
    }

    func disconnectClient(id: String, message: String = "Disconnected by administrator.") async -> Bool {
        guard let activeServer else { return false }
        return await activeServer.disconnectClient(id: id, message: message)
    }
}

#endif
