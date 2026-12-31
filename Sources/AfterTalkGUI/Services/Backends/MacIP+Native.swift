// MacIP+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `MacIPGatewayService` (matched by `WASI/Backends/MacIP+WASI.swift`).

#if !os(WASI)

import Foundation
import AFPSession
import AppleTalkCore
import Logging
import MacIPGateway

// MARK: - MacIPGatewayService Native Backend

private final class MacIPGatewayNativeState {
    var gateway: MacIPGateway?
}

extension MacIPGatewayService {
    private var nativeState: MacIPGatewayNativeState {
        if let existing = platformRuntime as? MacIPGatewayNativeState { return existing }
        let created = MacIPGatewayNativeState()
        platformRuntime = created
        return created
    }

    var gateway: MacIPGateway? {
        get { nativeState.gateway }
        set { nativeState.gateway = newValue }
    }

    func start(availableInterfaces: [String], useXPC: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
        } else if let first = validInterfaces.first {
            interfaceName = first
            selectedInterface = first
        } else {
            errorMessage = "No active network interface is available."
            return
        }

        let config: MacIPGatewayConfiguration
        do {
            config = try MacIPGatewayConfiguration.build(
                gatewayName: gatewayName,
                zone: zone,
                subnetCIDR: subnetCIDR,
                gatewayIP: gatewayIPOverride.isEmpty ? nil : gatewayIPOverride,
                poolStart: poolStart.isEmpty ? nil : poolStart,
                poolEnd: poolEnd.isEmpty ? nil : poolEnd,
                dnsServer: dnsServer,
                secondaryDNSServer: secondaryDNSServer.isEmpty ? nil : secondaryDNSServer,
                socket: socket,
                mtu: mtu,
                leaseDuration: leaseDuration,
                enableICMPProxy: enableICMPProxy,
                additionalHostPorts: hostPortsProvider?() ?? []
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        autoStart = true
        persistConfig()

        let ifaceLabel = NetworkInterfaceDisplay.shortLabel(for: interfaceName)
        isStarting = true
        gatewayIPDisplay = config.gatewayIP.description
        statusMessage = "Starting \"\(config.gatewayName)\" on \(ifaceLabel)..."

        let io: any AppleTalkDatagramIO
        do {
            let transport = try AppleTalkDatagramOpener.resolveTransport(interface: interfaceName)
            let mode: RuntimeMode
            #if os(macOS)
            mode = useXPC ? .xpc : .standalone
            #else
            _ = useXPC
            mode = .standalone
            #endif
            io = try AppleTalkDatagramOpener.make(
                transport: transport,
                mode: mode,
                replySocket: config.socket,
                isServerNode: true
            ).io
        } catch {
            isStarting = false
            errorMessage = error.localizedDescription
            return
        }

        runToken &+= 1
        let myToken = runToken
        let priorStop = pendingStopTask

        gatewayTask = Task { @MainActor [weak self] in
            if let priorStop {
                await priorStop.value
            }
            guard let self, self.runToken == myToken, !Task.isCancelled else {
                await io.close()
                return
            }
            let gw = MacIPGateway(
                io: io,
                interface: interfaceName,
                ownsIO: true,
                configuration: config
            )
            self.gateway = gw
            do {
                let bound = try await gw.start()
                guard self.runToken == myToken, !Task.isCancelled else {
                    throw CancellationError()
                }
                self.isStarting = false
                self.isRunning = true
                self.boundInterface = interfaceName
                self.boundAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                self.gatewayIPDisplay = config.gatewayIP.description
                self.statusMessage = "Active on \(ifaceLabel), \(self.boundAddress)"

                while !Task.isCancelled && self.runToken == myToken && self.isRunning {
                    let snap = await gw.snapshot()
                    guard !Task.isCancelled, self.runToken == myToken, self.isRunning else { break }
                    self.applySnapshot(snap)
                    try? await Task.sleep(for: .milliseconds(500))
                }
            } catch is CancellationError {
                // Normal stop
            } catch {
                if self.runToken == myToken {
                    self.errorMessage = PlatinumForm.friendlyError(error)
                }
            }

            await gw.stop()
            guard self.runToken == myToken else { return }
            self.gateway = nil
            self.isStarting = false
            self.isRunning = false
            self.boundInterface = ""
            self.boundAddress = ""
            self.leases = []
            self.activeTCPConnections = 0
            self.activeUDPFlows = 0
            self.totalPacketsRx = 0
            self.totalPacketsTx = 0
            self.totalBytesRx = 0
            self.totalBytesTx = 0
            if self.errorMessage.isEmpty {
                self.statusMessage = "MacIP Gateway is off."
            } else {
                self.statusMessage = "MacIP Gateway stopped."
            }
        }
    }

    func stop(persistStop: Bool = true) {
        runToken &+= 1
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || gateway != nil else {
            statusMessage = "MacIP Gateway is off."
            return
        }
        statusMessage = "Stopping MacIP Gateway..."
        isRunning = false
        isStarting = false
        gatewayTask?.cancel()
        gatewayTask = nil
        if let active = gateway {
            gateway = nil
            pendingStopTask = Task { await active.stop() }
        }
        leases = []
        activeTCPConnections = 0
        activeUDPFlows = 0
    }
}

#endif
