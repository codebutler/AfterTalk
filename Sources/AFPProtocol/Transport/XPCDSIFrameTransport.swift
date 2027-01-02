// XPCDSIFrameTransport.swift
// AFPProtocol
//
// DSIFrameTransport implementation that proxies DSI frame I/O
// through the AfterTalkHelper daemon via XPC.
// Used by FSKit extension and CLI in XPC mode.

#if os(macOS)
public import Foundation
import Shared
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.xpcdsi")

/// Carries DSI packets over a TCP connection that AfterTalkHelper holds.
public actor XPCDSIFrameTransport: DSIFrameTransport {
    private let host: String
    private let port: UInt16
    private var xpcConnection: XPCConnection<any AfterTalkDSIProtocol>?

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    public func connect() async throws {
        // Always start with a fresh XPCConnection: AFPClient disconnects and reconnects
        // after GetStatus (and AFPVolume reconnects after connection drops), and an
        // invalidated NSXPCConnection cannot be reused.
        if let existing = xpcConnection {
            xpcConnection = nil
            existing.invalidate()
        }

        let conn = XPCConnection<any AfterTalkDSIProtocol>(
            serviceName: AfterTalkHelperServiceName,
            interface: AfterTalkDSIXPC.interface()
        )
        xpcConnection = conn

        logger.info("XPC DSI connect: \(host):\(port)")
        do {
            try await conn.callVoid { proxy, reply in
                proxy.connect(host: self.host, port: self.port, reply: reply)
            }
        } catch {
            if xpcConnection === conn {
                xpcConnection = nil
            }
            conn.invalidate()
            throw error
        }
    }

    public func send(_ frame: Data) async throws {
        guard let xpcConnection else {
            throw DSIError.notConnected
        }
        try await xpcConnection.callVoid { proxy, reply in
            proxy.sendFrame(frame, reply: reply)
        }
    }

    public func recv() async throws -> Data {
        guard let xpcConnection else {
            throw DSIError.notConnected
        }
        return try await xpcConnection.call { proxy, reply in
            proxy.recvFrame(reply: reply)
        }
    }

    public func disconnect() async {
        guard let conn = xpcConnection else { return }
        xpcConnection = nil
        try? await conn.callVoid { proxy, reply in
            proxy.disconnect(reply: reply)
        }
        conn.invalidate()
    }
}
#endif
