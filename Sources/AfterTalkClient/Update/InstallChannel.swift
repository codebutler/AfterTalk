// InstallChannel.swift
// AfterTalkClient
//
// Detects *how* this copy of AfterTalk was installed so the update system can
// hand off to the right upgrade mechanism:
// - macOS notarized DMG / Homebrew Cask  → Sparkle 2 (EdDSA-signed appcast.xml)
// - Mac App Store                         → no in-app updater at all (App Store Review
//                                           Guideline 2.4.5(vii) forbids self-updating)
// - Debian / Ubuntu `.deb`                → `sudo apt update && sudo apt upgrade`
// - Arch Linux / Pacman package           → `sudo pacman -Syu`
// - AppImage                              → AppImageUpdate (`.zsync` delta) or re-download
// - Docker image                          → `docker pull` of the new image, then a new container
// - Local SwiftPM / source build          → GitHub Releases page
//
// Pure, WASI-safe value logic: every filesystem/environment lookup goes through
// `InstallChannelProbe` so detection is deterministic under unit tests.

public import Foundation

// MARK: - Install Channel

/// The distribution channel this AfterTalk binary was installed from.
///
/// Raw values are the stable identifiers used by `AFTERTALK_INSTALL_CHANNEL`,
/// `aft update --channel`, `share/aftertalk/build-info.json`, MCP output, and `aft update --json`.
public enum InstallChannel: String, CaseIterable, Sendable, Codable, Hashable {
    /// Developer ID–signed, notarized `AfterTalk-<version>-macOS.dmg` (or the Homebrew Cask that wraps it).
    case macOSDMG = "macos-dmg"
    /// Mac App Store build (compiled with `AFTERTALK_MAC_APP_STORE`, or carrying an App Store receipt).
    case macAppStore = "mac-app-store"
    /// `aftertalk` / `aftertalk-cli` / `aftertalk-daemon` Debian package installed with `apt` / `dpkg`.
    case debianAPT = "debian-apt"
    /// `aftertalk-bin` / `aftertalk` / `aftertalk-git` Arch Linux package (AUR).
    case archAUR = "arch-aur"
    /// Self-contained `AfterTalk-<version>-linux-<arch>.AppImage` (`$APPIMAGE` is set by the runtime).
    case linuxAppImage = "linux-appimage"
    /// Published container image `ghcr.io/codebutler/aftertalk` (`deploy/docker/Dockerfile`).
    case docker
    /// Local `swift build`, extracted tarball, or any other unmanaged install.
    case sourceBuild = "source-build"

    /// Parses a channel identifier, accepting the canonical raw value plus common aliases
    /// (`dmg`, `homebrew`, `mas`, `apt`, `deb`, `debian`, `ubuntu`, `aur`, `arch`, `appimage`, `container`, `source`, `swiftpm`).
    public init?(identifier: String) {
        let normalized = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = InstallChannel(rawValue: normalized) {
            self = exact
            return
        }
        switch normalized {
        case "dmg", "macos", "mac", "homebrew", "brew", "cask", "sparkle", "macosdmg":
            self = .macOSDMG
        case "mas", "appstore", "app-store", "mac-appstore", "macappstore":
            self = .macAppStore
        case "apt", "deb", "debian", "ubuntu", "raspbian", "debianapt":
            self = .debianAPT
        case "aur", "arch", "archlinux", "pacman", "omarchy", "archaur":
            self = .archAUR
        case "appimage", "app-image", "linuxappimage":
            self = .linuxAppImage
        case "container", "ghcr":
            self = .docker
        case "source", "src", "swiftpm", "spm", "git", "tarball", "sourcebuild", "dev":
            self = .sourceBuild
        default:
            return nil
        }
    }

    /// Human-readable channel name for Settings, the Update dialog, and `aft update`.
    public var displayName: String {
        switch self {
        case .macOSDMG: return "macOS Disk Image (Sparkle)"
        case .macAppStore: return "Mac App Store"
        case .debianAPT: return "Debian / Ubuntu (APT)"
        case .archAUR: return "Arch Linux (Pacman)"
        case .linuxAppImage: return "AppImage"
        case .docker: return "Docker"
        case .sourceBuild: return "Source Build"
        }
    }

    /// `false` for the Mac App Store, where the store itself owns updates and in-app
    /// update checks/UI must be omitted entirely.
    public var allowsInAppUpdateChecks: Bool {
        self != .macAppStore
    }

    /// `true` when the native updater for this channel is Sparkle 2 (`SPUStandardUpdaterController`).
    public var prefersSparkle: Bool {
        self == .macOSDMG
    }
}

// MARK: - Host Platform

/// Coarse host operating system used by channel detection.
public enum HostOperatingSystem: String, Sendable, Codable {
    case macOS
    case linux
    case other

    /// The operating system this binary was compiled for.
    public static var current: HostOperatingSystem {
        #if os(macOS)
        return .macOS
        #elseif os(Linux)
        return .linux
        #else
        return .other
        #endif
    }
}

/// CPU architecture naming helpers for release asset lookup.
public enum HostArchitecture: String, Sendable, Codable, CaseIterable {
    case x86_64
    case arm64

    /// The architecture this binary was compiled for.
    public static var current: HostArchitecture {
        #if arch(arm64)
        return .arm64
        #else
        return .x86_64
        #endif
    }

    /// Debian `dpkg --print-architecture` name (`amd64` / `arm64`), matching `aftertalk_<ver>_<arch>.deb`.
    public var debianName: String {
        switch self {
        case .x86_64: return "amd64"
        case .arm64: return "arm64"
        }
    }

    /// Linux `uname -m` name (`x86_64` / `aarch64`), matching `AfterTalk-<ver>-linux-<arch>.*` assets.
    public var linuxName: String {
        switch self {
        case .x86_64: return "x86_64"
        case .arm64: return "aarch64"
        }
    }
}

// MARK: - Baked Build Info

/// What a Linux package says about itself: its version and where it came from.
///
/// Optional `share/aftertalk/build-info.json` written by `scripts/package-linux.sh`, the
/// Arch `PKGBUILD`s, `deploy/raspberry-pi/build-deb.sh` and `deploy/docker/Dockerfile` next to the installed binaries (`/usr/share/aftertalk/build-info.json` for
/// `/usr/bin/aft`), carrying the packaged release version and install channel.
///
/// ```json
/// { "version": "1.3.0", "channel": "debian-apt", "package": "aftertalk-cli" }
/// ```
public struct AfterTalkBuildInfo: Codable, Sendable, Equatable {
    /// Packaged release version (`1.3.0`, `1.3.0-beta.1`).
    public var version: String?
    /// Install channel raw value (see ``InstallChannel``).
    public var channel: String?
    /// Name of the installed package (`aftertalk`, `aftertalk-cli`, `aftertalk-bin`), for channels that have packages.
    public var package: String?

    public init(version: String? = nil, channel: String? = nil, package: String? = nil) {
        self.version = version
        self.channel = channel
        self.package = package
    }

    /// Shared data directory for an executable at `<prefix>/bin/<name>`:
    /// `<prefix>/share/aftertalk`.
    ///
    /// Holds for every Linux layout `scripts/package-linux.sh` produces, including a `.tar.gz`
    /// run from wherever it was unpacked.
    public static func sharedDataDirectory(forExecutable executablePath: String) -> URL {
        URL(fileURLWithPath: executablePath)
            .deletingLastPathComponent()        // <prefix>/bin
            .deletingLastPathComponent()        // <prefix>
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("aftertalk", isDirectory: true)
    }

    /// Location of `build-info.json` relative to an executable at `<prefix>/bin/<name>`:
    /// `<prefix>/share/aftertalk/build-info.json`.
    public static func bakedFilePath(forExecutable executablePath: String) -> String {
        sharedDataDirectory(forExecutable: executablePath)
            .appendingPathComponent("build-info.json")
            .path
    }

    /// Decodes `build-info.json` bytes, returning `nil` for malformed JSON.
    public static func parse(_ data: Data) -> AfterTalkBuildInfo? {
        try? JSONDecoder().decode(AfterTalkBuildInfo.self, from: data)
    }
}

// MARK: - Build Flags

/// Compile-time build flags visible to shared library code.
///
/// Note: under XcodeGen, `AfterTalkClient` is a static library shared by both the
/// `AfterTalk` (Sparkle) and `AfterTalkMAS` app targets, so app code passes its own
/// `#if AFTERTALK_MAC_APP_STORE` result explicitly via ``InstallChannelProbe/isMacAppStoreBuild``.
/// SwiftPM builds with `AFTERTALK_MAC_APP_STORE=1` define the flag on this target as well.
public enum AfterTalkBuildFlags {
    /// `true` when this module was compiled with `-D AFTERTALK_MAC_APP_STORE`.
    public static var isMacAppStoreBuild: Bool {
        #if AFTERTALK_MAC_APP_STORE
        return true
        #else
        return false
        #endif
    }

    /// `true` for `DEBUG` builds.
    public static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
}

// MARK: - Probe

/// Injectable snapshot of everything channel detection looks at.
public struct InstallChannelProbe: Sendable {
    /// Process environment (`AFTERTALK_INSTALL_CHANNEL`, `APPIMAGE`, ...).
    public var environment: [String: String]
    /// Operating system the binary runs on.
    public var hostOS: HostOperatingSystem
    /// Absolute, symlink-resolved path of the running executable.
    public var executablePath: String
    /// `Bundle.main.bundlePath` (an `.app` directory for packaged macOS builds).
    public var bundlePath: String?
    /// Whether the *calling app target* was compiled with `AFTERTALK_MAC_APP_STORE`.
    public var isMacAppStoreBuild: Bool
    /// Filesystem existence check.
    public var fileExists: @Sendable (String) -> Bool
    /// Directory listing (entry names only; empty when missing).
    public var directoryContents: @Sendable (String) -> [String]
    /// Reads a small metadata file (`build-info.json`, `Info.plist`), returning `nil` when missing.
    public var readFile: @Sendable (String) -> Data?

    public init(
        environment: [String: String],
        hostOS: HostOperatingSystem,
        executablePath: String,
        bundlePath: String? = nil,
        isMacAppStoreBuild: Bool = false,
        fileExists: @escaping @Sendable (String) -> Bool = { _ in false },
        directoryContents: @escaping @Sendable (String) -> [String] = { _ in [] },
        readFile: @escaping @Sendable (String) -> Data? = { _ in nil }
    ) {
        self.environment = environment
        self.hostOS = hostOS
        self.executablePath = executablePath
        self.bundlePath = bundlePath
        self.isMacAppStoreBuild = isMacAppStoreBuild
        self.fileExists = fileExists
        self.directoryContents = directoryContents
        self.readFile = readFile
    }

    /// Live probe for the current process using `FileManager` and `ProcessInfo`.
    public static func current(
        isMacAppStoreBuild: Bool = AfterTalkBuildFlags.isMacAppStoreBuild,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> InstallChannelProbe {
        let rawExecutable = Bundle.main.executablePath ?? CommandLine.arguments.first ?? ""
        let resolvedExecutable = URL(fileURLWithPath: rawExecutable).resolvingSymlinksInPath().path
        return InstallChannelProbe(
            environment: environment,
            hostOS: .current,
            executablePath: resolvedExecutable,
            bundlePath: Bundle.main.bundlePath,
            isMacAppStoreBuild: isMacAppStoreBuild,
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            directoryContents: { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] },
            readFile: { path in
                // Tiny metadata files only (build-info.json / Info.plist); never large payloads.
                guard let data = FileManager.default.contents(atPath: path), data.count <= 256 * 1024 else {
                    return nil
                }
                return data
            }
        )
    }

    /// The AppImage that this program was started from, if it was.
    public var appImagePath: String? {
        Self.appImagePath(executable: executablePath, environment: environment)
    }

    /// The `.AppImage` file that `executable` lies in. The AppImage runtime passes its path in `APPIMAGE`. Programs that
    /// an AppImage starts inherit that variable, so it only counts for one in the same mount (`APPDIR`).
    public static func appImagePath(executable: String, environment: [String: String]) -> String? {
        guard let image = environment["APPIMAGE"], image.hasPrefix("/"),
              let mount = environment["APPDIR"], !mount.isEmpty else { return nil }
        // The executable's path can have its links resolved, such as a linked /tmp.
        let mounts = [mount, URL(fileURLWithPath: mount).resolvingSymlinksInPath().path]
        return mounts.contains { executable.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") } ? image : nil
    }

    /// The enclosing `.app` bundle for packaged macOS builds, whether the running executable is
    /// the GUI (`Bundle.main`) or the bundled CLI at `AfterTalk.app/Contents/MacOS/aft`.
    public var enclosingAppBundlePath: String? {
        if let bundlePath, bundlePath.hasSuffix(".app") {
            return bundlePath
        }
        let marker = ".app/Contents/MacOS/"
        if let range = executablePath.range(of: marker) {
            return String(executablePath[..<range.lowerBound]) + ".app"
        }
        return nil
    }

    /// Parsed `share/aftertalk/build-info.json` next to the executable, if present.
    public var bakedBuildInfo: AfterTalkBuildInfo? {
        guard !executablePath.isEmpty else { return nil }
        let path = AfterTalkBuildInfo.bakedFilePath(forExecutable: executablePath)
        guard let data = readFile(path) else { return nil }
        return AfterTalkBuildInfo.parse(data)
    }
}

// MARK: - Detection

/// Result of ``InstallChannelDetector/detect(_:)``.
public struct InstallChannelDetection: Sendable, Equatable, Codable {
    /// Detected channel.
    public var channel: InstallChannel
    /// Short human-readable explanation of *why* this channel was chosen (shown by `aft update`).
    public var reason: String
    /// Installed package name when known (`aftertalk`, `aftertalk-cli`, `aftertalk-bin`).
    public var packageName: String?

    public init(channel: InstallChannel, reason: String, packageName: String? = nil) {
        self.channel = channel
        self.reason = reason
        self.packageName = packageName
    }
}

/// Determines the ``InstallChannel`` for the running binary.
///
/// Precedence (first match wins):
/// 1. `AFTERTALK_INSTALL_CHANNEL` environment override (packagers / testing).
/// 2. Compile-time `AFTERTALK_MAC_APP_STORE` flag → ``InstallChannel/macAppStore``.
/// 3. macOS: App Store receipt at `AfterTalk.app/Contents/_MASReceipt/receipt` → Mac App Store;
///    any other `.app` bundle → ``InstallChannel/macOSDMG``; bare executables → source build.
/// 4. Linux: `$APPIMAGE` → AppImage; baked `share/aftertalk/build-info.json` channel; binaries in
///    `/usr/bin` owned by `dpkg` (`/var/lib/dpkg/info/aftertalk*.list`) → APT, or by `pacman`
///    (`/var/lib/pacman/local/aftertalk*`) → AUR.
/// 5. Fallback → ``InstallChannel/sourceBuild``.
public enum InstallChannelDetector {
    /// Environment variable that forces a specific channel (raw value or alias).
    public static let overrideEnvironmentKey = "AFTERTALK_INSTALL_CHANNEL"

    /// The Debian package that `deploy/raspberry-pi/build-deb.sh` builds, with `aft` and its service.
    static let daemonPackage = "aftertalk-daemon"

    public static func detect(_ probe: InstallChannelProbe) -> InstallChannelDetection {
        // 1. Explicit override wins so packagers can bake/force channels without code changes.
        if let raw = probe.environment[overrideEnvironmentKey], !raw.isEmpty,
           let forced = InstallChannel(identifier: raw) {
            return InstallChannelDetection(channel: forced, reason: "\(overrideEnvironmentKey)=\(raw)")
        }

        // 2. MAS builds compile out Sparkle and update UI entirely; never report another channel.
        if probe.isMacAppStoreBuild {
            return InstallChannelDetection(channel: .macAppStore, reason: "compiled with AFTERTALK_MAC_APP_STORE")
        }

        switch probe.hostOS {
        case .macOS:
            return detectMacOS(probe)
        case .linux:
            return detectLinux(probe)
        case .other:
            return InstallChannelDetection(channel: .sourceBuild, reason: "unsupported platform for packaged updates")
        }
    }

    private static func detectMacOS(_ probe: InstallChannelProbe) -> InstallChannelDetection {
        guard let appPath = probe.enclosingAppBundlePath else {
            return InstallChannelDetection(channel: .sourceBuild, reason: "running outside an .app bundle (SwiftPM build)")
        }
        // StoreKit receipt validation location: `Bundle.appStoreReceiptURL` resolves to
        // `Contents/_MASReceipt/receipt` for App Store–distributed apps.
        let receiptPath = appPath + "/Contents/_MASReceipt/receipt"
        if probe.fileExists(receiptPath) {
            return InstallChannelDetection(channel: .macAppStore, reason: "Mac App Store receipt present")
        }
        return InstallChannelDetection(channel: .macOSDMG, reason: "running from \(URL(fileURLWithPath: appPath).lastPathComponent)")
    }

    private static func detectLinux(_ probe: InstallChannelProbe) -> InstallChannelDetection {
        if let appImage = probe.appImagePath {
            return InstallChannelDetection(channel: .linuxAppImage, reason: "APPIMAGE=\(appImage)")
        }

        // Packager-baked channel marker (share/aftertalk/build-info.json).
        if let info = probe.bakedBuildInfo, let baked = info.channel, let channel = InstallChannel(identifier: baked) {
            return InstallChannelDetection(
                channel: channel, reason: "baked build-info.json channel \(baked)", packageName: info.package
            )
        }

        let exe = probe.executablePath
        let systemPrefixes = ["/usr/bin/", "/usr/local/bin/", "/bin/", "/usr/sbin/"]
        let isSystemInstall = systemPrefixes.contains { exe.hasPrefix($0) }
        if isSystemInstall {
            // dpkg records every installed package's file list in /var/lib/dpkg/info/<pkg>[:<arch>].list.
            let dpkgEntries = probe.directoryContents("/var/lib/dpkg/info")
            for name in [daemonPackage, "aftertalk-cli", "aftertalk"] {
                let matched = dpkgEntries.contains { entry in
                    entry == "\(name).list" || (entry.hasPrefix("\(name):") && entry.hasSuffix(".list"))
                } || probe.fileExists("/var/lib/dpkg/info/\(name).list")
                if matched {
                    return InstallChannelDetection(channel: .debianAPT, reason: "dpkg package \(name)", packageName: name)
                }
            }

            // pacman keeps one directory per installed package: /var/lib/pacman/local/<name>-<ver>-<rel>.
            let pacmanEntries = probe.directoryContents("/var/lib/pacman/local")
            for name in ["aftertalk-bin", "aftertalk-git", "aftertalk"] {
                let matched = pacmanEntries.contains { entry in
                    guard entry.hasPrefix(name + "-") else { return false }
                    // Require "<name>-<digit>" so "aftertalk" never matches "aftertalk-bin-1.0".
                    let rest = entry.dropFirst(name.count + 1)
                    return rest.first.map { ("0"..."9").contains($0) } ?? false
                }
                if matched {
                    return InstallChannelDetection(channel: .archAUR, reason: "pacman package \(name)", packageName: name)
                }
            }
        }

        return InstallChannelDetection(channel: .sourceBuild, reason: "no package manager owns \(exe.isEmpty ? "this binary" : exe)")
    }
}

// MARK: - Current Version

/// The running build's version, as best AfterTalk can determine it.
public struct ResolvedAppVersion: Sendable, Equatable, Codable {
    /// Parsed version, or `nil` for unversioned development builds.
    public var version: SemanticVersion?
    /// Display string (`1.2.0`, or `Development build`).
    public var displayString: String
    /// Where the version came from (`Info.plist`, `build-info.json`, `environment override`).
    public var source: String

    public init(version: SemanticVersion?, displayString: String, source: String) {
        self.version = version
        self.displayString = displayString
        self.source = source
    }

    /// The version, or nil for a development build.
    public var versionString: String? { version == nil ? nil : displayString }

    /// Placeholder used when no version metadata is available (local `swift build`).
    public static let unknown = ResolvedAppVersion(version: nil, displayString: "Development build", source: "none")
}

/// Resolves the running build's version from bundle metadata, baked build info, or an override.
public enum AfterTalkVersionResolver {
    /// Environment variable forcing the reported current version (testing / packagers).
    public static let overrideEnvironmentKey = "AFTERTALK_VERSION_OVERRIDE"

    /// Resolution order: `AFTERTALK_VERSION_OVERRIDE` → `infoDictionaryVersion` (GUI `Bundle.main`)
    /// → enclosing `.app`'s `Contents/Info.plist` (bundled CLI) → baked `build-info.json`.
    public static func resolve(
        probe: InstallChannelProbe,
        infoDictionaryVersion: String? = nil
    ) -> ResolvedAppVersion {
        if let override = probe.environment[overrideEnvironmentKey], let parsed = SemanticVersion(override) {
            return ResolvedAppVersion(version: parsed, displayString: parsed.description, source: "environment override")
        }
        if let info = infoDictionaryVersion, let parsed = SemanticVersion(info) {
            return ResolvedAppVersion(version: parsed, displayString: info, source: "Info.plist")
        }
        if let appPath = probe.enclosingAppBundlePath,
           let plistData = probe.readFile(appPath + "/Contents/Info.plist"),
           let version = version(fromInfoPlist: plistData),
           let parsed = SemanticVersion(version) {
            return ResolvedAppVersion(version: parsed, displayString: version, source: "Info.plist")
        }
        if let baked = probe.bakedBuildInfo?.version, let parsed = SemanticVersion(baked) {
            return ResolvedAppVersion(version: parsed, displayString: baked, source: "build-info.json")
        }
        return .unknown
    }

    /// The version in an app's `Info.plist`. `CFBundleShortVersionString` may hold only numbers, so
    /// `scripts/package-macos.sh` writes the full version of a beta into a key of its own.
    public static func version(inInfoDictionary info: [String: Any]?) -> String? {
        (info?["AfterTalkFullVersion"] ?? info?["CFBundleShortVersionString"]) as? String
    }

    /// The version in an XML or binary property list.
    static func version(fromInfoPlist data: Data) -> String? {
        #if os(WASI)
        return nil
        #else
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plist as? [String: Any] else {
            return nil
        }
        return version(inInfoDictionary: dict)
        #endif
    }
}
