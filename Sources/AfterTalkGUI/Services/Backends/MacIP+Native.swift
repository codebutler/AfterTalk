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
import Shared

// MARK: - MacIPGatewayService Native Backend

extension MacIPGatewayService {
    func start(on networks: AppleTalkNetworks) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let config: MacIPGatewayConfiguration
        do {
            let range = connectsDirectly ? try MacIPDirectSettings.bounds(ofRange: directRange) : nil
            config = try MacIPGatewayConfiguration.build(
                gatewayName: computerName(),
                zone: zone,
                subnetCIDR: connectsDirectly ? nil : subnetCIDR,
                gatewayIP: gatewayIPOverride.isEmpty ? nil : gatewayIPOverride,
                poolStart: connectsDirectly ? range?.start : poolStart.isEmpty ? nil : poolStart,
                poolEnd: connectsDirectly ? range?.end : poolEnd.isEmpty ? nil : poolEnd,
                dnsServer: connectsDirectly ? nil : dnsServer,
                secondaryDNSServer: secondaryDNSServer.isEmpty ? nil : secondaryDNSServer,
                socket: socket,
                mtu: mtu,
                leaseDuration: leaseDuration,
                enableICMPProxy: enableICMPProxy,
                serviceTCPPorts: hostPortsProvider?() ?? [],
                direct: connectsDirectly
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        gatewayName = config.gatewayName
        autoStart = true
        persistConfig()

        run(gatewayIP: config.direct == nil ? config.gatewayIP : nil, startingStatus: "Starting \"\(config.gatewayName)\"...") { [self] run in
            let gateway = MacIPGateways(on: networks, configuration: config, openPort: { interface in
                let useXPC = await MainActor.run { self.usesHelper?(interface) ?? false }
                return try await LANPorts.open(interface, mode: RuntimeMode(useXPC: useXPC))
            })
            run.onStop { await gateway.stop() }
            try await gateway.start()
            try run.checkWanted()
            showStarted(gatewayIP: await gateway.snapshot().gatewayIP) { await gateway.snapshot() }
            await run.poll { await gateway.snapshot() } show: { applySnapshot($0) }
        }
    }
}

#endif
