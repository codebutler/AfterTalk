// DaemonNetworks.swift
// AfterTalkDaemon

#if !os(WASI)
import AFPSession
import AppleTalkCore
import Shared
import Utilities

/// The AppleTalk networks of the daemon. Services on the same network share one node and one connection,
/// so that several can use one serial port or tunnel.
final class DaemonNetworks: @unchecked Sendable {
    private let mode: RuntimeMode
    private let lock = PlatformLock()
    private var all: AppleTalkNetworks?
    private var chosen: [String: AppleTalkNetworks] = [:]

    init(mode: RuntimeMode) { self.mode = mode }

    /// The network that `transport` leads to, or all networks of this computer without one.
    func networks(_ transport: NetworkTransport?, receiveInterface: String?) throws -> AppleTalkNetworks {
        try lock.withLock {
            guard let transport else {
                let networks = all ?? .all(mode: mode)
                all = networks
                return networks
            }
            let key = "\(transport.appleTalkInterface ?? "")|\(receiveInterface ?? "")"
            if let networks = chosen[key] { return networks }
            let networks = try AppleTalkNetworks.only(transport, mode: mode, receiveInterface: receiveInterface)
            chosen[key] = networks
            return networks
        }
    }
}
#endif
