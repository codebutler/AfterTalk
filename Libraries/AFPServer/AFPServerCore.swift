// AFPServerCore.swift
// AFPServer
//
// Main AFP server orchestrator that coordinates transport, sessions, and volumes.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore
import Logging
import AFPProtocol
import Utilities

/// A server session as the host sees it (`AFPServerCore.sessions()`).
public struct AFPServerSessionInfo: Sendable, Equatable {
    /// The server's own ID for the session: never reused while it runs.
    public var id: UInt32
    /// The ASP session ID (one byte, reused).
    public var aspSessionID: UInt8
    /// The workstation session socket.
    public var client: AppleTalkAddress?
    /// The user logged in, "" before login.
    public var userName: String
    public var isLoggedIn: Bool
    public var isGuest: Bool
    public var openForks: Int
    /// Names of the volumes the session has open.
    public var openVolumes: [String]
    public var connectedSince: Date

    public init(
        id: UInt32, aspSessionID: UInt8, client: AppleTalkAddress?, userName: String = "", isLoggedIn: Bool = false,
        isGuest: Bool = false, openForks: Int = 0, openVolumes: [String] = [], connectedSince: Date
    ) {
        self.id = id
        self.aspSessionID = aspSessionID
        self.client = client
        self.userName = userName
        self.isLoggedIn = isLoggedIn
        self.isGuest = isGuest
        self.openForks = openForks
        self.openVolumes = openVolumes
        self.connectedSince = connectedSince
    }
}

/// A server session starting or ending.
public enum AFPServerSessionEvent: Sendable, Equatable {
    case opened(AFPServerSessionInfo)
    case closed(id: UInt32, reason: AFPServerSessionEndReason)
}

/// Server-wide state the session handlers read: the server message and
/// whether the server is going down.
final class AFPServerSharedState: @unchecked Sendable {
    private let lock = ServerLock()
    private var message = ""
    private var goingDown = false
    private var desktops: [UInt16: InMemoryDesktopDatabase] = [:]
    let loginThrottle = AFPLoginThrottle()

    /// The server's in-memory Desktop database for a volume (one per volume
    /// for as long as the server runs, shared by every session).
    func fallbackDesktop(for volumeID: UInt16) -> InMemoryDesktopDatabase {
        lock.withLock {
            if let existing = desktops[volumeID] { return existing }
            let database = InMemoryDesktopDatabase()
            desktops[volumeID] = database
            return database
        }
    }

    var serverMessage: String {
        get { lock.withLock { message } }
        set { lock.withLock { message = newValue } }
    }

    var isGoingDown: Bool {
        get { lock.withLock { goingDown } }
        set { lock.withLock { goingDown = newValue } }
    }
}

/// A lock; WASI has no threads, so there it is a no-op.
final class ServerLock: @unchecked Sendable {
    #if os(WASI)
    func withLock<T>(_ body: () throws -> T) rethrows -> T { try body() }
    #else
    private let lock = NSLock()
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
    #endif
}

/// AFP attention codes (AFP 2.1, "New AFPUserBytes definitions"): the top
/// four bits say what, the low twelve carry minutes (0-4094; 4095 cancels).
public enum AFPAttention {
    public static let shutDown: UInt16 = 0x8000
    public static let serverCrash: UInt16 = 0x4000
    public static let serverMessage: UInt16 = 0x2000
    public static let disconnect: UInt16 = 0x1000
    public static let maxMinutes: UInt16 = 4094
    public static let cancel: UInt16 = 0x0FFF

    /// "Shutting down in N minutes": the whole minutes left, rounded down
    /// and clamped, so the warning never promises more time than there is.
    /// Under a minute that is 0, which AFP 2.1 allows (0-4094; "New
    /// AFPUserBytes definitions"): ShutDown with 0 minutes says the server
    /// is shutting down now, without the ServerCrash code's "internal
    /// error, minimal flushing", which would not be true.
    public static func shutdown(in grace: Duration, withMessage: Bool) -> UInt16 {
        let seconds = max(0, grace.components.seconds)
        let minutes = UInt16(clamping: min(Int64(maxMinutes), seconds / 60))
        return shutDown | (withMessage ? serverMessage : 0) | minutes
    }
}

/// Main AFP server actor
public actor AFPServerCore {
    private let logger = Logger(label: "com.codebutler.aftertalk.afpserver")

    public let config: AFPServerConfig
    private let transport: ASPServer
    private var volumes: [AFPServerVolume] = []

    private struct Running {
        let handler: AFPSessionHandler
        let task: Task<Void, Never>
    }
    private var sessionHandlers: [UInt32: Running] = [:]
    private var nextSessionID: UInt32 = 0
    private var observer: (@Sendable (AFPServerSessionEvent) -> Void)?
    private let shared = AFPServerSharedState()

    private var isRunning = false
    private var stopping = false
    private var stopped = false
    private var graceWaiter: CheckedContinuation<Void, Never>?
    private var graceCut = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []

    /// - Parameter ioFactory: the link the server runs on. Nil opens
    ///   `config.interface` with the platform's raw Ethernet device (NIO).
    public init(
        config: AFPServerConfig,
        volumes: [AFPServerVolume],
        ioFactory: (@Sendable () throws -> AppleTalkDatagramIO)? = nil
    ) async throws {
        self.config = config
        self.volumes = volumes

        // Create ASP server transport (also handles NBP)
        self.transport = try await ASPServer(
            name: config.serverName,
            interface: config.interface,
            localNode: config.localNode,
            network: config.network,
            timing: config.sessionTiming,
            ioFactory: ioFactory
        )

        logger.info("AFPServer '\(config.serverName)' initialized on \(config.network).\(config.localNode)")
    }

    /// Add a volume to the server
    public func addVolume(_ volume: AFPServerVolume) {
        volumes.append(volume)
    }

    /// Called for every session opened (ASP OpenSess) and closed. Set it
    /// before `start()`.
    public func setSessionObserver(_ observer: (@Sendable (AFPServerSessionEvent) -> Void)?) {
        self.observer = observer
    }

    /// The open sessions, in the order they opened.
    public func sessions() async -> [AFPServerSessionInfo] {
        var result: [AFPServerSessionInfo] = []
        for (_, running) in sessionHandlers.sorted(by: { $0.key < $1.key }) {
            result.append(await running.handler.snapshot())
        }
        return result
    }

    /// The server message clients read with FPGetSrvrMsg.
    public var serverMessage: String { shared.serverMessage }

    /// Set the server message and tell every logged-in client one is
    /// available (attention code: Server Message). An empty message clears
    /// it and sends nothing. Returns how many sessions acknowledged.
    @discardableResult
    public func sendServerMessage(_ message: String) async -> Int {
        shared.serverMessage = message
        guard !message.isEmpty else { return 0 }
        return await sendAttentionToAll(AFPAttention.serverMessage)
    }

    private func sendAttentionToAll(_ code: UInt16) async -> Int {
        let ids = await transport.sessionIDs
        let transport = self.transport
        return await withTaskGroup(of: Bool.self) { group in
            for id in ids { group.addTask { await transport.sendAttention(sessionID: id, code: code) } }
            var acknowledged = 0
            for await ok in group where ok { acknowledged += 1 }
            return acknowledged
        }
    }

    /// Start the AFP server
    public func start() async throws {
        guard !isRunning, !stopping else { return }
        isRunning = true

        logger.info("AFP Server '\(config.serverName)' starting...")

        // Build and set server info
        let serverInfo = buildServerInfo()
        await transport.setServerInfo(serverInfo)

        // Register with NBP for Chooser discovery (handled by ASPServer)
        await transport.registerNBP(object: config.serverName, type: "AFPServer", zone: "*")

        // Get session stream (continuation is set up at init time, no race)
        let sessionStream = transport.incomingSessions

        // Start transport
        try await transport.startListening()

        logger.info("AFP Server '\(config.serverName)' ready - listening for connections")

        // Process incoming sessions
        for await session in sessionStream {
            nextSessionID = nextSessionID == UInt32.max ? 1 : nextSessionID + 1
            let id = nextSessionID
            let handler = AFPSessionHandler(
                session: session, id: id, config: config, volumes: volumes, shared: shared
            )
            let opened = await handler.snapshot()
            let task = Task {
                await handler.run()
                await handler.waitForDrain()
                let reason = await session.closeReason()
                await self.sessionEnded(id, reason: reason)
            }
            sessionHandlers[id] = Running(handler: handler, task: task)
            observer?(.opened(opened))
        }
    }

    /// Stop the server. With a grace period every session is first told the
    /// server is shutting down (AFP 2.1 attention: ShutDown, the whole
    /// minutes of grace left, 0 under a minute; with `message`, also that a
    /// server message is available, which FPGetSrvrMsg returns), and the
    /// server keeps serving until the grace period ends.
    ///
    /// Then every session is ended in the order ASP needs (`AFPSessionHandler
    /// .drain`; Inside AppleTalk 11-36: a workstation cancels everything
    /// pending once CloseSess arrives): new commands are answered
    /// ServerGoingDown; the command in progress finishes and sends its reply
    /// (a volume that does not answer within `replyTimeout` gets the client
    /// a ServerGoingDown reply instead); the session's forks close, in
    /// order; only then CloseSess. Sessions drain concurrently. A second
    /// call during the grace period ends it at once; every call returns once
    /// the server stopped.
    public func stop(grace: Duration = .zero, message: String? = nil, replyTimeout: Duration = .seconds(10)) async {
        if stopped { return }
        if stopping {
            graceCut = true
            graceWaiter?.resume()
            graceWaiter = nil
            await withCheckedContinuation { stopWaiters.append($0) }
            return
        }
        stopping = true
        shared.isGoingDown = true

        if isRunning {
            if let message, !message.isEmpty { shared.serverMessage = message }
            let code = AFPAttention.shutdown(in: grace, withMessage: !(message ?? "").isEmpty)
            if grace > .zero {
                // The grace period starts now; the attentions (each retried
                // until acknowledged) go out meanwhile.
                let attentions = Task { await self.sendAttentionToAll(code) }
                let sleeper = Task { [weak self] in
                    try? await Task.sleep(for: grace)
                    await self?.endGrace()
                }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    // A second stop while the attentions went out ends it at once.
                    if stopped || graceCut { continuation.resume() } else { graceWaiter = continuation }
                }
                sleeper.cancel()
                // Not awaited: attentions still being retried end when their
                // sessions close below.
                _ = attentions
            }
            // Without a grace period no attention is sent: it could only
            // race the replies the sessions still owe (a workstation that
            // took "shutting down now" as the end of the session would drop
            // them). CloseSess follows those replies instead.
        }

        await transport.stopAcceptingSessions()
        let running = sessionHandlers.sorted(by: { $0.key < $1.key })
        await withTaskGroup(of: Void.self) { group in
            for (_, session) in running {
                group.addTask { await session.handler.drain(replyTimeout: replyTimeout) }
            }
        }
        // Each drained session is over for the host now, even if a command
        // the volume never answered is still pending inside it.
        for (id, session) in running {
            sessionEnded(id, reason: await session.handler.session.closeReason())
        }
        // Sessions that opened while the stop began.
        await transport.closeAllSessions(reason: .serverStopped)
        await transport.stopListening()
        isRunning = false
        stopped = true
        for waiter in stopWaiters { waiter.resume() }
        stopWaiters.removeAll()
        logger.info("AFPServer stopped")
    }

    private func endGrace() {
        graceWaiter?.resume()
        graceWaiter = nil
    }

    /// Reported once per session (a stop reports a drained session itself;
    /// its run loop ending later reports nothing).
    private func sessionEnded(_ id: UInt32, reason: AFPServerSessionEndReason) {
        guard sessionHandlers.removeValue(forKey: id) != nil else { return }
        logger.debug("Session \(id) removed (\(reason))")
        observer?(.closed(id: id, reason: reason))
    }

    /// Run session maintenance now (tickles, expiry) instead of on the timer.
    func maintainSessionsNow() async {
        await transport.maintainSessions()
    }

    // MARK: - Server Info Building

    /// The Flags word: what the configuration asks for, less what this
    /// server cannot do (it never supports FPChangePassword).
    var advertisedFlags: UInt16 {
        config.serverFlags & ~AFPServerFlags.supportsChangePassword
    }

    /// Build the server info payload for GetStatus response
    /// Format matches AFPServerInfo parsing in AFPTypes.swift
    private func buildServerInfo() -> Data {
        var data = Data()

        // We'll calculate offsets as we build
        // Header structure:
        // [0-1]: Machine type offset
        // [2-3]: AFP versions offset
        // [4-5]: UAM offset
        // [6-7]: Volume icon offset (0 = none)
        // [8-9]: Server flags
        // [10+]: Server name (Pascal string)

        let headerSize = 10

        // Server name (Pascal string, MacRoman)
        let serverNameBytes = MacRomanCodec.encode(config.serverName) ?? config.serverName.data(using: .utf8) ?? Data()
        let serverNamePascal = Data([UInt8(min(serverNameBytes.count, 31))]) + serverNameBytes.prefix(31)

        // Machine type (Pascal string)
        let machineTypeBytes = MacRomanCodec.encode(config.machineType) ?? Data()
        let machineTypePascal = Data([UInt8(min(machineTypeBytes.count, 31))]) + machineTypeBytes.prefix(31)

        // AFP versions (count + Pascal strings)
        var versionsData = Data([UInt8(config.supportedVersions.count)])
        for ver in config.supportedVersions {
            let verBytes = MacRomanCodec.encode(ver) ?? Data()
            versionsData.append(UInt8(min(verBytes.count, 31)))
            versionsData.append(verBytes.prefix(31))
        }

        // UAM list (count + Pascal strings)
        let uams = config.advertisedUAMs
        var uamData = Data([UInt8(uams.count)])
        for uam in uams {
            let uamBytes = MacRomanCodec.encode(uam) ?? Data()
            uamData.append(UInt8(min(uamBytes.count, 31)))
            uamData.append(uamBytes.prefix(31))
        }

        // Calculate offsets
        let machineTypeOffset = UInt16(headerSize + serverNamePascal.count)
        let versionsOffset = machineTypeOffset + UInt16(machineTypePascal.count)
        let uamOffset = versionsOffset + UInt16(versionsData.count)
        let volumeIconOffset: UInt16 = 0  // No icon

        // Build header
        data.append(contentsOf: machineTypeOffset.bigEndianBytes)
        data.append(contentsOf: versionsOffset.bigEndianBytes)
        data.append(contentsOf: uamOffset.bigEndianBytes)
        data.append(contentsOf: volumeIconOffset.bigEndianBytes)
        data.append(contentsOf: advertisedFlags.bigEndianBytes)

        // Server name
        data.append(serverNamePascal)

        // Machine type
        data.append(machineTypePascal)

        // Versions
        data.append(versionsData)

        // UAMs
        data.append(uamData)

        return data
    }
}

// MARK: - Byte Order Helpers

extension UInt16 {
    var bigEndianBytes: [UInt8] {
        [UInt8((self >> 8) & 0xFF), UInt8(self & 0xFF)]
    }
}

extension UInt32 {
    var bigEndianBytes: [UInt8] {
        [
            UInt8((self >> 24) & 0xFF),
            UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF),
            UInt8(self & 0xFF)
        ]
    }
}

extension Int32 {
    var bigEndianBytes: [UInt8] {
        UInt32(bitPattern: self).bigEndianBytes
    }
}
