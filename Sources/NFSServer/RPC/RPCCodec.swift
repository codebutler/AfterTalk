// RPCCodec.swift
// NFSServer
//
// SwiftNIO channel handlers for ONC RPC over TCP
// Handles record marking (fragment headers) per RFC 5531

import Foundation
import NIOCore
import Logging

/// Decodes RPC record-marked messages from TCP stream
/// Each record starts with a 4-byte header: high bit = last fragment, low 31 bits = length
public final class RPCRecordDecoder: ByteToMessageDecoder {
    public typealias InboundOut = ByteBuffer

    private enum State {
        case waitingForHeader
        case waitingForFragment(length: Int, isLast: Bool)
    }

    private var state: State = .waitingForHeader
    private var accumulatedData = ByteBuffer()

    public init() {}

    public func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        while true {
            switch state {
            case .waitingForHeader:
                guard buffer.readableBytes >= 4 else {
                    return .needMoreData
                }

                let header = buffer.readInteger(as: UInt32.self)!
                let isLast = (header & 0x80000000) != 0
                let length = Int(header & 0x7FFFFFFF)

                // Sanity check - don't accept unreasonably large fragments
                guard length <= 10 * 1024 * 1024 else {  // 10MB max
                    throw RPCError.parseError("Fragment too large: \(length) bytes")
                }

                state = .waitingForFragment(length: length, isLast: isLast)

            case .waitingForFragment(let length, let isLast):
                guard buffer.readableBytes >= length else {
                    return .needMoreData
                }

                // Read the fragment data
                var fragmentData = buffer.readSlice(length: length)!

                // Accumulate fragment data
                accumulatedData.writeBuffer(&fragmentData)

                if isLast {
                    // Complete record - emit it
                    context.fireChannelRead(wrapInboundOut(accumulatedData))
                    accumulatedData = ByteBuffer()
                    state = .waitingForHeader
                } else {
                    // More fragments coming
                    state = .waitingForHeader
                }
            }
        }
    }

    public func decodeLast(context: ChannelHandlerContext, buffer: inout ByteBuffer, seenEOF: Bool) throws -> DecodingState {
        // Try to decode any remaining data
        return try decode(context: context, buffer: &buffer)
    }
}

/// Encodes RPC messages with record marking for TCP
public final class RPCRecordEncoder: MessageToByteEncoder {
    public typealias OutboundIn = ByteBuffer

    public init() {}

    public func encode(data: ByteBuffer, out: inout ByteBuffer) throws {
        // Write record marker: high bit set (last fragment) + length
        let length = UInt32(data.readableBytes)
        let header = 0x80000000 | length  // Single fragment, last=true
        out.writeInteger(header)
        out.writeImmutableBuffer(data)
    }
}

/// Combined handler that processes RPC calls and generates replies
public final class RPCHandler: ChannelInboundHandler, @unchecked Sendable {
    public typealias InboundIn = ByteBuffer
    public typealias OutboundOut = ByteBuffer

    private let handler: @Sendable (RPCCallMessage) async throws -> Data

    public init(handler: @escaping @Sendable (RPCCallMessage) async throws -> Data) {
        self.handler = handler
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        let bytes = Data(buffer.readableBytesView)
        buffer.moveReaderIndex(forwardBy: buffer.readableBytes)

        // Parse RPC call
        var reader = XDRReader(data: bytes)
        guard let call = try? RPCCallMessage(reader: &reader) else {
            // Can't parse - ignore
            return
        }

        // Process asynchronously - capture only Sendable types (Channel is Sendable)
        let channel = context.channel
        let handlerRef = self.handler

        Task {
            let response: Data
            do {
                response = try await handlerRef(call)
            } catch {
                response = RPCReplyBuilder.systemError(xid: call.xid)
            }
            channel.eventLoop.execute {
                var outBuffer = channel.allocator.buffer(capacity: response.count)
                outBuffer.writeBytes(response)
                channel.writeAndFlush(outBuffer, promise: nil)
            }
        }
    }

    public func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
