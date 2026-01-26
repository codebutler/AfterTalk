import Foundation

public protocol AFPTransport: Sendable {
    func connect() async throws
    func disconnect() async
    func getServerStatus() async throws -> Data
    func openSession() async throws
    func sendAFPCommand(_ commandData: Data) async throws -> Data
    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data
}

actor DSITransport: AFPTransport {
    private let session: DSISession

    init(host: String, port: UInt16) {
        self.session = DSISession(host: host, port: port)
    }

    /// Initialize with a Unix domain socket path (for app group proxy communication)
    init(unixSocketPath: String) {
        self.session = DSISession(unixSocketPath: unixSocketPath)
    }

    func connect() async throws {
        try await session.connect()
    }

    func disconnect() async {
        await session.disconnect()
    }

    func getServerStatus() async throws -> Data {
        try await session.getServerStatus()
    }

    func openSession() async throws {
        try await session.openSession()
    }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        try await session.sendAFPCommand(commandData)
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        try await session.sendAFPWrite(commandData, writeData: writeData)
    }
}

actor UnsupportedAppleTalkTransport: AFPTransport {
    func connect() async throws {
        throw AFPError.protocolError("AppleTalk transport not configured.")
    }

    func disconnect() async {}

    func getServerStatus() async throws -> Data {
        throw AFPError.protocolError("AppleTalk transport not configured.")
    }

    func openSession() async throws {
        throw AFPError.protocolError("AppleTalk transport not configured.")
    }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        throw AFPError.protocolError("AppleTalk transport not configured.")
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        throw AFPError.protocolError("AppleTalk transport not configured.")
    }
}
