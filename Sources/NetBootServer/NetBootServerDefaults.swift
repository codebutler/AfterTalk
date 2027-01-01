// NetBootServerDefaults.swift
// NetBootServer
//
// The settings every frontend starts with. In a file of its own, because the browser demo shows
// them too but does not build the server.

import AppleTalkCore

/// Default addresses, ports and names of the NetBoot server, shared by every frontend.
public enum NetBootServerDefaults {
    public static let bindHost = "0.0.0.0"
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
}
