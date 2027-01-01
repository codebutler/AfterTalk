// DaemonPrivateFiles.swift
// AfterTalkDaemon
//
// The files of the daemon that no remote client may read or change, whichever way it asks.

#if !os(WASI)

public import Foundation
import Utilities

/// The files and folders that hold the daemon's configuration, keys and secrets.
///
/// No role can use them: whoever has the identity key can pose as this daemon. File transfers, the
/// MCP tunnel and the services that a remote client starts all check against this list. A shared
/// folder leaves them out, whoever shared it.
public enum DaemonPrivateFiles {
    /// - Parameters:
    ///   - configURL: Location of `daemon.json`, or nil for the default one.
    ///   - identityURL: Location of the identity file, if it is not beside `daemon.json`.
    /// - Returns: Paths with symbolic links resolved. A folder stands for everything in it.
    public static func paths(config: DaemonConfig, configURL: URL?, identityURL: URL? = nil) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        // Whole folders that only AfterTalk uses.
        var urls = [
            home.appendingPathComponent(".config/aftertalk"),
            home.appendingPathComponent("Library/Application Support/AfterTalk"),
            home.appendingPathComponent("Library/Application Support/AfterTalkGUI"),
        ]
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            urls.append(URL(fileURLWithPath: DaemonConfigStore.expandPath(xdg)).appendingPathComponent("aftertalk"))
        }
        // A configuration elsewhere may share its folder with other files, so protect by name.
        let configFile = configURL ?? DaemonConfigStore.defaultConfigURL()
        let folder = configFile.deletingLastPathComponent()
        urls.append(configFile)
        urls.append(folder.appendingPathComponent(configFile.lastPathComponent + ".lock"))
        urls.append(DaemonConfigStore.statusFileURL(for: config, configURL: configFile))
        for name in [
            "daemon-identity.json", "client-identity.json", "credentials.enc", "credentials.enc.lock",
            "credentials.key", "lan-tls-cert.pem", "lan-tls-key.pem",
        ] {
            urls.append(folder.appendingPathComponent(name))
        }
        if let identityURL { urls.append(identityURL) }
        let lan = config.remoteManagement.lanFallback
        for custom in [config.credentialsPath, config.credentialsKeyPath, lan.privateKeyPath] {
            if let custom, !custom.isEmpty {
                urls.append(URL(fileURLWithPath: DaemonConfigStore.expandPath(custom)))
            }
        }
        return urls.map { $0.resolvingExistingSymlinks.path }
    }

    /// Whether `path` is the private file or folder `root`, or lies below it. Both have their symbolic
    /// links resolved.
    public static func isPath(_ path: String, in root: String) -> Bool {
        HostPath.isPath(path, in: root)
    }

    /// Refuses a service configuration or the parameters of an action that lead to a private file.
    ///
    /// - Parameters:
    ///   - allowsParents: Whether a folder that holds private files is fine, because the service
    ///     leaves them out itself (the file server).
    ///   - privatePaths: From ``paths(config:configURL:identityURL:)``.
    static func refuse(in value: DaemonValue, allowsParents: Bool, privatePaths: [String]) throws {
        for path in hostPaths(in: value) {
            let resolved = URL(fileURLWithPath: DaemonConfigStore.expandPath(path)).resolvingExistingSymlinks.path
            if privatePaths.contains(where: { isPath(resolved, in: $0) }) {
                throw DaemonError.unauthorized("'\(path)' belongs to the daemon's own configuration and keys.")
            }
            if !allowsParents, privatePaths.contains(where: { isPath($0, in: resolved) }) {
                throw DaemonError.unauthorized("'\(path)' holds the daemon's own configuration and keys. Choose another folder.")
            }
        }
    }

    /// Every path on this computer that a service configuration names, at any depth.
    private static func hostPaths(in value: DaemonValue) -> [String] {
        if let items = value.arrayValue { return items.flatMap(hostPaths) }
        return (value.objectValue ?? [:]).flatMap { name, value -> [String] in
            let texts = ([value] + (value.arrayValue ?? [])).compactMap(\.stringValue)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            switch name {
            case "images":
                // `path` or `path:name`.
                return texts.flatMap { spec in
                    [spec] + (spec.lastIndex(of: ":").map { [String(spec[..<$0])] } ?? []).filter { !$0.isEmpty }
                } + hostPaths(in: value)
            case "path", "destination": return texts
            case _ where ["_path", "_dir", "_image", "_boot_blocks"].contains(where: name.hasSuffix): return texts
            default: return hostPaths(in: value)
            }
        }
    }

    /// Whether `path` is the folder `root`, which clients may use, or lies below it. Both have their
    /// symbolic links resolved.
    ///
    /// Upper and lower case are the same only where the file system says so: on other volumes "Shared"
    /// and "shared" are two folders.
    public static func isPath(_ path: String, inAllowedFolder root: String) -> Bool {
        if HostPath.isPath(path, in: root, ignoringCase: false) { return true }
        #if os(macOS)
        let volume = try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        return volume?.volumeSupportsCaseSensitiveNames == false && HostPath.isPath(path, in: root, ignoringCase: true)
        #else
        return false
        #endif
    }
}

#endif
