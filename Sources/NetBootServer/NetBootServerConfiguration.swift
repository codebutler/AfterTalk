// NetBootServerConfiguration.swift
// NetBootServer
//
// The settings of the NetBoot server and what it reports about itself.

#if !os(WASI)
import AFPServer
import AFPSession
import AppleTalkCore
public import Foundation
public import Utilities

// MARK: - Unified NetBoot Server Coordinator (TFTP + BSDP + AFPServer)

/// A mistake in the NetBoot settings.
public enum NetBootConfigError: Error, LocalizedError, Equatable, Sendable {
    case missingImagesDirectory
    case invalidIPv4(field: String, value: String)
    case invalidNetBoot1Range(String)
    case invalidNetBoot1Reservation(String)
    /// Apple II NetBoot AFP has `afpAllowGuest == false` with no explicit non-default credentials.
    case apple2AFPCredentialsRequired
    /// Apple II NetBoot AFP username contains characters that cannot be encoded in MacRoman for AFP 1.1/2.0.
    case invalidApple2AFPUsername(String)
    /// The user name or password for Mac OS 9 contains characters that Mac Roman does not have.
    case afpLoginNotMacRoman
    /// An entry of the list of computers that may start up is not a MAC address.
    case invalidClientMAC(String)

    public var errorDescription: String? {
        switch self {
        case .missingImagesDirectory:
            return "NetBoot images directory path cannot be empty."
        case .invalidIPv4(let field, let value):
            return "Invalid IPv4 address '\(value)' for NetBoot \(field)."
        case .invalidNetBoot1Range(let raw):
            return "Invalid NetBoot 1.0 IP range '\(raw)'. Expected '<startIP>-<endIP>'."
        case .invalidNetBoot1Reservation(let raw):
            return "Invalid NetBoot 1.0 reservation '\(raw)'. Expected 'AA:BB:CC:DD:EE:FF=IP'."
        case .apple2AFPCredentialsRequired:
            return "Apple II NetBoot AFP requires a custom non-default username and password when guest access is disabled (or enable Allow Guest)."
        case .invalidApple2AFPUsername(let name):
            return "Apple II NetBoot AFP username '\(name)' contains characters not representable in MacRoman (required by AFP 1.1/2.0)."
        case .afpLoginNotMacRoman:
            return "The NetBoot user name and password can only contain characters that Classic Mac OS has (Mac Roman)."
        case .invalidClientMAC(let raw):
            return "Invalid NetBoot client MAC address '\(raw)'. Expected 'AA:BB:CC:DD:EE:FF'."
        }
    }
}

/// Summary of a per-client NetBoot writable shadow image file in `NetBootClients`.
public struct NetBootClientShadowInfo: Sendable, Equatable, Codable {
    public let clientDirectory: String
    public let fileName: String
    public let relativePath: String
    public let sizeBytes: UInt64
    public let modifiedAt: Date?

    public init(
        clientDirectory: String,
        fileName: String,
        relativePath: String,
        sizeBytes: UInt64,
        modifiedAt: Date?
    ) {
        self.clientDirectory = clientDirectory
        self.fileName = fileName
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
    }

    /// Scan `clientsDirectory` for per-client writable shadow `.img`/`.dmg` files.
    public static func scan(clientsDirectory: URL) -> [NetBootClientShadowInfo] {
        let fm = FileManager.default
        guard let clientDirs = try? fm.contentsOfDirectory(
            at: clientsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var results: [NetBootClientShadowInfo] = []
        for entry in clientDirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                guard let files = try? fm.contentsOfDirectory(
                    at: entry,
                    includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    results.append(NetBootClientShadowInfo(
                        clientDirectory: entry.lastPathComponent,
                        fileName: file.lastPathComponent,
                        relativePath: "\(entry.lastPathComponent)/\(file.lastPathComponent)",
                        sizeBytes: UInt64(vals?.fileSize ?? 0),
                        modifiedAt: vals?.contentModificationDate
                    ))
                }
            } else {
                let vals = try? entry.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                results.append(NetBootClientShadowInfo(
                    clientDirectory: "",
                    fileName: entry.lastPathComponent,
                    relativePath: entry.lastPathComponent,
                    sizeBytes: UInt64(vals?.fileSize ?? 0),
                    modifiedAt: vals?.contentModificationDate
                ))
            }
        }
        return results
    }
}

/// Unified configuration for running a complete Classic Mac & Apple II NetBoot server:
/// - New World PowerPC Macs: TFTP bootloader + BSDP ProxyDHCP / optional NetBoot 1.0 BOOTP + AFP-over-TCP
/// - Apple IIgs & Apple IIe: `a2boot` AppleTalk NBP/ATP boot-block responder + paired AFP 1.1/2.0 ProDOS server.
public struct NetBootServerConfiguration: Sendable, Equatable {
    /// Whether to run New World PowerPC NetBoot (TFTP + BSDP ProxyDHCP + optional NetBoot 1.0 BOOTP + AFP-over-TCP).
    /// Defaults to `true`; set to `false` for standalone Apple IIgs/IIe `a2boot` mode without binding UDP 67/69.
    public var enablePowerPCNetBoot: Bool
    /// Directory containing `.nbi` bundles / `Mac OS ROM` + shared system `.img` files.
    public var imagesDirectory: URL
    /// Directory for per-client writable shadow `.img` files (default `<imagesDirectory>/NetBootClients`).
    public var clientsDirectory: URL?
    /// Local IPv4 address advertised to booting Macs in BSDP `siaddr`, Option 54, and `afp://` URLs.
    public var serverIP: NetBootIPv4
    /// UDP bind host for TFTP & BSDP (default `"0.0.0.0"`).
    public var bindHost: String
    /// TFTP UDP port (default `69`).
    public var tftpPort: UInt16
    /// BSDP/BOOTP UDP port (default `67`).
    public var bsdpPort: UInt16
    /// Whether to start an integrated TCP/DSI `AFPServerCore` exporting `NetBootImages` and one
    /// volume per client (`<shadowVolumeName>-<mac>`), each opened only with that client's own login.
    public var startAFPServer: Bool
    /// TCP/DSI port for the integrated `AFPServerCore` (default `548`).
    /// Note: Classic Mac OS 9 `.LANDisk` (`LANDisk_922.pef` `.afp_login @ 0x10002840`) hardcodes
    /// TCP port `548` (`0x0224`) and ignores non-548 ports on real Classic Mac hardware.
    public var afpPort: UInt16
    /// Server name advertised via AFP and BOOTP `sname`.
    public var serverName: String
    /// Shared read-only AFP volume name (default `"NetBootImages"`).
    public var sharedVolumeName: String
    /// Writable shadow AFP volume name (default `"NetBootClients"`). With the integrated AFP
    /// server, each client gets its own volume named `<first 14 characters>-<mac>` (27 bytes at most).
    public var shadowVolumeName: String
    /// AFP username for `"Cleartxt Passwrd"` login (emitted in DHCP tag `232`, default `"netboot"`)
    /// when the shadow images are on another AFP server (`startAFPServer == false`). The integrated
    /// AFP server never registers it: every client gets its own random login instead.
    ///
    /// Verified against `Mac OS ROM 9.6.1` (`0x1064DB`) and `.LANDisk` (`.afp_login @ 0x10002840`):
    /// Classic Mac OS 9 NetBoot unconditionally uses `"Cleartxt Passwrd"` with NO guest fallback.
    /// Empty values fall back to ``BOOTPConstants/defaultNetBootAFPUsername``.
    public var afpUsername: String
    /// AFP password (`<= 8` Mac Roman characters) paired with `afpUsername` (emitted in DHCP tag `233`, default `"netboot"`).
    public var afpPassword: String
    /// Optional Classic NetBoot 1.0 BOOTP configuration (disabled by default for LAN safety).
    public var netBoot1: NetBoot1Config
    /// The computers that may start up, by MAC address; empty lets any computer start up.
    /// BSDP cannot prove a MAC address, so a device that copies an allowed Mac's address still
    /// gets that one Mac's shadow image and login, but never another client's.
    public var allowedClientMACs: Set<NetBootMACAddress>
    /// Default sparse shadow image size in bytes (default 64 MiB).
    public var defaultShadowSizeBytes: UInt64
    /// Optional Apple IIgs / Apple IIe `a2boot` AppleTalk diskless boot configuration.
    public var apple2: A2BootConfiguration
    /// Whether top-level `afpPassword` was explicitly supplied (vs omitted and filled with PowerPC's
    /// built-in fallback default). Keeps omitted PowerPC passwords distinct from explicitly empty
    /// PowerPC passwords (`""`) while preventing omitted passwords from authenticating Apple II.
    private var hasExplicitTopLevelAFPPassword: Bool

    /// Resolved AFP username guaranteed non-empty for Classic Mac OS 9 `"Cleartxt Passwrd"` login.
    public var effectiveAFPUsername: String {
        afpUsername.isEmpty ? BOOTPConstants.defaultNetBootAFPUsername : afpUsername
    }

    /// Resolved AFP password (clamped to 8 ASCII bytes for `Mac OS ROM` `auStack_60` & AFP 2.2 Cleartext).
    ///
    /// Used exclusively by PowerPC BSDP NetBoot, where `Mac OS ROM` / `.LANDisk` hardcodes
    /// `"Cleartxt Passwrd"` with no guest fallback. Preserves an explicitly configured empty
    /// password (`""`) when a custom `afpUsername` is set.
    public var effectiveAFPPassword: String {
        let raw = afpUsername.isEmpty ? BOOTPConstants.defaultNetBootAFPPassword : afpPassword
        return String(raw.prefix(8))
    }

    /// Non-MacRoman Apple II AFP username if one was supplied, so startup and CLI validation
    /// can report a specific MacRoman encoding error instead of registering an unusable account.
    public var invalidApple2AFPUsername: String? {
        let a2User = (apple2.afpUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let a2Pass = apple2.afpPassword ?? ""
        if !a2User.isEmpty || !a2Pass.isEmpty {
            if !a2User.isEmpty && !Defaults.isValidApple2AFPUsername(a2User) {
                return a2User
            }
            return nil
        }
        guard hasExplicitTopLevelAFPPassword else { return nil }
        let topUser = afpUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if !topUser.isEmpty && !Defaults.isValidApple2AFPUsername(topUser) {
            return topUser
        }
        return nil
    }

    /// Resolved explicit, non-default AFP credentials for the paired Apple II startup volume,
    /// or `nil` when no complete custom credentials were supplied.
    ///
    /// Resolution rules:
    /// 1. If either `apple2.afpUsername` or `apple2.afpPassword` is non-empty, validate that
    ///    pair exclusively — partial Apple II credentials never fall through to top-level fields.
    /// 2. Otherwise, accept top-level `afpUsername` / `afpPassword` only when `afpPassword` was
    ///    explicitly supplied, both username and password are non-empty, username is valid MacRoman,
    ///    and the pair differs from the built-in PowerPC BSDP fallback (`netboot` / `netboot`) after
    ///    AFP case-folding and 8-byte truncation.
    /// 3. Passwords are clamped to 8 ASCII/MacRoman characters per AFP 1.1/2.0 `"Randnum Exchange"`
    ///    and `"Cleartxt Passwrd"` wire limits (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-112–13-113).
    public var resolvedApple2AFPCredentials: (username: String, password: String)? {
        let a2User = (apple2.afpUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let a2Pass = apple2.afpPassword ?? ""
        if !a2User.isEmpty || !a2Pass.isEmpty {
            guard Defaults.isValidApple2AFPUsername(a2User),
                  Defaults.hasNonEmptyAFPPassword(a2Pass),
                  !Defaults.isBuiltInDefaultAFPCredentials(username: a2User, password: a2Pass) else {
                return nil
            }
            return (a2User, String(a2Pass.prefix(8)))
        }

        guard hasExplicitTopLevelAFPPassword else { return nil }
        let topUser = afpUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let topPass = afpPassword
        guard Defaults.isValidApple2AFPUsername(topUser),
              Defaults.hasNonEmptyAFPPassword(topPass),
              !Defaults.isBuiltInDefaultAFPCredentials(username: topUser, password: topPass) else {
            return nil
        }
        return (topUser, String(topPass.prefix(8)))
    }

    /// Validate Apple II AFP credential requirements for startup (shared by CLI and coordinator).
    public func validateApple2AFPCredentials() throws {
        guard apple2.isEnabled, apple2.enableAppleTalkAFP else { return }
        if let badUser = invalidApple2AFPUsername {
            throw NetBootConfigError.invalidApple2AFPUsername(badUser)
        }
        if !apple2.afpAllowGuest && !hasExplicitAFPCredentials {
            throw NetBootConfigError.apple2AFPCredentialsRequired
        }
    }

    /// Resolved PowerPC and Apple II AFP credential inputs derived from CLI flags, stdin, and environment.
    public struct ResolvedCLICredentials: Sendable, Equatable {
        public let ppcUsername: String?
        public let ppcPassword: String?
        public let apple2Username: String?
        public let apple2Password: String?

        public init(
            ppcUsername: String?,
            ppcPassword: String?,
            apple2Username: String?,
            apple2Password: String?
        ) {
            self.ppcUsername = ppcUsername
            self.ppcPassword = ppcPassword
            self.apple2Username = apple2Username
            self.apple2Password = apple2Password
        }
    }

    /// Resolve PowerPC and Apple II AFP credentials from CLI options, stdin, and environment variables
    /// without leaking Apple II passwords into PowerPC BSDP replies or collapsing explicit empty
    /// PowerPC passwords (`AFTERTALK_PASSWORD=""`) into the built-in default.
    public static func resolveCLICredentials(
        wantsPowerPC: Bool,
        enableApple2: Bool,
        afpUser: String?,
        afpPasswordStdin: Bool,
        a2AfpUser: String?,
        a2AfpPasswordStdin: Bool,
        stdinPassword: String?,
        environment: [String: String]
    ) -> ResolvedCLICredentials {
        let trimmedSharedUser = afpUser?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitSharedUser = (trimmedSharedUser?.isEmpty == false) ? trimmedSharedUser : nil
        let trimmedA2User = a2AfpUser?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitA2User = (trimmedA2User?.isEmpty == false) ? trimmedA2User : nil

        // Preserve distinction between unset env var (nil -> PowerPC default) and explicitly empty
        // AFTERTALK_PASSWORD="" ("" -> PowerPC empty password when custom --afp-user is set).
        let envTopPassword = environment["AFTERTALK_PASSWORD"]
        let nonEmptyEnvTopPassword = (envTopPassword?.isEmpty == false) ? envTopPassword : nil
        let envA2Password = environment["AFTERTALK_APPLE2_PASSWORD"]
        let nonEmptyEnvA2Password = (envA2Password?.isEmpty == false) ? envA2Password : nil

        // 1. PowerPC credentials — NEVER receive --a2-afp-password-stdin or AFTERTALK_APPLE2_PASSWORD.
        let ppcUser = explicitSharedUser
        let ppcPassword: String?
        if a2AfpPasswordStdin {
            ppcPassword = envTopPassword
        } else if afpPasswordStdin {
            ppcPassword = wantsPowerPC ? stdinPassword : nil
        } else {
            ppcPassword = envTopPassword
        }

        // 2. Apple II credentials
        guard enableApple2 else {
            return ResolvedCLICredentials(
                ppcUsername: ppcUser,
                ppcPassword: ppcPassword,
                apple2Username: nil,
                apple2Password: nil
            )
        }

        let resolvedA2User: String?
        let resolvedA2Password: String?

        if a2AfpPasswordStdin {
            resolvedA2User = explicitA2User ?? explicitSharedUser
            resolvedA2Password = stdinPassword
        } else if let a2User = explicitA2User {
            resolvedA2User = a2User
            if afpPasswordStdin {
                resolvedA2Password = wantsPowerPC ? nonEmptyEnvA2Password : stdinPassword
            } else {
                resolvedA2Password = nonEmptyEnvA2Password ?? (wantsPowerPC ? nil : nonEmptyEnvTopPassword)
            }
        } else if let a2EnvPass = nonEmptyEnvA2Password {
            // Pair AFTERTALK_APPLE2_PASSWORD with explicitly configured --afp-user while keeping
            // AFTERTALK_APPLE2_PASSWORD out of PowerPC's configuration.
            resolvedA2User = explicitSharedUser
            resolvedA2Password = a2EnvPass
        } else if !wantsPowerPC, afpPasswordStdin {
            resolvedA2User = explicitSharedUser
            resolvedA2Password = stdinPassword
        } else {
            resolvedA2User = nil
            resolvedA2Password = nil
        }

        return ResolvedCLICredentials(
            ppcUsername: ppcUser,
            ppcPassword: ppcPassword,
            apple2Username: resolvedA2User,
            apple2Password: resolvedA2Password
        )
    }

    /// Whether explicit, non-default AFP credentials were provided for Apple II NetBoot.
    ///
    /// Returns `false` when only the built-in PowerPC BSDP defaults (`netboot` / `netboot`)
    /// or incomplete/blank credentials are present.
    public var hasExplicitAFPCredentials: Bool {
        resolvedApple2AFPCredentials != nil
    }

    /// Canonical single-source-of-truth defaults shared across `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
    public typealias Defaults = NetBootServerDefaults

    /// Build a validated ``NetBootServerConfiguration`` from normalized frontend options
    /// (including optional Classic NetBoot 1.0 BOOTP and Apple IIgs / IIe `a2boot` options).
    public static func build(
        enablePowerPCNetBoot: Bool = true,
        imagesDirectoryPath: String,
        clientsDirectoryPath: String? = nil,
        serverIP: String? = nil,
        bindHost: String? = nil,
        tftpPort: UInt16 = Defaults.tftpPort,
        bsdpPort: UInt16 = Defaults.bsdpPort,
        startAFPServer: Bool = Defaults.startAFPServer,
        afpPort: UInt16 = Defaults.afpPort,
        serverName: String? = nil,
        sharedVolumeName: String? = nil,
        shadowVolumeName: String? = nil,
        afpUsername: String? = nil,
        afpPassword: String? = nil,
        allowedClientMACs: [String] = [],
        defaultShadowSizeBytes: UInt64 = Defaults.defaultShadowSizeBytes,
        enableNetBoot1: Bool = false,
        netBoot1IPRange: String? = nil,
        netBoot1Reservations: [String] = [],
        netBoot1SubnetMask: String? = nil,
        netBoot1Router: String? = nil,
        netBoot1DNS: String? = nil,
        netBoot1LeaseSeconds: UInt32 = Defaults.netBoot1LeaseSeconds,
        enableApple2: Bool = false,
        apple2BootDirectoryPath: String? = nil,
        apple2ServerName: String? = nil,
        apple2Zone: String? = nil,
        apple2Socket: UInt8? = nil,
        apple2ProDOS16BootBlocksPath: String? = nil,
        apple2IIeBootBlocksPath: String? = nil,
        apple2ProDOS16ImagePath: String? = nil,
        apple2EnableAFP: Bool = true,
        apple2AFPVolumeDirectoryPath: String? = nil,
        apple2AFPVolumeName: String? = nil,
        apple2AFPAllowGuest: Bool = true,
        apple2AFPUsername: String? = nil,
        apple2AFPPassword: String? = nil
    ) throws -> NetBootServerConfiguration {
        let expandedImages = Self.expandTilde(imagesDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines))
        let expandedA2Boot = apple2BootDirectoryPath.map {
            Self.expandTilde($0.trimmingCharacters(in: .whitespacesAndNewlines))
        } ?? ""
        if enablePowerPCNetBoot && expandedImages.isEmpty {
            throw NetBootConfigError.missingImagesDirectory
        }
        let fallbackDir = expandedImages.isEmpty ? expandedA2Boot : expandedImages
        guard !fallbackDir.isEmpty else {
            throw NetBootConfigError.missingImagesDirectory
        }
        let imagesURL = URL(fileURLWithPath: fallbackDir, isDirectory: true)

        let clientsURL: URL?
        if let rawClients = clientsDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawClients.isEmpty {
            clientsURL = URL(fileURLWithPath: Self.expandTilde(rawClients), isDirectory: true)
        } else {
            clientsURL = nil
        }

        let allowedMACs = try parseClientMACs(allowedClientMACs)
        let resolvedServerIP = try parseServerIP(serverIP)

        let nb1 = try Self.buildNetBoot1Config(
            isEnabled: enableNetBoot1,
            ipRangeSpec: netBoot1IPRange,
            reservationSpecs: netBoot1Reservations,
            subnetMask: netBoot1SubnetMask,
            router: netBoot1Router,
            dnsServer: netBoot1DNS,
            leaseTimeSeconds: netBoot1LeaseSeconds
        )

        let trimmedBind = (bindHost ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = (serverName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveServerName = trimmedName.isEmpty ? Defaults.serverName : trimmedName
        let trimmedShared = (sharedVolumeName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedShadow = (shadowVolumeName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = (afpUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if enablePowerPCNetBoot, !trimmedUser.isEmpty,
           MacRomanCodec.encode(trimmedUser) == nil || MacRomanCodec.encode(afpPassword ?? "") == nil {
            throw NetBootConfigError.afpLoginNotMacRoman
        }

        let a2BootURL: URL? = expandedA2Boot.isEmpty
            ? imagesURL
            : URL(fileURLWithPath: expandedA2Boot, isDirectory: true)
        let a2VolURL: URL? = {
            guard let raw = apple2AFPVolumeDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return URL(fileURLWithPath: Self.expandTilde(raw), isDirectory: true)
        }()
        let a2NameTrimmed = (apple2ServerName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let a2ZoneTrimmed = (apple2Zone ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let a2VolNameTrimmed = (apple2AFPVolumeName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        func optionalFileURL(_ raw: String?) -> URL? {
            guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return URL(fileURLWithPath: Self.expandTilde(s), isDirectory: false)
        }

        let a2UserTrimmed = (apple2AFPUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let a2PasswordRaw = apple2AFPPassword ?? ""

        let apple2Config = A2BootConfiguration(
            isEnabled: enableApple2,
            bootDirectory: a2BootURL,
            serverName: a2NameTrimmed.isEmpty ? effectiveServerName : a2NameTrimmed,
            zone: a2ZoneTrimmed.isEmpty ? "*" : a2ZoneTrimmed,
            socket: apple2Socket,
            proDOS16BootBlocksPath: optionalFileURL(apple2ProDOS16BootBlocksPath),
            appleIIeBootBlocksPath: optionalFileURL(apple2IIeBootBlocksPath),
            proDOS16ImagePath: optionalFileURL(apple2ProDOS16ImagePath),
            enableAppleTalkAFP: apple2EnableAFP,
            afpVolumeDirectory: a2VolURL,
            afpVolumeName: a2VolNameTrimmed.isEmpty ? A2BootConstants.defaultAFPVolumeName : a2VolNameTrimmed,
            afpAllowGuest: apple2AFPAllowGuest,
            afpUsername: a2UserTrimmed.isEmpty ? nil : a2UserTrimmed,
            afpPassword: a2PasswordRaw.isEmpty ? nil : a2PasswordRaw
        )

        return NetBootServerConfiguration(
            enablePowerPCNetBoot: enablePowerPCNetBoot,
            imagesDirectory: imagesURL,
            clientsDirectory: clientsURL,
            serverIP: resolvedServerIP,
            bindHost: trimmedBind.isEmpty ? Defaults.bindHost : trimmedBind,
            tftpPort: tftpPort,
            bsdpPort: bsdpPort,
            startAFPServer: startAFPServer,
            afpPort: afpPort,
            serverName: effectiveServerName,
            sharedVolumeName: trimmedShared.isEmpty ? Defaults.sharedVolumeName : trimmedShared,
            shadowVolumeName: trimmedShadow.isEmpty ? Defaults.shadowVolumeName : trimmedShadow,
            afpUsername: trimmedUser.isEmpty ? Defaults.afpUsername : trimmedUser,
            afpPassword: trimmedUser.isEmpty ? Defaults.afpPassword : (afpPassword ?? Defaults.afpPassword),
            netBoot1: nb1,
            allowedClientMACs: allowedMACs,
            defaultShadowSizeBytes: max(4 * 1024 * 1024, defaultShadowSizeBytes),
            apple2: apple2Config,
            hasExplicitTopLevelAFPPassword: !trimmedUser.isEmpty && afpPassword != nil
        )
    }

    /// The listed hardware addresses. Blank entries are left out, a wrong one is an error.
    private static func parseClientMACs(_ texts: [String]) throws -> Set<NetBootMACAddress> {
        var allowedMACs = Set<NetBootMACAddress>()
        for raw in texts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard let mac = NetBootMACAddress(string: trimmed) else {
                throw NetBootConfigError.invalidClientMAC(trimmed)
            }
            allowedMACs.insert(mac)
        }
        return allowedMACs
    }

    /// The given address, or the best one of this computer when it is blank.
    private static func parseServerIP(_ text: String?) throws -> NetBootIPv4 {
        guard let rawIP = text?.trimmingCharacters(in: .whitespacesAndNewlines), !rawIP.isEmpty else {
            return NetBootServerCoordinator.detectDefaultServerIP()
        }
        guard let parsed = NetBootIPv4(string: rawIP) else {
            throw NetBootConfigError.invalidIPv4(field: "server_ip", value: rawIP)
        }
        return parsed
    }

    /// Build a validated ``NetBoot1Config`` from string range/reservation inputs.
    public static func buildNetBoot1Config(
        isEnabled: Bool,
        ipRangeSpec: String? = nil,
        reservationSpecs: [String] = [],
        subnetMask: String? = nil,
        router: String? = nil,
        dnsServer: String? = nil,
        leaseTimeSeconds: UInt32 = Defaults.netBoot1LeaseSeconds
    ) throws -> NetBoot1Config {
        guard isEnabled else {
            return NetBoot1Config(isEnabled: false)
        }

        let parsedRange: NetBoot1IPRange?
        if let rawRange = ipRangeSpec?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRange.isEmpty {
            guard let range = NetBoot1IPRange(rangeString: rawRange) else {
                throw NetBootConfigError.invalidNetBoot1Range(rawRange)
            }
            parsedRange = range
        } else {
            parsedRange = nil
        }

        var reservations: [NetBootMACAddress: NetBootIPv4] = [:]
        for spec in reservationSpecs {
            let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1).map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard parts.count == 2,
                  let mac = NetBootMACAddress(string: parts[0]),
                  let ip = NetBootIPv4(string: parts[1]) else {
                throw NetBootConfigError.invalidNetBoot1Reservation(trimmed)
            }
            reservations[mac] = ip
        }

        let parsedMask: NetBootIPv4
        if let rawMask = subnetMask?.trimmingCharacters(in: .whitespacesAndNewlines), !rawMask.isEmpty {
            guard let m = NetBootIPv4(string: rawMask) else {
                throw NetBootConfigError.invalidIPv4(field: "netboot1_subnet_mask", value: rawMask)
            }
            parsedMask = m
        } else {
            parsedMask = Defaults.netBoot1SubnetMask
        }

        let parsedRouter: NetBootIPv4?
        if let rawRouter = router?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRouter.isEmpty {
            guard let r = NetBootIPv4(string: rawRouter) else {
                throw NetBootConfigError.invalidIPv4(field: "netboot1_router", value: rawRouter)
            }
            parsedRouter = r
        } else {
            parsedRouter = nil
        }

        let parsedDNS: NetBootIPv4?
        if let rawDNS = dnsServer?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDNS.isEmpty {
            guard let d = NetBootIPv4(string: rawDNS) else {
                throw NetBootConfigError.invalidIPv4(field: "netboot1_dns", value: rawDNS)
            }
            parsedDNS = d
        } else {
            parsedDNS = nil
        }

        return NetBoot1Config(
            isEnabled: true,
            ipRange: parsedRange,
            reservations: reservations,
            subnetMask: parsedMask,
            router: parsedRouter,
            dnsServer: parsedDNS,
            leaseTimeSeconds: max(60, leaseTimeSeconds)
        )
    }

    private static func expandTilde(_ path: String) -> String {
        guard path.hasPrefix("~") else { return path }
        #if os(WASI)
        return path
        #else
        return (path as NSString).expandingTildeInPath
        #endif
    }

    public init(
        enablePowerPCNetBoot: Bool = true,
        imagesDirectory: URL,
        clientsDirectory: URL? = nil,
        serverIP: NetBootIPv4,
        bindHost: String = Defaults.bindHost,
        tftpPort: UInt16 = Defaults.tftpPort,
        bsdpPort: UInt16 = Defaults.bsdpPort,
        startAFPServer: Bool = Defaults.startAFPServer,
        afpPort: UInt16 = Defaults.afpPort,
        serverName: String = Defaults.serverName,
        sharedVolumeName: String = Defaults.sharedVolumeName,
        shadowVolumeName: String = Defaults.shadowVolumeName,
        afpUsername: String = Defaults.afpUsername,
        afpPassword: String = Defaults.afpPassword,
        netBoot1: NetBoot1Config = NetBoot1Config(),
        allowedClientMACs: Set<NetBootMACAddress> = [],
        defaultShadowSizeBytes: UInt64 = Defaults.defaultShadowSizeBytes,
        apple2: A2BootConfiguration = A2BootConfiguration(),
        hasExplicitTopLevelAFPPassword: Bool = true
    ) {
        self.enablePowerPCNetBoot = enablePowerPCNetBoot
        self.imagesDirectory = imagesDirectory
        self.clientsDirectory = clientsDirectory
        self.serverIP = serverIP
        self.bindHost = bindHost
        self.tftpPort = tftpPort
        self.bsdpPort = bsdpPort
        self.startAFPServer = startAFPServer
        self.afpPort = afpPort
        self.serverName = serverName
        self.sharedVolumeName = sharedVolumeName
        self.shadowVolumeName = shadowVolumeName
        self.afpUsername = afpUsername
        self.afpPassword = afpPassword
        self.netBoot1 = netBoot1
        self.allowedClientMACs = allowedClientMACs
        self.defaultShadowSizeBytes = defaultShadowSizeBytes
        self.apple2 = apple2
        self.hasExplicitTopLevelAFPPassword = hasExplicitTopLevelAFPPassword
    }
}

/// Combined live status snapshot of all NetBoot subsystems (PowerPC TFTP/BSDP/AFP-TCP
/// and Apple IIgs/IIe `a2boot` ATP + paired AppleTalk AFP 1.1/2.0).
public struct NetBootServerSnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let serverIP: NetBootIPv4
    public let images: [NetBootImageSet]
    public let tftp: TFTPServerSnapshot?
    public let bsdp: BSDPServerSnapshot?
    public let afpRunning: Bool
    public let afpPort: UInt16?
    public let afpConnectedClients: Int
    public let apple2: A2BootServerSnapshot?

    public init(
        isRunning: Bool,
        serverIP: NetBootIPv4,
        images: [NetBootImageSet],
        tftp: TFTPServerSnapshot?,
        bsdp: BSDPServerSnapshot?,
        afpRunning: Bool,
        afpPort: UInt16?,
        afpConnectedClients: Int,
        apple2: A2BootServerSnapshot? = nil
    ) {
        self.isRunning = isRunning
        self.serverIP = serverIP
        self.images = images
        self.tftp = tftp
        self.bsdp = bsdp
        self.afpRunning = afpRunning
        self.afpPort = afpPort
        self.afpConnectedClients = afpConnectedClients
        self.apple2 = apple2
    }
}

#endif
