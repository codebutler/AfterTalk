// AppState+ServiceNetworks.swift
// AfterTalkGUI
//
// The networks that all services of the app run on.

import AFPSession
import AppleTalkCore
import Shared

extension AppState {
    /// Follows the networks that are on in Settings > Network, for all services.
    static func makeServiceNetworks(for app: @escaping @MainActor @Sendable () -> AppState?) -> AppleTalkNetworks {
        #if os(WASI)
        // The browser has one network, which its services use directly.
        AppleTalkNetworks(find: { [] }, make: { _ in throw CancellationError() })
        #else
        AppleTalkNetworks(
            find: {
                let ethernet = AppleTalkNetworks.ethernetInterfaces()
                return await MainActor.run {
                    guard let links = app()?.links else { return [] }
                    links.useInterfaces(ethernet)
                    return links.enabledNetworks
                }
            },
            make: { interface in
                let useXPC = await MainActor.run { app()?.shouldUseHelper(forInterface: interface) ?? false }
                return try AppleTalkNetwork(
                    transport: AppleTalkDatagramOpener.resolveTransport(interface: interface),
                    mode: RuntimeMode(useXPC: useXPC)
                )
            }
        )
        #endif
    }
}
