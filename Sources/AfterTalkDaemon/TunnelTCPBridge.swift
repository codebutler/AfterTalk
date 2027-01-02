// TunnelTCPBridge.swift
// AfterTalkDaemon
//
// Carries the bytes of one TCP connection over a tunnel channel and back.

#if !os(WASI)

import Foundation
import NIOCore

/// Connects a TCP connection with a ``BinaryTunnelChannel``.
///
/// Neither side is read faster than the other takes the data: `NIOAsyncChannel` stops reading from the
/// socket while its buffer is full, and `BinaryTunnelChannel.send` waits for the tunnel's window. TCP then
/// slows the sender down (RFC 9293, section 3.8.6), so a slow receiver costs no memory here.
enum TunnelTCPBridge {
    typealias TCPConnection = NIOAsyncChannel<ByteBuffer, ByteBuffer>

    /// The two ends that the bridge connects.
    private enum Side { case tcp, tunnel }

    /// Runs until the tunnel ends, or with `endsWithTCP` also when the TCP connection ends. Closes the TCP
    /// connection, but not the tunnel channel.
    static func run(_ tcp: TCPConnection, tunnel: BinaryTunnelChannel, endsWithTCP: Bool) async {
        try? await tcp.executeThenClose { inbound, _ in
            await withTaskGroup(of: Side.self) { group in
                group.addTask {
                    do {
                        for try await buffer in inbound { try await tunnel.send(Data(buffer.readableBytesView)) }
                    } catch {
                        // The connection or the tunnel is gone. Both ends learn it below.
                    }
                    try? await tunnel.sendEOF()
                    return .tcp
                }
                group.addTask {
                    for await bytes in tunnel.incoming {
                        // Written to the channel itself, whose promise says when the bytes are out. Closing
                        // right after the last chunk would lose any that were still waiting.
                        guard (try? await tcp.channel.writeAndFlush(ByteBuffer(bytes: bytes)).get()) != nil else { break }
                    }
                    return .tunnel
                }
                for await side in group where side == .tunnel || endsWithTCP {
                    group.cancelAll()
                }
            }
        }
    }
}

#endif
