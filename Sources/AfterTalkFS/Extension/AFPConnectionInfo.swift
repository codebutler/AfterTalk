// AFPConnectionInfo.swift
// AfterTalkFS
//
// What the Finder extension needs to know to connect to a server.

import Foundation

/// A server, a volume on it and how to log in. The volume keeps it to connect again after a lost connection.
struct AFPConnectionInfo: Sendable {
    /// How to reach the server.
    enum Transport: Sendable {
        case tcp(host: String, port: UInt16)
        case appleTalk(interface: String, serverNet: UInt16, serverNode: UInt8, serverSocket: UInt8)
    }

    let transport: Transport
    let username: String
    var password: String
    /// Empty to take the server's first volume.
    var volumeName: String
    var volumePassword: String?
    let isGuest: Bool
    let isReadOnly: Bool
}
