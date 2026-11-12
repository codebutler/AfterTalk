#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore

public actor AppleTalkTransport: AFPTransport {
    private let interface: String
    private let serverSLS: AppleTalkAddress
    private let sourceSocket: UInt8
    private let localNode: UInt8
    private let ioFactory: @Sendable () throws -> AppleTalkDatagramIO
    private var io: AppleTalkDatagramIO?
    private var dispatcher: AppleTalkPacketDispatcher?
    private var aspClient: ASPClient?
    private var isConnected = false
    private var hasSession = false

    public init(interface: String, serverSLS: AppleTalkAddress, sourceSocket: UInt8 = 244, localNode: UInt8 = 1, ioFactory: @escaping @Sendable () throws -> AppleTalkDatagramIO) {
        self.interface = interface
        self.serverSLS = serverSLS
        self.sourceSocket = sourceSocket
        self.localNode = localNode
        self.ioFactory = ioFactory
    }

    public func connect() async throws {
        // AppleTalk is stateless - don't recreate if already connected
        // (DSI needs reconnect after GetStatus, but AppleTalk doesn't)
        if isConnected && io != nil && dispatcher != nil && aspClient != nil {
            return
        }

        let io = try ioFactory()
        try await io.open(interface: interface, promiscuous: true)
        let localAddress = (try? await AppleTalkAddressAcquirer.acquire(interface: interface, io: io))
            ?? AppleTalkAddress(network: 0, node: localNode, socket: 0)
        // Keep network 0 for UDP tunnel - matches Classic Mac on network 0
        try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)
        self.io = io

        // Create and configure the packet dispatcher
        let dispatcher = AppleTalkPacketDispatcher(io: io, sourceSocket: sourceSocket)
        await dispatcher.setLocalNode(localAddress.node)
        await dispatcher.setServerNode(serverSLS.node)

        // Register background handlers for AEP, Tickle, and CloseSession
        await dispatcher.registerBackgroundHandler(AEPHandler())
        await dispatcher.registerBackgroundHandler(TickleHandler())
        await dispatcher.registerBackgroundHandler(CloseSessionHandler())

        // Start the dispatcher's read loop
        await dispatcher.start()
        self.dispatcher = dispatcher

        // Yield to let the read loop task start before sending packets
        await Task.yield()

        // Create ASP client using the dispatcher
        self.aspClient = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: sourceSocket)
        self.isConnected = true
    }

    public func disconnect() async {
        // For AppleTalk, disconnect() before session is opened is a no-op
        // (DSI needs reconnect after GetStatus, but AppleTalk doesn't)
        guard hasSession else { return }

        if let aspClient {
            try? await aspClient.closeSession()
        }
        if let dispatcher {
            await dispatcher.stop()
        }
        if let io {
            await io.close()
        }
        self.io = nil
        self.dispatcher = nil
        aspClient = nil
        isConnected = false
        hasSession = false
    }

    public func getServerStatus() async throws -> Data {
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }
        return try await aspClient.getStatus()
    }

    public func openSession() async throws {
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }
        try await aspClient.openSession()
        hasSession = true
    }

    public func sendAFPCommand(_ commandData: Data) async throws -> Data {
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }
        let response = try await aspClient.sendCommand(commandData)
        try checkResultCode(response.resultCode, payload: response.payload)
        return response.payload
    }

    public func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }

        // Use ASP Command (function 2) with WriteContinue flow instead of ASP Write (function 6)
        // Mac OS 9 Personal File Sharing doesn't support ASP Write function 6,
        // but it does send WriteContinue when it sees FPWrite in an ASP Command.
        let response = try await aspClient.sendCommandWithWriteData(commandData, writeData: writeData)
        try checkResultCode(response.resultCode, payload: response.payload)
        return response.payload
    }

    // MARK: - Private Helpers

    /// Check ASP result code and throw AFPError if non-zero.
    private func checkResultCode(_ resultCode: UInt32, payload: Data) throws {
        guard resultCode != 0 else { return }
        let signedCode = Int32(bitPattern: resultCode)
        throw AFPError.afpError(code: signedCode, payload: payload)
    }
}
