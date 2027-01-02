// NetworkTransport+Interface.swift
// AFPSession
//
// The name of a network as services, settings and logs write it.

import AppleTalkCore
public import Shared

extension NetworkTransport {
    /// The interface name that services, settings and logs use for this transport, such as `"en0"`
    /// or `"ltoudp://239.192.76.84:1954"`. `nil` for TCP.
    public var appleTalkInterface: String? {
        switch self {
        case .tcp: nil
        case .etherTalk(let interface): interface
        case .ltoUDP(let group, let port): LToUDPConstants.interfaceString(group: group, port: port)
        case .aurp(let host, let port, let localPort):
            AURPConstants.interfaceString(peerHost: host, peerPort: port, localPort: localPort)
        case .tashTalk(let device): TashTalkConstants.interfaceString(device: device)
        }
    }
}
