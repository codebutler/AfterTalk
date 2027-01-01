// DaemonPrivateFiles.swift
// AfterTalkDaemon
//
// The files of the daemon that no remote client may read or change, whichever way it asks.

#if !os(WASI)

public import Foundation
import Utilities

/// The files and folders that hold the daemon's configuration, keys and secrets.
///
/// No role can use them: whoever has the identity key can pose as this daemon. File transfers and the
/// MCP tunnel both check against this list.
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
        #if os(macOS)
        // The default macOS file system ignores case, so "DAEMON.JSON" is the same file.
        isPath(path, in: root, ignoringCase: true)
        #else
        isPath(path, in: root, ignoringCase: false)
        #endif
    }

    /// Whether `path` is the folder `root`, which clients may use, or lies below it. Both have their
    /// symbolic links resolved.
    ///
    /// Upper and lower case are the same only where the file system says so: on other volumes "Shared"
    /// and "shared" are two folders.
    public static func isPath(_ path: String, inAllowedFolder root: String) -> Bool {
        if isPath(path, in: root, ignoringCase: false) { return true }
        #if os(macOS)
        let volume = try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        return volume?.volumeSupportsCaseSensitiveNames == false && isPath(path, in: root, ignoringCase: true)
        #else
        return false
        #endif
    }

    private static func isPath(_ path: String, in root: String, ignoringCase: Bool) -> Bool {
        let root = ignoringCase ? root.lowercased() : root, path = ignoringCase ? path.lowercased() : path
        return path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}

#endif
