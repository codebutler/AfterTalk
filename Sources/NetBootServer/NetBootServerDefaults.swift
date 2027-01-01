// NetBootServerDefaults.swift
// NetBootServer
//
// The settings every frontend starts with. In a file of its own, because the browser demo shows
// them too but does not build the server.

import Foundation

/// Default addresses, ports and names of the NetBoot server, shared by every frontend.
public enum NetBootServerDefaults {
    public static let bindHost = "0.0.0.0"
    public static let tftpPort: UInt16 = TFTPConstants.defaultPort
    public static let bsdpPort: UInt16 = BOOTPConstants.serverPort
    public static let startAFPServer = true
    public static let afpPort: UInt16 = 548
    public static let serverName = "AfterTalk NetBoot"
    public static let sharedVolumeName = "NetBootImages"
    public static let shadowVolumeName = "NetBootClients"
    public static let afpUsername = BOOTPConstants.defaultNetBootAFPUsername
    public static let afpPassword = BOOTPConstants.defaultNetBootAFPPassword
    public static let defaultShadowSizeBytes: UInt64 = 64 * 1024 * 1024
    public static let netBoot1SubnetMask = NetBootIPv4(255, 255, 255, 0)
    public static let netBoot1LeaseSeconds: UInt32 = BOOTPConstants.defaultNetBoot1LeaseSeconds

    /// Whether a `(username, password)` pair matches the built-in PowerPC BSDP default
    /// (`netboot` / `netboot`).
    ///
    /// Apple II NetBoot refuses to register or accept this built-in PowerPC fallback account;
    /// callers must either use Guest (`"No User Authent"`) or supply custom non-default credentials.
    public static func isBuiltInDefaultAFPCredentials(username: String, password: String) -> Bool {
        username.trimmingCharacters(in: .whitespacesAndNewlines) == afpUsername
            && password == afpPassword
    }
}
