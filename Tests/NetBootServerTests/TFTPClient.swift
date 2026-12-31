// TFTPClient.swift
// NetBootServerTests
//
// Small TFTP client that downloads from the server under test
// (RFC 1350, with the options of RFC 2347, 2348 and 2349).

import Dispatch
import Foundation
import NIOCore
import NIOPosix
@testable import NetBootServer

/// Errors thrown by ``TFTPClient/download(host:port:filename:blockSize:requestTransferSize:timeout:)``.
enum TFTPClientError: Error, LocalizedError, Sendable, Equatable {
    case timeout
    case serverError(code: TFTPErrorCode, message: String)
    case protocolViolation(String)

    var errorDescription: String? {
        switch self {
        case .timeout: return "TFTP request timed out."
        case .serverError(let code, let msg): return "TFTP server error \(code.rawValue): \(msg)"
        case .protocolViolation(let msg): return "TFTP protocol error: \(msg)"
        }
    }
}

/// Result of a TFTP download completed via ``TFTPClient``.
struct TFTPDownloadResult: Sendable, Equatable {
    /// Complete downloaded file bytes.
    let data: Data
    /// Effective negotiated block size in bytes.
    let negotiatedBlockSize: Int
    /// Server-announced `tsize` from `OACK`, if negotiated.
    let announcedTransferSize: UInt64?
}

private final class TFTPClientBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<TFTPDownloadResult, any Error>?

    init(_ continuation: CheckedContinuation<TFTPDownloadResult, any Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<TFTPDownloadResult, any Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}

private final class TFTPClientHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    typealias OutboundOut = AddressedEnvelope<ByteBuffer>

    private let box: TFTPClientBox
    private var negotiatedBlockSize: Int = TFTPConstants.defaultBlockSize
    private var announcedSize: UInt64? = nil
    private var expectedBlock: UInt16 = 1
    private var serverTID: SocketAddress?
    private var buffer = Data()

    init(box: TFTPClientBox) {
        self.box = box
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let env = unwrapInboundIn(data)
        var byteBuf = env.data
        guard let raw = byteBuf.readBytes(length: byteBuf.readableBytes),
              let packet = try? TFTPPacket.parse(Data(raw)) else {
            return
        }

        if serverTID == nil {
            serverTID = env.remoteAddress
        } else if serverTID != env.remoteAddress {
            return
        }

        switch packet {
        case .oack(let options):
            for opt in options {
                switch opt.name.lowercased() {
                case "blksize":
                    if let v = Int(opt.value) { negotiatedBlockSize = v }
                case "tsize":
                    if let v = UInt64(opt.value) { announcedSize = v }
                default:
                    break
                }
            }
            // RFC 2347 §2: acknowledge OACK with ACK(0).
            sendAck(block: 0, to: env.remoteAddress, on: context.channel)

        case .data(let blockNumber, let payload):
            if blockNumber == expectedBlock {
                buffer.append(payload)
                sendAck(block: blockNumber, to: env.remoteAddress, on: context.channel)
                expectedBlock = expectedBlock &+ 1
                if payload.count < negotiatedBlockSize {
                    let result = TFTPDownloadResult(
                        data: buffer,
                        negotiatedBlockSize: negotiatedBlockSize,
                        announcedTransferSize: announcedSize
                    )
                    box.finish(.success(result))
                    context.channel.close(promise: nil)
                }
            }

        case .error(let code, let message):
            box.finish(.failure(TFTPClientError.serverError(code: code, message: message)))
            context.channel.close(promise: nil)

        default:
            box.finish(.failure(TFTPClientError.protocolViolation("Unexpected TFTP packet")))
            context.channel.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        box.finish(.failure(error))
        context.channel.close(promise: nil)
    }

    private func sendAck(block: UInt16, to remote: SocketAddress, on channel: any Channel) {
        let encoded = TFTPPacket.ack(blockNumber: block).encode()
        var out = channel.allocator.buffer(capacity: encoded.count)
        out.writeBytes(encoded)
        channel.writeAndFlush(AddressedEnvelope(remoteAddress: remote, data: out), promise: nil)
    }
}

/// Minimal RFC 1350 + RFC 2347/2348/2349 TFTP UDP client for tests.
enum TFTPClient {
    /// Download `filename` from a TFTP server at `host:port`, optionally negotiating `blksize` and `tsize`.
    static func download(
        host: String,
        port: UInt16 = TFTPConstants.defaultPort,
        filename: String,
        blockSize: Int? = nil,
        requestTransferSize: Bool = false,
        timeout: Duration = .seconds(5)
    ) async throws -> TFTPDownloadResult {
        // Resolve hostname off Swift's cooperative pool BEFORE allocating the EventLoopGroup
        // so blocking `getaddrinfo(3)` never starves cooperative threads and DNS errors never leak `group`.
        let target: SocketAddress = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: try SocketAddress.makeAddressResolvingHost(host, port: Int(port)))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        var opts: [TFTPOption] = []
        if let blockSize {
            opts.append(TFTPOption(name: "blksize", value: "\(blockSize)"))
        }
        if requestTransferSize {
            opts.append(TFTPOption(name: "tsize", value: "0"))
        }
        let rrqBytes = TFTPPacket.rrq(filename: filename, mode: .octet, options: opts).encode()

        do {
            let result: TFTPDownloadResult = try await withCheckedThrowingContinuation { continuation in
                let box = TFTPClientBox(continuation)
                let handler = TFTPClientHandler(box: box)
                let bindHost = target.protocol == .inet6 ? "::" : "0.0.0.0"

                let bootstrap = DatagramBootstrap(group: group)
                    .channelInitializer { channel in
                        channel.pipeline.addHandler(handler)
                    }

                bootstrap.bind(host: bindHost, port: 0).whenComplete { bindRes in
                    switch bindRes {
                    case .failure(let err):
                        box.finish(.failure(err))
                    case .success(let channel):
                        var buf = channel.allocator.buffer(capacity: rrqBytes.count)
                        buf.writeBytes(rrqBytes)
                        channel.writeAndFlush(AddressedEnvelope(remoteAddress: target, data: buf), promise: nil)

                        let nanos = Int64(timeout.components.seconds) * 1_000_000_000
                            + timeout.components.attoseconds / 1_000_000_000
                        channel.eventLoop.scheduleTask(in: .nanoseconds(nanos)) {
                            box.finish(.failure(TFTPClientError.timeout))
                            channel.close(promise: nil)
                        }
                    }
                }
            }
            try? await group.shutdownGracefully()
            return result
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }
}
