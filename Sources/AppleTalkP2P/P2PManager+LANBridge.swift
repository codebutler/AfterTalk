// P2PManager+LANBridge.swift
// AppleTalkP2P
//
// Attachment to a router, the user's own or an automatically started soft-seed one, and to the AFP
// server. Shared by the native and the browser build. How a peer's link is moved on and off the
// router differs, see `attachBridgedSessions`, `detachAllSessionPorts`, `makeAutoBridgeRouter`,
// `wantsAutoBridge` and `autoBridgeSoftSeedTimeout` in each build's files.

public import AFPServer
public import AppleTalkCore
public import AppleTalkRouter
import Foundation
import Logging
import Utilities

extension P2PManager {
    /// The router in use: the user's own one takes precedence.
    var effectiveRouter: AppleTalkRouter? {
        userAttachedRouter ?? autoManagedRouter
    }

    func resolvedLocalZoneName() -> String {
        let trimmed = config.zoneName.trimmingASCIIWhitespace()
        return trimmed.isEmpty ? RouterPortConfig.defaultZoneName : trimmed
    }

    // MARK: - Attachment Hooks (Router + AFPServer + Auto-LAN Bridge)

    /// Tears down any P2P-auto-started `.softSeed` bridge BEFORE a user-configured
    /// `AppleTalkRouter` opens its local ports, preventing USB serial (`TashTalk`) or
    /// interface contention while never touching user router state.
    public func prepareForUserRouterStart() async {
        bridgeReconcileGeneration &+= 1
        await stopAutoManagedRouter()
    }

    /// Attaches or detaches an explicitly user-managed `AppleTalkRouter`.
    ///
    /// - When `router != nil`: tears down any auto-started `.softSeed` bridge, attaches to the
    ///   user's router without modifying its ports, and hot-plugs all currently connected bridged
    ///   trusted peer sessions onto `router`.
    /// - When `router == nil`: detaches P2P ports from the previous user router and reconciles
    ///   the automatic `.softSeed` LAN bridge if any trusted peer still requires bridging.
    public func attachRouter(_ router: AppleTalkRouter?) async {
        let oldUserRouter = userAttachedRouter
        if oldUserRouter === router {
            if router != nil {
                await attachBridgedSessions()
            } else {
                // The user's router failed to start. `prepareForUserRouterStart()` has stopped the
                // automatic bridge for it.
                await reconcileAutoLANBridge()
            }
            return
        }

        // Detach existing P2P ports from whichever router previously hosted them.
        if let prev = effectiveRouter {
            await detachAllSessionPorts(from: prev)
        }

        userAttachedRouter = router
        if router != nil {
            // User router takes ownership; stop any auto-started bridge so ports don't conflict.
            bridgeReconcileGeneration &+= 1
            await stopAutoManagedRouter()
            await attachBridgedSessions()
            await refreshBridgeStatus()
            notifCont.yield(.snapshotChanged)
        } else {
            await reconcileAutoLANBridge()
        }
    }

    /// Returns `true` when `P2PManager` is currently running an auto-started `.softSeed` bridge.
    public func isAutoManagedBridgeActive() -> Bool {
        autoManagedRouter != nil
    }

    /// Returns a live `RouterSnapshot` of the auto-started `.softSeed` LAN bridge when active
    /// (returns `nil` when using a user-managed router or when no auto-bridge is running).
    public func activeBridgeRouterSnapshot() async -> RouterSnapshot? {
        guard let autoRouter = autoManagedRouter else { return nil }
        return await autoRouter.snapshot()
    }

    /// Reconciles the automatic safe `.softSeed` local AppleTalk LAN bridge against current
    /// `isRunning`, `userAttachedRouter`, `config.autoLANBridge`, and trusted peer permissions.
    ///
    /// Safety invariants:
    /// - Never modifies or stops `userAttachedRouter`.
    /// - Always constructs local ports in `RouterSeedMode.softSeed` mode via
    ///   `P2PAutoLANBridgeBuilder.buildRouterConfig(...)` so an existing LAN seed router is
    ///   joined non-seed without conflicting broadcasts.
    /// - On interface open failure (e.g., no BPF permission or no active interface), falls back
    ///   gracefully to standalone `P2PAppleTalkService` without breaking P2P.
    func reconcileAutoLANBridge() async {
        bridgeReconcileGeneration &+= 1
        if isReconcilingAutoBridge {
            needsAnotherAutoBridgeReconcile = true
            return
        }
        isReconcilingAutoBridge = true
        defer { isReconcilingAutoBridge = false }
        repeat {
            needsAnotherAutoBridgeReconcile = false
            await performSingleAutoLANBridgeReconcile(generation: bridgeReconcileGeneration)
        } while needsAnotherAutoBridgeReconcile
    }

    func performSingleAutoLANBridgeReconcile(generation gen: UInt64) async {

        // 1. User-managed router always takes precedence; never start a competing auto-bridge.
        if userAttachedRouter != nil {
            await stopAutoManagedRouter()
            await attachBridgedSessions()
            await refreshBridgeStatus()
            notifCont.yield(.snapshotChanged)
            return
        }

        // 2. Opted out -> tear down any auto-started bridge cleanly.
        guard config.autoLANBridge.enabled else {
            await stopAutoManagedRouter()
            await attachBridgedSessions()
            autoBridgeStatus = .disabled
            notifCont.yield(.snapshotChanged)
            return
        }

        // 3. P2P stopped or no trusted peer has Bridge enabled -> tear down auto-bridge to standby.
        guard isRunning, wantsAutoBridge else {
            await stopAutoManagedRouter()
            autoBridgeStatus = .standby
            notifCont.yield(.snapshotChanged)
            return
        }

        // 4. Resolve candidate local AppleTalk interfaces (explicit override or host discovery).
        let explicitIfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(config.autoLANBridge.interfaces)
        let resolvedIfaces: [String]
        if !explicitIfaces.isEmpty {
            resolvedIfaces = explicitIfaces
        } else {
            let discovered = await localInterfacesProvider()
            guard isStillReconciling(gen) else {
                return
            }
            resolvedIfaces = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(discovered)
        }

        guard !resolvedIfaces.isEmpty else {
            await stopAutoManagedRouter()
            await attachBridgedSessions()
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .fallbackStandalone,
                autoEnabled: true,
                bridgedInterfaces: [],
                joinedExistingRouter: false,
                detail: "no active local AppleTalk interface available."
            )
            p2pLogger.info("Auto-LAN bridge fell back to standalone P2P: no active local AppleTalk interface")
            notifCont.yield(.snapshotChanged)
            return
        }

        let configuredZone = config.autoLANBridge.fallbackZoneName.trimmingASCIIWhitespace()
        let fallbackZone = configuredZone.isEmpty ? resolvedLocalZoneName() : configuredZone
        let desiredSignature = "\(resolvedIfaces.map { $0.lowercased() }.joined(separator: ","))|\(fallbackZone.lowercased())|\(config.autoLANBridge.fallbackNetworkBase)"

        // 5. Already running with matching interfaces & fallback zone -> ensure bridged sessions attached.
        if autoManagedRouter != nil, autoManagedBridgeSignature == desiredSignature {
            await attachBridgedSessions()
            await refreshBridgeStatus()
            notifCont.yield(.snapshotChanged)
            return
        }

        // 6. Start (or restart for new interface set) a safe `.softSeed` AppleTalkRouter.
        await stopAutoManagedRouter()
        autoBridgeStatus = P2PAutoLANBridgeStatus(
            state: .starting,
            autoEnabled: true,
            bridgedInterfaces: resolvedIfaces,
            joinedExistingRouter: false,
            detail: nil
        )
        notifCont.yield(.snapshotChanged)

        do {
            let routerConfig = try P2PAutoLANBridgeBuilder.buildRouterConfig(
                interfaces: resolvedIfaces,
                fallbackZone: fallbackZone,
                fallbackNetworkBase: config.autoLANBridge.fallbackNetworkBase,
                softSeedProbeTimeout: autoBridgeSoftSeedTimeout
            )
            let candidate = try await makeAutoBridgeRouter(routerConfig)
            do {
                try await candidate.router.start()
            } catch {
                candidate.cleanup()
                throw error
            }

            // Re-check actor state after suspension points so racing stop()/attachRouter() wins cleanly.
            guard isStillReconciling(gen) else {
                await candidate.router.stop()
                candidate.cleanup()
                return
            }

            autoManagedRouter = candidate.router
            autoManagedRouterCleanup = candidate.cleanup
            autoManagedBridgeSignature = desiredSignature
            await attachBridgedSessions()
            await refreshBridgeStatus()
            scheduleAutoBridgeProbeRefresh(generation: gen)
            p2pLogger.info("Auto-started safe soft-seed P2P LAN bridge on \(resolvedIfaces.joined(separator: ", "))")
            notifCont.yield(.snapshotChanged)
        } catch {
            guard gen == bridgeReconcileGeneration else { return }
            await attachBridgedSessions()
            let reason = (error as? any LocalizedError)?.errorDescription ?? String(describing: error)
            autoBridgeStatus = P2PAutoLANBridgeStatus(
                state: .fallbackStandalone,
                autoEnabled: true,
                bridgedInterfaces: [],
                joinedExistingRouter: false,
                detail: "could not open \(resolvedIfaces.joined(separator: ", ")) (\(reason))."
            )
            p2pLogger.warning("Auto-LAN bridge fell back to standalone P2P on \(resolvedIfaces.joined(separator: ", ")): \(reason)")
            notifCont.yield(.snapshotChanged)
        }
    }

    func scheduleAutoBridgeProbeRefresh(generation: UInt64) {
        autoBridgeProbeNotifyTask?.cancel()
        let delay = autoBridgeSoftSeedTimeout + .milliseconds(150)
        autoBridgeProbeNotifyTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.refreshAutoBridgeAfterProbe(expectedGeneration: generation)
        }
    }

    func refreshAutoBridgeAfterProbe(expectedGeneration: UInt64) async {
        guard expectedGeneration == bridgeReconcileGeneration, autoManagedRouter != nil else { return }
        await refreshBridgeStatus()
        notifCont.yield(.snapshotChanged)
    }

    /// Brings `autoBridgeStatus` up to date with the router in use. Without one, the last reconcile
    /// decides the status.
    func refreshBridgeStatus() async {
        guard let router = effectiveRouter else { return }
        let localPorts = await router.snapshot().ports.filter { !$0.kind.isExterior }
        // Which router is in use may have changed while the snapshot was taken.
        guard effectiveRouter === router else { return }
        let isAuto = userAttachedRouter == nil
        autoBridgeStatus = P2PAutoLANBridgeStatus(
            state: isAuto ? .active : .usingUserRouter,
            autoEnabled: config.autoLANBridge.enabled,
            bridgedInterfaces: localPorts.map(\.interface),
            joinedExistingRouter: isAuto && localPorts.contains { $0.joinedExistingRouter },
            detail: nil
        )
    }

    /// Ends the bridge when P2P stops. Never stops the user's own router.
    func stopBridge() async {
        bridgeReconcileGeneration &+= 1
        await stopAutoManagedRouter()
        autoBridgeStatus = config.autoLANBridge.enabled ? .standby : .disabled
        await refreshBridgeStatus()
    }

    /// Whether the reconcile that started as `generation` still matches what is wanted. Checked
    /// after every suspension, so that a racing `stop()` or `attachRouter(_:)` wins.
    private func isStillReconciling(_ generation: UInt64) -> Bool {
        generation == bridgeReconcileGeneration && isRunning && userAttachedRouter == nil
            && config.autoLANBridge.enabled && wantsAutoBridge
    }

    func stopAutoManagedRouter() async {
        autoBridgeProbeNotifyTask?.cancel()
        autoBridgeProbeNotifyTask = nil
        guard let router = autoManagedRouter else {
            autoManagedBridgeSignature = nil
            return
        }
        let cleanup = autoManagedRouterCleanup
        autoManagedRouter = nil
        autoManagedRouterCleanup = nil
        autoManagedBridgeSignature = nil
        await detachAllSessionPorts(from: router)
        await router.stop()
        cleanup?()
        p2pLogger.info("Stopped auto-started P2P soft-seed LAN bridge")
    }

    // MARK: - Router ports and announcements

    /// The id `P2PRouterPort` gives the port of a peer.
    static func routerPortID(peerID: String) -> String {
        "p2p-\(peerID.prefix(12).lowercased())"
    }

    func makeRouterPort(
        for session: PeerSession,
        policy: PortForwardingPolicy,
        router: AppleTalkRouter
    ) -> P2PRouterPort {
        let portLink = session.linkFanout.makeSubscriber(replayControl: true)
        let peerKey = session.peerID
        let selfPortID = Self.routerPortID(peerID: peerKey)
        let table = peerOriginTable
        let service = datagramService
        return P2PRouterPort(
            peerID: session.peerID,
            displayName: session.displayName,
            isPublicGuest: session.isBridgedAsGuest,
            policy: policy,
            link: portLink,
            serviceGate: service.serviceGates.gate(forPeer: peerKey),
            localPeerID: identity.peerID,
            localDisplayName: config.displayName,
            localZoneName: resolvedLocalZoneName(),
            localVirtualNetwork: identity.defaultVirtualNetwork,
            closesLinkOnClose: false,
            aliasRegistry: aliasRegistry,
            occupiedRangesProvider: {
                // Exclude this P2PRouterPort's own previously installed ranges so repeated
                // `routesSync`/`routesDelta` updates never self-collide and ping-pong aliases
                // (`docs/P2P_PROTOCOL.md` §7.1).
                // Networks the standalone service gave other peers are taken as well.
                await router.usedNetworkRanges(excludingPortID: selfPortID)
                    + service.occupiedRanges(excludingPeer: peerKey)
            },
            onOwnedRangesChanged: { ranges in
                table.setPortRanges(ranges, for: peerKey)
            },
            onDatagramArrived: { table.noteArrival(of: $0, from: peerKey) }
        )
    }

    /// Ranges routed by the active router, except those of `peerKey`'s own port.
    func routerRanges(excludingPeer peerKey: String) async -> [AppleTalkNetworkRange] {
        guard let router = effectiveRouter else { return [] }
        return await router.usedNetworkRanges(excludingPortID: Self.routerPortID(peerID: peerKey))
    }

    /// Announces this standalone P2P node's virtual network and AppleTalk zone over the
    /// reliable `"ctrl"` channel so remote peers whose local AppleTalk LAN is bridged via
    /// `AppleTalkRouter` learn our zone and virtual network even when we do not bridge a LAN.
    func sendStandaloneControlAnnouncement(on fanout: PeerChannelLinkFanout) async {
        let zone = resolvedLocalZoneName()
        let hello = P2PControlMessage.hello(
            peerID: identity.peerID,
            displayName: config.displayName,
            zoneName: zone,
            virtualNetwork: identity.defaultVirtualNetwork,
            localNode: identity.defaultVirtualNode
        )
        let routeSync = P2PControlMessage.routesSync(routes: [
            P2PRouteAdvertisement(
                networkStart: identity.defaultVirtualNetwork,
                networkEnd: identity.defaultVirtualNetwork,
                distance: 1,
                zones: [zone]
            ),
        ])
        if let helloData = try? hello.encoded() {
            try? await fanout.upstream.sendControl(helloData)
        }
        if let syncData = try? routeSync.encoded() {
            try? await fanout.upstream.sendControl(syncData)
        }
    }

    // MARK: - AFP server

    /// Makes `server` the one whose sessions end with a peer's access.
    ///
    /// - Parameter offersToPeers: Also lets it listen for peers on this node's own AppleTalk address,
    ///   whenever ``startAppleTalkNode()`` has been called. Leave it out for a server that listens there
    ///   already.
    public func attachAFPServer(_ server: AFPServerCore?, offersToPeers: Bool = false) async {
        attachedAFPServer = server
        offersAFPServer = offersToPeers
        await updatePeerAFPListener()
    }

    /// Build a dynamic ACL resolver closure to plug directly into `AFPServerConfig.dynamicAccessResolver`.
    public nonisolated func makeAFPAccessResolver(
        shareNameForVolumeID: @escaping @Sendable (UInt16) -> (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)?
    ) -> @Sendable (UInt16, AFPSessionOrigin, String?, Bool) -> AFPShareAccessLevel? {
        let store = trustStore
        let table = peerOriginTable
        return { volumeID, origin, _, _ in
            guard origin != .localLAN else { return nil }
            if case .p2pPublicGuest = origin, !table.acceptsGuests { return .hidden }
            guard let info = shareNameForVolumeID(volumeID) else { return .hidden }
            return store.effectiveShareAccess(
                origin: origin,
                shareName: info.name,
                defaultAudience: info.defaultAudience,
                volumeReadOnly: info.isReadOnly
            )
        }
    }

    /// Build a synchronous origin resolver closure to plug directly into
    /// ``AFPServerConfig/sessionOriginResolver``, enabling P2P Guest UAM bypass in both
    /// `ASPGetStatus` (`FPGetSrvrInfo`) and `FPLogin`, plus peer attribution in Activity monitors.
    public nonisolated func makeAFPSessionOriginResolver() -> @Sendable (AppleTalkAddress?) -> AFPSessionOrigin {
        let table = peerOriginTable
        return { address in
            table.resolve(address)
        }
    }

    /// Makes a file server tell peers from local clients, and a peer's session from one of a local computer that
    /// uses the peer's network number (`docs/P2P_PROTOCOL.md` §7.3 Invariant 4).
    public nonisolated func addPeerChecks(to config: inout AFPServerConfig) {
        let table = peerOriginTable
        config.sessionOriginResolver = { table.resolve($0) }
        config.peerLinkVerifier = { table.takeDelivery(of: $0) }
    }

    /// Whether the link of the peer that owns the address has just delivered this `OpenSess`.
    public nonisolated func takeDelivery(of opening: AFPSessionOpening) -> Bool {
        peerOriginTable.takeDelivery(of: opening)
    }

    /// The connected peer that `address` belongs to, or `nil`.
    public nonisolated func peerID(at address: AppleTalkAddress) -> String? {
        peerOriginTable.connectedPeer(at: address)
    }

    /// Resolve an ASP workstation address back to `.p2pTrusted` or `.p2pPublicGuest` for `AFPServerConfig.sessionOriginResolver`.
    public func resolveAFPSessionOrigin(for address: AppleTalkAddress?) async -> AFPSessionOrigin {
        peerOriginTable.resolve(address)
    }
}
