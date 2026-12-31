// MountPlatformSupport.swift
// AfterTalkClient
//
// Pure-Swift platform-aware mount UI labels, Linux FUSE environment status model,
// and default mount base directory resolution. Compiled and unit-tested on both
// macOS and Linux so GUI screens stay consistent across platforms.

public import Foundation

/// Host desktop mount integration backend.
public enum MountPlatformKind: String, Sendable, Equatable {
    case macOS
    case linux
    /// WebAssembly build running in a browser (Web Demo), whose mounts appear on the page's own desktop.
    case web

    public static var current: MountPlatformKind {
        #if os(WASI)
        return .web
        #elseif os(Linux)
        return .linux
        #else
        return .macOS
        #endif
    }
}

/// Platform-appropriate labels and guidance strings for native volume mounting UI.
public struct MountPlatformLabels: Sendable, Equatable {
    public let platform: MountPlatformKind

    public static var current: MountPlatformLabels {
        MountPlatformLabels(platform: .current)
    }

    public init(platform: MountPlatformKind) {
        self.platform = platform
    }

    /// True when the platform uses macOS AfterTalkHelper LaunchDaemon / XPC.
    public var supportsHelperDaemon: Bool {
        platform == .macOS
    }

    /// Title of Settings tab #1 (`Finder` on macOS, `FUSE Mounts` on Linux, `Volumes` in a browser).
    public var settingsTabTitle: String {
        switch platform {
        case .macOS: return "Finder"
        case .linux: return "FUSE Mounts"
        case .web: return "Volumes"
        }
    }

    /// Destination radio button label in Volume Select (`macOS Finder`, `File Manager (FUSE)`, or `Desktop` in a browser).
    public var mountDestinationName: String {
        switch platform {
        case .macOS: return "macOS Finder"
        case .linux: return "File Manager (FUSE)"
        case .web: return "Desktop"
        }
    }

    /// Toolbar button tooltip when no volumes are mounted.
    public var toolbarTooltipEmpty: String {
        switch platform {
        case .macOS: return "Finder & Mounted Volumes"
        case .linux: return "FUSE Mounts & Mounted Volumes"
        case .web: return "Mounted Volumes"
        }
    }

    /// Toolbar button tooltip when one or more volumes are mounted.
    public func toolbarTooltipMounted(count: Int) -> String {
        let noun = count == 1 ? "Mounted Volume" : "Mounted Volumes"
        switch platform {
        case .macOS: return "Finder (\(count) \(noun))"
        case .linux: return "FUSE Mounts (\(count) \(noun))"
        case .web: return "\(count) \(noun)"
        }
    }

    /// Toolbar menu item opening mount integration settings.
    public var toolbarSettingsItem: String {
        switch platform {
        case .macOS: return "Finder Settings..."
        case .linux: return "FUSE Mount Settings..."
        case .web: return "Volume Settings..."
        }
    }

    /// File menu label for mounting the focused volume.
    public var mountMenuItemLabel: String {
        switch platform {
        case .macOS: return "Mount in Finder"
        case .linux: return "Mount via FUSE"
        case .web: return "Mount on Desktop"
        }
    }

    /// Header text at the top of the Mounted Volumes window.
    public var mountedVolumesHeader: String {
        switch platform {
        case .macOS: return "Volumes mounted in macOS Finder:"
        case .linux: return "Volumes mounted via FUSE:"
        case .web: return "Volumes mounted on the desktop:"
        }
    }

    /// Empty-state guidance line in the Mounted Volumes window.
    public var mountedVolumesEmptyHint: String {
        switch platform {
        case .macOS:
            return "Connect to a server in Chooser and choose macOS Finder to mount a volume."
        case .linux:
            return "Connect to a server in Chooser and choose File Manager (FUSE) to mount a volume."
        case .web:
            return "Connect to a server in Chooser and choose Desktop to mount a volume."
        }
    }

    /// Context menu action to reveal a mounted volume in the host file manager.
    public var mountedVolumesOpenMenuItem: String {
        switch platform {
        case .macOS: return "Open in Finder"
        case .linux: return "Open in File Manager"
        case .web: return "Open"
        }
    }

    /// Button / context menu label to unmount a mounted volume.
    public var mountedVolumesUnmountAction: String {
        switch platform {
        case .macOS: return "Eject"
        case .linux: return "Unmount"
        case .web: return "Eject"
        }
    }

    /// Caption shown in Volume Select when OS mounting is unavailable.
    public var volumeSelectDisabledCaption: String {
        switch platform {
        case .macOS: return "Finder Integration is not enabled."
        case .linux: return "FUSE mounting is not available."
        case .web: return "Mounting is not available in this browser."
        }
    }

    /// Settings shortcut button label in Volume Select when OS mounting is unavailable.
    public var volumeSelectSettingsButton: String {
        switch platform {
        case .macOS: return "Finder Settings..."
        case .linux: return "FUSE Settings..."
        case .web: return "Volume Settings..."
        }
    }

    /// Alert title shown when attempting to mount while the platform backend is unavailable.
    public var mountUnavailableAlertTitle: String {
        switch platform {
        case .macOS: return "Finder Integration Is Not Enabled"
        case .linux: return "FUSE Mounting Is Not Available"
        case .web: return "Mounting Is Not Available"
        }
    }

    /// Alert body shown when attempting to mount while the platform backend is unavailable.
    public var mountUnavailableAlertMessage: String {
        switch platform {
        case .macOS:
            return "Enable AfterTalk File System in System Settings > Login Items & Extensions to mount volumes in macOS Finder."
        case .linux:
            return "Install fuse3 (fusermount3) and ensure /dev/fuse is accessible to mount AFP volumes via FUSE."
        case .web:
            return "Volumes cannot be mounted here. Open the volume in AfterTalk instead."
        }
    }

    /// LToUDP informational caption in AppleTalk settings.
    public var ltoUDPCaption: String {
        switch platform {
        case .macOS:
            return "Discovers Mini vMac, Snow, and TashRouter Macs with no Helper required."
        case .linux:
            return "Discovers Mini vMac, Snow, and TashRouter Macs with no root privileges required."
        case .web:
            return "Discovers Mini vMac, Snow, and TashRouter Macs."
        }
    }

    /// Whether LocalTalk over UDP can run. Browsers have no UDP multicast sockets.
    public var supportsLToUDP: Bool { platform != .web }

    /// Checkbox that stores the login password, or `nil` where ``SavedPasswordStore`` stores nothing.
    public var savePasswordLabel: String? {
        switch platform {
        case .macOS: return "Add to Keychain"
        case .linux: return "Remember password"
        case .web: return nil
        }
    }

    /// Hint in an empty password field of a saved item.
    ///
    /// - Parameter hasSavedPassword: A password is already stored, so an empty field keeps it.
    public func storedPasswordHint(hasSavedPassword: Bool = false) -> String {
        switch platform {
        case .macOS: return hasSavedPassword ? "Saved in Keychain (leave blank to keep)" : "Stored in Keychain"
        case .linux: return hasSavedPassword ? "Saved (leave blank to keep)" : "Stored encrypted"
        case .web: return "Not saved in the browser"
        }
    }

    /// Plain-English permission error message for raw EtherTalk access failures.
    public var permissionDeniedError: String {
        switch platform {
        case .macOS:
            return "AfterTalk Helper is needed to access this network interface. Enable it in Settings > Finder."
        case .linux:
            return "Permission denied accessing this network interface. Raw EtherTalk on Linux requires root or membership in the aftertalk group (LToUDP, AURP, and TCP/IP work without elevated privileges)."
        case .web:
            return "This network interface is not available in the browser."
        }
    }

    /// Plain-English XPC / helper unreachable error message.
    public var helperUnavailableError: String {
        switch platform {
        case .macOS:
            return "Could not reach AfterTalk Helper. Make sure it is enabled in Settings > Finder."
        case .linux:
            return "Could not access the network transport. Check interface permissions and try again."
        case .web:
            return "Could not access the network transport. Reload the page and try again."
        }
    }
}

/// UI-ready status model for Linux FUSE readiness (`/dev/fuse` + `fusermount3`/`fusermount`).
public struct LinuxFuseStatusInfo: Sendable, Equatable {
    public let fuseDevicePath: String
    public let fuseDeviceExists: Bool
    public let fuseDeviceAccessible: Bool
    public let fusermountPath: String?

    public init(
        fuseDevicePath: String = "/dev/fuse",
        fuseDeviceExists: Bool,
        fuseDeviceAccessible: Bool,
        fusermountPath: String?
    ) {
        self.fuseDevicePath = fuseDevicePath
        self.fuseDeviceExists = fuseDeviceExists
        self.fuseDeviceAccessible = fuseDeviceAccessible
        self.fusermountPath = fusermountPath
    }

    public static let unavailable = LinuxFuseStatusInfo(
        fuseDeviceExists: false,
        fuseDeviceAccessible: false,
        fusermountPath: nil
    )

    public var isReady: Bool {
        fuseDeviceExists && fuseDeviceAccessible && fusermountPath != nil
    }

    public var overallStatusText: String {
        isReady ? "Ready" : "Unavailable"
    }

    public var fuseDeviceStatusText: String {
        if !fuseDeviceExists {
            return "Not found"
        }
        return fuseDeviceAccessible ? "Available (read/write)" : "Permission denied"
    }

    public var fusermountStatusText: String {
        guard let path = fusermountPath, !path.isEmpty else {
            return "Not found"
        }
        let binary = URL(fileURLWithPath: path).lastPathComponent
        return "\(binary) (\(path))"
    }

    public var guidanceText: String? {
        if isReady {
            return nil
        }
        if !fuseDeviceExists && fusermountPath == nil {
            return "Install the fuse3 package and load the fuse kernel module (sudo modprobe fuse)."
        }
        if !fuseDeviceExists {
            return "\(fuseDevicePath) was not found. Load the fuse kernel module (sudo modprobe fuse)."
        }
        if !fuseDeviceAccessible {
            return "Your user does not have read/write access to \(fuseDevicePath). Add your user to the fuse group or adjust device permissions."
        }
        return "fusermount3 (or fusermount) was not found in PATH. Install the fuse3 package."
    }
}

/// Pure-Swift helpers for resolving and validating the configurable Linux FUSE mount base directory.
public enum LinuxFuseMountBaseDirectory {
    public static let userDefaultsKey = "linuxFuseMountBaseDirectory"

    /// Default Linux mount base folder (`~/AfterTalk`).
    public static func defaultPath(homeDirectory: String) -> String {
        let trimmedHome = homeDirectory.hasSuffix("/") && homeDirectory.count > 1
            ? String(homeDirectory.dropLast())
            : homeDirectory
        return "\(trimmedHome)/AfterTalk"
    }

    /// Resolves a user-configured mount base directory string, expanding leading `~`
    /// and falling back to `defaultPath(homeDirectory:)` if empty.
    public static func resolve(_ configured: String, homeDirectory: String) -> String {
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return defaultPath(homeDirectory: homeDirectory)
        }
        let expanded: String
        if trimmed == "~" {
            expanded = homeDirectory
        } else if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            let base = homeDirectory.hasSuffix("/") && homeDirectory.count > 1
                ? String(homeDirectory.dropLast())
                : homeDirectory
            expanded = "\(base)/\(suffix)"
        } else {
            expanded = trimmed
        }
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
    }

    /// Sanitizes an AFP volume name into a safe single directory component.
    public static func sanitizedVolumeDirectoryName(_ raw: String) -> String {
        let filtered = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if filtered.isEmpty || filtered == "." || filtered == ".." {
            return "AFPVolume"
        }
        return filtered
    }
}

/// Pure-Swift command builder for launching Linux desktop URLs and FUSE mount
/// directories through freedesktop `xdg-open(1)`.
///
/// Using an explicit `argv` array (rather than shell interpolation) ensures
/// FUSE mount points containing spaces or Classic Mac punctuation (for example
/// `/home/eric/AfterTalk/Macintosh HD-a1b2c3d4`) open cleanly in Omarchy's
/// default file manager and standard freedesktop environments.
public enum LinuxDesktopOpenCommand {
    /// Executable invoked via `Process` to locate `xdg-open` on `PATH`.
    public static let executablePath = "/usr/bin/env"

    /// Builds the `argv` array passed to `/usr/bin/env` for opening `url`.
    ///
    /// Local `file://` URLs are passed as their unescaped POSIX path (`url.path`)
    /// so file managers receive the real mount-point directory path; non-file
    /// URLs (such as `https://`) are passed as `url.absoluteString`.
    public static func arguments(for url: URL) -> [String] {
        let target = url.isFileURL ? url.path : url.absoluteString
        return ["xdg-open", target]
    }
}
