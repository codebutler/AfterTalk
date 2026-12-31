// RealHardwareQuirkGuardTests.swift
// AppleTalkCoreTests
//
// Unit and loopback tests for Issue #353 real-hardware AppleTalk L2/DDP/TashTalk
// interoperability quirk guards:
// - TashTalk v2 Self-ID probe (`0x04` -> `0x00 0xFB 'TT'vvv`, `lampmerchant/tashtalk #2`)
// - TashTalk USB hotplug disconnect/reconnect recovery & non-hanging shutdown (`tashrouter #12`)
// - BlueSCSI Wi-Fi DaynaPORT 4-byte-padded 802.3 LLC length tolerance (`BlueSCSI-v2 #400`)
// - Linux 6.9+ bogus `0.0` (and `0xFF`) source datagram drop (`tashrouter #8`)
// - ImageWriter LocalTalk Option card Extended DDP NBP lookup (`tashrouter PR #2`)

import Testing
import Foundation
@testable import AppleTalkCore

@Suite("Real-Hardware AppleTalk & TashTalk Quirk Guards (#353)")
struct RealHardwareQuirkGuardTests {

    // MARK: - TashTalk v2 Self-ID Wire Codec & Discovery (lampmerchant/tashtalk #2)

    @Test("TashTalk v2 Self-ID wire query, response, and RXDecoder mid-frame interleaving")
    func tashTalkSelfIDWireAndDecoder() {
        #expect(TashTalkFrameCodec.encodeSelfIDQuery() == Data([0x04]))

        let selfID = TashTalkSelfID(major: 2, minor: 1, patch: 3)
        #expect(selfID.displayVersion == "2.1.3")
        #expect("\(selfID.magic)\(selfID.rawVersion)" == "TT213")

        let encoded = TashTalkFrameCodec.encodeSelfIDResponse(selfID)
        #expect(encoded == Data([0x00, 0xFB, 0x54, 0x54, 0x32, 0x31, 0x33]))

        // Build an escaped LLAP frame and interleave the Self-ID response RIGHT IN THE MIDDLE
        // of the frame bytes, then feed byte-by-byte to verify out-of-band parsing never
        // corrupts the LLAP frame in progress.
        let llap = Data([0x01, 0x02, 0x01, 0x00, 0x05, 0x20, 0x20, 0x04])
        let withFCS = LocalTalkFCS.appendFCS(to: llap)
        let wireFrame = TashTalkFrameCodec.encodeEscapedRXBytes(withFCS)

        // Split at byte 3 (between LLAP header `[01, 02, 01]` and escaped literal zero `[00, FF]`)
        // so the Self-ID sequence arrives on a valid byte boundary mid-frame.
        var combined = Data()
        combined.append(wireFrame.prefix(3))
        combined.append(encoded)
        combined.append(wireFrame.dropFirst(3))

        var decoder = TashTalkFrameCodec.RXDecoder()
        var events: [TashTalkFrameCodec.RXEvent] = []
        for byte in combined {
            events.append(contentsOf: decoder.feed(Data([byte])))
        }

        #expect(events.count == 2)
        if case .selfID(let parsed) = events[0] {
            #expect(parsed == selfID)
        } else {
            Issue.record("Expected first event to be .selfID, got \(events[0])")
        }
        if case .frame(let parsedFrame) = events[1] {
            #expect(parsedFrame.destinationNode == 0x01)
            #expect(parsedFrame.sourceNode == 0x02)
            #expect(parsedFrame.lapType == 0x01)
            #expect(parsedFrame.payload == Data([0x00, 0x05, 0x20, 0x20, 0x04]))
        } else {
            Issue.record("Expected second event to be .frame, got \(events[1])")
        }

        // Malformed Self-ID magic ("XX213") must be discarded cleanly without emitting .selfID
        var badDecoder = TashTalkFrameCodec.RXDecoder()
        let badEvents = badDecoder.feed(Data([0x00, 0xFB, 0x58, 0x58, 0x32, 0x31, 0x33]))
        #expect(badEvents.isEmpty)
    }

    @Test("TashTalkConstants parses 'auto' and 'tashtalk://auto' Self-ID discovery specs")
    func tashTalkAutoSpecs() {
        #expect(TashTalkConstants.parseSpec("auto") == "auto")
        #expect(TashTalkConstants.parseSpec("AUTO") == "auto")
        #expect(TashTalkConstants.parseSpec("tashtalk://auto") == "auto")
        #expect(TashTalkConstants.parseSpec("tashtalk:auto") == "auto")
        #expect(TashTalkConstants.isAutoSpec("auto"))
        #expect(TashTalkConstants.isAutoSpec("tashtalk://auto"))
        #expect(TashTalkConstants.isAutoSpec(""))
        #expect(!TashTalkConstants.isAutoSpec("/dev/cu.usbserial-TT1"))
    }

    @Test("TashTalkDiscovery probes candidate serial ports and identifies v2 bridges vs silent ports")
    func tashTalkSelfIDDiscovery() async {
        let bus = VirtualTashTalkBus()
        let bridgeStream = bus.attachPort(
            name: "bridge-v2",
            selfID: TashTalkSelfID(major: 2, minor: 2, patch: 0),
            overrideSelfID: true
        )
        let legacyStream = bus.attachPort(name: "legacy-v1", selfID: nil, overrideSelfID: true)

        let discovered = await TashTalkDiscovery.discoverDevices(
            candidates: [
                SerialPortDevice(path: "/dev/cu.usbserial-legacy", name: "legacy", kind: .usbSerial),
                SerialPortDevice(path: "/dev/cu.usbserial-tt220", name: "tt220", kind: .usbSerial),
            ],
            timeout: .milliseconds(150),
            streamFactory: { device in
                if device.path.contains("tt220") { return bridgeStream }
                return legacyStream
            }
        )

        #expect(discovered.count == 1)
        #expect(discovered[0].device.path == "/dev/cu.usbserial-tt220")
        #expect(discovered[0].selfID == TashTalkSelfID(major: 2, minor: 2, patch: 0))
    }

    // MARK: - TashTalk USB Hotplug Recovery & Non-Hanging Shutdown (tashrouter #12)

    @Test("TashTalkService recovers from USB disconnect/reconnect and preserves node address & DDP flow")
    func tashTalkHotplugReconnect() async throws {
        let bus = VirtualTashTalkBus()
        let peerStream = bus.attachPort(name: "peer")
        let peer = TashTalkService(
            devicePath: "/virtual/peer",
            preferredNode: 20,
            probeCount: 3,
            probeInterval: .milliseconds(5),
            streamFactory: { peerStream }
        )
        try await peer.open(interface: "tashtalk:///virtual/peer", promiscuous: true)
        defer { Task { await peer.close() } }

        final class ReconnectBox: @unchecked Sendable {
            private let lock = NSLock()
            var activeStream: VirtualTashTalkPort?
            var opens = 0

            func nextStream(bus: VirtualTashTalkBus) -> VirtualTashTalkPort {
                let count = lock.withLock { () -> Int in
                    opens += 1
                    return opens
                }
                let s = bus.attachPort(name: "host-\(count)")
                lock.withLock { activeStream = s }
                return s
            }
        }
        let box = ReconnectBox()
        let host = TashTalkService(
            devicePath: "/virtual/host",
            preferredNode: 10,
            probeCount: 3,
            probeInterval: .milliseconds(5),
            hotplugPolicy: TashTalkHotplugPolicy(
                enabled: true,
                initialRetryDelay: .milliseconds(25),
                maxRetryDelay: .milliseconds(50)
            ),
            streamFactory: { box.nextStream(bus: bus) }
        )

        try await host.open(interface: "tashtalk:///virtual/host", promiscuous: true)
        let originalAddr = await host.acquiredLocalAddress()
        #expect(originalAddr?.node == 10)
        #expect(await host.currentLinkState() == .connected)

        // Simulate abrupt USB unplug on the active stream
        if let current = box.activeStream {
            await current.simulateDisconnect()
        }

        // Wait for hotplug loop to reconnect onto a fresh stream and restore node bitmap
        var reconnected = false
        for _ in 0..<40 {
            let count = await host.hotplugReconnectCount()
            let state = await host.currentLinkState()
            if count >= 1 && state == .connected {
                reconnected = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reconnected)
        #expect(await host.acquiredLocalAddress() == originalAddr)

        // Verify bidirectional DDP traffic resumes seamlessly after hotplug reconnect
        // (use socket 0x20 / ATP so peer's built-in AEP Echoer on socket 4 doesn't swallow it)
        let dest = AppleTalkAddress(network: 0, node: 20, socket: 0x20)
        try await host.sendDDP(destination: dest, sourceSocket: 0x20, protocolType: DDPConstants.protocolATP, payload: Data([0x40, 0xAA, 0xBB]))

        var received: AppleTalkDatagram?
        for _ in 0..<25 {
            // The host's own RTMP Request, sent when it started, may come first.
            if let dg = try await peer.readDDP(), dg.protocolType == DDPConstants.protocolATP {
                received = dg
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(received?.sourceNode == 10)
        #expect(received?.payload == Data([0x40, 0xAA, 0xBB]))

        await host.close()
        #expect(await host.currentLinkState() == .disconnected)
    }

    @Test("TashTalkService.close() returns promptly without hanging when USB bridge is unplugged (tashrouter #12)")
    func tashTalkCloseWhileUnpluggedDoesNotHang() async throws {
        let bus = VirtualTashTalkBus()
        let firstStream = bus.attachPort(name: "unplug-host")

        final class UnplugBox: @unchecked Sendable {
            private let lock = NSLock()
            var attempts = 0
            func next(first: VirtualTashTalkPort) throws -> any SerialByteStream {
                let n = lock.withLock { () -> Int in
                    attempts += 1
                    return attempts
                }
                if n == 1 { return first }
                throw SerialPortError.openFailed(path: "/virtual/unplugged", errno: ENOENT, message: "unplugged")
            }
        }
        let box = UnplugBox()
        let svc = TashTalkService(
            devicePath: "/virtual/unplugged",
            preferredNode: 33,
            probeCount: 2,
            probeInterval: .milliseconds(5),
            hotplugPolicy: TashTalkHotplugPolicy(enabled: true, initialRetryDelay: .milliseconds(30), maxRetryDelay: .milliseconds(60)),
            streamFactory: { try box.next(first: firstStream) }
        )

        try await svc.open(interface: "tashtalk:///virtual/unplugged", promiscuous: true)
        await firstStream.simulateDisconnect()

        // Let hotplug loop enter disconnected/reconnecting retry state
        try await Task.sleep(for: .milliseconds(80))
        let start = ContinuousClock.now
        await svc.close()
        let elapsed = ContinuousClock.now - start
        #expect(elapsed < .seconds(2))
        #expect(await svc.currentLinkState() == .disconnected)
    }

    // MARK: - BlueSCSI Wi-Fi DaynaPORT 4-Byte-Padded 802.3 Length Tolerance (BlueSCSI-v2 #400)

    @Test("EtherTalkFramer tolerates BlueSCSI-v2 #400 4-byte-padded 802.3 lengths and slices exact DDP length")
    func blueSCSIPadded8023LengthTolerance() {
        let dstMAC: [UInt8] = [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF]
        let srcMAC: [UInt8] = [0x02, 0x11, 0x22, 0x33, 0x44, 0x55]
        let ddpSNAP: [UInt8] = [0x08, 0x00, 0x07, 0x80, 0x9B]

        // Exact upstream examples from BlueSCSI-v2 #400:
        // ddp=21 -> 802.3=32 (exact=29, +3 pad), ddp=37 -> 802.3=48 (exact=45, +3 pad), ddp=50 -> 802.3=60 (exact=58, +2 pad)
        for ddpLen in [21, 37, 50] {
            let payloadLen = ddpLen - 13
            let payload = Data((0..<payloadLen).map { UInt8($0 & 0xFF) })
            let ddpBytes = DDPHelper.buildLongHeader(
                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: 2),
                source: AppleTalkAddress(network: 100, node: 42, socket: 2),
                protocolType: DDPConstants.protocolNBP,
                payload: payload
            )
            #expect(ddpBytes.count == ddpLen)

            let exact8023Len = 8 + ddpLen
            let padded8023Len = DDPWireDoctor.blueSCSIPadded8023Length(forDDPLength: ddpLen)
            #expect(padded8023Len % 4 == 0)
            #expect(padded8023Len >= exact8023Len && padded8023Len - exact8023Len <= 3)

            // Build Ethernet 802.3 + SNAP frame advertising the 4-byte-padded length
            var frame = Data()
            frame.append(contentsOf: dstMAC)
            frame.append(contentsOf: srcMAC)
            frame.append(UInt8((padded8023Len >> 8) & 0xFF))
            frame.append(UInt8(padded8023Len & 0xFF))
            frame.append(contentsOf: [0xAA, 0xAA, 0x03]) // LLC SNAP
            frame.append(contentsOf: ddpSNAP)
            frame.append(ddpBytes)
            // Append trailing zero padding up to 60B Ethernet minimum
            while frame.count < 60 { frame.append(0x00) }

            let parsed = EtherTalkFramer.parseDetailed(frame)
            #expect(parsed != nil)
            #expect(parsed?.hadPadded8023Length == true)
            #expect(parsed?.payload.count == ddpLen)
            #expect(parsed?.payload == ddpBytes)

            // Packet decoder must also decode cleanly and annotate the Wire Doctor quirk
            let decoded = AppleTalkPacketDecoder.decodeFrame(frame, interface: "en0", id: 1)
            #expect(decoded != nil)
            #expect(decoded?.details.contains(where: { $0.field == "Wire Doctor" }) == true)
        }

        // Non-4-byte-aligned overshoot (+5 bytes) MUST NOT be accepted as BlueSCSI padding,
        // and when it overshoots the captured frame bytes `parseDetailed` must return nil.
        let ddp = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 100, node: 1, socket: 4),
            source: AppleTalkAddress(network: 100, node: 2, socket: 4),
            protocolType: DDPConstants.protocolAEP,
            payload: Data([0x01, 0x02, 0x03, 0x04])
        )
        let badLen = 8 + ddp.count + 5 // +5 exceeds BlueSCSI 1..3 pad window
        #expect(!DDPWireDoctor.isTolerablePadded8023Length(
            snapLength: badLen,
            innerDDPLength: ddp.count,
            availableBytesAfterSNAP: ddp.count + 20
        ))
        var bogusFrame = Data()
        bogusFrame.append(contentsOf: dstMAC)
        bogusFrame.append(contentsOf: srcMAC)
        bogusFrame.append(UInt8((badLen >> 8) & 0xFF))
        bogusFrame.append(UInt8(badLen & 0xFF))
        bogusFrame.append(contentsOf: [0xAA, 0xAA, 0x03])
        bogusFrame.append(contentsOf: ddpSNAP)
        bogusFrame.append(ddp) // frame ends right after DDP, so badLen overshoots by 5 bytes
        #expect(EtherTalkFramer.parseDetailed(bogusFrame) == nil)
    }

    // MARK: - Linux 6.9+ 0.0 Source Datagram Drop (tashrouter #8)

    @Test("DDPWireDoctor rejects bogus source node 0x00 (Linux 6.9+ 0.0) and 0xFF")
    func bogusSourceDatagramGuard() async throws {
        let bogusZero = DDPDatagram(
            source: AppleTalkAddress(network: 0, node: 0, socket: 2),
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: 2),
            protocolType: DDPConstants.protocolNBP,
            payload: Data([0x21, 0x01])
        )
        let bogusBroadcast = DDPDatagram(
            source: AppleTalkAddress(network: 100, node: 0xFF, socket: 4),
            destination: AppleTalkAddress(network: 100, node: 10, socket: 4),
            protocolType: DDPConstants.protocolAEP,
            payload: Data([0x01])
        )
        let valid = DDPDatagram(
            source: AppleTalkAddress(network: 0, node: 42, socket: 4),
            destination: AppleTalkAddress(network: 100, node: 10, socket: 4),
            protocolType: DDPConstants.protocolAEP,
            payload: Data([0x01])
        )

        #expect(!DDPWireDoctor.isValidSource(bogusZero))
        #expect(!DDPWireDoctor.isValidSource(bogusBroadcast))
        #expect(DDPWireDoctor.isValidSource(valid))

        // Verify LocalAppleTalkService drops EtherTalk frames with 0.0 source and keeps valid ones
        let device = QueuedFrameDevice { _ in }
        let service = LocalAppleTalkService(device: device, mac: [0x02, 0x01, 0x02, 0x03, 0x04, 0x05])
        try await service.open(interface: "mock0", promiscuous: true)
        defer { Task { await service.close() } }

        let badDDPBytes = DDPHelper.buildLongHeader(
            destination: bogusZero.destination,
            source: bogusZero.source,
            protocolType: bogusZero.protocolType,
            payload: bogusZero.payload
        )
        let badEthFrame = EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF]),
            source: MacAddress(bytes: [0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE]),
            payload: badDDPBytes
        )
        let goodDDPBytes = DDPHelper.buildLongHeader(
            destination: valid.destination,
            source: valid.source,
            protocolType: valid.protocolType,
            payload: valid.payload
        )
        let goodEthFrame = EtherTalkFramer.buildAppleTalkFrame(
            destination: MacAddress(bytes: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF]),
            source: MacAddress(bytes: [0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE]),
            payload: goodDDPBytes
        )

        device.deliver(badEthFrame)
        device.deliver(goodEthFrame)

        // The bogus 0.0 frame is dropped; the first delivered datagram must be `valid`
        let drainedGood = try await service.readDDP()
        #expect(drainedGood?.sourceNet == valid.source.network)
        #expect(drainedGood?.sourceNode == valid.source.node)

        await service.close()
    }

    // MARK: - ImageWriter LocalTalk Extended DDP NBP Lookup (tashrouter PR #2)

    @Test("LocalTalk LLAPFrame.fromDDP always uses Long/Extended DDP (0x02) for NBP lookups")
    func localTalkNBPUsesExtendedDDP() {
        let nbpPayload = NBPBuilder.lookupPacket(
            object: "=",
            type: "ImageWriter",
            zone: "*",
            id: 7,
            address: AppleTalkAddress(network: 0, node: 10, socket: 0x20)
        )
        let llapNBP = LLAPFrame.fromDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            source: AppleTalkAddress(network: 0, node: 10, socket: 0x20),
            nextHopNode: 0xFF,
            protocolType: DDPConstants.protocolNBP,
            payload: nbpPayload,
            preferShortDDP: true
        )
        #expect(llapNBP.lapType == TashTalkConstants.lapDDPLong)
        #expect(DDPHelper.parse(llapNBP.payload, lapType: llapNBP.lapType)?.isShortHeader == false)

        // Non-NBP local datagram (AEP Echo) still uses compact Short DDP (0x01)
        let llapAEP = LLAPFrame.fromDDP(
            destination: AppleTalkAddress(network: 0, node: 20, socket: 4),
            source: AppleTalkAddress(network: 0, node: 10, socket: 0x20),
            nextHopNode: 20,
            protocolType: DDPConstants.protocolAEP,
            payload: Data([0x01, 0x42]),
            preferShortDDP: true
        )
        #expect(llapAEP.lapType == TashTalkConstants.lapDDPShort)
    }
}
