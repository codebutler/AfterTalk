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
                serviceTCPPorts: hostPortsProvider?() ?? []
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        autoStart = true
        persistConfig()

        let ifaceLabel = NetworkInterfaceDisplay.shortLabel(for: interfaceName)
        run(
            gatewayIP: config.gatewayIP,
            startingStatus: "Starting \"\(config.gatewayName)\" on \(ifaceLabel)..."
        ) { [self] run in
            let io = try PlatformBridge.makeAppleTalkIO(
                interface: interfaceName,
                useXPC: useXPC,
                replySocket: config.socket,
                isServerNode: true
            ).io
            run.onStop { await io.close() }
            let gateway = MacIPGateway(io: io, interface: interfaceName, ownsIO: true, configuration: config)
            run.onStop { await gateway.stop() }
            let bound = try await gateway.start()
            try run.checkWanted()
            showStarted(
                gateway,
                address: bound,
                gatewayIP: config.gatewayIP,
                interface: interfaceName,
                status: "Active on \(ifaceLabel), \(bound.network).\(bound.node).\(bound.socket)"
            )
            await run.poll { await gateway.snapshot() } show: { applySnapshot($0) }
        }
    }
}

#endif
