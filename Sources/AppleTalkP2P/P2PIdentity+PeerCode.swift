// P2PIdentity+PeerCode.swift
// AppleTalkP2P
//
// Peer codes, invite links and the names, networks and nodes derived from a peer ID. Native and
// browser builds share it, and `scripts/wasm/demo/p2p-crypto.mjs` gives the same results.

public import Foundation

extension NodeIdentity {
    // MARK: - Peer Codes & Invites

    /// First byte of a peer code's payload, before the 32 bytes of the peer ID.
    private static let peerCodeFormat: UInt8 = 1

    /// Bech32 peer code (`aft1...`) of a 32-byte peer ID. The keys that belong to it come from the
    /// peer's key card (`docs/P2P_PROTOCOL.md` §3.2.1).
    public static func peerCode(for id: Data) -> String {
        Bech32.encode(hrp: "aft", data: Data([peerCodeFormat]) + id)
    }

    /// Shareable URI (`aftertalk://peer/aft1...`).
    public var peerURI: String { "aftertalk://peer/\(peerCode)" }

    /// Build a single-use invite URI carrying our peer code and one-time auto-approve token.
    public func inviteURI(token: String, displayName: String? = nil) -> String {
        var comps = URLComponents()
        comps.scheme = "aftertalk"
        comps.host = "peer"
        comps.path = "/\(peerCode)"
        var items = [URLQueryItem(name: "invite", value: token)]
        if let displayName, !displayName.isEmpty {
            items.append(URLQueryItem(name: "name", value: displayName))
        }
        comps.queryItems = items
        return comps.string ?? "aftertalk://peer/\(peerCode)?invite=\(token)"
    }

    /// Parse a Bech32 peer code (`aft1...`), hex peer ID, or `aftertalk://peer/...` invite URI.
    public static func parsePeerReference(_ raw: String) throws -> ParsedPeerReference {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw P2PIdentityError.unreadablePeerReference }

        var codePart = trimmed
        var inviteToken: String?
        var nameHint: String?

        if trimmed.lowercased().hasPrefix("aftertalk://") {
            guard let comps = URLComponents(string: trimmed) else {
                throw P2PIdentityError.unreadablePeerReference
            }
            let pathToken = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if comps.host?.lowercased() == "peer" && !pathToken.isEmpty {
                codePart = pathToken
            } else if let host = comps.host, !host.isEmpty {
                codePart = host
            } else {
                throw P2PIdentityError.unreadablePeerReference
            }
            inviteToken = comps.queryItems?.first(where: { $0.name == "invite" })?.value
            nameHint = comps.queryItems?.first(where: { $0.name == "name" })?.value
        }

        let id: Data
        let isPeerCode: Bool
        if let decoded = Bech32.decode(codePart), decoded.hrp == "aft", decoded.data.count == 33,
           decoded.data.first == peerCodeFormat {
            id = decoded.data.dropFirst()
            isPeerCode = true
        } else if let hexData = Data(p2pHexString: codePart), hexData.count == 32 {
            id = hexData
            isPeerCode = false
        } else {
            throw P2PIdentityError.unreadablePeerReference
        }
        return ParsedPeerReference(
            peerID: id.p2pHexString, isPeerCode: isPeerCode, inviteToken: inviteToken, displayNameHint: nameHint
        )
    }

    /// Short uppercase fingerprint `XXXX-XXXX` for visual verification.
    public static func fingerprint(for id: Data) -> String {
        let hash = p2pSHA256(id)
        let hi = String(format: "%02X%02X", hash[0], hash[1])
        let lo = String(format: "%02X%02X", hash[2], hash[3])
        return "\(hi)-\(lo)"
    }

    public static func fingerprint(forPeerID peerID: String) -> String {
        if let data = Data(p2pHexString: peerID), data.count == 32 {
            return fingerprint(for: data)
        }
        return String(peerID.prefix(8)).uppercased()
    }

    /// Deterministic virtual AppleTalk network (10000...64999) for a 32-byte peer ID.
    public static func defaultVirtualNetwork(for id: Data) -> UInt16 {
        let hash = p2pSHA256(Data("aftertalk.net.v1:".utf8) + id)
        let raw = (UInt16(hash[0]) << 8) | UInt16(hash[1])
        return 10000 + (raw % 55000)
    }

    /// Deterministic virtual AppleTalk node ID (1...253) for a 32-byte peer ID.
    public static func defaultVirtualNode(for id: Data) -> UInt8 {
        let hash = p2pSHA256(Data("aftertalk.node.v1:".utf8) + id)
        return 1 + (hash[0] % 253)
    }

    // MARK: - Browser Display Name

    /// Deterministic default display name for this node identity in browser `/demo/`
    /// sessions (e.g., `"AfterTalk-A7F2"`).
    public var defaultBrowserDisplayName: String {
        Self.defaultBrowserDisplayName(fingerprint: fingerprint)
    }

    /// Derives a concise, deterministic, 14-byte ASCII display name (`"AfterTalk-<4HEX>"`)
    /// from an identity's short hex fingerprint (e.g., `"A7F2-91C4"` -> `"AfterTalk-A7F2"`).
    ///
    /// Byte-for-byte identical to `defaultBrowserDisplayName(fingerprint)` in
    /// `scripts/wasm/demo/p2p-crypto.mjs`:
    /// 1. Strips all non-hex ASCII characters and uppercases the fingerprint (`"a7f2-91c4"` -> `"A7F2"`).
    /// 2. Takes the first 4 uppercase hex digits (right-padding with `'0'` if fewer than 4 hex digits).
    /// 3. Formats as `"AfterTalk-<4HEX>"` (14 ASCII bytes, well within the 31-byte AppleTalk
    ///    NBP/AFP name limit in *Inside AppleTalk, 2nd Ed.*, Ch. 7 p. 7-4 and *AFP 2.1* §3).
    public static func defaultBrowserDisplayName(fingerprint: String) -> String {
        // Strip non-hex ASCII bytes and uppercase without Foundation/regex overhead.
        var hexBytes: [UInt8] = []
        hexBytes.reserveCapacity(4)
        for b in fingerprint.utf8 {
            if hexBytes.count == 4 { break }
            if b >= 0x30 && b <= 0x39 {
                hexBytes.append(b)
            } else if b >= 0x41 && b <= 0x46 {
                hexBytes.append(b)
            } else if b >= 0x61 && b <= 0x66 {
                hexBytes.append(b - 32)
            }
        }
        while hexBytes.count < 4 {
            hexBytes.append(0x30) // '0'
        }

        let suffix = String(decoding: hexBytes, as: UTF8.self)
        return "AfterTalk-\(suffix)"
    }
}
