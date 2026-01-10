import Foundation
import AppleTalkCore

actor AppleTalkTransport: AFPTransport {
    private let interface: String
    private let serverSLS: AppleTalkAddress
    private let sourceSocket: UInt8
    private let localNode: UInt8
    private let ioFactory: @Sendable () throws -> AppleTalkDatagramIO
    private var io: AppleTalkDatagramIO?
    private var dispatcher: AppleTalkPacketDispatcher?
    private var aspClient: ASPClient?

    init(interface: String, serverSLS: AppleTalkAddress, sourceSocket: UInt8 = 200, localNode: UInt8 = 1, ioFactory: (@Sendable () throws -> AppleTalkDatagramIO)? = nil) {
        self.interface = interface
        self.serverSLS = serverSLS
        self.sourceSocket = sourceSocket
        self.localNode = localNode
        self.ioFactory = ioFactory ?? { try EtherTalkHelperClient() }
    }

    func connect() async throws {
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

        // Create ASP client using the dispatcher
        self.aspClient = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: sourceSocket)
    }

    func disconnect() async {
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
    }

    func getServerStatus() async throws -> Data {
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }
        return try await aspClient.getStatus()
    }

    func openSession() async throws {
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }
        try await aspClient.openSession()
    }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }
        let response = try await aspClient.sendCommand(commandData)
        return response.payload
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }
        let response = try await aspClient.sendWrite(commandData, writeData: writeData)
        return response.payload
    }
}
