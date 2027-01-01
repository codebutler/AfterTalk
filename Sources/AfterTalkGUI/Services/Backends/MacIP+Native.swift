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

extension MacIPGatewayService {
    func start(on networks: AppleTalkNetworks) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let config: MacIPGatewayConfiguration
        do {
            config = try MacIPGatewayConfiguration.build(
                gatewayName: computerName(),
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
                serviceTCPPorts: hostPortsProvider?() ?? []
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        gatewayName = config.gatewayName
        autoStart = true
        persistConfig()

        run(gatewayIP: config.gatewayIP, startingStatus: "Starting \"\(config.gatewayName)\"...") { [self] run in
            let gateway = MacIPGateways(on: networks, configuration: config)
            run.onStop { await gateway.stop() }
            try await gateway.start()
            try run.checkWanted()
            showStarted(gatewayIP: config.gatewayIP) { await gateway.snapshot() }
            await run.poll { await gateway.snapshot() } show: { applySnapshot($0) }
        }
    }
}

#endif
