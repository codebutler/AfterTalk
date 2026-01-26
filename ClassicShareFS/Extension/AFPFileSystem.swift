// AFPFileSystem.swift
// ClassicShareFS
//
// FSKit file system extension for mounting AFP 2.1/2.2 volumes
// Allows mounting Classic Mac OS (System 7/8/9) file shares in modern Finder

import Foundation
@preconcurrency import FSKit
import os.log  // For startupLogger (before swift-log is bootstrapped)
import Logging
import AFPProtocol

// MARK: - Extension Entry Point

/// Main entry point for the FSKit extension
@main
struct ClassicShareFSExtension: UnaryFileSystemExtension {
    // Use Apple's os.Logger for early startup before swift-log is bootstrapped
    static let startupLogger = os.Logger(subsystem: "com.classicshare.fs", category: "startup")

    init() {
        Self.startupLogger.fault("ClassicShareFSExtension: INIT called")
        // Configure swift-log to output to OSLog BEFORE any Logger is created
        configureOSLogging(level: .trace)
        Self.startupLogger.fault("ClassicShareFSExtension: logging configured")
    }

    var fileSystem: some FSUnaryFileSystem & FSUnaryFileSystemOperations {
        Self.startupLogger.fault("ClassicShareFSExtension: fileSystem property accessed")
        return AFPFileSystem()
    }
}

// MARK: - AFP File System

/// FSKit file system implementation for AFP volumes
final class AFPFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations, @unchecked Sendable {
    private let logger = Logging.Logger(label: "com.classicshare.fs.filesystem")

    override init() {
        super.init()
        logger.info("AFPFileSystem initialized")
    }

    // MARK: - FSUnaryFileSystemOperations

    /// Probe a resource to check if we can handle it
    func probeResource(resource: FSResource, replyHandler reply: @escaping (FSProbeResult?, Error?) -> Void) {
        logger.info("probeResource called with resource: \(String(describing: resource))")

        guard let urlResource = resource as? FSGenericURLResource else {
            logger.info("probeResource: not a FSGenericURLResource")
            reply(FSProbeResult.notRecognized, nil)
            return
        }

        let url = urlResource.url
        logger.info("probeResource: URL = \(url.absoluteString)")

        guard url.scheme == "csafp" else {
            logger.info("probeResource: wrong scheme \(url.scheme ?? "nil")")
            reply(FSProbeResult.notRecognized, nil)
            return
        }

        // We recognize AFP URLs
        let containerID = FSContainerIdentifier(uuid: UUID())
        let name = url.host ?? "AFP Volume"
        logger.info("probeResource: recognized, name = \(name)")
        reply(FSProbeResult.usable(name: name, containerID: containerID), nil)
    }

    /// Load a resource and present it as a volume
    func loadResource(resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping (FSVolume?, Error?) -> Void) {
        // Capture what we need before entering async context
        let urlResource = resource as? FSGenericURLResource

        // Use assumeIsolated to suppress Sendable check for callback
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSVolume?, Error?) -> Void).self)

        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, AFPFSError.invalidResource)
                return
            }
            do {
                let volume = try await self.loadResourceAsync(urlResource: urlResource, options: options)
                // Set container status to ready
                self.containerStatus = .ready
                sendableReply(volume, nil)
            } catch {
                self.logger.error("Failed to load resource: \(error.localizedDescription)")
                sendableReply(nil, error)
            }
        }
    }

    private func loadResourceAsync(urlResource: FSGenericURLResource?, options: FSTaskOptions) async throws -> FSVolume {
        // Extract URL from resource
        guard let urlResource = urlResource else {
            throw AFPFSError.invalidResource
        }

        let url = urlResource.url
        guard url.scheme == "csafp" else {
            throw AFPFSError.invalidResource
        }

        logger.info("Loading CSAFP resource: \(url.absoluteString)")

        // Parse AFP URL components
        guard let host = url.host, !host.isEmpty else {
            throw AFPFSError.invalidURL("Missing host")
        }

        let port = UInt16(url.port ?? 548)
        let volumeName = url.pathComponents.dropFirst().joined(separator: "/")
        let username = url.user ?? ""

        // Get password from URL (percent-decoded)
        let password = url.password ?? ""

        // Check for guest login
        let isGuest = username.isEmpty || username.lowercased() == "guest"

        logger.info("Connecting to \(host):\(port) via XPC, volume: '\(volumeName)', user: \(isGuest ? "guest" : username)")

        // Create XPC transport - this forwards all network calls to the main app
        // which has Local Network permission and can connect to any address
        let transport = XPCTransport(host: host, port: port)
        let client = AFPClient(transport: transport)

        do {
            try await client.connect()
        } catch {
            logger.error("XPC connection failed: \(error.localizedDescription)")
            throw AFPFSError.invalidURL("XPC connection failed - is ClassicShare.app running? Error: \(error.localizedDescription)")
        }

        // Authenticate
        if isGuest {
            try await client.loginGuest()
        } else {
            try await client.login(username: username, password: password)
        }

        // Get available volumes
        let availableVolumes = try await client.getVolumes()
        logger.debug("Available volumes: \(availableVolumes.map { $0.name })")

        // Find and open the requested volume
        var targetVolume = volumeName
        if targetVolume.isEmpty && !availableVolumes.isEmpty {
            // If no volume specified, use the first one
            targetVolume = availableVolumes[0].name
            logger.info("No volume specified, using '\(targetVolume)'")
        }

        guard availableVolumes.contains(where: { $0.name == targetVolume }) else {
            throw AFPFSError.volumeNotFound(targetVolume)
        }

        // Check if volume requires password
        // Note: Volume passwords are not supported via URL - volumes requiring passwords will fail
        let volumePassword: String? = nil

        // Open the volume
        let afpVolumeID = try await client.openVolume(name: targetVolume, password: volumePassword)

        // Create volume identifier
        let volumeID = FSVolume.Identifier(uuid: UUID())
        let volumeFSName = FSFileName(string: targetVolume)

        // Create connection info for auto-reconnection
        let connectionInfo = AFPConnectionInfo(
            host: host,
            port: port,
            username: username,
            password: password,
            volumeName: targetVolume,
            isGuest: isGuest
        )

        // Create and return the FSVolume
        let volume = AFPVolume(
            volumeID: volumeID,
            volumeName: volumeFSName,
            client: client,
            afpVolumeID: afpVolumeID,
            connectionInfo: connectionInfo
        )

        logger.info("Successfully loaded volume '\(targetVolume)'")
        return volume
    }

    /// Unload a resource
    func unloadResource(resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping (Error?) -> Void) {
        logger.info("Unloading AFP resource")
        // Set to not ready - use EAGAIN to indicate resource unavailable
        containerStatus = .notReady(status: POSIXError(.EAGAIN))
        reply(nil)
    }

    /// Called when the extension has finished loading
    func didFinishLoading() {
        logger.info("AFP file system extension loaded and ready")
    }
}

// MARK: - Errors

enum AFPFSError: Error, LocalizedError {
    case invalidResource
    case invalidURL(String)
    case volumeNotFound(String)
    case notMounted

    var errorDescription: String? {
        switch self {
        case .invalidResource:
            return "Invalid AFP resource"
        case .invalidURL(let reason):
            return "Invalid AFP URL: \(reason)"
        case .volumeNotFound(let name):
            return "Volume '\(name)' not found on server"
        case .notMounted:
            return "Volume is not mounted"
        }
    }
}
