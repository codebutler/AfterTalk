// AFPVolumeFactory.swift
// AFPServer
//
// Turns the settings of a shared volume into a running one.

#if !os(WASI) // Not in the WASI embed reactor, like the volume types it makes.
import AFPProtocol
public import ClassicMacArchives
import Foundation
public import Utilities

// MARK: - Shared Volume Factory (CLI, GUI, MCP Single Source of Truth)

/// Single-source-of-truth volume loader shared by `AfterTalkCLI`, `AfterTalkGUI`, and
/// `AfterTalkMCP` so folder vs. classic disk image detection, `--image` spec parsing, and
/// `AFPServerVolume` instantiation are never duplicated across frontends.
public enum AFPVolumeFactory {
    /// Returns `true` if `path` exists as a regular file (not a directory) and either has a
    /// supported classic disk image extension (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`,
    /// `.hfv`) or parses as a supported Classic HFS / DC42 / APM / NDIF image.
    public static func isDiskImageFile(at path: String) -> Bool {
        var isDir: ObjCBool = false
        guard unsafe FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        if HFSVolume.isDiskImageFilename(path) {
            return true
        }
        return (try? HFSVolume.parse(fileURL: URL(fileURLWithPath: path))) != nil
    }

    /// Parse a CLI `--image` spec of the form `<path>` or `<path>:<VolumeName>`.
    ///
    /// Checks whether the full expanded `spec` already exists on disk before splitting on `:`,
    /// so filenames containing colons (common on macOS/HFS) are never truncated unexpectedly.
    public static func parseImageSpec(_ spec: String) -> (path: String, explicitName: String?) {
        let expandedWhole = NSString(string: spec).expandingTildeInPath
        var isDir: ObjCBool = false
        if unsafe FileManager.default.fileExists(atPath: expandedWhole, isDirectory: &isDir), !isDir.boolValue {
            return (expandedWhole, nil)
        }
        if let lastColon = spec.lastIndex(of: ":"), lastColon > spec.startIndex {
            let rawPath = String(spec[..<lastColon])
            let rawName = String(spec[spec.index(after: lastColon)...])
            let expandedPrefix = NSString(string: rawPath).expandingTildeInPath
            if !rawName.isEmpty && (unsafe FileManager.default.fileExists(atPath: expandedPrefix, isDirectory: &isDir)), !isDir.boolValue {
                return (expandedPrefix, rawName)
            }
        }
        return (expandedWhole, nil)
    }

    /// Open and validate a classic Mac disk image at `path`, returning a live read-only
    /// ``DiskImageVolume`` (defaulting its advertised name to the HFS MDB volume name when
    /// `name` is `nil` or blank).
    public static func makeDiskImageVolume(
        at path: String,
        volumeID: UInt16,
        name: String? = nil
    ) throws -> DiskImageVolume {
        let expanded = NSString(string: path).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        var isDir: ObjCBool = false
        guard unsafe FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw AFPVolumeError(.objectNotFound, "Disk image file does not exist: \(path)")
        }
        return try DiskImageVolume(name: name, volumeID: volumeID, imageURL: url)
    }

    /// Makes the volume that `config` describes, and who may use it. The daemon and the desktop app
    /// share every volume through this function.
    ///
    /// - Parameters:
    ///   - serverReadOnly: Whether the server allows no changes on any volume.
    ///   - requiresFolder: Whether a folder that is missing now is an error. Without it the volume
    ///     works once the folder is there, for example when its disk is mounted.
    ///   - privatePaths: Files and folders of this computer that a shared folder leaves out.
    public static func makeShare(
        from config: AFPSharedVolumeConfig,
        volumeID: UInt16,
        allowGuest: Bool,
        serverReadOnly: Bool = false,
        requiresFolder: Bool = true,
        remotePassword: String? = nil,
        macEncoding: MacScriptEncoding = .macRoman,
        unicodeNormalization: AFPUnicodeNormalization = .nfc,
        privatePaths: [String] = []
    ) throws -> (volume: any AFPServerVolume, access: AFPVolumeAccess) {
        let volume = try makeVolume(
            from: config,
            volumeID: volumeID,
            forceReadOnly: serverReadOnly,
            requiresFolder: requiresFolder,
            remotePassword: remotePassword,
            macEncoding: macEncoding,
            unicodeNormalization: unicodeNormalization,
            privatePaths: privatePaths
        )
        return (volume, config.access(allowGuest: allowGuest, serverReadOnly: serverReadOnly || volume.isReadOnly))
    }

    /// Instantiate the appropriate ``AFPServerVolume`` (``DiskImageVolume`` for `.diskImage`,
    /// ``RemoteAFPProxyVolume`` for `.remoteAFP`, or ``LocalFilesystemVolume`` for `.folder`)
    /// from a shared ``AFPSharedVolumeConfig``.
    public static func makeVolume(
        from config: AFPSharedVolumeConfig,
        volumeID: UInt16,
        forceReadOnly: Bool = false,
        requiresFolder: Bool = true,
        remotePassword: String? = nil,
        remoteVolumePassword: String? = nil,
        macEncoding: MacScriptEncoding = .macRoman,
        unicodeNormalization: AFPUnicodeNormalization = .nfc,
        privatePaths: [String] = []
    ) throws -> any AFPServerVolume {
        if config.isRemoteAFP {
            var proxyCfg: RemoteAFPProxyConfig
            if let stored = config.remoteAFPConfig {
                proxyCfg = stored
            } else {
                proxyCfg = try RemoteAFPProxyConfig.parse(config.path)
            }
            if !config.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                proxyCfg.displayName = config.name
            }
            if let remotePassword {
                proxyCfg.password = remotePassword
            }
            if let remoteVolumePassword {
                proxyCfg.volumePassword = remoteVolumePassword
            }
            if forceReadOnly || config.isReadOnly {
                proxyCfg.isReadOnly = true
            }
            return RemoteAFPProxyVolume(
                config: proxyCfg,
                volumeID: volumeID,
                forceReadOnly: forceReadOnly || config.isReadOnly,
                legacyVolumeSizeCap: config.legacyVolumeSizeCap,
                macEncoding: macEncoding,
                unicodeNormalization: unicodeNormalization
            )
        }
        if config.isDiskImage {
            return try makeDiskImageVolume(at: config.path, volumeID: volumeID, name: config.name)
        }
        let expanded = NSString(string: config.path).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        if requiresFolder {
            var isDir: ObjCBool = false
            guard unsafe FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                throw AFPVolumeError(.dirNotFound, "Folder does not exist: \(config.path)")
            }
        }
        let effectiveRO = forceReadOnly || config.isReadOnly
        return LocalFilesystemVolume(
            name: config.name,
            volumeID: volumeID,
            rootPath: url,
            readOnly: effectiveRO,
            isTimeMachineTarget: config.isTimeMachineTarget && !effectiveRO,
            quotaMegabytes: config.quotaMegabytes,
            legacyVolumeSizeCap: config.legacyVolumeSizeCap,
            macEncoding: macEncoding,
            unicodeNormalization: unicodeNormalization,
            autoRestoreTypeCreator: config.autoRestoreTypeCreator,
            privatePaths: privatePaths
        )
    }

    /// Inspect a local disk image file to verify it parses cleanly and retrieve its HFS MDB
    /// volume name and container format (used by GUI pickers/drag-and-drop and MCP validation).
    public static func probeDiskImage(at path: String) throws -> (volumeName: String, containerFormat: HFSDiskImageContainer) {
        let expanded = NSString(string: path).expandingTildeInPath
        let parsed = try HFSVolume.parse(fileURL: URL(fileURLWithPath: expanded))
        return (parsed.volumeName, parsed.containerFormat)
    }
}
#endif
