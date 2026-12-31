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

        trackedRouterPorts[port.id] = TrackedRouterPort(peerKey: key, portID: port.id, router: router)
        await port.updateGameLobbySockets(activeGameLobbySockets)

        guard isCurrent(generation, for: key),
              effectiveRouter === router,
              trackedRouterPorts[port.id]?.router === router else {
            if trackedRouterPorts[port.id]?.router === router {
                trackedRouterPorts.removeValue(forKey: port.id)
            }
            return false
        }

        do {
            try await router.attachPort(port)
        } catch {
            if trackedRouterPorts[port.id]?.router === router {
                trackedRouterPorts.removeValue(forKey: port.id)
            }
            return false
        }

        guard isCurrent(generation, for: key),
              effectiveRouter === router,
              trackedRouterPorts[port.id]?.router === router else {
            if trackedRouterPorts[port.id]?.router === router {
                trackedRouterPorts.removeValue(forKey: port.id)
            }
            await router.detachPort(id: port.id)
            return false
        }
        // The service can now see the router's cable ranges; keep its aliases clear of them.
        await datagramService.refreshPeerMappings(peerID: key)
        return true
    }

    func detachPeerRouterPort(portID: String, fallbackRouter: AppleTalkRouter? = nil) async {
        let router = trackedRouterPorts.removeValue(forKey: portID)?.router ?? fallbackRouter ?? effectiveRouter
        if let router {
            await router.detachPort(id: portID)
        }
    }

    func detachTrackedRouterPorts(forPeerKey key: String) async {
        let matching = trackedRouterPorts.values.filter { $0.peerKey == key }
        for entry in matching {
            trackedRouterPorts.removeValue(forKey: entry.portID)
        }
        for entry in matching {
            await entry.router.detachPort(id: entry.portID)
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
            trackedRouterPorts.removeValue(forKey: entry.portID)
        }
        for entry in matching {
            await entry.router.detachPort(id: entry.portID)
        }
    }

    func attachBridgedSessions() async {
        guard isRunning, let router = effectiveRouter else { return }
        let gen = lifecycleGeneration
        for key in Array(activeSessions.keys) {
            guard isRunning,
                  lifecycleGeneration == gen,
                  effectiveRouter === router,
                  let session = activeSessions[key],
                  !session.isPublicGuest,
                  session.routerPort == nil,
                  let peer = trustStore.trustedPeer(for: key),
                  peer.permissions.allowRouterBridge else {
                continue
            }
            let generation = currentGeneration(of: key)
            let policy = peer.permissions.toRouterPolicy(isPublicGuest: false)
            let port = makeRouterPort(for: session, policy: policy, router: router)
            if await attachPeerRouterPort(
                port,
                forPeerKey: key,
                to: router,
                generation: generation
            ) {
                if var latest = activeSessions[key],
                   latest.sessionNonce == session.sessionNonce,
                   latest.routerPort == nil,
                   isCurrent(generation, for: key),
                   effectiveRouter === router {
                    latest.routerPort = port
                    activeSessions[key] = latest
                } else {
                    await detachPeerRouterPort(portID: port.id, fallbackRouter: router)
                }
            }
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
            await detachPeerRouterPort(portID: port.id, fallbackRouter: router)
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

    /// Attaches the router port of a connected trusted peer, updates it, or detaches it, following
    /// the peer's current permissions.
    func applyBridging(for updated: TrustedPeerRecord) async {
        let key = updated.peerID
        let policy = updated.permissions.toRouterPolicy(isPublicGuest: false)
        if let session = activeSessions[key] {
            let expectedNonce = session.sessionNonce
            let generation = currentGeneration(of: key)
            if let routerPort = session.routerPort {
                await routerPort.updatePolicy(policy)
                if let router = effectiveRouter {
                    if updated.permissions.allowRouterBridge {
                        await router.updatePortPolicy(id: routerPort.id, policy: policy)
                    } else {
                        await detachPeerRouterPort(portID: routerPort.id, fallbackRouter: router)
                        if var latest = activeSessions[key], latest.sessionNonce == expectedNonce {
                            latest.routerPort = nil
                            activeSessions[key] = latest
                            await withdrawBridgedRoutes(from: key)
                        }
                    }
                }
            } else if updated.permissions.allowRouterBridge, let router = effectiveRouter {
                let port = makeRouterPort(for: session, policy: policy, router: router)
                if await attachPeerRouterPort(
                    port,
                    forPeerKey: key,
                    to: router,
                    generation: generation
                ) {
                    // Re-read `activeSessions[key]` after `await` so a concurrent disconnect,
                    // revoke, or reconnect is never resurrected or clobbered.
                    if var latest = activeSessions[key],
                       latest.sessionNonce == expectedNonce,
                       latest.routerPort == nil,
                       isCurrent(generation, for: key) {
                        latest.routerPort = port
                        activeSessions[key] = latest
                    } else {
                        await detachPeerRouterPort(portID: port.id, fallbackRouter: router)
                    }
                }
            }
        }
    }
}
#endif
