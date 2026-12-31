// AFPMountRequest.swift
// Shared
//
// What `mount -F -t aft` needs to mount an AFP volume in the macOS Finder. The desktop app and the MCP
// tool `mount_volume` both use it.

#if !os(WASI)
public import Foundation

/// The address of a volume for the file system extension (`AFPFileSystem.loadResource`), and where the
/// extension looks for its passwords.
///
/// `aft://user@host[:port]/volume` is AFP over TCP, `aft+at://user@interface/net.node.socket/volume` AFP
/// over EtherTalk. The extension gets no password in the address, which other programs can see, but
/// reads it from the Keychain (`AFPKeychainStore`).
public struct AFPMountRequest: Sendable, Equatable {
    /// Why a volume can't be mounted in the Finder.
    public enum Failure: Error, LocalizedError, Equatable {
        /// The extension has no way into this network.
        case unsupportedNetwork(String)
        /// The extension can't look up names.
        case missingAddress
        case invalidAddress

        public var errorDescription: String? {
            switch self {
            case .unsupportedNetwork(let name):
                "Finder mounting is not supported for \(name) servers; open this volume in AfterTalk instead."
            case .missingAddress:
                "Mounting an AppleTalk server needs its address (net.node.socket)."
            case .invalidAddress:
                "Could not construct a valid AFP mount address."
            }
        }
    }

    public let url: URL
    /// The server key of the passwords in the Keychain.
    public let keychainKey: String

    /// - Parameters:
    ///   - network: The network that leads to the server.
    ///   - address: The server's AppleTalk address, `net.node.socket`. Not used for TCP.
    ///   - username: `nil` or empty for a guest.
    public init(
        network: NetworkTransport, address: String?, volumeName: String, username: String?, readOnly: Bool
    ) throws {
        var components = URLComponents()
        switch network {
        case .tcp(let host, let port):
            components.scheme = "aft"
            components.host = host
            if port != 548 { components.port = Int(port) }
            components.path = "/\(volumeName)"
            keychainKey = "\(host):\(port)"
        case .etherTalk(let interface):
            guard let address, !address.isEmpty else { throw Failure.missingAddress }
            components.scheme = "aft+at"
            components.host = interface
            components.path = "/\(address)/\(volumeName)"
            keychainKey = address
        case .ltoUDP: throw Failure.unsupportedNetwork("LToUDP")
        case .aurp: throw Failure.unsupportedNetwork("AURP tunnel")
        case .tashTalk: throw Failure.unsupportedNetwork("TashTalk serial")
        }
        if let username, !username.isEmpty { components.user = username }
        if readOnly { components.queryItems = [URLQueryItem(name: "readonly", value: "1")] }
        guard let url = components.url else { throw Failure.invalidAddress }
        self.url = url
    }
}

#if os(macOS)
/// Passwords that are in the Keychain only while a volume is mounted, because the extension reads them there.
public struct AFPTemporaryMountLogin: Sendable {
    private let serverKey: String
    private let login: (username: String, previous: String?)?
    private let volume: (name: String, previous: String?)?

    /// Saves the passwords that are given, over those saved before.
    public init(
        serverKey: String, username: String?, password: String?, volumeName: String, volumePassword: String?
    ) {
        self.serverKey = serverKey
        if let username, !username.isEmpty, let password, !password.isEmpty {
            login = (username, AFPKeychainStore.loadPassword(serverKey: serverKey, username: username))
            AFPKeychainStore.savePassword(password, serverKey: serverKey, username: username)
        } else {
            login = nil
        }
        if let volumePassword, !volumePassword.isEmpty {
            volume = (volumeName, AFPKeychainStore.loadVolumePassword(serverKey: serverKey, volumeName: volumeName))
            AFPKeychainStore.saveVolumePassword(volumePassword, serverKey: serverKey, volumeName: volumeName)
        } else {
            volume = nil
        }
    }

    /// Puts back what was in the Keychain before.
    public func restore() {
        if let login {
            if let previous = login.previous {
                AFPKeychainStore.savePassword(previous, serverKey: serverKey, username: login.username)
            } else {
                AFPKeychainStore.deletePassword(serverKey: serverKey, username: login.username)
            }
        }
        if let volume {
            if let previous = volume.previous {
                AFPKeychainStore.saveVolumePassword(previous, serverKey: serverKey, volumeName: volume.name)
            } else {
                AFPKeychainStore.deleteVolumePassword(serverKey: serverKey, volumeName: volume.name)
            }
        }
    }
}
#endif
#endif
