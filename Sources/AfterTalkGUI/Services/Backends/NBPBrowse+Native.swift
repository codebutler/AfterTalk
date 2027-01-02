// NBPBrowse+Native.swift
// AfterTalkGUI
//
// Native macOS/Linux backend for `NBPBrowseService` (matched by `WASI/Backends/NBPBrowse+WASI.swift`).

#if !os(WASI)

import Foundation
import AFPSession
import AfterTalkChat
import AppleTalkCore
import PAPProtocol
import Logging
import Shared

// MARK: - NBPBrowseService Native Backend

extension NBPBrowseService {
    func runInterfaceWorker(
        interface: String,
        accessMode: NetworkAccessMode,
        helperWorking: Bool,
        generation gen: UInt64
    ) async {
        if PeerAppleTalkNode.isPeerInterface(interface) {
            await runPeerWorker(generation: gen)
            return
        }
        let isVirtual = interface.hasPrefix("vmenet") || interface.lowercased().hasPrefix("udp://")
        let transport: NetworkTransport
        do {
            transport = try AppleTalkDatagramOpener.resolveTransport(interface: interface)
        } catch {
            setStatus(interface: interface, state: .failed(error.localizedDescription), generation: gen)
            return
        }

        let mode: RuntimeMode
        if case .etherTalk = transport {
            // Determine EtherTalk transport mode: Direct vs Helper XPC
            switch accessMode {
            case .direct:
                mode = .standalone
            case .helper:
                if !helperWorking {
                    setStatus(interface: interface, state: .needsHelper, generation: gen)
                    return
                }
                mode = .xpc
            case .automatic:
                #if os(macOS)
                if isVirtual {
                    mode = .standalone
                } else if helperWorking {
                    mode = .xpc
                } else {
                    // Physical en* requires BPF privilege on macOS; avoid surfacing raw EACCES
                    setStatus(interface: interface, state: .needsHelper, generation: gen)
                    return
                }
                #else
                mode = .standalone
                #endif
            }
        } else {
            // LToUDP / TashTalk / AURP never require AfterTalk Helper
            mode = .standalone
        }

        let io: any AppleTalkDatagramIO
        do {
            io = try AppleTalkDatagramOpener.make(
                transport: transport,
                mode: mode,
                replySocket: 0x20
            ).io
        } catch {
            setStatus(interface: interface, state: .failed(error.localizedDescription), generation: gen)
            return
        }
        do {
            // Phase 2 startup: acquire provisional address, probe for A-ROUTER (ZIP GetNetInfo / RTMP),
            // re-acquire inside THIS-NET-RANGE if routed, and fetch the zone list.
            let setup = AppleTalkClientSetup(zones: .all, queryTimeout: .milliseconds(900))
            try await withAppleTalkClient(io, interface: interface, replySocket: 0x20, setup: setup) { client in
                guard generation == gen else { return }
                if let router = client.router {
                    registerDiscoveredRouter(
                        router,
                        myZone: client.discovery.myZone,
                        zones: client.discovery.zones,
                        for: interface,
                        generation: gen
                    )
                }

                setStatus(interface: interface, state: .browsing, generation: gen)

                // Progressive backoff: 1s, 2s, 4s, then steady 10s
                let backoffSchedule: [TimeInterval] = [1.0, 2.0, 4.0, 10.0]
                var sendCount = 0
                var lastLookup = Date.distantPast
                var lastPrune = Date.distantPast
                var lastZoneVersion = zoneSelectionVersion
                /// The zone that each lookup was for, by its NBP ID, which the replies repeat.
                var askedZones: [UInt8: String] = [:]

                while !Task.isCancelled && generation == gen {
                    // Immediately re-query when the user selects a different zone in the Chooser
                    if zoneSelectionVersion != lastZoneVersion {
                        lastZoneVersion = zoneSelectionVersion
                        sendCount = 0
                        lastLookup = Date.distantPast
                    }

                    let interval = backoffSchedule[min(sendCount, backoffSchedule.count - 1)]
                    if Date().timeIntervalSince(lastLookup) >= interval {
                        let targetZone = selectedZone
                        if let router = routerByInterface[interface] {
                            let ifaceZones = zonesByInterface[interface] ?? []
                            let zoneMatchesInterface = targetZone == "*"
                                || ifaceZones.isEmpty
                                || ifaceZones.contains(where: { $0.caseInsensitiveCompare(targetZone) == .orderedSame })
                            if zoneMatchesInterface {
                                let effectiveZone = router.effectiveNBPZone(for: targetZone)
                                let id = UInt8.random(in: 1...255)
                                askedZones[id] = targetZone == "*" ? effectiveZone : targetZone
                                let brRq = NBPBuilder.broadcastRequestPacket(
                                    object: "=",
                                    type: "=",
                                    zone: effectiveZone,
                                    id: id,
                                    address: client.address
                                )
                                let routerNIS = AppleTalkAddress(
                                    network: router.address.network,
                                    node: router.address.node,
                                    socket: NBPConstants.nisSocket
                                )
                                try await client.io.sendDDP(
                                    destination: routerNIS,
                                    sourceSocket: client.socket,
                                    protocolType: DDPConstants.protocolNBP,
                                    payload: brRq
                                )
                            }
                        } else {
                            // No router, so no zones either. The zone chosen in the Chooser belongs to a router on
                            // another interface and says nothing about this one: all nodes here are asked.
                            let id = UInt8.random(in: 1...255)
                            askedZones[id] = "*"
                            let nbpRequest = NBPBuilder.lookupPacket(
                                object: "=",
                                type: "=",
                                zone: "*",
                                id: id,
                                address: client.address
                            )
                            try await client.io.sendDDP(
                                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                                sourceSocket: client.socket,
                                protocolType: DDPConstants.protocolNBP,
                                payload: nbpRequest
                            )
                            try await client.io.sendDDP(
                                destination: AppleTalkAddress(network: client.address.network, node: 0xFF, socket: NBPConstants.nisSocket),
                                sourceSocket: client.socket,
                                protocolType: DDPConstants.protocolNBP,
                                payload: nbpRequest
                            )
                        }
                        lastLookup = Date()
                        sendCount += 1
                    }

                    for question in dueRoomQuestions(on: interface) {
                        try? await client.io.sendDDP(
                            destination: question.room, sourceSocket: client.socket,
                            protocolType: DDPConstants.protocolATP, payload: question.request
                        )
                    }

                    // On a quiet network nothing arrives for minutes, and the next lookup must not wait for that.
                    if let datagram = try await client.io.nextDatagram(before: .now + .milliseconds(250)) {
                        if datagram.protocolType == DDPConstants.protocolNBP {
                            let tuples = NBPParser.parseLookupReply(datagram.payload)
                            if !tuples.isEmpty {
                                let now = Date()
                                let askedZone = datagram.payload.dropFirst().first.flatMap { askedZones[$0] } ?? "*"
                                for tuple in tuples {
                                    // Per Inside AppleTalk Ch. 7: non-extended responders may echo "*"
                                    // even when queried for a named zone. Without a router no zone is known.
                                    let resolvedZone = tuple.zone == "*" ? askedZone : tuple.zone
                                    let entity = DiscoveredServer(
                                        object: tuple.object,
                                        type: tuple.type,
                                        zone: resolvedZone,
                                        network: tuple.network,
                                        node: tuple.node,
                                        socket: tuple.socket,
                                        interface: interface,
                                        lastSeen: now,
                                        isUnavailable: false
                                    )
                                    add(entity, heardOn: interface)
                                    publishSoon()
                                }
                            }
                        } else if datagram.protocolType == DDPConstants.protocolATP {
                            takeRoomAnswer(datagram)
                        } else if datagram.protocolType == RTMPConstants.dataProtocolType,
                                  let rtmp = RTMPParser.parseData(datagram.payload) {
                            if let existing = routerByInterface[interface] {
                                // Inside AppleTalk Ch. 5 p. 5-20: verify cable range matches THIS-NET-RANGE
                                // and refresh the 50s router aging timer.
                                if rtmp.networkRange == existing.networkRange {
                                    routerLastHeardByInterface[interface] = Date()
                                    if existing.address != rtmp.routerAddress {
                                        let rotated = AppleTalkRouterInfo(
                                            address: rtmp.routerAddress,
                                            networkRange: existing.networkRange,
                                            isExtended: existing.isExtended,
                                            defaultZone: existing.defaultZone,
                                            multicastAddress: existing.multicastAddress,
                                            onlyOneZone: existing.onlyOneZone,
                                            useBroadcast: existing.useBroadcast
                                        )
                                        routerByInterface[interface] = rotated
                                        if let routerConfigurable = client.io as? any AppleTalkRouterConfigurable {
                                            await routerConfigurable.setRouter(rotated)
                                        }
                                    }
                                }
                            } else {
                                // Passively detected a router from its periodic 10s RTMP Data broadcast
                                let detected = AppleTalkRouterInfo(
                                    address: rtmp.routerAddress,
                                    networkRange: rtmp.networkRange,
                                    isExtended: rtmp.isExtended
                                )
                                if let routerConfigurable = client.io as? any AppleTalkRouterConfigurable {
                                    await routerConfigurable.setRouter(detected)
                                }
                                let fetched = await AppleTalkZoneDiscovery.fetchZones(
                                    from: detected,
                                    io: client.io,
                                    replySocket: client.socket,
                                    timeout: .milliseconds(900)
                                )
                                if let finalRouter = fetched.router {
                                    if let routerConfigurable = client.io as? any AppleTalkRouterConfigurable {
                                        await routerConfigurable.setRouter(finalRouter)
                                    }
                                    registerDiscoveredRouter(
                                        finalRouter,
                                        myZone: fetched.myZone,
                                        zones: fetched.zones,
                                        for: interface,
                                        generation: gen
                                    )
                                    sendCount = 0
                                    lastLookup = Date.distantPast
                                }
                            }
                        }
                    } else {
                        try await Task.sleep(for: .milliseconds(15))
                    }

                    let now = Date()
                    // Inside AppleTalk Ch. 5 p. 5-20 & Ch. 8 p. 8-10: age out A-ROUTER & zones after 50s without RTMP.
                    if let lastHeard = routerLastHeardByInterface[interface],
                       now.timeIntervalSince(lastHeard) >= RTMPConstants.agingTimeout {
                        routerByInterface.removeValue(forKey: interface)
                        routerLastHeardByInterface.removeValue(forKey: interface)
                        zonesByInterface.removeValue(forKey: interface)
                        myZoneByInterface.removeValue(forKey: interface)
                        if let routerConfigurable = client.io as? any AppleTalkRouterConfigurable {
                            await routerConfigurable.setRouter(nil)
                        }
                        recomputeZones()
                        sendCount = 0
                        lastLookup = Date.distantPast
                    }
                    if now.timeIntervalSince(lastPrune) >= 0.5 {
                        if pruneStaleEntries(for: interface, now: now) { publishSoon() }
                        lastPrune = now
                    }
                }
            }
        } catch is CancellationError {
            // Normal stop
        } catch {
            if generation == gen {
                let msg = error.localizedDescription
                let lowered = msg.lowercased()
                if lowered.contains("permission") || lowered.contains("eperm") || lowered.contains("eacces") || lowered.contains("operation not permitted") {
                    setStatus(interface: interface, state: .needsHelper, generation: gen)
                } else {
                    setStatus(interface: interface, state: .failed(msg), generation: gen)
                }
            }
        }
    }

    /// Looks for the file servers, printers and chat rooms of connected peers (`docs/P2P_PROTOCOL.md` §7.2).
    ///
    /// There is no router on these links to ask about zones, and each peer has a zone of its own. So the
    /// lookup is for zone `*` whatever zone is selected, and peers' servers are listed in every zone, as
    /// in the browser build.
    private func runPeerWorker(generation gen: UInt64) async {
        let interface = PeerAppleTalkNode.interface
        let socket: AppleTalkHostSocket
        do {
            socket = try PeerAppleTalkNode.openSocket()
        } catch {
            setStatus(interface: interface, state: .failed("\(error)"), generation: gen)
            return
        }
        setStatus(interface: interface, state: .browsing, generation: gen)
        let reader = Task {
            while let datagram = try? await socket.readDDP(), self.generation == gen {
                takeRoomAnswer(datagram)
                guard datagram.protocolType == DDPConstants.protocolNBP else { continue }
                for tuple in NBPParser.parseLookupReply(datagram.payload)
                    where tuple.type == "AFPServer" || ClassicPrinterType.from(nbpType: tuple.type) != nil
                        || Self.isChatRoom(type: tuple.type) || tuple.type == RoomHeadcount.nbpType {
                    let address = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                    guard let peer = PeerAppleTalkNode.owner?(address) else { continue }
                    let entity = DiscoveredServer(
                        object: tuple.object, type: tuple.type, zone: tuple.zone, network: tuple.network,
                        node: tuple.node, socket: tuple.socket, interface: PeerAppleTalkNode.interface(ofPeer: peer),
                        lastSeen: Date(),
                        isUnavailable: false
                    )
                    if add(entity, heardOn: interface) { publishSoon() }
                }
            }
        }

        // Backs off like the lookups on network interfaces: 1 s, 2 s, 4 s, then every 10 s.
        let backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(10)]
        var versions = (zoneSelectionVersion, peerLookupVersion)
        var sent = 0
        var next = ContinuousClock.now
        while !Task.isCancelled, generation == gen, !socket.isClosed {
            if versions != (zoneSelectionVersion, peerLookupVersion) {
                versions = (zoneSelectionVersion, peerLookupVersion)
                sent = 0
                next = .now
            }
            if ContinuousClock.now >= next {
                let lookup = NBPBuilder.lookupPacket(
                    object: "=", type: "=", zone: "*", id: UInt8.random(in: 1...255), address: socket.boundAddress
                )
                try? await socket.sendDDP(
                    destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                    sourceSocket: socket.number, protocolType: DDPConstants.protocolNBP, payload: lookup
                )
                next = .now + backoff[min(sent, backoff.count - 1)]
                sent += 1
                if pruneStaleEntries(for: interface, now: Date()) { recomputePublished() }
            }
            for question in dueRoomQuestions(on: interface) {
                try? await socket.sendDDP(
                    destination: question.room, sourceSocket: socket.number,
                    protocolType: DDPConstants.protocolATP, payload: question.request
                )
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        reader.cancel()
        socket.closeNow()
    }
}

#endif
