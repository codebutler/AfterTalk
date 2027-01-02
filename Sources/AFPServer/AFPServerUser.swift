// AFPServerUser.swift
// AFPServer
//
// Users of the file server, how they log in, and where they are kept.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import Utilities

/// The user authentication methods this server implements.
///
/// Verified against AppleShare Client 3.8.8/3.9.4 (`AppleShareClientAPI :: AFPGetBestAccessMethod @ 10000ebc`,
/// preference order `DHCAST128 > 2-Way Randnum > Randnum > Cleartxt > Guest`), AppleShare IP 6.2.0
/// (`Login__10AFPRequest @ 1007f708` passthrough for pluggable UAMs), and *Apple Filing Protocol Reference*
/// (AFP 3.1+ `"DHX2"` UAM).
public enum AFPServerUAM: String, CaseIterable, Sendable {
    case guest = "No User Authent"
    case cleartext = "Cleartxt Passwrd"
    case randnum = "Randnum Exchange"
    case twoWayRandnum = "2-Way Randnum exchange"
    case dhcast128 = "DHCAST128"
    case dhx2 = "DHX2"

    /// UAM names compare case-insensitively per *Inside AppleTalk* p. 13-28 and ASIP 6.2.0
    /// (`Login__10AFPRequest @ 1007f708` using `FastRelString`).
    public init?(name: String) {
        guard let match = Self.allCases.first(where: { MacRomanFastRelString.equal($0.rawValue, name) }) else { return nil }
        self = match
    }

    /// Every UAM, in the order a server lists them.
    public static let allNames = allCases.map(\.rawValue)
}

/// A registered user. The password is the bytes the client's UAM sends
/// (at most 8 bytes for Cleartext / Randnum / 2-Way Randnum; up to 64 bytes
/// for DHCAST128; AFP compares user names via MacRoman `FastRelString` and
/// passwords byte-for-byte). Never logged.
public struct AFPServerUser: Sendable, Hashable, CustomStringConvertible {
    public let username: String
    public let passwordBytes: [UInt8]
    /// Whether this user is permitted to call `FPChangePassword` (`0x24`).
    /// When `false`, `FPChangePassword` returns `kFPAccessDenied (-5000)` per ASIP 6.2.0 `10103fe4`.
    public var canChangePassword: Bool
    /// When `true`, login authenticates into restricted password-change state and returns
    /// `kFPPwdExpiredErr (-5042)` (AFP 2.1 p. 9; AppleShare 3.8.8 `PACK -4096 @ 0x0c62`).
    public var passwordExpired: Bool
    /// When `true`, login authenticates into restricted password-change state and returns
    /// `kFPPwdNeedsChangeErr (-5045)` (AFP 2.1 p. 9; AppleShare 3.8.8 `PACK -4096 @ 0x0c62`).
    public var passwordNeedsChange: Bool

    /// A password given as text is its MacRoman bytes.
    public init(
        username: String,
        password: String,
        canChangePassword: Bool = true,
        passwordExpired: Bool = false,
        passwordNeedsChange: Bool = false
    ) {
        self.username = username
        self.passwordBytes = Array(MacRomanCodec.encode(password) ?? Data(password.utf8))
        self.canChangePassword = canChangePassword
        self.passwordExpired = passwordExpired
        self.passwordNeedsChange = passwordNeedsChange
    }

    public init(
        username: String,
        passwordBytes: [UInt8],
        canChangePassword: Bool = true,
        passwordExpired: Bool = false,
        passwordNeedsChange: Bool = false
    ) {
        self.username = username
        self.passwordBytes = passwordBytes
        self.canChangePassword = canChangePassword
        self.passwordExpired = passwordExpired
        self.passwordNeedsChange = passwordNeedsChange
    }

    public var password: String { MacRomanCodec.decode(Data(passwordBytes)) ?? "" }

    /// The user name only: a password never reaches a log line.
    public var description: String { "AFPServerUser(\(username))" }
}

/// Mutable user/password backing store for `AFPServer`, enabling `FPChangePassword` (`0x24`).
///
/// Implementing this protocol (or supplying `AFPServerConfig.passwordChangeHandler`) opts the
/// server into advertising `AFPServerFlags.supportsChangePassword` (`0x0002`) in `FPGetSrvrInfo`
/// while preserving read-only compatibility for servers configured with only `AFPServerConfig.users`.
public protocol AFPServerUserStore: Sendable {
    /// Look up a user by MacRoman username bytes using ASIP 6.2.0 `FastRelString` equality.
    func findUser(macRomanName: [UInt8]) async -> AFPServerUser?
    /// Return all registered users (for `FPMapID` / `FPMapName` and user ID assignment).
    func allUsers() async -> [AFPServerUser]
    /// Persist a verified password change for `username`, clearing any expired/needs-change flags.
    func updatePassword(username: String, newPasswordBytes: [UInt8]) async throws
}

/// The users of a running server. A new password also goes to `save`, if there is one.
public actor InMemoryAFPUserStore: AFPServerUserStore {
    /// Keeps a new password (Mac Roman bytes, never empty) for the next start.
    public typealias Save = @Sendable (_ username: String, _ password: [UInt8]) async throws -> Void

    private var users: [AFPServerUser]
    private let save: Save?
    private var lastChange: Task<Void, any Error>?

    public init(users: [AFPServerUser], save: Save? = nil) {
        self.users = users
        self.save = save
    }

    public func findUser(macRomanName: [UInt8]) -> AFPServerUser? {
        let wanted = MacRomanCodec.decode(macRomanName) ?? String(decoding: macRomanName, as: UTF8.self)
        return users.first { MacRomanFastRelString.equal($0.username, wanted) }
    }

    public func allUsers() -> [AFPServerUser] {
        users
    }

    /// Changes follow one another, so that the last one saved is also the one that counts here.
    public func updatePassword(username: String, newPasswordBytes: [UInt8]) async throws {
        let change = Task { [lastChange] in
            _ = await lastChange?.result
            try await saveAndSet(username: username, newPasswordBytes: newPasswordBytes)
        }
        lastChange = change
        try await change.value
    }

    private func saveAndSet(username: String, newPasswordBytes: [UInt8]) async throws {
        if let save {
            // The UAMs pad a password with zeros. Accounts without a password are refused at the next start.
            let end = newPasswordBytes.lastIndex { $0 != 0 }.map { $0 + 1 } ?? 0
            guard end > 0 else { throw AFPVolumeError(.pwdTooShortErr, "empty password") }
            try await save(username, Array(newPasswordBytes[..<end]))
        }
        guard let index = users.firstIndex(where: { MacRomanFastRelString.equal($0.username, username) }) else {
            throw AFPVolumeError(.paramErr, "unknown user")
        }
        let existing = users[index]
        users[index] = AFPServerUser(
            username: existing.username,
            passwordBytes: newPasswordBytes,
            canChangePassword: existing.canChangePassword,
            passwordExpired: false,
            passwordNeedsChange: false
        )
    }
}
