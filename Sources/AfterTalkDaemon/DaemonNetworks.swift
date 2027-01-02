// DaemonNetworks.swift
// AfterTalkDaemon

#if !os(WASI)
import AFPSession
import AppleTalkCore
import Shared
import Utilities

/// The AppleTalk networks of the daemon. Services on the same network share one node and one connection,
/// so that several can use one serial port or tunnel.
final class DaemonNetworks: Sendable {
    private let mode: RuntimeMode
    /// What is open: all networks of this computer, and single ones by name.
    private struct Opened {
        var all: AppleTalkNetworks?
        var chosen: [String: AppleTalkNetworks] = [:]
    }

    private let opened = Locked(Opened())

    init(mode: RuntimeMode) { self.mode = mode }

    /// The network that `transport` leads to, or all networks of this computer without one.
    func networks(_ transport: NetworkTransport?, receiveInterface: String?) throws -> AppleTalkNetworks {
        try opened.withLock { opened in
            guard let transport else {
                let networks = opened.all ?? .all(mode: mode)
                opened.all = networks
                return networks
            }
            let key = "\(transport.appleTalkInterface ?? "")|\(receiveInterface ?? "")"
            if let networks = opened.chosen[key] { return networks }
            let networks = try AppleTalkNetworks.only(transport, mode: mode, receiveInterface: receiveInterface)
            opened.chosen[key] = networks
            return networks
        }
    }
}
#endif
