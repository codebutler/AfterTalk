// AFPFileSystem.swift
// RetroMountFS
//
// FSKit file system extension for mounting AFP 2.1/2.2 volumes
// Allows mounting Classic Mac OS (System 7/8/9) file shares in modern Finder

import Foundation
@preconcurrency import FSKit
import os.log
import AFPProtocol

// MARK: - Extension Entry Point

/// Main entry point for the FSKit extension
@main
struct RetroMountFSExtension: UnaryFileSystemExtension {
    var fileSystem: some FSUnaryFileSystem & FSUnaryFileSystemOperations {
        AFPFileSystem()
    }
}

// MARK: - AFP File System

/// FSKit file system implementation for AFP volumes
final class AFPFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations, @unchecked Sendable {
    private let logger = Logger(subsystem: "com.retromount.fs", category: "FileSystem")

    override init() {
        super.init()
        logger.info("AFPFileSystem initialized")
    }

    // MARK: - FSUnaryFileSystemOperations

    /// Probe a resource to check if we can handle it
    func probeResource(resource: FSResource, replyHandler reply: @escaping (FSProbeResult?, Error?) -> Void) {
        guard let urlResource = resource as? FSGenericURLResource else {
            reply(FSProbeResult.notRecognized, nil)
            return
        }

        let url = urlResource.url
        guard url.scheme == "retroafp" else {
            reply(FSProbeResult.notRecognized, nil)
            return
        }

        // We recognize AFP URLs
        let containerID = FSContainerIdentifier(uuid: UUID())
        let name = url.host ?? "AFP Volume"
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
        guard url.scheme == "retroafp" else {
            throw AFPFSError.invalidResource
        }

        logger.info("Loading RetroAFP resource: \(url.absoluteString)")

        // Parse AFP URL components
        guard let host = url.host, !host.isEmpty else {
            throw AFPFSError.invalidURL("Missing host")
        }

        let port = UInt16(url.port ?? 548)
        let volumeName = url.pathComponents.dropFirst().joined(separator: "/")
        let username = url.user ?? ""

        // Get password from options
        let password = options.value(forKey: "password") as? String ?? ""

        // Check for guest login
        let isGuest = username.isEmpty || username.lowercased() == "guest"

        logger.info("Connecting to \(host):\(port), volume: '\(volumeName)', user: \(isGuest ? "guest" : username)")

        // Create and connect AFP client
        let client = AFPClient(host: host, port: port)
        try await client.connect()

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
        let volumeInfo = availableVolumes.first { $0.name == targetVolume }
        let volumePassword: String?
        if volumeInfo?.hasPassword == true {
            volumePassword = options.value(forKey: "volumePassword") as? String
        } else {
            volumePassword = nil
        }

        // Open the volume
        let afpVolumeID = try await client.openVolume(name: targetVolume, password: volumePassword)

        // Create volume identifier
        let volumeID = FSVolume.Identifier(uuid: UUID())
        let volumeFSName = FSFileName(string: targetVolume)

        // Create and return the FSVolume
        let volume = AFPVolume(
            volumeID: volumeID,
            volumeName: volumeFSName,
            client: client,
            afpVolumeID: afpVolumeID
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
