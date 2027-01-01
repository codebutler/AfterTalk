// P2PManager+RouterPorts.swift
// AppleTalkP2P
//
// Native part of the LAN bridge: moves peer sessions on and off the router, safely against a
// disconnect, a stop or a router change that happens meanwhile.

#if !os(WASI)
import AppleTalkRouter
import Foundation

extension P2PManager {
    /// Only peers that may reach the local Macs need the router; without one there is no bridge.
    var wantsAutoBridge: Bool {
        linksToPeers && trustStore.trustedPeers.contains { $0.permissions.allowRouterBridge }
    }

    func makeAutoBridgeRouter(_ config: AppleTalkRouterConfig) async throws -> P2PAutoBridgeRouter {
        P2PAutoBridgeRouter(router: try await autoLANBridgeRouterFactory(config))
    }

    /// Attaches a `P2PRouterPort` to `router`, registering it in `trackedRouterPorts` before
    /// any suspension so a concurrent `disconnectPeer`, `attachRouter`, or `stop()` can
    /// immediately detach it from `router` even if `router.attachPort` has already added the
    /// port to `router.activePorts` before returning to this actor.
    func attachPeerRouterPort(
        _ port: P2PRouterPort,
        forPeerKey key: String,
        to router: AppleTalkRouter,
        generation: SessionGeneration
    ) async -> Bool {
        guard isCurrent(generation, for: key),
              effectiveRouter === router else {
            return false
        }

        trackedRouterPorts[port.id] = TrackedRouterPort(peerKey: key, port: port, router: router)
        await port.updateGameLobbySockets(activeGameLobbySockets)

        guard isCurrent(generation, for: key),
              effectiveRouter === router,
              trackedRouterPorts[port.id]?.port === port else {
            if trackedRouterPorts[port.id]?.port === port {
                trackedRouterPorts.removeValue(forKey: port.id)
            }
            return false
        }

        do {
            try await router.attachPort(port)
        } catch {
            if trackedRouterPorts[port.id]?.port === port {
                trackedRouterPorts.removeValue(forKey: port.id)
            }
            return false
        }

        guard isCurrent(generation, for: key),
              effectiveRouter === router,
              trackedRouterPorts[port.id]?.port === port else {
            await detachPeerRouterPort(port, fallbackRouter: router)
            return false
        }
        // The service can now see the router's cable ranges; keep its aliases clear of them.
        await datagramService.refreshPeerMappings(peerID: key)
        return true
    }

    /// Takes `port` off the router, but not the port of a newer link to the same peer, which has the same ID there.
    func detachPeerRouterPort(_ port: P2PRouterPort, fallbackRouter: AppleTalkRouter? = nil) async {
        let tracked = trackedRouterPorts[port.id]
        if let tracked {
            guard tracked.port === port else { return }
            trackedRouterPorts.removeValue(forKey: port.id)
        }
        await (tracked?.router ?? fallbackRouter ?? effectiveRouter)?.detachPort(id: port.id)
    }

    func detachTrackedRouterPorts(forPeerKey key: String) async {
        let matching = trackedRouterPorts.values.filter { $0.peerKey == key }
        for entry in matching {
            trackedRouterPorts.removeValue(forKey: entry.port.id)
        }
        for entry in matching {
            await entry.router.detachPort(id: entry.port.id)
        }
    }

    func detachAllTrackedRouterPorts(on router: AppleTalkRouter? = nil) async {
        let matching: [TrackedRouterPort]
        if let router {
            matching = trackedRouterPorts.values.filter { $0.router === router }
        } else {
            matching = Array(trackedRouterPorts.values)
        }
        for entry in matching {
            trackedRouterPorts.removeValue(forKey: entry.port.id)
        }
        for entry in matching {
            await entry.router.detachPort(id: entry.port.id)
        }
    }

    func attachBridgedSessions() async {
        guard isRunning, let router = effectiveRouter else { return }
        let gen = lifecycleGeneration
        for key in Array(activeSessions.keys) {
            guard isRunning, lifecycleGeneration == gen, effectiveRouter === router else { return }
            await updateRouterPort(ofPeer: key)
        }
    }

    func detachAllSessionPorts(from router: AppleTalkRouter) async {
        for key in Array(activeSessions.keys) {
            guard var session = activeSessions[key], let port = session.routerPort else { continue }
            if let tracked = trackedRouterPorts[port.id], tracked.router !== router {
                continue
            }
            session.routerPort = nil
            activeSessions[key] = session
            await detachPeerRouterPort(port, fallbackRouter: router)
            await withdrawBridgedRoutes(from: key)
        }
        await detachAllTrackedRouterPorts(on: router)
    }

    /// Replaces the routes the peer has from the detached port with the one of this node alone.
    /// Otherwise the peer keeps offering a zone where nothing answers, and never finds this node's
    /// own services (`docs/P2P_PROTOCOL.md` §7). Does nothing if another port took over.
    private func withdrawBridgedRoutes(from key: String) async {
        guard let session = activeSessions[key], session.routerPort == nil else { return }
        await sendStandaloneControlAnnouncement(on: session.linkFanout)
    }

    func applyBridging(for updated: TrustedPeerRecord) async {
        await updateRouterPort(ofPeer: updated.peerID)
    }

    /// Attaches the router port of a connected trusted peer, updates it, or detaches it, following
    /// the peer's current permissions.
    ///
    /// Starting the router and changing a permission both lead here, and both wait for the router. So they take
    /// turns, or else each would attach a port.
    private func updateRouterPort(ofPeer key: String) async {
        await taking(.routerPort(peerID: key)) {
            guard let session = activeSessions[key], !session.isPublicGuest, let router = effectiveRouter,
                  let permissions = trustStore.trustedPeer(for: key)?.permissions else { return }
            let generation = currentGeneration(of: key)
            let policy = permissions.toRouterPolicy(isPublicGuest: false)
            if let port = session.routerPort {
                await port.updatePolicy(policy)
                if permissions.allowRouterBridge {
                    await router.updatePortPolicy(id: port.id, policy: policy)
                    return
                }
                await detachPeerRouterPort(port, fallbackRouter: router)
                if activeSessions[key]?.routerPort === port {
                    activeSessions[key]?.routerPort = nil
                    await withdrawBridgedRoutes(from: key)
                }
            } else if permissions.allowRouterBridge {
                let port = makeRouterPort(for: session, policy: policy, router: router)
                guard await attachPeerRouterPort(port, forPeerKey: key, to: router, generation: generation) else { return }
                // A disconnect, a new link or another router meanwhile must not be undone.
                if let latest = activeSessions[key], latest.sessionNonce == session.sessionNonce,
                   latest.routerPort == nil, isCurrent(generation, for: key), effectiveRouter === router {
                    activeSessions[key]?.routerPort = port
                } else {
                    await detachPeerRouterPort(port, fallbackRouter: router)
                }
            }
        }
    }
}
#endif
