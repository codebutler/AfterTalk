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

    public private(set) var url: URL
    /// Names the permission to send the password unencrypted. See ``allowCleartextPassword()``.
    public private(set) var approval: String?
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
            // An IPv6 address stands in brackets, and the "%" before its interface is written "%25"
            // (RFC 3986, section 3.2.2; RFC 6874, section 2).
            if host.contains(":") {
                components.encodedHost = "[\(host.replacingOccurrences(of: "%", with: "%25"))]"
            } else {
                components.host = host
            }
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

    /// Lets the extension log in with `Cleartxt Passwrd` if the server has nothing better, where the user has
    /// allowed this.
    ///
    /// Any program can make up an address, so the address only names the permission. The permission itself is in
    /// the Keychain while the volume is mounted (`AFPTemporaryMountLogin`), and is good for this request only.
    public mutating func allowCleartextPassword() {
        let name = UUID().uuidString
        approval = name
        url.append(queryItems: [URLQueryItem(name: Self.approvalItem, value: name)])
    }

    /// The name that ``allowCleartextPassword()`` has put into `url`.
    public static func approval(in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == approvalItem }?.value
    }

    private static let approvalItem = "approval"
}

extension AFPMountRequest {
    /// The TCP server named in a mount address, as `init` got it: an IPv6 address has no brackets.
    public static func tcpHost(of url: URL) -> String? {
        guard var host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.encodedHost, !host.isEmpty else {
            return nil
        }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host.removingPercentEncoding ?? host
    }
}

/// What the Keychain holds for ``AFPMountRequest/approval``: the server, and when the permission ends.
/// It ends by itself in case the program is stopped before it can take it back.
struct AFPMountApproval {
    private static let lifetime: TimeInterval = 300
    let serverKey: String
    let end: Date

    init(serverKey: String, now: Date = Date()) {
        self.serverKey = serverKey
        end = now.addingTimeInterval(Self.lifetime)
    }

    init?(_ text: String) {
        let parts = text.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let seconds = TimeInterval(parts[0]) else { return nil }
        end = Date(timeIntervalSince1970: seconds)
        serverKey = String(parts[1])
    }

    var text: String { "\(Int(end.timeIntervalSince1970)) \(serverKey)" }

    func isValid(for serverKey: String, now: Date = Date()) -> Bool {
        self.serverKey == serverKey && now < end && end.timeIntervalSince(now) <= Self.lifetime
    }
}

#if os(macOS)
/// Passwords that are in the Keychain only while a volume is mounted, because the extension reads them there.
public struct AFPTemporaryMountLogin: Sendable {
    /// Shared by all mounts of this program, because two can use one login at the same time.
    private static let values = TemporaryValues()

    private let serverKey: String
    private let login: (username: String, password: String)?
    private let volume: (name: String, password: String)?
    /// The permission to send the password with `Cleartxt Passwrd`, and the user whose password it is.
    private let approval: (name: String, username: String)?

    /// Another mount is using a different password for the same login.
    public struct InUse: LocalizedError {
        public var errorDescription: String? {
            "Another volume is being mounted with a different password for the same server. Try again when it is mounted."
        }
    }

    /// Saves the passwords that are given, over those saved before.
    /// - Parameter approval: ``AFPMountRequest/approval`` of the request.
    public init(
        serverKey: String, username: String?, password: String?, volumeName: String, volumePassword: String?,
        approval: String?
    ) throws {
        self.serverKey = serverKey
        if let approval, let username, !username.isEmpty {
            self.approval = (approval, username)
        } else {
            self.approval = nil
        }
        if let username, !username.isEmpty, let password, !password.isEmpty {
            login = (username, password)
            guard Self.values.begin(Self.loginKey(serverKey, username), value: password, load: {
                AFPKeychainStore.loadPassword(serverKey: serverKey, username: username)
            }, store: {
                AFPKeychainStore.savePassword(password, serverKey: serverKey, username: username)
            }) else { throw InUse() }
        } else {
            login = nil
        }
        guard let volumePassword, !volumePassword.isEmpty else {
            volume = nil
            beginApproval()
            return
        }
        guard Self.values.begin(Self.volumeKey(serverKey, volumeName), value: volumePassword, load: {
            AFPKeychainStore.loadVolumePassword(serverKey: serverKey, volumeName: volumeName)
        }, store: {
            AFPKeychainStore.saveVolumePassword(volumePassword, serverKey: serverKey, volumeName: volumeName)
        }) else {
            volume = nil
            restore()
            throw InUse()
        }
        volume = (volumeName, volumePassword)
        beginApproval()
    }

    /// Whether the program that asked for the mount `url` says that the password may be sent unencrypted.
    public static func allowsCleartextPassword(for url: URL, serverKey: String, username: String) -> Bool {
        guard let name = AFPMountRequest.approval(in: url),
              let saved = AFPKeychainStore.loadPassword(serverKey: approvalKey(name), username: username)
        else { return false }
        return AFPMountApproval(saved)?.isValid(for: serverKey) ?? false
    }

    private func beginApproval() {
        guard let approval else { return }
        AFPKeychainStore.savePassword(
            AFPMountApproval(serverKey: serverKey).text,
            serverKey: Self.approvalKey(approval.name), username: approval.username
        )
    }

    private func endApproval() {
        guard let approval else { return }
        AFPKeychainStore.deletePassword(serverKey: Self.approvalKey(approval.name), username: approval.username)
    }

    /// Puts back what was in the Keychain before, once no other mount uses the same login.
    public func restore() {
        endApproval()
        if let login {
            Self.values.end(Self.loginKey(serverKey, login.username)) { previous in
                if let previous {
                    AFPKeychainStore.savePassword(previous, serverKey: serverKey, username: login.username)
                } else {
                    AFPKeychainStore.deletePassword(serverKey: serverKey, username: login.username)
                }
            }
        }
        if let volume {
            Self.values.end(Self.volumeKey(serverKey, volume.name)) { previous in
                if let previous {
                    AFPKeychainStore.saveVolumePassword(previous, serverKey: serverKey, volumeName: volume.name)
                } else {
                    AFPKeychainStore.deleteVolumePassword(serverKey: serverKey, volumeName: volume.name)
                }
            }
        }
    }

    /// Leaves the passwords in the Keychain. The permission to send them unencrypted is for one mount only.
    public func keep() {
        endApproval()
        if let login { Self.values.keep(Self.loginKey(serverKey, login.username)) }
        if let volume { Self.values.keep(Self.volumeKey(serverKey, volume.name)) }
    }

    private static func approvalKey(_ name: String) -> String { "approval:\(name)" }
    private static func loginKey(_ serverKey: String, _ username: String) -> String { "login \(username)@\(serverKey)" }
    private static func volumeKey(_ serverKey: String, _ name: String) -> String { "volume \(name)@\(serverKey)" }
}
#endif
#endif
