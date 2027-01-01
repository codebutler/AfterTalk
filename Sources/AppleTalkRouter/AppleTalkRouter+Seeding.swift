// AppleTalkRouter+Seeding.swift
// AppleTalkRouter

import Foundation
import Logging
import AppleTalkCore

/// How a port finds out which networks its cable has: it asks the routers there, and may seed its own range when none answers.
extension AppleTalkRouter {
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
                    source: AppleTalkAddress(network: active.address.network, node: active.address.node, socket: RTMPConstants.socket),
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
            source: AppleTalkAddress(network: active.address.network, node: active.address.node, socket: ZIPConstants.socket),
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
            // The node the port holds was probed. LocalTalk ports take what they are given without
            // probing again, and `preferredNode` may belong to a Mac, so it only counts when none is held.
            let prefNode = active.address.node != 0 ? active.address.node : (active.port.config.preferredNode ?? 1)
            try? await active.port.updateAddress(network: range.start, node: prefNode)
            let newAddr = await active.port.currentAddress()
            if var refreshed = activePorts[portID] {
                refreshed.address = newAddr
                activePorts[portID] = refreshed
            }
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
            source: AppleTalkAddress(network: active.address.network, node: active.address.node, socket: RTMPConstants.socket),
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
