// MacIP+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly backend for `MacIPGatewayService` bridging AppleTalk
// DDP Type 22 (`IPGATEWAY`) onto `VirtualTCPIPRouter` (`10.0.2.1/24`).

#if os(WASI)

import Foundation
import AppleTalkCore
import MacIPGateway

// MARK: - MacIPGatewayService WASI Backend (AppleTalk DDP Type 22 <-> VirtualTCPIPRouter)

private final class WASIMacIPRuntime {
    var gateway: MacIPGateway?
}

extension MacIPGatewayService {
    func start(availableInterfaces: [String], useXPC: Bool = false) {
        _ = (availableInterfaces, useXPC)
        guard !isRunning && !isStarting else { return }

        // Default cleanly to the virtual LAN subnet `10.0.2.0/24` (pool `10.0.2.200–10.0.2.240`,
        // gateway & DNS `10.0.2.1`) so MacIP Classic Macs talk directly to `VirtualTCPIPRouter`
        // without colliding with DHCP (`10.0.2.100–10.0.2.199`).
        let effectiveCIDR = subnetCIDR.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "10.0.2.0/24"
            : subnetCIDR
        let effectivePoolStart = poolStart.isEmpty && effectiveCIDR == "10.0.2.0/24" ? "10.0.2.200" : poolStart
        let effectivePoolEnd = poolEnd.isEmpty && effectiveCIDR == "10.0.2.0/24" ? "10.0.2.240" : poolEnd
        let effectiveDNS = dnsServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "10.0.2.1" : dnsServer

        let config: MacIPGatewayConfiguration
        do {
            config = try MacIPGatewayConfiguration.build(
                gatewayName: gatewayName,
                zone: zone,
                subnetCIDR: effectiveCIDR,
                gatewayIP: gatewayIPOverride.isEmpty ? nil : gatewayIPOverride,
                poolStart: effectivePoolStart.isEmpty ? nil : effectivePoolStart,
                poolEnd: effectivePoolEnd.isEmpty ? nil : effectivePoolEnd,
                dnsServer: effectiveDNS,
                secondaryDNSServer: secondaryDNSServer.isEmpty ? nil : secondaryDNSServer,
                socket: socket,
                mtu: mtu,
                leaseDuration: leaseDuration,
                enableICMPProxy: enableICMPProxy
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        isStarting = true
        errorMessage = ""
        statusMessage = "Registering IPGATEWAY on wasm0 (\(config.gatewayIP))..."

        let runtime = WASIMacIPRuntime()
        platformRuntime = runtime

        gatewayTask?.cancel()
        gatewayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let hosts = WASIMacIPHosts()
            let gw = MacIPGateway(
                node: WASIVirtualEnvironment.node,
                interfaceName: "wasm0",
                configuration: config,
                hostnameResolver: { name in
                    ["aftertalk.internal", "gateway.internal", "aftertalk"].contains(name.lowercased())
                        ? config.gatewayIP : nil
                },
                onEvent: { hosts.update(for: $0) },
                uplink: { WASIMacIPUplink(hosts: hosts, send: $0) }
            )
            runtime.gateway = gw
            do {
                let bound = try await gw.start()
                guard !Task.isCancelled else {
                    await gw.stop()
                    return
                }
                self.isStarting = false
                self.isRunning = true
                self.boundInterface = "wasm0"
                self.boundAddress = "\(bound.network).\(bound.node).\(bound.socket)"
                self.gatewayIPDisplay = config.gatewayIP.description
                self.errorMessage = ""
                self.statusMessage = "Active on wasm0, \(bound.network).\(bound.node).\(bound.socket), \(config.gatewayIP)"
                self.persistConfig()
                while !Task.isCancelled {
                    self.applySnapshot(await gw.snapshot())
                    try? await Task.sleep(for: .milliseconds(500))
                }
            } catch {
                self.isStarting = false
                self.isRunning = false
                self.errorMessage = error.localizedDescription
                self.statusMessage = "MacIP Gateway failed to start."
            }
        }
    }

    func stop(persistStop: Bool = true) {
        gatewayTask?.cancel()
        gatewayTask = nil
        let gw = (platformRuntime as? WASIMacIPRuntime)?.gateway
        platformRuntime = nil
        isRunning = false
        isStarting = false
        boundInterface = ""
        boundAddress = ""
        errorMessage = ""
        statusMessage = "MacIP Gateway is off."
        if persistStop {
            autoStart = false
            persistConfig()
        }
        if let gw {
            Task { await gw.stop() }
        }
    }
}

#endif
