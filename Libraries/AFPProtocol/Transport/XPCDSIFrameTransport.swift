// XPCDSIFrameTransport.swift
// AFPProtocol
//
// DSIFrameTransport implementation that proxies DSI frame I/O
// through the AfterTalkHelper daemon via XPC.
// Used by FSKit extension and CLI in XPC mode.

#if os(macOS)
import Foundation
import Shared
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.xpcdsi")

/// DSI frame transport that communicates via XPC to AfterTalkHelper
public actor XPCDSIFrameTransport: DSIFrameTransport {
    private let host: String
    private let port: UInt16
    private let xpcConnection: XPCConnection<AfterTalkDSIProtocol>

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
        self.xpcConnection = XPCConnection<AfterTalkDSIProtocol>(
            serviceName: AfterTalkHelperServiceName,
            interface: AfterTalkDSIXPC.interface()
        )
    }

    public func connect() async throws {
        logger.info("XPC DSI connect: \(host):\(port)")
        try await xpcConnection.callVoid { proxy, reply in
            proxy.connect(host: self.host, port: self.port, reply: reply)
        }
    }

    public func send(_ frame: Data) async throws {
        try await xpcConnection.callVoid { proxy, reply in
            proxy.sendFrame(frame, reply: reply)
        }
    }

    public func recv() async throws -> Data {
        try await xpcConnection.call { proxy, reply in
            proxy.recvFrame(reply: reply)
        }
    }

    public func disconnect() async {
        try? await xpcConnection.callVoid { proxy, reply in
            proxy.disconnect(reply: reply)
        }
        xpcConnection.invalidate()
    }
}
#endif
