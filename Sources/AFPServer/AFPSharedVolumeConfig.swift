// AFPSharedVolumeConfig.swift
// AFPServer
//
// Settings of a shared folder: what it is, and who may open it.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Effective access level for a shared folder for a given session/peer/user.
public enum AFPShareAccessLevel: String, Codable, CaseIterable, Sendable {
    /// Omitted from FPGetSrvrParms and refused in FPOpenVol.
    case hidden = "hidden"
    /// Visible and browsable; writes, deletes, and renames are refused.
    case readOnly = "read_only"
    /// Full read/write access (unless the underlying volume itself is read-only).
    case readWrite = "read_write"

    func lesser(_ other: AFPShareAccessLevel) -> AFPShareAccessLevel {
        switch (self, other) {
        case (.hidden, _), (_, .hidden): .hidden
        case (.readOnly, _), (_, .readOnly): .readOnly
        case (.readWrite, .readWrite): .readWrite
        }
    }

    public var displayLabel: String {
        switch self {
        case .hidden: return "Hidden"
        case .readOnly: return "Read-only"
        case .readWrite: return "Read & Write"
        }
    }
}

/// Default P2P audience for a shared folder (overridable per Trusted Peer).
public enum AFPP2PAudience: String, Codable, CaseIterable, Sendable {
    case localLANOnly = "local_only"
    case trustedReadOnly = "trusted_ro"
    case trustedReadWrite = "trusted_rw"
    case publicReadOnly = "public_ro"

    public var displayLabel: String {
        switch self {
        case .localLANOnly: return "Local LAN only"
        case .trustedReadOnly: return "Trusted Peers (Read-only)"
        case .trustedReadWrite: return "Trusted Peers (Read & Write)"
        case .publicReadOnly: return "Public & Trusted (Read-only)"
        }
    }
}

/// Backing storage kind for a configured AFP shared volume.
///
/// - `folder`: Standard host filesystem directory (``LocalFilesystemVolume``), supporting
///   optional read-only mode, Time Machine `_adisk._tcp.` advertisement, and quota caps.
/// - `diskImage`: Read-only classic Mac HFS disk image (``DiskImageVolume``) parsed from
///   `.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.smi`, or NDIF containers. Always read-only
///   (`kReadOnly` / `kFPVolLocked` `-5031`) and never a Time Machine target.
/// - `remoteAFP`: Live AFP-over-TCP (DSI) proxy volume (``RemoteAFPProxyVolume``) bridging
///   an upstream TCP-only AFP server (Mac OS X 10.6+, Netatalk, NAS) with zero host OS mounting.
public enum AFPSharedVolumeKind: String, Codable, CaseIterable, Sendable {
    case folder = "folder"
    case diskImage = "disk_image"
    case remoteAFP = "remote_afp"

    public var displayLabel: String {
        switch self {
        case .folder: return "Folder"
        case .diskImage: return "Disk Image"
        case .remoteAFP: return "Remote AFP (TCP)"
        }
    }
}

/// Persisted per-share volume configuration shared across frontends (`AfterTalkGUI`,
/// `AfterTalkCLI`, `AfterTalkMCP`), including read-only classic disk image shares,
/// bridged AFP-over-TCP proxy shares, native Time Machine AFP target status (`_adisk._tcp.`),
/// and optional volume quota cap in megabytes.
public struct AFPSharedVolumeConfig: Identifiable, Codable, Equatable, Sendable {
    /// Megabytes per gigabyte (`1024 MiB = 1 GiB`, matching binary AFP/Time Machine byte math).
    public static let megabytesPerGigabyte: UInt64 = 1024

    public let id: UUID
    public var name: String
    public var path: String
    public var kind: AFPSharedVolumeKind
    public var p2pAudience: AFPP2PAudience
    public var isReadOnly: Bool
    /// When `true` (and volume is a writable folder), advertise this share via Bonjour `_adisk._tcp.`.
    public var isTimeMachineTarget: Bool
    /// Optional volume size cap in megabytes (`nil` = unlimited; ignored for read-only disk images and remote AFP proxies).
    public var quotaMegabytes: UInt64?
    /// Per-volume legacy 2 GB / 4 GB free-space cap for System 7 / Mac OS 8–9 (`Netatalk #3038`).
    public var legacyVolumeSizeCap: AFPLegacyVolumeSizeCap
    /// Optional Fix-a-Fork automatic HFS Type/Creator restoration for host files lacking FinderInfo.
    public var autoRestoreTypeCreator: Bool
    /// Upstream AFP-over-TCP proxy settings when `kind == .remoteAFP` (secrets stripped before disk persistence).
    public var remoteAFPConfig: RemoteAFPProxyConfig?
    /// Guests may read but not change files (the default), while signed-in users keep the
    /// volume's own access.
    public var guestReadOnly: Bool

    /// Convenience predicate returning `true` when this share is backed by a classic Mac disk image.
    public var isDiskImage: Bool {
        kind == .diskImage
    }

    /// Convenience predicate returning `true` when this share bridges an upstream AFP-over-TCP volume.
    public var isRemoteAFP: Bool {
        kind == .remoteAFP
    }

    public init(
        id: UUID = UUID(),
        name: String,
        path: String,
        kind: AFPSharedVolumeKind = .folder,
        p2pAudience: AFPP2PAudience = .localLANOnly,
        isReadOnly: Bool = false,
        isTimeMachineTarget: Bool = false,
        quotaMegabytes: UInt64? = nil,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none,
        autoRestoreTypeCreator: Bool = false,
        remoteAFPConfig: RemoteAFPProxyConfig? = nil,
        guestReadOnly: Bool = true
    ) {
        self.guestReadOnly = guestReadOnly
        self.id = id
        self.name = name
        self.path = path
        self.kind = kind
        self.p2pAudience = p2pAudience
        self.isReadOnly = (kind == .diskImage) ? true : isReadOnly
        self.isTimeMachineTarget = (kind != .folder) ? false : isTimeMachineTarget
        self.quotaMegabytes = (kind != .folder) ? nil : ((quotaMegabytes ?? 0) > 0 ? quotaMegabytes : nil)
        self.legacyVolumeSizeCap = legacyVolumeSizeCap
        self.autoRestoreTypeCreator = (kind != .folder) ? false : autoRestoreTypeCreator
        self.remoteAFPConfig = (kind == .remoteAFP) ? remoteAFPConfig : nil
    }

    /// Who may open the volume, and whether guests may change files on it.
    ///
    /// - Parameter serverReadOnly: Whether the server allows no changes on any volume.
    public func access(allowGuest: Bool, serverReadOnly: Bool = false) -> AFPVolumeAccess {
        AFPVolumeAccess(
            guestAllowed: allowGuest,
            guestReadOnly: serverReadOnly || isReadOnly || isDiskImage || guestReadOnly,
            p2pAudience: p2pAudience
        )
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        let decodedKind = try c.decodeIfPresent(AFPSharedVolumeKind.self, forKey: .kind) ?? .folder
        kind = decodedKind
        p2pAudience = try c.decodeIfPresent(AFPP2PAudience.self, forKey: .p2pAudience) ?? .localLANOnly
        let decodedRO = try c.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? false
        isReadOnly = (decodedKind == .diskImage) ? true : decodedRO
        let decodedTM = try c.decodeIfPresent(Bool.self, forKey: .isTimeMachineTarget) ?? false
        isTimeMachineTarget = (decodedKind != .folder) ? false : decodedTM
        let decodedQuota = try c.decodeIfPresent(UInt64.self, forKey: .quotaMegabytes)
        quotaMegabytes = (decodedKind != .folder) ? nil : ((decodedQuota ?? 0) > 0 ? decodedQuota : nil)
        legacyVolumeSizeCap = try c.decodeIfPresent(AFPLegacyVolumeSizeCap.self, forKey: .legacyVolumeSizeCap) ?? .none
        let decodedFixAFork = try c.decodeIfPresent(Bool.self, forKey: .autoRestoreTypeCreator) ?? false
        autoRestoreTypeCreator = (decodedKind != .folder) ? false : decodedFixAFork
        remoteAFPConfig = (decodedKind == .remoteAFP)
            ? try c.decodeIfPresent(RemoteAFPProxyConfig.self, forKey: .remoteAFPConfig)?.withoutSecrets()
            : nil
        guestReadOnly = try c.decodeIfPresent(Bool.self, forKey: .guestReadOnly) ?? true
    }

    /// Editable gigabytes string for Settings → AppleShare `Max Size (GB)` input fields.
    /// Empty string represents unlimited (`quotaMegabytes == nil`).
    public var quotaGigabytesText: String {
        guard let mb = quotaMegabytes, mb > 0 else { return "" }
        let gb = max(1, (mb + Self.megabytesPerGigabyte / 2) / Self.megabytesPerGigabyte)
        return "\(gb)"
    }

    /// Concise human-readable quota label (e.g., `"500 GB"`, `"1.5 GB"`, or `"512 MB"`),
    /// or `nil` when unlimited. Pure integer arithmetic (100% WASI-safe).
    public var quotaDisplayLabel: String? {
        guard let mb = quotaMegabytes, mb > 0 else { return nil }
        if mb >= Self.megabytesPerGigabyte && mb % Self.megabytesPerGigabyte == 0 {
            return "\(mb / Self.megabytesPerGigabyte) GB"
        }
        if mb >= Self.megabytesPerGigabyte {
            let tenths = (mb &* 10 &+ Self.megabytesPerGigabyte / 2) / Self.megabytesPerGigabyte
            let whole = tenths / 10
            let frac = tenths % 10
            return frac == 0 ? "\(whole) GB" : "\(whole).\(frac) GB"
        }
        return "\(mb) MB"
    }

    /// Parse a user-entered gigabytes string (empty or `0` → `nil` = unlimited) into megabytes.
    public static func quotaMegabytes(fromGigabytesText text: String) -> UInt64? {
        let digits = text.filter(\.isNumber)
        guard !digits.isEmpty, let gb = UInt64(digits), gb > 0 else { return nil }
        let (mb, overflow) = gb.multipliedReportingOverflow(by: megabytesPerGigabyte)
        return overflow ? UInt64.max : mb
    }
}

/// Who may open a volume, and how.
public struct AFPVolumeAccess: Sendable, Equatable {
    /// Guests may open the volume (on local LAN).
    public var guestAllowed: Bool
    /// Guests may open it, but not change it (on local LAN). The default: a guest is anyone who
    /// can reach the server.
    public var guestReadOnly: Bool
    /// The volume password (FPOpenVol; at most 8 bytes, compared exactly).
    public var password: [UInt8]?
    /// Whether this volume contains Apple II ProDOS / GS/OS configuration info (`HasConfigInfo`,
    /// bit 0 `0x01` of the volume flags byte in `FPGetSrvrParms` under AFP 2.0+;
    /// *Inside AppleTalk, Second Edition* Ch. 13 pp. 13-98–13-99).
    public var hasConfigInfo: Bool
    /// Default P2P audience when no per-peer override is configured.
    public var p2pAudience: AFPP2PAudience
    /// Per-peer overrides keyed by peer ID (hex).
    public var peerOverrides: [String: AFPShareAccessLevel]
    /// Per-user overrides keyed by lowercase AFP username.
    public var userOverrides: [String: AFPShareAccessLevel]

    public init(
        guestAllowed: Bool = true,
        guestReadOnly: Bool = true,
        password: [UInt8]? = nil,
        hasConfigInfo: Bool = false,
        p2pAudience: AFPP2PAudience = .localLANOnly,
        peerOverrides: [String: AFPShareAccessLevel] = [:],
        userOverrides: [String: AFPShareAccessLevel] = [:]
    ) {
        self.guestAllowed = guestAllowed
        self.guestReadOnly = guestReadOnly
        self.password = password.map { Array($0.prefix(8)) }
        self.hasConfigInfo = hasConfigInfo
        self.p2pAudience = p2pAudience
        self.peerOverrides = peerOverrides
        self.userOverrides = userOverrides
    }

    /// Resolve effective access for a session on this volume.
    public func effectiveAccess(
        origin: AFPSessionOrigin,
        username: String?,
        isGuest: Bool,
        volumeReadOnly: Bool
    ) -> AFPShareAccessLevel {
        let base: AFPShareAccessLevel
        switch origin {
        case .localLAN:
            if !isGuest, let name = username,
               let override = userOverrides.first(where: { MacRomanFastRelString.equal($0.key, name) })?.value {
                base = override
            } else if isGuest {
                if !guestAllowed {
                    return .hidden
                }
                base = guestReadOnly ? .readOnly : .readWrite
            } else {
                base = .readWrite
            }

        case .p2pTrusted(let peerID, _):
            if let override = peerOverrides[peerID] {
                base = override
            } else {
                switch p2pAudience {
                case .localLANOnly: base = .hidden
                case .trustedReadOnly, .publicReadOnly: base = .readOnly
                case .trustedReadWrite: base = .readWrite
                }
            }

        case .p2pPublicGuest(let peerID, _):
            if let override = peerOverrides[peerID] {
                base = override == .readWrite ? .readOnly : override
            } else {
                base = (p2pAudience == .publicReadOnly) ? .readOnly : .hidden
            }
        }

        if base == .readWrite && volumeReadOnly {
            return .readOnly
        }
        return base
    }
}
