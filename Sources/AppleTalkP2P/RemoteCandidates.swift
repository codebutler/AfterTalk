// RemoteCandidates.swift
// AppleTalkP2P
//
// The network addresses in a peer's offer or answer, before the WebRTC library sees them.

#if !os(WASI)

import Foundation

/// Takes out of a peer's session description (RFC 8866) the ICE candidates that this node should not try.
///
/// RFC 8839 §5.1: `candidate:<foundation> <component> <transport> <priority> <address> <port> typ <type>`.
/// The address may be a host name, and RFC 8839 says to ignore those that are not understood. libdatachannel
/// looks up every name in a thread of its own, without a limit. AfterTalk itself and browsers send
/// addresses, and browsers also the `<UUID>.local` names that hide a local address
/// (draft-ietf-mmusic-mdns-ice-candidates, §3.1.1), one for each network interface.
enum RemoteCandidates {
    /// The most candidates that are kept. libjuice takes about as many.
    static let maxCandidates = 30
    /// The most `.local` names that are looked up.
    static let maxLocalNames = 4

    /// - Parameter allowsLocalNames: false when nothing may be looked up on the local network, as with Relay Only.
    static func checked(_ sdp: String, allowsLocalNames: Bool) -> String {
        var candidateCount = 0
        var localNames: Set<Substring> = []

        func isKept(_ line: Substring.UnicodeScalarView) -> Bool {
            let line = Substring(line)
            guard line.hasPrefix("a=candidate:") else { return true }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 8, UInt16(fields[5]) != nil, candidateCount < maxCandidates else { return false }
            let address = fields[4]
            if !isIPAddress(address) {
                guard allowsLocalNames, isHiddenLocalName(address),
                      localNames.contains(address) || localNames.count < maxLocalNames else { return false }
                localNames.insert(address)
            }
            candidateCount += 1
            return true
        }
        // By scalar: a Character would join the CR and LF that end a line.
        return sdp.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
            .filter(isKept)
            .map { String($0) }
            .joined(separator: "\n")
    }

    private static func isHiddenLocalName(_ name: Substring) -> Bool {
        name.hasSuffix(".local") && UUID(uuidString: String(name.dropLast(6))) != nil
    }

    private static func isIPAddress(_ text: Substring) -> Bool {
        var address4 = in_addr(), address6 = in6_addr()
        return text.withCString { inet_pton(AF_INET, $0, &address4) == 1 || inet_pton(AF_INET6, $0, &address6) == 1 }
    }
}

#endif
