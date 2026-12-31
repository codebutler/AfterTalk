// RoutedZonesEndToEndTests.swift
// AFPSessionTests
//
// End-to-end verification of a two-network routed AppleTalk internet:
//   Net 100 ("Engineering") <--- Simulated AppleTalk Router ---> Net 200 ("Media Lab")
//
// Proves:
// 1. Client on Net 100 discovers A-ROUTER (100.1) via ZIP GetNetInfo and re-acquires inside 100...105.
// 2. Client enumerates zones ["Engineering", "Media Lab"] via ZIP GetZoneList.
// 3. Client sends NBP BrRq to 100.1:2 for =:AFPServer@Media Lab.
// 4. Router converts BrRq -> LkUp on Net 200; Server on Net 200 (registered as "RemoteMac:AFPServer@*")
//    filters by its learned zone ("Media Lab") and replies directly to Client's 100.x tuple address via 200.1.
// 5. Client connects via AppleTalkTransport + AFPClient across the router to RemoteMac on Net 200,
//    logs in as guest, opens "Macintosh HD", and reads a file!

import Foundation
import Testing
import TestSupport
@testable import AFPServer
@testable import AFPProtocol
@testable import AppleTalkCore

/// Two-port simulated Phase 2 AppleTalk router bridging two `VirtualEthernet` segments.
private final class SimulatedAppleTalkRouter: @unchecked Sendable {
    struct Port {
        let lan: VirtualEthernet
        let mac: [UInt8]
        let net: UInt16
        let node: UInt8
        let range: AppleTalkNetworkRange
        let zone: String
        var proto: [UInt8] { [0, UInt8(net >> 8), UInt8(net & 0xFF), node] }
    }

    let portA: Port
    let portB: Port
    private let lock = NSLock()
    /// Known station MACs per segment (gleaned from frames & AARP on each segment).
    private var macTable: [AppleTalkAddress: (portIndex: Int, mac: [UInt8])] = [:]

    init(
        lanA: VirtualEthernet, rangeA: AppleTalkNetworkRange, zoneA: String,
        lanB: VirtualEthernet, rangeB: AppleTalkNetworkRange, zoneB: String
    ) {
        self.portA = Port(
            lan: lanA, mac: [0x02, 0xAA, 0x00, 0x00, 0x01, 0x01],
            net: rangeA.start, node: 1, range: rangeA, zone: zoneA
        )
        self.portB = Port(
            lan: lanB, mac: [0x02, 0xAA, 0x00, 0x00, 0x02, 0x01],
            net: rangeB.start, node: 1, range: rangeB, zone: zoneB
        )
        lanA.add(mac: portA.mac) { [weak self] frame in self?.receive(frame, onPort: 0) }
        lanB.add(mac: portB.mac) { [weak self] frame in self?.receive(frame, onPort: 1) }
    }

    private func port(_ index: Int) -> Port { index == 0 ? portA : portB }
    private func otherPort(_ index: Int) -> Port { index == 0 ? portB : portA }

    private func receive(_ frame: Data, onPort index: Int) {
        guard frame.count >= 14, let parsed = EtherTalkFramer.parse(frame) else { return }
        let srcMac = Array(frame[(frame.startIndex + 6)..<(frame.startIndex + 12)])
        let ingress = port(index)

        // 1. Handle AARP (learn station MACs from requests/responses and defend router port against requests & probes)
        if !parsed.isAppleTalk {
            guard let aarp = AARPHelper.parse(parsed.payload) else { return }
            let srcNet = UInt16(aarp.sourceProto[1]) << 8 | UInt16(aarp.sourceProto[2])
            let srcNode = aarp.sourceProto[3]
            if aarp.function != 3 && srcNode != 0 && srcNode != 0xFF {
                lock.withLock {
                    macTable[AppleTalkAddress(network: srcNet, node: srcNode, socket: 0)] = (index, srcMac)
                }
            }
            // Defend router port against both AARP Request (1) and AARP Probe (3)
            if (aarp.function == 1 || aarp.function == 3) && aarp.targetProto == ingress.proto {
                let resp = AARPHelper.buildResponse(
                    sourceMac: MacAddress(bytes: ingress.mac),
                    sourceProto: ingress.proto,
                    targetMac: MacAddress(bytes: srcMac),
                    targetProto: aarp.sourceProto
                )
                let out = EtherTalkFramer.buildAARPFrame(
                    destination: MacAddress(bytes: srcMac),
                    source: MacAddress(bytes: ingress.mac),
                    payload: resp
                )
                ingress.lan.forward(out, from: ingress.mac)
            }
            return
        }

        // 2. Parse DDP
        guard let ddp = DDPHelper.parse(parsed.payload) else { return }
        if ddp.source.node != 0 && ddp.source.node != 0xFF {
            lock.withLock {
                macTable[AppleTalkAddress(network: ddp.source.network, node: ddp.source.node, socket: 0)] = (index, srcMac)
            }
        }

        // 3. ZIP GetNetInfo Request (DDP type 6, socket 6)
        if ddp.protocolType == ZIPConstants.ddpProtocolType && ddp.destination.socket == ZIPConstants.socket,
           ddp.payload.first == ZIPConstants.getNetInfoRequest {
            let reply = ZIPBuilder.getNetInfoReply(
                flags: ZIPConstants.flagZoneInvalid | ZIPConstants.flagOnlyOneZone,
                networkRange: ingress.range,
                requestedZoneName: "",
                multicastAddress: ZIPZoneMulticast.ethernetAddress(for: ingress.zone),
                defaultZoneName: ingress.zone
            )
            let replyDDP = DDPHelper.buildLongHeader(
                destination: ddp.source,
                source: AppleTalkAddress(network: ingress.net, node: ingress.node, socket: ZIPConstants.socket),
                protocolType: ZIPConstants.ddpProtocolType,
                payload: reply
            )
            let out = EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: srcMac),
                source: MacAddress(bytes: ingress.mac),
                payload: replyDDP
            )
            ingress.lan.forward(out, from: ingress.mac)
            return
        }

        // 4. ZIP ATP GetZoneList / GetMyZone / GetLocalZones (DDP type 3, socket 6, addressed to router)
        if ddp.protocolType == DDPConstants.protocolATP && ddp.destination.socket == ZIPConstants.socket,
           ddp.destination.network == ingress.net && ddp.destination.node == ingress.node,
           ddp.payload.count >= 8 {
            let tid = (UInt16(ddp.payload[2]) << 8) | UInt16(ddp.payload[3])
            let fn = ddp.payload[4]
            let zones: [String]
            switch fn {
            case ZIPConstants.atpGetMyZone, ZIPConstants.atpGetLocalZones:
                zones = [ingress.zone]
            case ZIPConstants.atpGetZoneList:
                zones = [portA.zone, portB.zone]
            default:
                return
            }
            let reply = ZIPBuilder.atpQueryReplyPacket(transactionID: tid, isLastPacket: true, zones: zones)
            let replyDDP = DDPHelper.buildLongHeader(
                destination: ddp.source,
                source: AppleTalkAddress(network: ingress.net, node: ingress.node, socket: ZIPConstants.socket),
                protocolType: DDPConstants.protocolATP,
                payload: reply
            )
            let out = EtherTalkFramer.buildAppleTalkFrame(
                destination: MacAddress(bytes: srcMac),
                source: MacAddress(bytes: ingress.mac),
                payload: replyDDP
            )
            ingress.lan.forward(out, from: ingress.mac)
            return
        }

        // 5. NBP BrRq (DDP type 2, socket 2, function 1) -> convert to LkUp on matching zone's segment!
        if ddp.protocolType == DDPConstants.protocolNBP && ddp.destination.socket == NBPConstants.nisSocket,
           ddp.payload.count >= 2 && (ddp.payload[0] >> 4) == NBPConstants.brRq {
            // Rewrite function nibble from BrRq (1) to LkUp (2) and parse requested zone
            var lkUp = Data(ddp.payload)
            lkUp[0] = (NBPConstants.lookup << 4) | (lkUp[0] & 0x0F)
            guard let (_, tuple) = NBPParser.parseLookupRequest(lkUp) else { return }

            for targetIndex in [0, 1] {
                let egress = port(targetIndex)
                if AppleTalkNameCodec.equalsCaseInsensitive(tuple.zone, egress.zone) {
                    let fwdDDP = DDPHelper.buildLongHeader(
                        destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                        source: AppleTalkAddress(network: egress.net, node: egress.node, socket: NBPConstants.nisSocket),
                        protocolType: DDPConstants.protocolNBP,
                        payload: lkUp,
                        hopCount: 1
                    )
                    let out = EtherTalkFramer.buildAppleTalkFrame(
                        destination: EtherTalkConstants.broadcastMac,
                        source: MacAddress(bytes: egress.mac),
                        payload: fwdDDP
                    )
                    egress.lan.forward(out, from: egress.mac)
                }
            }
            return
        }

        // 6. Standard DDP forwarding between segments
        let egress = otherPort(index)
        guard egress.range.contains(ddp.destination.network) else { return }
        let destKey = AppleTalkAddress(network: ddp.destination.network, node: ddp.destination.node, socket: 0)
        let destMac: [UInt8]
        if ddp.destination.node == 0xFF {
            destMac = EtherTalkConstants.broadcastMac.bytes
        } else if let entry = lock.withLock({ macTable[destKey] }), entry.portIndex != index {
            destMac = entry.mac
        } else {
            destMac = EtherTalkConstants.broadcastMac.bytes
        }
        let fwdDDP = DDPHelper.buildLongHeader(
            destination: ddp.destination,
            source: ddp.source,
            protocolType: ddp.protocolType,
            payload: ddp.payload,
            hopCount: 1
        )
        let out = EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: destMac),
            source: MacAddress(bytes: egress.mac),
            payload: fwdDDP
        )
        egress.lan.forward(out, from: egress.mac)
    }
}

@Suite("Routed AppleTalk Zones End-to-End", .timeLimit(.minutes(1)))
struct RoutedZonesEndToEndTests {
    @Test("Discover zones via ZIP, find AFPServer in remote zone via NBP BrRq, connect & read file across router")
    func crossZoneDiscoveryAndAFPRead() async throws {
        let lanEng = VirtualEthernet()
        let lanMedia = VirtualEthernet()
        let _router = SimulatedAppleTalkRouter(
            lanA: lanEng, rangeA: AppleTalkNetworkRange(start: 100, end: 105), zoneA: "Engineering",
            lanB: lanMedia, rangeB: AppleTalkNetworkRange(start: 200, end: 205), zoneB: "Media Lab"
        )
        _ = _router

        // --- Server on Net 200 ("Media Lab") ---
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-zone-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let expectedContents = Data("Hello across AppleTalk zones!".utf8)
        try expectedContents.write(to: tempRoot.appendingPathComponent("Hello.txt"))

        let serverMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x02, 0x10]
        let serverDev = QueuedFrameDevice { lanMedia.forward($0, from: serverMac) }
        lanMedia.add(mac: serverMac) { serverDev.deliver($0) }
        defer { serverDev.close() }

        let serverService = LocalAppleTalkService(device: serverDev, mac: serverMac)
        let (serverAddr, serverDiscovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "lanMedia",
            io: serverService,
            replySocket: 0x20,
            fetchZoneList: false,
            probeTimeout: .seconds(2)
        )
        #expect((200...205).contains(serverAddr.network))
        #expect(serverDiscovery.myZone == "Media Lab")

        let volume = LocalFilesystemVolume(name: "Macintosh HD", volumeID: 1, rootPath: tempRoot)
        let config = AFPServerConfig(
            serverName: "RemoteMac",
            interface: "lanMedia",
            localNode: serverAddr.node,
            network: serverAddr.network,
            allowGuest: true
        )
        let afpServer = try await AFPServerCore(config: config, volumes: [volume], ioFactory: { serverService })
        let serverTask = Task { try await afpServer.start() }
        defer {
            serverTask.cancel()
            Task { await afpServer.stop() }
        }
        await afpServer.waitUntilListening()

        // --- Client Discovery on Net 100 ("Engineering") ---
        let clientDiscMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x01, 0x20]
        let clientDiscDev = QueuedFrameDevice { lanEng.forward($0, from: clientDiscMac) }
        lanEng.add(mac: clientDiscMac) { clientDiscDev.deliver($0) }
        defer { clientDiscDev.close() }

        let discService = LocalAppleTalkService(device: clientDiscDev, mac: clientDiscMac)
        let (clientAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: "lanEng",
            io: discService,
            replySocket: 0x20,
            fetchZoneList: true,
            probeTimeout: .seconds(2),
            queryTimeout: .seconds(2)
        )
        #expect((100...105).contains(clientAddr.network))
        #expect(discovery.myZone == "Engineering")
        #expect(discovery.zones == ["Engineering", "Media Lab"])

        // Lookup in local zone "Engineering" -> should NOT see RemoteMac (which is in "Media Lab")
        let engServers = try await AppleTalkZoneDiscovery.nbpLookup(
            io: discService,
            localAddress: clientAddr,
            replySocket: 0x20,
            router: discovery.router,
            object: "=",
            type: "AFPServer",
            zone: "Engineering",
            timeout: .milliseconds(300),
            retryInterval: .milliseconds(150)
        )
        #expect(engServers.isEmpty)

        // Lookup in remote zone "Media Lab" -> MUST discover RemoteMac on Net 200!
        let mediaServers = try await AppleTalkZoneDiscovery.nbpLookup(
            io: discService,
            localAddress: clientAddr,
            replySocket: 0x20,
            router: discovery.router,
            object: "=",
            type: "AFPServer",
            zone: "Media Lab",
            timeout: .seconds(2),
            retryInterval: .milliseconds(300)
        )
        #expect(mediaServers.count == 1)
        let remote = try #require(mediaServers.first)
        #expect(remote.object == "RemoteMac")
        #expect(remote.zone == "Media Lab")
        #expect((200...205).contains(remote.network))

        // --- AFPClient connects across router from Net 100 to RemoteMac on Net 200 ---
        let afpClientMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x01, 0x21]
        let afpClientDev = QueuedFrameDevice { lanEng.forward($0, from: afpClientMac) }
        lanEng.add(mac: afpClientMac) { afpClientDev.deliver($0) }
        defer { afpClientDev.close() }

        let transport = AppleTalkTransport(
            interface: "lanEng",
            serverSLS: AppleTalkAddress(network: remote.network, node: remote.node, socket: remote.socket),
            localNode: 42,
            ioFactory: { LocalAppleTalkService(device: afpClientDev, mac: afpClientMac) }
        )
        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()
        defer { Task { await client.disconnect() } }

        let volumes = try await client.getVolumes()
        #expect(volumes.map(\.name) == ["Macintosh HD"])

        let volumeID = try await client.openVolume(name: "Macintosh HD")
        let files = try await client.enumerate(volumeID: volumeID, directoryID: 2)
        #expect(files.map(\.name) == ["Hello.txt"])

        let fork = try await client.openFork(volumeID: volumeID, directoryID: 2, path: "Hello.txt", resourceFork: false, accessMode: .readOnly)
        let readData = try await client.read(forkRefNum: fork, offset: 0, length: 128)
        try await client.closeFork(fork)
        #expect(readData == expectedContents)
        await client.disconnect()
        await afpServer.stop()
    }
}
