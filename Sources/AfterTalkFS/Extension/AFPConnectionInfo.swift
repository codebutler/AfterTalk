// AFPConnectionInfo.swift
// AfterTalkFS
//
// What the Finder extension needs to know to connect to a server.

import Foundation
@preconcurrency import FSKit
import Logging
import AFPProtocol
import Shared
import Utilities

/// Connection credentials for auto-reconnection
struct AFPConnectionInfo: Sendable {
    enum Transport: Sendable {
        case tcp(host: String, port: UInt16)
        case appleTalk(interface: String, serverNet: UInt16, serverNode: UInt8, serverSocket: UInt8)
    }

    let transport: Transport
    let username: String
    let password: String
    let volumeName: String
    let volumePassword: String?
    let isGuest: Bool
    let isReadOnly: Bool

    init(
        host: String,
        port: UInt16,
        username: String,
        password: String,
        volumeName: String,
        volumePassword: String? = nil,
        isGuest: Bool,
        isReadOnly: Bool = false
    ) {
        self.transport = .tcp(host: host, port: port)
        self.username = username
        self.password = password
        self.volumeName = volumeName
        self.volumePassword = volumePassword
        self.isGuest = isGuest
        self.isReadOnly = isReadOnly
    }

    init(
        interface: String,
        serverNet: UInt16,
        serverNode: UInt8,
        serverSocket: UInt8,
        username: String,
        password: String,
        volumeName: String,
        volumePassword: String? = nil,
        isGuest: Bool,
        isReadOnly: Bool = false
    ) {
        self.transport = .appleTalk(interface: interface, serverNet: serverNet, serverNode: serverNode, serverSocket: serverSocket)
        self.username = username
        self.password = password
        self.volumeName = volumeName
        self.volumePassword = volumePassword
        self.isGuest = isGuest
        self.isReadOnly = isReadOnly
    }
}
