// AppleTalkRouter+Seeding.swift
// AppleTalkRouter

import Foundation
import Logging
import AppleTalkCore

/// How a port finds out which networks its cable has: it asks the routers there, and may seed its own range when none answers.
extension AppleTalkRouter {
    /// Asks the cable of a port that doesn't seed it for its networks, and keeps asking.
    func startSeeding(portID: String, generation: UInt64) async {
        guard let active = activePorts[portID], !active.port.config.kind.isExterior,
              active.port.config.seedMode != .seed else { return }
        await sendInitialDiscoveryProbes(on: portID)
        guard isCurrent(generation), activePorts[portID] != nil else { return }
        if active.port.config.seedMode == .nonSeed {
            nonSeedBootstrapTasks[portID] = makeNonSeedTask(portID: portID)
        } else {
            softSeedTasks[portID] = makeSoftSeedTask(portID: portID)
        }
    }

    /// tashrouter #6: Non-seed Ethernet ports keep retrying ZIP GetNetInfo (and
    /// LocalTalk ports retry RTMP Request) until an existing seed router answers.
    private func makeNonSeedTask(portID: String) -> Task<Void, Never> {
        let interval = config.nonSeedProbeInterval
        return Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                let done = await self.retryNonSeedBootstrapIfNeeded(portID: portID)
                if done { return }
            }
        }
    }

    /// Seeds the port's own range unless a router answers within `softSeedProbeTimeout`.
    private func makeSoftSeedTask(portID: String) -> Task<Void, Never> {
        let timeout = config.softSeedProbeTimeout
        return Task { [weak self] in
            let deadline = ContinuousClock.now + timeout
            // Re-probe periodically across the soft-seed window (AIR 3.0.1 `actChkNet`
            // retries GetNetInfo / Route Data Request before asserting fallback seed)
            // so a single delayed reply under heavy CPU load never causes false fallback.
            let retryInterval: Duration = timeout < .milliseconds(180)
                ? timeout
                : min(timeout / 3, .milliseconds(300))
            while !Task.isCancelled {
                let now = ContinuousClock.now
                if now >= deadline { break }
                let step = min(retryInterval, deadline - now)
                try? await Task.sleep(for: step)
                guard !Task.isCancelled, let self else { return }
                if ContinuousClock.now < deadline {
                    await self.retrySoftSeedProbeIfNeeded(portID: portID)
                }
            }
            guard !Task.isCancelled else { return }
            await self?.completeSoftSeedFallbackIfNeeded(portID: portID)
        }
    }

    /// Gives a port that got its range while it still had a startup address (0xFF00 to 0xFFFE) an
    /// address in that range. Call it only if the range doesn't contain the port's address.
    /// - Parameter fallbackNode: The node to try if the port holds none and no preferred one is set.
    /// - Returns: The port with its new address, or `nil` if it is gone.
    func moveIntoCable(
        _ range: AppleTalkNetworkRange, port active: ActivePort, fallbackNode: UInt8
    ) async -> ActivePort? {
        // The node the port holds was probed. LocalTalk ports take what they are given without
        // probing again, and `preferredNode` may belong to a Mac, so it only counts when none is held.
        let node = active.address.node != 0 ? active.address.node : (active.port.config.preferredNode ?? fallbackNode)
        try? await active.port.updateAddress(network: range.start, node: node)
        let newAddress = await active.port.currentAddress()
        activePorts[active.port.id]?.address = newAddress
        return activePorts[active.port.id]
    }

    func retrySoftSeedProbeIfNeeded(portID: String) async {
        guard isRunning, let active = activePorts[portID], !active.isSeeded,
              active.port.config.seedMode == .softSeed else {
            return
        }
        await sendInitialDiscoveryProbes(on: portID)
    }

    /// Periodically re-probe a `.nonSeed` port until it has learned its cable range AND
    /// (for extended Ethernet ports) its authoritative default zone via ZIP `GetNetInfo`
    /// (`lampmerchant/tashrouter #6`; *Inside AppleTalk, 2nd Ed.* Ch. 8 pp. 8-16, 8-20–8-21).
    /// Returns `true` when bootstrapping is complete and the retry task may exit.
    func retryNonSeedBootstrapIfNeeded(portID: String) async -> Bool {
        guard isRunning, let active = activePorts[portID],
              active.port.config.seedMode == .nonSeed else {
            nonSeedBootstrapTasks.removeValue(forKey: portID)
            return true
        }
        if active.isSeeded && (!active.port.isExtended || active.learnedDefaultZoneFromGNI) {
            nonSeedBootstrapTasks.removeValue(forKey: portID)
            return true
        }
        if active.port.isExtended {
            // Extended non-seed Ethernet port: send ZIP GetNetInfo with empty (NIL) zone name
            // to acquire the authoritative cable range + default zone (Shiva FastPath / Netatalk / tashrouter #6).
            await sendZIPGetNetInfoBootstrap(on: portID)
            if !active.isSeeded {
                let rtmpReq = DDPDatagram(
                    source: active.address(socket: RTMPConstants.socket),
                    destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
                    protocolType: RTMPConstants.requestProtocolType,
                    payload: RTMPBuilder.routeDataRequestPacket(splitHorizon: true)
                )
                await transmit(rtmpReq, outPort: portID, target: .broadcast)
            }
        } else {
            // Non-extended LocalTalk port: ZIP GetNetInfo is never used on LocalTalk; retry RTMP Request.
            await sendInitialDiscoveryProbes(on: portID)
        }
        return false
    }

    /// Transmit a ZIP `GetNetInfo` Request with NIL (empty) zone name on an extended port and
    /// arm `pendingGetNetInfoRequest = true` so the matching `GetNetInfoReply` is accepted
    /// (`lampmerchant/tashrouter #6`, *Inside AppleTalk* Ch. 8 pp. 8-16–8-17).
    func sendZIPGetNetInfoBootstrap(on portID: String) async {
        guard var active = activePorts[portID], active.port.isExtended else { return }
        active.pendingGetNetInfoRequest = true
        activePorts[portID] = active
        let gni = DDPDatagram(
            source: active.address(socket: ZIPConstants.socket),
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: ZIPConstants.socket),
            protocolType: ZIPConstants.ddpProtocolType,
            payload: ZIPBuilder.getNetInfoRequest(zoneName: "")
        )
        await transmit(gni, outPort: portID, target: .broadcast)
    }

    /// Completes `.softSeed` fallback for `portID` after `softSeedProbeTimeout` elapses with no
    /// response from an existing seed router (*Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-16–5-18,
    /// Ch. 8 p. 8-16).
    ///
    /// Transitions the port from its provisional startup-range address (`0xFF00...0xFFFE`) into
    /// its configured fallback range, registers the directly connected route & zone list,
    /// broadcasts initial RTMP Data, and notifies eligible exterior ports (`P2PRouterPort` /
    /// `AURPRouterPort`) so already-connected P2P peers immediately learn the newly seeded local
    /// LAN segment.
    func completeSoftSeedFallbackIfNeeded(portID: String) async {
        softSeedTasks.removeValue(forKey: portID)
        guard isRunning, var active = activePorts[portID], !active.isSeeded,
              active.port.config.seedMode == .softSeed,
              let range = active.port.config.networkRange else {
            return
        }
        guard connectCable(range, portID: portID, isExtended: active.port.isExtended) else { return }
        active.networkRange = range
        active.isSeeded = true
        active.joinedExistingRouter = false
        active.pendingGetNetInfoRequest = false
        activePorts[portID] = active
        zit.setCompleteZones(
            for: range,
            zones: active.port.config.seedZones,
            defaultZone: active.port.config.effectiveDefaultZone
        )
        // Re-acquire an AARP/node address inside the fallback cable range if the port opened
        // in the provisional AppleTalk startup range (0xFF00...0xFFFE).
        if !range.contains(active.address.network) {
            _ = await moveIntoCable(range, port: active, fallbackNode: 1)
        }
        guard isRunning, activePorts[portID] != nil else { return }
        routerLogger.info("Soft-seed port '\(portID)' heard no existing router; seeding \(range.start)-\(range.end) (\(active.port.config.zones.joined(separator: ", ")))")
        await broadcastRTMPData(outPort: portID)
        await pushExteriorLocalSegmentUpdate(
            for: range,
            portID: portID,
            isExtended: active.port.isExtended,
            eventCode: .netAdded
        )
    }

    /// Broadcast initial RTMP Route Data Request (`0x02`) and (on extended ports) ZIP `GetNetInfo`
    /// discovery probes when bringing up a non-seed or soft-seed port.
    ///
    /// Per *Inside AppleTalk, Second Edition*, Chapter 5 (pp. 5-16–5-17) and verified in
    /// `Apple Internet Router 3.0.1` (`Router` `CODE 2` `actChkNet` `0x1086..0x1112` & `SENDRDR`
    /// `0x3a46`), sending Route Data Request with split horizon (`0x02`) rather than bare RTMP
    /// Request (`0x01`) elicits the cable range AND remote routing table immediately instead of
    /// waiting up to 10 seconds for the next periodic RTMP broadcast.
    func sendInitialDiscoveryProbes(on portID: String) async {
        guard let active = activePorts[portID] else { return }
        // AIR 3.0.1 CODE 2 actChkNet (0x10da) & SENDRDR (0x3a46): DDP type 5 payload [0x02]
        // (Route Data Request with split horizon) to (0, 0xFF, socket 1).
        let rtmpReq = DDPDatagram(
            source: active.address(socket: RTMPConstants.socket),
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
            protocolType: RTMPConstants.requestProtocolType,
            payload: RTMPBuilder.routeDataRequestPacket(splitHorizon: true)
        )
        await transmit(rtmpReq, outPort: portID, target: .broadcast)

        // When Phase 1 transition routing is enabled on an extended EtherTalk port, also probe
        // over Ethernet II 0x809B so a soft-seed/non-seed port can discover an existing Phase 1 router.
        if active.port.isExtended && active.port.phase1TransitionEnabled {
            await transmit(rtmpReq, outPort: portID, target: .phase1Broadcast)
        }

        if active.port.isExtended {
            await sendZIPGetNetInfoBootstrap(on: portID)
        }
    }
}
