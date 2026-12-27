#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

public protocol AFPTransport: Sendable {
    /// The largest block of write data this transport will carry in one
    /// request, once the session has been opened.
    var maximumWriteSize: Int { get async }

    func connect() async throws
    func disconnect() async
    func getServerStatus() async throws -> Data
    func openSession() async throws
    func sendAFPCommand(_ commandData: Data) async throws -> Data
    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data
    /// Register a callback invoked with the 16-bit big-endian `AFPUserBytes` attention code
    /// whenever the server sends an asynchronous attention packet:
    /// - Over AppleTalk/ASP: `SPAttention` (`SPFunction = 8`, *Inside AppleTalk, 2nd Ed.* Ch. 11,
    ///   pp. 11-35–36, Fig. 11-15), deduplicated per ATP transaction ID.
    /// - Over TCP/DSI: `DSIAttention` (DSI command `8`, 2-byte attention quantum payload).
    ///
    /// Implementations should fan out to all registered handlers so upper layers (`AFPClient`)
    /// and embedders/tests can observe attention packets simultaneously.
    func onAttention(_ handler: @escaping @Sendable (UInt16) -> Void) async
}

public extension AFPTransport {
    var maximumWriteSize: Int { 4096 }
    func onAttention(_ handler: @escaping @Sendable (UInt16) -> Void) async {}
}

public actor DSITransport: AFPTransport {
    private let session: DSISession

    public var maximumWriteSize: Int {
        get async { await session.maximumWriteSize }
    }

    /// Initialize with a DSIFrameTransport (generic - works with any transport)
    public init(frameTransport: any DSIFrameTransport) {
        self.session = DSISession(frameTransport: frameTransport)
    }

    #if !os(WASI)
    public init(host: String, port: UInt16) {
        self.session = DSISession(host: host, port: port)
    }

    /// Initialize with a Unix domain socket path (for app group proxy communication)
    public init(unixSocketPath: String) {
        self.session = DSISession(unixSocketPath: unixSocketPath)
    }
    #endif

    public func connect() async throws {
        try await session.connect()
    }

    public func disconnect() async {
        await session.disconnect()
    }

    public func getServerStatus() async throws -> Data {
        try await session.getServerStatus()
    }

    public func openSession() async throws {
        try await session.openSession()
    }

    public func sendAFPCommand(_ commandData: Data) async throws -> Data {
        try await session.sendAFPCommand(commandData)
    }

    public func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        try await session.sendAFPWrite(commandData, writeData: writeData)
    }

    /// Register a callback invoked when the server sends a `DSIAttention` packet.
    public func onAttention(_ handler: @escaping @Sendable (UInt16) -> Void) async {
        await session.onAttention(handler)
    }
}

actor UnsupportedAppleTalkTransport: AFPTransport {
    var maximumWriteSize: Int { 0 }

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
