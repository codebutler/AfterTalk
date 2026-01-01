import Foundation

actor AppleTalkTransport: AFPTransport {
    private let interface: String
    private let serverSLS: AppleTalkAddress
    private let sourceSocket: UInt8
    private let localNode: UInt8
    private var helper: EtherTalkHelperClient?
    private var aspClient: ASPClient?

    init(interface: String, serverSLS: AppleTalkAddress, sourceSocket: UInt8 = 0x20, localNode: UInt8 = 1) {
        self.interface = interface
        self.serverSLS = serverSLS
        self.sourceSocket = sourceSocket
        self.localNode = localNode
    }

    func connect() async throws {
        let helper = try EtherTalkHelperClient()
        try await helper.open(interface: interface, promiscuous: true)
        try await helper.setLocalAddress(network: 0, node: localNode)
        self.helper = helper
        self.aspClient = ASPClient(helper: helper, serverSLS: serverSLS, sourceSocket: sourceSocket)
    }

    func disconnect() async {
        if let aspClient {
            try? await aspClient.closeSession()
        }
        if let helper {
            await helper.close()
        }
        helper = nil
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
