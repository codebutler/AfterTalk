// EmbedStation.swift
// AfterTalkEmbedKit
//
// One AppleTalk station on an embedder's LAN: a port (QueuedFrameDevice) and
// the request/response channel the embedder drives it with.
//
// Threading: an embedder calls in from one thread, and every task runs on the
// executor the embedder pumps (`at_poll`). The station is not locked; it is
// `@unchecked Sendable` for that reason.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import AFPServer
import AFPSession
import AppleTalkCore
import Logging

/// What the station needs from its embedder. None of these may call back
/// into the station synchronously: an embedder queues frames and replies and
/// delivers them on a later turn.
public struct EmbedHost: Sendable {
    /// A frame the station transmits onto the LAN.
    public var sendFrame: @Sendable ([UInt8]) -> Void
    /// An event record (`EmbedOp.responseReady`).
    public var event: @Sendable ([UInt8]) -> Void
    /// A volume call record, answered through `EmbedStation.volumeReply`.
    public var volumeCall: @Sendable ([UInt8]) -> Void

    public init(
        sendFrame: @escaping @Sendable ([UInt8]) -> Void,
        event: @escaping @Sendable ([UInt8]) -> Void,
        volumeCall: @escaping @Sendable ([UInt8]) -> Void
    ) {
        self.sendFrame = sendFrame
        self.event = event
        self.volumeCall = volumeCall
    }
}

/// A failure with an embed status and a message for the host.
struct EmbedFailure: Error {
    let status: EmbedStatus
    let message: String
}

public final class EmbedStation: VolumeCalling, @unchecked Sendable {
    /// The link is a single queue of frames, so one role owns it at a time.
    private enum Role {
        case idle
        case busy
        case server(AFPServerCore, Task<Void, any Error>)
        case client(AFPSession)
    }

    private static let logger = Logger(label: "com.codebutler.aftertalk.embed")

    public let mac: [UInt8]
    private let device: QueuedFrameDevice
    private let host: EmbedHost
    private var role = Role.idle

    private var nextRequestID: UInt32 = 0
    private var responses: [UInt32: [UInt8]] = [:]
    private var nextCallID: UInt32 = 0
    private var calls: [UInt32: CheckedContinuation<RecordReader, any Error>] = [:]

    public init(mac: [UInt8], host: EmbedHost) {
        self.mac = mac
        self.host = host
        self.device = QueuedFrameDevice { frame in host.sendFrame(Array(frame)) }
    }

    /// Close the port; anything reading from it fails.
    public func close() {
        device.close()
    }

    // MARK: - Host entry points

    /// One frame from the LAN.
    public func receiveFrame(_ frame: [UInt8]) {
        device.deliver(Data(frame))
    }

    /// Start a request. Returns its id (positive), or a negative
    /// `EmbedStatus` when the record cannot be read.
    public func request(_ bytes: [UInt8]) -> Int32 {
        guard let record = EmbedRecord(decoding: bytes) else { return EmbedStatus.malformed.rawValue }
        guard let op = EmbedOp(rawValue: record.op) else { return EmbedStatus.unknownOp.rawValue }
        nextRequestID = nextRequestID == UInt32(Int32.max) ? 1 : nextRequestID + 1
        let id = nextRequestID
        Task {
            var status = EmbedStatus.ok.rawValue
            var payload: [UInt8] = []
            do {
                payload = try await perform(op, RecordReader(record.payload))
            } catch {
                (status, payload) = Self.failure(error)
                Self.logger.debug("request \(id) op \(op) failed: \(status) \(error)")
            }
            responses[id] = EmbedRecord(id: id, op: op, status: status, payload: payload).encoded()
            host.event(EmbedRecord(id: id, op: .responseReady, status: status).encoded())
        }
        return Int32(id)
    }

    /// The response to request `id`, once; nil until it is ready.
    public func takeResponse(_ id: UInt32) -> [UInt8]? {
        responses.removeValue(forKey: id)
    }

    /// The host's answer to a volume call. Returns 0, or a negative
    /// `EmbedStatus` when the record is unreadable or answers no call.
    public func volumeReply(_ bytes: [UInt8]) -> Int32 {
        guard let record = EmbedRecord(decoding: bytes) else { return EmbedStatus.malformed.rawValue }
        guard let continuation = calls.removeValue(forKey: record.id) else { return EmbedStatus.badState.rawValue }
        if record.status == 0 {
            continuation.resume(returning: RecordReader(record.payload))
        } else {
            let message = String(decoding: record.payload, as: UTF8.self)
            continuation.resume(throwing: AFPVolumeError(resultCode: record.status, message: message))
        }
        return 0
    }

    public func callVolume(_ op: EmbedOp, _ payload: [UInt8]) async throws -> RecordReader {
        nextCallID = nextCallID == UInt32.max ? 1 : nextCallID + 1
        let id = nextCallID
        return try await withCheckedThrowingContinuation { continuation in
            calls[id] = continuation
            host.volumeCall(EmbedRecord(id: id, op: op, payload: payload).encoded())
        }
    }

    // MARK: - Operations

    private func perform(_ op: EmbedOp, _ input: RecordReader) async throws -> [UInt8] {
        var input = input
        var output = RecordWriter()
        switch op {
        case .discover:
            let timeout = try input.u32()
            let type = try input.string()
            try await discover(type: type, timeoutMs: timeout, into: &output)
        case .serverStart:
            try await startServer(&input, into: &output)
        case .serverStop:
            try await stopServer()
        case .clientConnect:
            let address = AppleTalkAddress(network: try input.u16(), node: try input.u8(), socket: try input.u8())
            try await connectClient(to: address, into: &output)
        case .clientLoginGuest:
            try await clientSession().loginGuest()
        case .clientVolumes:
            let volumes = try await clientSession().listVolumes()
            let count = UInt16(clamping: volumes.count)
            output.u16(count)
            for volume in volumes.prefix(Int(count)) {
                output.u8(volume.hasPassword ? 1 : 0)
                output.string(volume.name)
            }
        case .clientOpenVolume:
            try await clientSession().openVolume(try input.string())
        case .clientList:
            let path = try input.string()
            let listing = try await clientSession().listDirectory(path.isEmpty ? nil : path)
            let count = UInt16(clamping: listing.items.count)
            output.u16(count)
            for item in listing.items.prefix(Int(count)) {
                output.u8(item.isDirectory ? 1 : 0)
                output.u64(UInt64(max(0, item.dataForkLength)))
                output.u64(UInt64(max(0, item.resourceForkLength)))
                output.string(item.name)
            }
        case .clientRead:
            output.bytes(try await clientSession().download(try input.string()).dataFork)
        case .clientWrite:
            let path = try input.string()
            try await clientSession().upload(Data(input.rest()), to: path)
        case .clientRename:
            let path = try input.string()
            try await clientSession().rename(from: path, to: try input.string())
        case .clientDelete:
            try await clientSession().delete(try input.string())
        case .clientOpenFork:
            let path = try input.string()
            let resourceFork = try input.bool()
            let mode = ForkAccessMode(rawValue: try input.u16())
            output.u16(try await clientSession().openFork(path, resourceFork: resourceFork, accessMode: mode))
        case .clientWriteFork:
            let fork = try input.u16()
            let offset = Int32(bitPattern: try input.u32())
            let end = try await clientSession().writeFork(fork, offset: offset, data: Data(input.rest()))
            output.u32(UInt32(bitPattern: end))
        case .clientCloseFork:
            try await clientSession().closeFork(try input.u16())
        case .clientDisconnect:
            guard case .client(let session) = role else { throw EmbedFailure(status: .badState, message: "no client session") }
            role = .idle
            await session.disconnect()
        default:
            throw EmbedFailure(status: .unknownOp, message: "op \(op) is not a request")
        }
        return output.buffer
    }

    private func claimLink(for role: Role) throws {
        guard case .idle = self.role else {
            throw EmbedFailure(status: .badState, message: "the link is in use by another role")
        }
        self.role = role
    }

    /// The most entities one discovery keeps: replies are network input, and
    /// anyone on the LAN can send them.
    public static let maxDiscovered = 64

    /// NBP lookup `=:<type>@*` every second until `timeoutMs`. Only replies
    /// carrying this lookup's NBP id count, and at most `maxDiscovered`
    /// distinct entities are kept.
    private func discover(type: String, timeoutMs: UInt32, into output: inout RecordWriter) async throws {
        try claimLink(for: .busy)
        let io = LocalAppleTalkService(device: device, mac: mac)
        defer {
            role = .idle
            Task { await io.close() }
        }
        let address = try await AppleTalkAddressAcquirer.acquire(interface: "embed", io: io)
        try await io.setLocalAddress(network: address.network, node: address.node)
        let socket: UInt8 = 0xFD
        let lookupID = UInt8.random(in: 1...255)
        let lookup = NBPBuilder.lookupPacket(
            object: "=", type: type, zone: "*", id: lookupID,
            address: AppleTalkAddress(network: address.network, node: address.node, socket: socket)
        )
        let end = ContinuousClock.now + .milliseconds(Int64(timeoutMs))
        var found: [String: NBPTuple] = [:]
        while ContinuousClock.now < end {
            try await io.sendDDP(
                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                sourceSocket: socket, protocolType: DDPConstants.protocolNBP, payload: lookup
            )
            let next = min(end, ContinuousClock.now + .seconds(1))
            while let datagram = try await io.readDDP(until: next) {
                // An NBP packet: function/count, then the NBP id.
                guard datagram.protocolType == DDPConstants.protocolNBP,
                      datagram.payload.count >= 2,
                      datagram.payload[datagram.payload.startIndex + 1] == lookupID else { continue }
                for tuple in NBPParser.parseLookupReply(datagram.payload) {
                    let key = "\(tuple.object):\(tuple.type)@\(tuple.zone)"
                    if found[key] != nil || found.count < Self.maxDiscovered {
                        found[key] = tuple
                    }
                }
            }
        }
        output.u16(UInt16(clamping: found.count))
        for tuple in found.values.sorted(by: { $0.object < $1.object }) {
            output.string(tuple.object)
            output.string(tuple.type)
            output.string(tuple.zone)
            output.u16(tuple.network)
            output.u8(tuple.node)
            output.u8(tuple.socket)
        }
    }

    private func startServer(_ input: inout RecordReader, into output: inout RecordWriter) async throws {
        let name = try input.string()
        let count = Int(try input.u16())
        var volumes: [any AFPServerVolume] = []
        for _ in 0..<count {
            let volumeID = try input.u16()
            let flags = try input.u8()
            volumes.append(HostVolume(
                name: try input.string(), volumeID: volumeID, isReadOnly: flags & 0x01 != 0, host: self
            ))
        }
        try claimLink(for: .busy)
        do {
            let io = LocalAppleTalkService(device: device, mac: mac)
            let address = try await AppleTalkAddressAcquirer.acquire(interface: "embed", io: io)
            let config = AFPServerConfig(
                serverName: name, interface: "embed", localNode: address.node, network: address.network,
                supportedUAMs: ["No User Authent"]
            )
            let core = try await AFPServerCore(config: config, volumes: volumes, ioFactory: { io })
            let task = Task { try await core.start() }
            role = .server(core, task)
            output.u16(address.network)
            output.u8(address.node)
        } catch {
            role = .idle
            throw error
        }
    }

    private func stopServer() async throws {
        guard case .server(let core, let task) = role else {
            throw EmbedFailure(status: .badState, message: "no server running")
        }
        role = .idle
        await core.stop()
        task.cancel()
    }

    private func connectClient(to address: AppleTalkAddress, into output: inout RecordWriter) async throws {
        try claimLink(for: .busy)
        do {
            let device = self.device, mac = self.mac
            let transport = AppleTalkTransport(
                interface: "embed", serverSLS: address,
                ioFactory: { LocalAppleTalkService(device: device, mac: mac) }
            )
            try await transport.connect()
            let info = try AFPServerInfo(data: try await transport.getServerStatus())
            let session = AFPSession(config: AFPSessionConfig(transport: .etherTalk(interface: "embed")), transport: transport)
            try await session.connect()
            role = .client(session)
            output.string(info.serverName)
            output.string(info.machineType)
            output.u8(UInt8(min(info.afpVersions.count, 255)))
            info.afpVersions.prefix(255).forEach { output.string($0) }
            output.u8(UInt8(min(info.uamList.count, 255)))
            info.uamList.prefix(255).forEach { output.string($0) }
        } catch {
            role = .idle
            throw error
        }
    }

    private func clientSession() throws -> AFPSession {
        guard case .client(let session) = role else {
            throw EmbedFailure(status: .badState, message: "no client session")
        }
        return session
    }

    /// Status and payload for a failed request: AFP result codes pass
    /// through; anything else is `EmbedStatus.failed` with its description.
    private static func failure(_ error: any Error) -> (Int32, [UInt8]) {
        switch error {
        case let failure as EmbedFailure:
            return (failure.status.rawValue, Array(failure.message.utf8))
        case AFPError.afpError(let code, _):
            return (code, Array("\(error)".utf8))
        case let volumeError as AFPVolumeError:
            return (volumeError.resultCode, Array(volumeError.message.utf8))
        case is RecordError:
            return (EmbedStatus.malformed.rawValue, Array("malformed request".utf8))
        default:
            return (EmbedStatus.failed.rawValue, Array("\(error)".utf8))
        }
    }
}
