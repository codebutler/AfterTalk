// NetBootServerDefaults.swift
// NetBootServer
//
// The settings every frontend starts with. In a file of its own, because the browser demo shows
// them too but does not build the server.

import AppleTalkCore
import Foundation
public import Utilities

/// Default addresses, ports and names of the NetBoot server, shared by every frontend.
public enum NetBootServerDefaults {
    public static let bindHost = "0.0.0.0"
    /// Datagrams of one server that wait to be handled. More are dropped.
    static let maxPendingDatagrams = 256
    public static let tftpPort: UInt16 = TFTPConstants.defaultPort
    public static let bsdpPort: UInt16 = BOOTPConstants.serverPort
    public static let startAFPServer = true
    public static let afpPort: UInt16 = 548
    public static var serverName: String { serverName(computer: ComputerName.system) }
    /// The boot server's name on a computer named `computer`. A name of its own, because it also runs a file
    /// server for Apple IIs, and two `AFPServer`s with one name can't be told apart in NBP.
    public static func serverName(computer: String) -> String { ComputerName.adding("NetBoot", to: computer) }
    public static let sharedVolumeName = "NetBootImages"
    public static let shadowVolumeName = "NetBootClients"
    public static let afpUsername = BOOTPConstants.defaultNetBootAFPUsername
    public static let afpPassword = BOOTPConstants.defaultNetBootAFPPassword
    public static let defaultShadowSizeBytes: UInt64 = 64 * 1024 * 1024
    public static let netBoot1SubnetMask = NetBootIPv4(255, 255, 255, 0)
    public static let netBoot1LeaseSeconds: UInt32 = BOOTPConstants.defaultNetBoot1LeaseSeconds

    /// Encode and NUL-pad an AFP 1.1/2.0 password to the exact 8-byte block compared by
    /// `AFPServer` (`AFPServerUser.passwordBytes` + `AFPSessionHandler.paddedPassword` /
    /// `unpaddedPassword`, *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-112–13-113).
    private static func afpPasswordBlock8(_ password: String) -> [UInt8] {
        let truncatedChars = String(password.prefix(8))
        let encoded = Array((MacRomanCodec.encode(truncatedChars) ?? Data(truncatedChars.utf8)).prefix(8))
        let effectiveCount = encoded.firstIndex(of: 0) ?? encoded.count
        var block = Array(encoded[0..<effectiveCount])
        while block.count < 8 { block.append(0) }
        return block
    }

    /// Whether an AFP 1.1/2.0 password has at least one non-NUL byte after 8-byte truncation.
    public static func hasNonEmptyAFPPassword(_ password: String) -> Bool {
        afpPasswordBlock8(password).first != 0
    }

    /// Whether `username` can be encoded as a valid MacRoman AFP 1.1/2.0 login name
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 13 & Appendix D; `AFPSessionHandler.findUser`).
    ///
    /// Accepts ASCII and supported MacRoman accented characters (such as `é`), and rejects
    /// characters without a MacRoman mapping (such as CJK scripts or emoji), embedded NULs,
    /// or names exceeding the 255-byte Pascal string wire limit.
    public static func isValidApple2AFPUsername(_ username: String) -> Bool {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let bytes = MacRomanCodec.encode(trimmed) else {
            return false
        }
        return !bytes.isEmpty && bytes.count <= 255 && !bytes.contains(0)
    }

    /// Whether a `(username, password)` pair matches the built-in PowerPC BSDP default
    /// (`netboot` / `netboot`) after applying AFP's exact username case/diacritic folding
    /// (`MacRomanFastRelString.equal`) and 8-byte password truncation/NUL-padding.
    ///
    /// Apple II NetBoot refuses to register or accept this built-in PowerPC fallback account;
    /// callers must either use Guest (`"No User Authent"`) or supply custom non-default credentials.
    public static func isBuiltInDefaultAFPCredentials(username: String, password: String) -> Bool {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MacRomanFastRelString.equal(trimmedUser, afpUsername) else {
            return false
        }
        return afpPasswordBlock8(password) == afpPasswordBlock8(afpPassword)
    }

    /// Shared validation issue for Apple II NetBoot AFP credentials across GUI, CLI, Daemon, and Server.
    public enum Apple2AFPCredentialIssue: Sendable, Equatable {
        case builtInDefaultNotAllowed
        case usernameNotMacRoman
        case credentialsRequired
        case incompleteCredentials

        /// Human-readable validation message shown in GUI, CLI, and server errors.
        public var message: String {
            switch self {
            case .builtInDefaultNotAllowed:
                return "Built-in default credentials ('\(NetBootServerDefaults.afpUsername)') are not allowed for Apple II NetBoot."
            case .usernameNotMacRoman:
                return "Apple II AFP username must use MacRoman characters only (AFP 1.1/2.0 cannot encode non-MacRoman Unicode)."
            case .credentialsRequired:
                return "Enter a custom username and password (up to 8 characters), or enable Allow Guest."
            case .incompleteCredentials:
                return "Enter both username and password for registered login, or leave both blank for Guest only."
            }
        }
    }

    /// Validate a GUI/CLI Apple II AFP credential pair (`username`, `password`, `allowGuest`).
    /// Returns `nil` when valid (either Guest-only with both fields blank, or valid non-default
    /// MacRoman username + non-empty password).
    public static func validateApple2AFPCredentials(
        username: String,
        password: String,
        allowGuest: Bool
    ) -> Apple2AFPCredentialIssue? {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasUser = !trimmedUser.isEmpty
        let hasPass = hasNonEmptyAFPPassword(password)

        if hasUser && hasPass && isBuiltInDefaultAFPCredentials(username: trimmedUser, password: password) {
            return .builtInDefaultNotAllowed
        }
        if hasUser && !isValidApple2AFPUsername(trimmedUser) {
            return .usernameNotMacRoman
        }
        if !allowGuest {
            if !hasUser || !hasPass {
                return .credentialsRequired
            }
        } else if hasUser != hasPass {
            return .incompleteCredentials
        }
        return nil
    }
}
