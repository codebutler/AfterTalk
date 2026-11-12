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

/// Main AFP server actor
public actor AFPServerCore {
    private let logger = Logger(label: "com.codebutler.aftertalk.afpserver")

    public let config: AFPServerConfig
    private let transport: ASPServer
    private var volumes: [AFPServerVolume] = []
    private var sessionHandlers: [UInt8: AFPSessionHandler] = [:]

    private var isRunning = false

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
            ioFactory: ioFactory
        )

        logger.info("AFPServer '\(config.serverName)' initialized on \(config.network).\(config.localNode)")
    }

    /// Add a volume to the server
    public func addVolume(_ volume: AFPServerVolume) {
        volumes.append(volume)
    }

    /// Start the AFP server
    public func start() async throws {
        guard !isRunning else { return }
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
            let handler = AFPSessionHandler(
                session: session,
                serverName: config.serverName,
                volumes: volumes
            )
            sessionHandlers[session.sessionID] = handler

            // Start handling this session
            Task {
                await handler.run()
                self.removeSession(session.sessionID)
            }
        }
    }

    /// Stop the server
    public func stop() async {
        isRunning = false
        await transport.stopListening()

        for (_, handler) in sessionHandlers {
            await handler.close()
        }
        sessionHandlers.removeAll()

        logger.info("AFPServer stopped")
    }

    private func removeSession(_ sessionID: UInt8) {
        sessionHandlers.removeValue(forKey: sessionID)
        logger.debug("Session \(sessionID) removed")
    }

    // MARK: - Server Info Building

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
        var uamData = Data([UInt8(config.supportedUAMs.count)])
        for uam in config.supportedUAMs {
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
        data.append(contentsOf: config.serverFlags.bigEndianBytes)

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
