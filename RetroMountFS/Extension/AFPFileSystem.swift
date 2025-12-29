// AFPFileSystem.swift
// RetroMountFS
//
// FSKit file system extension for mounting AFP 2.1/2.2 volumes
// Allows mounting Classic Mac OS (System 7/8/9) file shares in modern Finder

import Foundation
import FSKit
import os.log

/// FSKit file system implementation for AFP volumes
final class AFPFileSystem: FSUnaryFileSystem {
    private let logger = Logger(subsystem: "com.retromount.fs", category: "FileSystem")

    override init() {
        super.init()
        logger.info("AFPFileSystem initialized")
    }
}

// MARK: - FSUnaryFileSystemOperations

extension AFPFileSystem: FSUnaryFileSystemOperations {

    /// Load and mount an AFP volume from a resource URL
    /// URL format: afp://user@host:port/VolumeName
    func loadResource(
        _ resource: FSResource,
        options: FSTaskOptionsBundle,
        replyHandler reply: @escaping (FSVolume?, Error?) -> Void
    ) {
        Task {
            do {
                let volume = try await loadResourceAsync(resource, options: options)
                reply(volume, nil)
            } catch {
                logger.error("Failed to load resource: \(error.localizedDescription)")
                reply(nil, error)
            }
        }
    }

    private func loadResourceAsync(_ resource: FSResource, options: FSTaskOptionsBundle) async throws -> FSVolume {
        // Extract URL from resource
        guard let urlResource = resource as? FSGenericURLResource,
              let url = urlResource.url,
              url.scheme == "afp" else {
            throw AFPFSError.invalidResource
        }

        logger.info("Loading AFP resource: \(url.absoluteString)")

        // Parse AFP URL components
        guard let host = url.host, !host.isEmpty else {
            throw AFPFSError.invalidURL("Missing host")
        }

        let port = UInt16(url.port ?? 548)
        let volumeName = url.pathComponents.dropFirst().joined(separator: "/")
        let username = url.user ?? ""

        // Get password from options
        let password = options.string(forKey: "password") ?? ""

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
            volumePassword = options.string(forKey: "volumePassword")
        } else {
            volumePassword = nil
        }

        // Open the volume
        let volumeID = try await client.openVolume(name: targetVolume, password: volumePassword)

        // Create and return the FSVolume
        let volume = AFPVolume(
            client: client,
            volumeID: volumeID,
            volumeName: targetVolume
        )

        logger.info("Successfully mounted volume '\(targetVolume)'")
        return volume
    }

    /// Called when the extension has finished loading
    func didFinishLoading() {
        logger.info("AFP file system extension loaded and ready")
    }
}

// MARK: - Extension Entry Point

/// Main entry point for the FSKit extension
@main
struct RetroMountFSExtension {
    static func main() {
        let logger = Logger(subsystem: "com.retromount.fs", category: "Main")
        logger.info("RetroMount AFP File System Extension starting...")

        let fileSystem = AFPFileSystem()

        // Run the FSKit main loop
        FSModule.main(withExtension: fileSystem)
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

// MARK: - FSTaskOptionsBundle Extension

extension FSTaskOptionsBundle {
    func string(forKey key: String) -> String? {
        return self.value(forKey: key) as? String
    }
}
