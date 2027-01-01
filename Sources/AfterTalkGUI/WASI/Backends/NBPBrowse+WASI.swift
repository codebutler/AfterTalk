// NBPBrowse+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly backend for `NBPBrowseService` performing live EtherTalk
// Phase 2 (`wasm0`), TashTalk WebSerial, and RFC 1504 AURP NBP discovery.

#if os(WASI)

import Foundation
import AppleTalkCore
import Shared

// MARK: - NBPBrowseService WASI Backend

extension NBPBrowseService {
    /// Asks the chat rooms how many people they have, and waits a second for the answers.
    ///
    /// - Parameter open: Opens what sends the questions from a socket and gets the answers. Nothing is opened without
    ///   a question.
    private func askRooms(on interface: String, open: () async throws -> (any AppleTalkDatagramIO, socket: UInt8)) async {
        let questions = dueRoomQuestions(on: interface)
        guard !questions.isEmpty, let (io, socket) = try? await open() else { return }
        for question in questions {
            try? await io.sendDDP(
                destination: question.room, sourceSocket: socket,
                protocolType: DDPConstants.protocolATP, payload: question.request
            )
        }
        let deadline = ContinuousClock.now + .seconds(1)
        var unanswered = questions.count
        while unanswered > 0, ContinuousClock.now < deadline, !Task.isCancelled {
            do {
                // An AURP tunnel returns nothing already after 20 ms of silence.
                if let datagram = try await io.nextDatagram(before: deadline), takeRoomAnswer(datagram) { unanswered -= 1 }
            } catch { break }
        }
    }

    /// Runs live EtherTalk Phase 2 NBP (`=:=@*`) discovery over AfterTalk's real
    /// `AppleTalkNode` (`QueuedFrameDevice`) bridged into the browser's JS L2 switch
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 7, pp. 7-9–7-16).
    func runInterfaceWorker(
        interface: String,
        accessMode: NetworkAccessMode,
        helperWorking: Bool,
        generation gen: UInt64
    ) async {
        _ = (accessMode, helperWorking)
        // Handle TashTalk WebSerial hardware LocalTalk bridge alongside virtual `wasm0`.
        if TashTalkConstants.isTashTalkInterface(interface) {
            guard WASIWebSerialBridge.isSupported else {
                setStatus(
                    interface: interface,
                    state: .failed(WASIWebSerialBridge.tashTalkUnsupportedMessage),
                    generation: gen
                )
                return
            }
            do {
                _ = try await WASIWebSerialBridge.openTashTalkBridge()
                guard !Task.isCancelled && generation == gen else {
                    WASIWebSerialBridge.closeTashTalkBridge()
                    return
                }
                setStatus(interface: interface, state: .browsing, generation: gen)
                // TashTalk LLAP frames are bridged directly onto `l2-switch.mjs` and discovered
                // via the `wasm0` worker; keep the hardware bridge open until cancelled/disabled.
                while !Task.isCancelled && generation == gen && WASIWebSerialBridge.tashtalkPortOpen {
                    try? await Task.sleep(for: .milliseconds(500))
                }
                WASIWebSerialBridge.closeTashTalkBridge()
            } catch is CancellationError {
                WASIWebSerialBridge.closeTashTalkBridge()
            } catch {
                if generation == gen {
                    setStatus(interface: interface, state: .failed(error.localizedDescription), generation: gen)
                }
            }
            return
        }

        // Support RFC 1504 AURP peer discovery over `WASIAURPUDPWireLink` (UDP 387).
        if interface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(interface) {
            let tunnel = AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort,
                link: WASIAURPUDPWireLink(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                )
            )
            do {
                try await tunnel.open(interface: interface, promiscuous: true)
                guard !Task.isCancelled && generation == gen else {
                    await tunnel.close()
                    return
                }
                setStatus(interface: interface, state: .browsing, generation: gen)
                let localAddr = await tunnel.acquiredLocalAddress()
                    ?? AppleTalkAddress(network: AURPConstants.defaultLocalNetwork, node: AURPConstants.defaultLocalNode, socket: 0x26)
                let replySock: UInt8 = 0x26
                while !Task.isCancelled && generation == gen {
                    let zones = await tunnel.learnedZones()
                    let entities = (try? await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
                        io: tunnel,
                        localAddress: AppleTalkAddress(network: localAddr.network, node: localAddr.node, socket: replySock),
                        replySocket: replySock,
                        router: nil,
                        zones: zones.isEmpty ? ["*"] : zones,
                        object: "=",
                        type: "=",
                        targetZone: nil,
                        interface: interface,
                        timeout: .seconds(2)
                    )) ?? []
                    guard !Task.isCancelled && generation == gen else { break }
                    let now = Date()
                    var dirty = false
                    for ent in entities {
                        let entity = DiscoveredServer(
                            object: ent.object,
                            type: ent.type,
                            zone: ent.zone,
                            network: ent.address.network,
                            node: ent.address.node,
                            socket: ent.address.socket,
                            interface: interface,
                            lastSeen: now,
                            isUnavailable: false
                        )
                        add(entity, heardOn: interface)
                        dirty = true
                    }
                    let expired = pruneStaleEntries(for: interface, now: now)
                    if dirty || expired {
                        recomputePublished()
                    }
                    await askRooms(on: interface) { (tunnel, replySock) }
                    try? await Task.sleep(for: .seconds(4))
                }
                await tunnel.close()
            } catch is CancellationError {
                await tunnel.close()
            } catch {
                await tunnel.close()
                if generation == gen {
                    setStatus(interface: interface, state: .failed(String(describing: error)), generation: gen)
                }
            }
            return
        }

        // Only the virtual EtherTalk Phase 2 interface (`wasm0`) is backed by the browser's
        // JS L2 learning switch; skip desktop-only transports such as `ltoudp://` cleanly.
        guard interface == "wasm0" else {
            setStatus(interface: interface, state: .failed("Desktop app required"), generation: gen)
            return
        }
        let node = WASIVirtualEnvironment.node
        do {
            _ = try await node.start()
            guard !Task.isCancelled && generation == gen else { return }
            setStatus(interface: interface, state: .browsing, generation: gen)

            let schedule: [Duration] = [.milliseconds(600), .seconds(1), .seconds(2), .milliseconds(2500)]
            var step = 0
            var lastRefreshToken = WASIVirtualEnvironment.shared.nbpRefreshToken
            var lastZoneVersion = zoneSelectionVersion

            while !Task.isCancelled && generation == gen {
                // If an AppleTalk router is active on `wasm0` (e.g., P2P auto-bridge or user Router),
                // refresh the live ZIP zone list via `GetZoneList` so Chooser displays remote P2P
                // zones and multi-zone NBP `BrRq -> FwdReq -> LkUp` discovers remote Classic Macs
                // (*Inside AppleTalk, 2nd Ed.*, Ch. 8 pp. 8-14–8-20).
                var zonesToQuery: [String] = ["*"]
                if node.router != nil {
                    if let zoneResult = try? await node.discoverRouterAndZones(
                        probeTimeout: .milliseconds(200),
                        queryTimeout: .milliseconds(500)
                    ), let discoveredRouter = zoneResult.router {
                        registerDiscoveredRouter(
                            discoveredRouter,
                            myZone: zoneResult.myZone,
                            zones: zoneResult.zones,
                            for: interface,
                            generation: gen
                        )
                        if !zoneResult.zones.isEmpty {
                            let preferred = selectedZone
                            var ordered = zoneResult.zones
                            if preferred != "*",
                               let idx = ordered.firstIndex(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, preferred) }) {
                                let picked = ordered.remove(at: idx)
                                ordered.insert(picked, at: 0)
                            }
                            zonesToQuery = ordered
                        }
                    }
                } else if !zonesByInterface[interface, default: []].isEmpty {
                    routerByInterface.removeValue(forKey: interface)
                    zonesByInterface.removeValue(forKey: interface)
                    myZoneByInterface.removeValue(forKey: interface)
                    recomputeZones()
                }

                let now = Date()
                let selfAddr = node.address
                var dirty = false

                for queryZone in zonesToQuery {
                    guard !Task.isCancelled && generation == gen else { break }
                    let perZoneTimeout: Duration = zonesToQuery.count > 1 ? .milliseconds(550) : .milliseconds(900)
                    let perZoneInterval: Duration = zonesToQuery.count > 1 ? .milliseconds(275) : .milliseconds(450)
                    let tuples = (try? await node.lookup(
                        object: "=",
                        type: "=",
                        zone: queryZone,
                        timeout: perZoneTimeout,
                        interval: perZoneInterval,
                        limit: 128
                    )) ?? []
                    guard !Task.isCancelled && generation == gen else { break }

                    for tuple in tuples {
                        // In shared virtual LAN demo mode, hide AfterTalk's own locally hosted
                        // AFPServer from its own Chooser AppleShare list (remote Classic Macs on
                        // the virtual L2 switch still discover and mount AfterTalk via NBP), while
                        // preserving locally registered services like `TimeLord` for inspection.
                        if WASIVirtualEnvironment.isVirtualLANMode,
                           let selfAddr,
                           tuple.network == selfAddr.network && tuple.node == selfAddr.node,
                           tuple.type == "AFPServer" {
                            continue
                        }
                        // Per Inside AppleTalk Ch. 7 p. 7-17: LkUp-Reply carries "*" in the zone
                        // field; attribute the queried zone name when browsing a named zone.
                        let resolvedZone = (tuple.zone == "*" && queryZone != "*") ? queryZone : tuple.zone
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
                        dirty = true
                    }
                }
                guard !Task.isCancelled && generation == gen else { break }

                let expired = pruneStaleEntries(for: interface, now: now)
                if dirty || expired {
                    recomputePublished()
                }

                var roomSocket: AppleTalkSocket?
                await askRooms(on: interface) {
                    let socket = try await node.openSocket()
                    roomSocket = socket
                    return (socket, socket.number)
                }
                await roomSocket?.close()
                guard !Task.isCancelled && generation == gen else { break }

                let wait = schedule[min(step, schedule.count - 1)]
                step += 1
                let deadline = ContinuousClock.now + wait
                while ContinuousClock.now < deadline && !Task.isCancelled && generation == gen {
                    if WASIVirtualEnvironment.shared.nbpRefreshToken != lastRefreshToken
                        || zoneSelectionVersion != lastZoneVersion {
                        lastRefreshToken = WASIVirtualEnvironment.shared.nbpRefreshToken
                        lastZoneVersion = zoneSelectionVersion
                        step = 0
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
        } catch is CancellationError {
            // Normal stop
        } catch {
            if generation == gen {
                setStatus(interface: interface, state: .failed(error.localizedDescription), generation: gen)
            }
        }
    }
}

#endif
