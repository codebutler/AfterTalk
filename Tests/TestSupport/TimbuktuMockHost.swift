// TimbuktuMockHost.swift
// TestSupport
//
// In-memory mock Farallon / Netopia Timbuktu Pro host implementing the verified
// `0x0023` (2-step) and `0x0020`/`0x22` (legacy 1-step) wire protocols for deterministic
// unit & loopback testing (never a substitute for live System 7.5.5 QEMU interop!).
//
// Authoritative reverse-engineered specification:
// `docs/reverse-engineering/11-timbuktu.md` §§3–6.

public import Foundation
import AppleTalkCore
public import TimbuktuProtocol
public import ClassicMacFormats
import Utilities

/// Deterministic in-memory mock Timbuktu Pro host implementing ``TimbuktuTransportProvider``
/// for loopback tests of auth (Guest, Registered User DES, Old Guest), QDP Observe/Control
/// screen streaming, Control input event reception, and Service 2 FlashNote / Send File reception.
public actor TimbuktuMockHost: TimbuktuTransportProvider {
    /// Recorded received file from a Service 2 FlashNote / Send File transfer.
    public struct ReceivedFile: Sendable, Equatable {
        public let filename: String
        public let fileType: UInt32
        public let fileCreator: UInt32
        public let dataFork: Data
        public let resourceFork: Data
    }

    /// Recorded raw Control input packet received on a ScreenShare stream.
    public struct ReceivedInput: Sendable, Equatable {
        public let opcode: UInt8
        public let payload: Data
    }

    /// Host configuration for loopback scenarios.
    public struct Configuration: Sendable {
        public var hostName: String = "Quadra 800"
        public var machineInfo: String = "Macintosh Quadra 800 (System 7.5.5)"
        public var guestAllowed: Bool = true
        public var registeredUsers: [String: String] = ["admin": "secret"]
        public var oldGuestPassword: String? = nil
        public var legacyOnlyMode: Bool = false
        public var screenWidth: Int = 64
        public var screenHeight: Int = 48
        public var challenge: Data = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
        public var initialQDPFrames: [Data] = []
        /// Initial Scrap Manager flavors served by Service 4 (`clipboard`).
        public var initialClipboardFlavors: [MacScrapFlavor] = []
        /// Optional forced OSStatus error returned by Service 4 (`clipboard`) for error-path tests.
        public var clipboardErrorStatus: Int16 = 0
        /// Newest version of the file transfer service that the host speaks.
        public var sendVersion: UInt16 = TimbuktuConstants.maxSendVersion
        /// Newest version of the screen service that the host speaks.
        public var screenShareVersion: UInt16 = TimbuktuConstants.maxScreenShareVersion
        /// Steps of a file transfer (`TimbuktuWire.SendOpcode`) that fail, with their error.
        public var sendErrors: [UInt8: Int16] = [:]
        public init() {}
    }

    private struct PendingSession {
        let clientCookie: UInt32
        let hostToken: UInt32
        let service: TimbuktuServiceID
        let negotiatedVersion: UInt16
    }

    private var config: Configuration
    private var pendingSessions: [UInt16: PendingSession] = [:]
    private var nextPort: UInt16 = 200
    private var nextToken: UInt32 = 0x1020_3040
    private var receivedInputs: [ReceivedInput] = []
    private var receivedFiles: [ReceivedFile] = []
    private var clipboardFlavors: [MacScrapFlavor]
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var activeStreams: [UUID: TimbuktuLoopbackStream] = [:]

    public nonisolated let endpointDescription: String = "mock-timbuktu-host"

    public init(configuration: Configuration = Configuration()) {
        self.config = configuration
        self.clipboardFlavors = configuration.initialClipboardFlavors
    }

    /// Stops all active mock stream handlers and closes all server-side loopback streams.
    ///
    /// Call on test teardown so no background mock-host tasks outlive the test.
    public func stop() async {
        let streams = Array(activeStreams.values)
        activeStreams.removeAll()
        let tasks = Array(activeTasks.values)
        activeTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
        for stream in streams {
            await stream.close()
        }
        for task in tasks {
            await task.value
        }
    }

    private func finishStreamTask(id: UUID) {
        activeTasks.removeValue(forKey: id)
        activeStreams.removeValue(forKey: id)
    }

    public func recordedInputs() -> [ReceivedInput] {
        receivedInputs
    }

    public func recordedFiles() -> [ReceivedFile] {
        receivedFiles
    }

    /// Returns the mock host's current Scrap Manager flavors (updated by Service 4 push).
    public func currentClipboardFlavors() -> [MacScrapFlavor] {
        clipboardFlavors
    }

    /// Replaces the mock host's Scrap Manager flavors (served by Service 4 pull).
    public func setClipboardFlavors(_ flavors: [MacScrapFlavor]) {
        clipboardFlavors = flavors
    }

    // MARK: - TimbuktuTransportProvider

    public func sendTransaction(_ payload: Data, timeout: Duration) async throws -> Data {
        guard payload.count >= 4 else {
            throw TimbuktuError.malformedPacket("Mock host received < 4 B transaction")
        }
        let version = TimbuktuWire.readU16BE(payload, at: 0)
        let opcode = payload[payload.startIndex + 2]

        if config.legacyOnlyMode && version == TimbuktuConstants.modernProtocolVersion {
            return makeErrorReply(version: version, code: -12001)
        }

        if version == TimbuktuConstants.legacyInfoProtocolVersion && opcode == 0x00 {
            return encodeLegacyInfoReply()
        }

        if version == TimbuktuConstants.modernProtocolVersion || version == TimbuktuConstants.extendedProtocolVersion {
            switch opcode {
            case 0x00:
                let svc = payload.count >= 5 ? (TimbuktuServiceID(rawValue: payload[payload.startIndex + 4]) ?? .observe) : .observe
                return encodeModernInfoReply(version: version, service: svc)
            case 0x07:
                return handleSessionSetup(payload)
            default:
                return makeErrorReply(version: version, code: -12001)
            }
        }
        return makeErrorReply(version: version, code: -12001)
    }

    public func openStream(port: UInt16, timeout: Duration) async throws -> any TimbuktuStreamTransport {
        let (client, server) = TimbuktuLoopbackStream.makePair()
        if config.legacyOnlyMode {
            let taskID = UUID()
            activeStreams[taskID] = server
            activeTasks[taskID] = Task { [weak self] in
                guard let self else {
                    await server.close()
                    return
                }
                await self.serveLegacyStream(server)
                await self.finishStreamTask(id: taskID)
            }
        } else if let pending = pendingSessions.removeValue(forKey: port) {
            let taskID = UUID()
            activeStreams[taskID] = server
            activeTasks[taskID] = Task { [weak self] in
                guard let self else {
                    await server.close()
                    return
                }
                await self.serveModernStream(server, pending: pending)
                await self.finishStreamTask(id: taskID)
            }
        } else {
            await server.close()
        }
        return client
    }

    // MARK: - Info & Auth Handlers

    private func makeErrorReply(version: UInt16, code: Int16) -> Data {
        var buf = [UInt8](repeating: 0, count: 4)
        TimbuktuWire.writeU16BE(version, into: &buf, at: 0)
        TimbuktuWire.writeI16BE(code, into: &buf, at: 2)
        return Data(buf)
    }

    private func encodeModernInfoReply(version: UInt16, service: TimbuktuServiceID) -> Data {
        var buf = [UInt8](repeating: 0, count: 0x8E)
        TimbuktuWire.writeU16BE(version, into: &buf, at: 0x00)
        TimbuktuWire.writeI16BE(0, into: &buf, at: 0x02)
        TimbuktuWire.writePascalString(config.hostName, into: &buf, at: 0x04, slotLength: 34)
        TimbuktuWire.writePascalString(config.machineInfo, into: &buf, at: 0x26, slotLength: 66)
        buf[0x68] = TimbuktuPlatform.macintosh.rawValue
        buf[0x69] = TimbuktuAuthMethod.desChallengeResponse.rawValue
        for i in 0..<min(8, config.challenge.count) {
            buf[0x6A + i] = config.challenge[config.challenge.startIndex + i]
        }
        buf[0x76] = service.rawValue
        let svcVer: UInt16
        switch service {
        case .send: svcVer = config.sendVersion
        case .clipboard: svcVer = TimbuktuConstants.maxClipboardVersion
        default: svcVer = config.screenShareVersion
        }
        TimbuktuWire.writeU16BE(svcVer, into: &buf, at: 0x78)
        buf[0x7B] = config.guestAllowed ? 1 : 0
        buf[0x7C] = config.guestAllowed ? 0 : 1
        buf[0x7D] = config.oldGuestPassword != nil ? 1 : 0
        buf[0x7E] = config.registeredUsers.isEmpty ? 0 : 1
        return Data(buf)
    }

    private func encodeLegacyInfoReply() -> Data {
        var buf = [UInt8](repeating: 0, count: 0xD4)
        TimbuktuWire.writeU16BE(TimbuktuConstants.legacyInfoProtocolVersion, into: &buf, at: 0x00)
        TimbuktuWire.writeI16BE(0, into: &buf, at: 0x02)
        TimbuktuWire.writePascalString(config.hostName, into: &buf, at: 0x04, slotLength: 34)
        TimbuktuWire.writePascalString(config.machineInfo, into: &buf, at: 0x36, slotLength: 66)
        buf[0x79] = TimbuktuAuthMethod.scrambledPassword.rawValue
        for i in 0..<min(8, config.challenge.count) {
            buf[0x7A + i] = config.challenge[config.challenge.startIndex + i]
        }
        for svc: UInt8 in 0..<5 {
            let off = 0x84 + Int(svc) * 12
            buf[off + 0] = config.registeredUsers.isEmpty ? 0 : 1
            buf[off + 1] = config.guestAllowed ? 1 : 0
            buf[off + 2] = config.guestAllowed ? 0 : 1
            buf[off + 3] = config.oldGuestPassword != nil ? 1 : 0
            let legacyVer: UInt16
            switch svc {
            case 2: legacyVer = config.sendVersion
            case 4: legacyVer = TimbuktuConstants.maxClipboardVersion
            default: legacyVer = config.screenShareVersion
            }
            TimbuktuWire.writeU16BE(legacyVer, into: &buf, at: off + 6)
            TimbuktuWire.writeU16BE(UInt16(150 + svc), into: &buf, at: off + 8)
        }
        return Data(buf)
    }

    private func verifyAuth(
        authMethod: UInt8,
        authKind: UInt8,
        challenge: Data,
        desResponse: Data,
        username: String,
        rawPasswordSlot: [UInt8]
    ) -> Int16 {
        guard let kind = TimbuktuAuthKind(rawValue: authKind) else { return -12101 }
        switch kind {
        case .guest, .autoGuest:
            return config.guestAllowed ? 0 : -12101
        case .askPermission:
            return 0
        case .registeredUser:
            guard let expectedPass = config.registeredUsers[username] else { return -12104 }
            if authMethod == TimbuktuAuthMethod.desChallengeResponse.rawValue {
                let expectedResp = TimbuktuCrypto.registeredUserResponse(challenge: challenge, password: expectedPass)
                return expectedResp == desResponse ? 0 : -12105
            } else {
                let expectedScrambled = TimbuktuCrypto.encodeScrambledPassword(expectedPass)
                let len = Int(expectedScrambled[0])
                let actual = Array(rawPasswordSlot.prefix(len + 1))
                let expected = Array(expectedScrambled.prefix(len + 1))
                return actual == expected ? 0 : -12105
            }
        case .oldGuestPassword:
            guard let expectedPass = config.oldGuestPassword else { return -12101 }
            if authMethod == TimbuktuAuthMethod.desChallengeResponse.rawValue {
                let expectedResp = TimbuktuCrypto.oldGuestResponse(challenge: challenge, password: expectedPass)
                return expectedResp == desResponse ? 0 : -12105
            } else {
                let len = Int(rawPasswordSlot.first ?? 0)
                let decoded = MacRomanCodec.decode(Data(rawPasswordSlot.dropFirst().prefix(len))) ?? ""
                return decoded == expectedPass ? 0 : -12105
            }
        }
    }

    private func handleSessionSetup(_ req: Data) -> Data {
        guard req.count >= 0xA8 else { return makeErrorReply(version: 0x0023, code: -12001) }
        let version = TimbuktuWire.readU16BE(req, at: 0x00)
        let authMethod = req[req.startIndex + 0x04]
        let challenge = Data(req[(req.startIndex + 0x06)..<(req.startIndex + 0x0E)])
        let desResp = Data(req[(req.startIndex + 0x0E)..<(req.startIndex + 0x16)])
        let authKind = req[req.startIndex + 0x16]
        let username = TimbuktuWire.readPascalString(req, at: 0x18, maxSlotLength: 32)
        let passSlot = Array(req[(req.startIndex + 0x38)..<(req.startIndex + 0x48)])
        let svcID = TimbuktuServiceID(rawValue: req[req.startIndex + 0x95]) ?? .observe
        let maxSvcVer = TimbuktuWire.readU16BE(req, at: 0x96)
        let clientCookie = TimbuktuWire.readU32BE(req, at: 0x98)

        let authErr = verifyAuth(
            authMethod: authMethod,
            authKind: authKind,
            challenge: challenge,
            desResponse: desResp,
            username: username,
            rawPasswordSlot: passSlot
        )
        if authErr != 0 {
            return makeErrorReply(version: version, code: authErr)
        }

        let port = nextPort
        nextPort = (nextPort >= 250) ? 200 : nextPort + 1
        let token = nextToken
        nextToken &+= 1
        let maxSupported: UInt16
        switch svcID {
        case .send: maxSupported = config.sendVersion
        case .clipboard: maxSupported = TimbuktuConstants.maxClipboardVersion
        default: maxSupported = config.screenShareVersion
        }
        let negVer = min(maxSvcVer, maxSupported)
        pendingSessions[port] = PendingSession(
            clientCookie: clientCookie,
            hostToken: token,
            service: svcID,
            negotiatedVersion: negVer
        )

        var reply = [UInt8](repeating: 0, count: 0x2C)
        TimbuktuWire.writeU16BE(version, into: &reply, at: 0x00)
        TimbuktuWire.writeI16BE(0, into: &reply, at: 0x02)
        reply[0x04] = (authKind == TimbuktuAuthKind.askPermission.rawValue) ? 0x01 : 0x00
        reply[0x06] = TimbuktuPlatform.macintosh.rawValue
        reply[0x07] = svcID.rawValue
        TimbuktuWire.writeU16BE(negVer, into: &reply, at: 0x08)
        TimbuktuWire.writeU16BE(port, into: &reply, at: 0x0A)
        TimbuktuWire.writeU32BE(token, into: &reply, at: 0x0E)
        TimbuktuWire.writeU16BE(0xFFFF, into: &reply, at: 0x12)
        if svcID == .control || svcID == .observe {
            TimbuktuWire.writeI16BE(Int16(config.screenWidth), into: &reply, at: 0x24)
            TimbuktuWire.writeI16BE(Int16(config.screenHeight), into: &reply, at: 0x26)
            reply[0x29] = 1 // 1 monitor
            reply[0x2A] = 1 // color enabled
        }
        return Data(reply)
    }

    // MARK: - Stream Service Runners

    /// Reads exactly `count` bytes from an in-memory loopback `stream` without an artificial
    /// wall-clock timeout (exits cleanly on EOF or task cancellation via ``stop()``).
    ///
    /// Using an EOF/cancellation-driven read prevents the mock host from spuriously closing
    /// loopback sessions under heavy CI CPU contention while the client is still scheduled.
    private func readExactLoopback(from stream: TimbuktuLoopbackStream, count: Int) async -> Data? {
        var acc = Data(capacity: count)
        while acc.count < count {
            if Task.isCancelled { return nil }
            guard let chunk = try? await stream.receive(maxBytes: count - acc.count),
                  !chunk.isEmpty else {
                return nil
            }
            acc.append(chunk)
        }
        return acc
    }

    private func serveModernStream(_ stream: TimbuktuLoopbackStream, pending: PendingSession) async {
        defer { Task { await stream.close() } }
        guard let bind = await readExactLoopback(from: stream, count: 16) else {
            return
        }
        let cookie = TimbuktuWire.readU32BE(bind, at: 0)
        let token = TimbuktuWire.readU32BE(bind, at: 4)
        guard cookie == pending.clientCookie && token == pending.hostToken else {
            return
        }
        await runService(stream, service: pending.service, negotiatedVersion: pending.negotiatedVersion)
    }

    private func serveLegacyStream(_ stream: TimbuktuLoopbackStream) async {
        defer { Task { await stream.close() } }
        guard let req = await readExactLoopback(from: stream, count: 0xA2),
              req[req.startIndex] == TimbuktuConstants.legacyStreamMagic else {
            return
        }
        let authMethod = req[req.startIndex + 0x01]
        let challenge = Data(req[(req.startIndex + 0x02)..<(req.startIndex + 0x0A)])
        let desResp = Data(req[(req.startIndex + 0x0A)..<(req.startIndex + 0x12)])
        let authKind = req[req.startIndex + 0x12]
        let username = TimbuktuWire.readPascalString(req, at: 0x14, maxSlotLength: 32)
        let passSlot = Array(req[(req.startIndex + 0x34)..<(req.startIndex + 0x44)])
        let svcID = TimbuktuServiceID(rawValue: req[req.startIndex + 0x99]) ?? .observe
        let maxSvcVer = TimbuktuWire.readU16BE(req, at: 0x9A)

        let err = verifyAuth(
            authMethod: authMethod,
            authKind: authKind,
            challenge: challenge,
            desResponse: desResp,
            username: username,
            rawPasswordSlot: passSlot
        )
        var reply = [UInt8](repeating: 0, count: 0x1A)
        TimbuktuWire.writeI16BE(err, into: &reply, at: 0x00)
        reply[0x05] = svcID.rawValue
        let maxLegacy: UInt16
        switch svcID {
        case .send: maxLegacy = config.sendVersion
        case .clipboard: maxLegacy = TimbuktuConstants.maxClipboardVersion
        default: maxLegacy = config.screenShareVersion
        }
        let negVer = min(maxSvcVer, maxLegacy)
        TimbuktuWire.writeU16BE(negVer, into: &reply, at: 0x06)
        TimbuktuWire.writeI16BE(Int16(config.screenWidth), into: &reply, at: 0x08)
        TimbuktuWire.writeI16BE(Int16(config.screenHeight), into: &reply, at: 0x0A)
        reply[0x0D] = 1
        reply[0x0E] = 1
        try? await stream.send(Data(reply))
        guard err == 0 else { return }
        await runService(stream, service: svcID, negotiatedVersion: negVer)
    }

    private func runService(_ stream: TimbuktuLoopbackStream, service: TimbuktuServiceID, negotiatedVersion: UInt16) async {
        switch service {
        case .observe, .control:
            await runScreenShareHost(stream, qdpVer: negotiatedVersion)
        case .send:
            await runSendHost(stream, version: negotiatedVersion)
        case .clipboard:
            await runClipboardHost(stream)
        default:
            break
        }
    }

    /// Simulates Timbuktu Pro 5.0 Service 4 (`CH_TClipboardServiceHandler`,
    /// `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x1000aba0..0x1000add4`) over `stream`.
    private func runClipboardHost(_ stream: TimbuktuLoopbackStream) async {
        while let opData = await readExactLoopback(from: stream, count: 1) {
            let op = opData[opData.startIndex]
            if op == TimbuktuClipboardOpcode.noop.rawValue {
                continue
            } else if op == TimbuktuClipboardOpcode.pushStart.rawValue {
                // Read 4-byte allocSize, reply Int16 status.
                guard (await readExactLoopback(from: stream, count: 4)) != nil else {
                    return
                }
                let startErr = config.clipboardErrorStatus
                try? await stream.send(TimbuktuClipboardWire.encodeStatus(startErr))
                guard startErr == 0 else { continue }

                var incoming = Data()
                var aborted = false
                while let subOpData = await readExactLoopback(from: stream, count: 1) {
                    let subOp = subOpData[subOpData.startIndex]
                    if subOp == TimbuktuClipboardOpcode.pushChunk.rawValue {
                        guard let lenData = await readExactLoopback(from: stream, count: 2) else {
                            return
                        }
                        let len = Int(TimbuktuWire.readU16BE(lenData, at: 0))
                        guard len < 0x404 else { return }
                        if len > 0 {
                            guard let chunk = await readExactLoopback(from: stream, count: len) else {
                                return
                            }
                            incoming.append(chunk)
                        }
                    } else if subOp == TimbuktuClipboardOpcode.pushEnd.rawValue {
                        guard let flagData = await readExactLoopback(from: stream, count: 1) else {
                            return
                        }
                        aborted = flagData[flagData.startIndex] != 0
                        break
                    } else {
                        return
                    }
                }
                if !aborted {
                    if let decoded = try? MacClipboardCodec.decodeScrapBuffer(incoming) {
                        clipboardFlavors = decoded
                        try? await stream.send(TimbuktuClipboardWire.encodeStatus(0))
                    } else {
                        try? await stream.send(TimbuktuClipboardWire.encodeStatus(-50))
                    }
                }
            } else if op == TimbuktuClipboardOpcode.pullStart.rawValue {
                let prepErr = config.clipboardErrorStatus
                try? await stream.send(TimbuktuClipboardWire.encodeStatus(prepErr))
                guard prepErr == 0 else { continue }

                let (scrapData, maxFlavorBytes) = MacClipboardCodec.encodeScrapBuffer(clipboardFlavors)
                let header = TimbuktuClipboardWire.encodePullHeader(
                    maxFlavorBytes: maxFlavorBytes,
                    totalScrapBytes: UInt32(scrapData.count)
                )
                try? await stream.send(header)

                guard let ackData = await readExactLoopback(from: stream, count: 2),
                      let ackStatus = try? TimbuktuClipboardWire.decodeStatus(ackData),
                      ackStatus == 0 else {
                    continue
                }

                var offset = scrapData.startIndex
                while offset < scrapData.endIndex {
                    let end = min(offset + TimbuktuConstants.clipboardMaxChunkSize, scrapData.endIndex)
                    let chunk = Data(scrapData[offset..<end])
                    if let framed = try? TimbuktuClipboardWire.encodePullChunk(chunk) {
                        try? await stream.send(framed)
                    }
                    offset = end
                }
                try? await stream.send(TimbuktuClipboardWire.encodePullEnd(status: 0))
            } else {
                return
            }
        }
    }

    private func runScreenShareHost(_ stream: TimbuktuLoopbackStream, qdpVer: UInt16) async {
        // Advertise Host Capabilities (0x82, 5 bytes: [0x82][caps:u32 BE]) with compact keys + clipboard enabled.
        var caps = [UInt8](repeating: 0, count: 5)
        caps[0] = 0x82
        TimbuktuWire.writeU32BE(
            TimbuktuConstants.hostCapCompactKeys | TimbuktuConstants.hostCapClipboard,
            into: &caps,
            at: 1
        )
        try? await stream.send(Data(caps))

        // Send QDP stream header + configured frames (or default solid test frame).
        let header = TimbuktuQDPEncoder.encodeStreamHeader(
            width: config.screenWidth,
            height: config.screenHeight,
            depth: 8,
            qdpVersion: qdpVer
        )
        try? await stream.send(Data(header))

        if config.initialQDPFrames.isEmpty {
            // Default 8-bit solid test frame (opcode 0x16 paletted solid fill, color index 0x42).
            var payload: [UInt8] = [0x16]
            payload.append(contentsOf: TimbuktuQDPEncoder.encodeDeltaRect(
                dt: 0, dl: 0, dh: Int16(config.screenHeight), dw: Int16(config.screenWidth)
            ))
            payload.append(0x00) // numColors - 1 = 0 -> 1 color solid fill
            payload.append(0x42) // 8-bit color index 0x42
            try? await stream.send(Data(TimbuktuQDPEncoder.wrapChunk(payload: payload)))
        } else {
            for frame in config.initialQDPFrames {
                try? await stream.send(frame)
            }
        }

        // Read client display capabilities and Control input packets until EOF.
        var buf = Data()
        while let chunk = try? await stream.receive(maxBytes: 4096), !chunk.isEmpty {
            buf.append(chunk)
            while !buf.isEmpty {
                let op = buf[buf.startIndex]
                let expectedLen: Int
                switch op {
                case 0x00: expectedLen = 34
                case 0x01: expectedLen = 18
                case 0x02: expectedLen = 18
                case 0x05: expectedLen = 10
                case 0x06: expectedLen = 10
                case 0x08: expectedLen = 6
                case 0x03:
                    guard buf.count >= 4 else { expectedLen = Int.max; break }
                    let n = Int(TimbuktuWire.readI16BE(buf, at: 2))
                    expectedLen = 4 + max(0, n) * 8
                default:
                    expectedLen = 1
                }
                guard buf.count >= expectedLen else { break }
                let packet = Data(buf.prefix(expectedLen))
                buf.removeFirst(expectedLen)
                if op != 0x05 && op != 0x03 {
                    receivedInputs.append(ReceivedInput(opcode: op, payload: packet))
                }
            }
        }
    }

    private func runSendHost(_ stream: TimbuktuLoopbackStream, version: UInt16) async {
        var currentName = ""
        var currentType: UInt32 = 0
        var currentCreator: UInt32 = 0
        var currentData = Data()
        var currentRsrc = Data()
        var inRsrc = false
        var firstError: Int16 = 0

        while let opData = await readExactLoopback(from: stream, count: 1) {
            let op = opData[opData.startIndex]
            switch op {
            case TimbuktuWire.SendOpcode.startTransfer.rawValue:
                if version >= 5 {
                    _ = await readExactLoopback(from: stream, count: 8)
                }
            case TimbuktuWire.SendOpcode.startFile.rawValue:
                guard let meta = await readExactLoopback(from: stream, count: 0x36),
                      let nameLenB = await readExactLoopback(from: stream, count: 1) else {
                    return
                }
                let nameLen = Int(nameLenB[nameLenB.startIndex])
                let nameBytes = (nameLen > 0) ? (await readExactLoopback(from: stream, count: nameLen) ?? Data()) : Data()
                currentName = MacRomanCodec.decode(nameBytes) ?? ""
                currentType = TimbuktuWire.readU32BE(meta, at: 0x04)
                currentCreator = TimbuktuWire.readU32BE(meta, at: 0x08)
                currentData = Data()
                currentRsrc = Data()
            case TimbuktuWire.SendOpcode.startFork.rawValue:
                if let forkB = await readExactLoopback(from: stream, count: 1) {
                    inRsrc = forkB[forkB.startIndex] != 0
                }
            case TimbuktuWire.SendOpcode.dataChunk.rawValue:
                guard let lenB = await readExactLoopback(from: stream, count: 2) else { return }
                let len = Int(TimbuktuWire.readI16BE(lenB, at: 0))
                if len > 0, let chunk = await readExactLoopback(from: stream, count: len) {
                    if inRsrc { currentRsrc.append(chunk) } else { currentData.append(chunk) }
                }
            case TimbuktuWire.SendOpcode.endFork.rawValue:
                break
            case TimbuktuWire.SendOpcode.endFile.rawValue:
                receivedFiles.append(ReceivedFile(
                    filename: currentName,
                    fileType: currentType,
                    fileCreator: currentCreator,
                    dataFork: currentData,
                    resourceFork: currentRsrc
                ))
            case TimbuktuWire.SendOpcode.endTransfer.rawValue:
                break
            default:
                return
            }

            // `docs/reverse-engineering/11-timbuktu.md` §6: which steps get a 2-byte big-endian OSErr.
            let error = config.sendErrors[op] ?? 0
            if firstError == 0 { firstError = error }
            let isEnd = op == TimbuktuWire.SendOpcode.endTransfer.rawValue
            let answers = op == TimbuktuWire.SendOpcode.startTransfer.rawValue
                || (version < 5 ? !isEnd && op != TimbuktuWire.SendOpcode.dataChunk.rawValue : isEnd || error != 0)
            if answers {
                let status = UInt16(bitPattern: isEnd ? firstError : error)
                try? await stream.send(Data([UInt8(status >> 8), UInt8(status & 0xFF)]))
            }
            if isEnd { return }
        }
    }
}
