// AFPVersionNegotiator.swift
// AfterTalk
//
// Pure version negotiation logic for AFP protocol
// These functions are network-independent and fully testable

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// AFP version negotiation utilities
public enum AFPVersionNegotiator {

    /// Select the best AFP version supported by both client and server.
    /// AfterTalk's file/directory/fork commands use the AFP 2.x wire protocol, so when the
    /// server advertises AFP 2.2–2.0 we prefer the highest AFP 2.x version (matching Netatalk
    /// and Classic Mac OS). If a modern server only advertises AFP 3.x (e.g. macOS
    /// AppleFileServer or AFP 3-only Netatalk), we fall back to the highest AFP 3.4–3.0 version.
    /// - Parameter serverVersions: List of version strings advertised by server
    /// - Returns: Best matching version, or nil if no compatible version found
    public static func selectVersion(serverVersions: [String]) -> AFPVersion? {
        // Classic Mac servers use "AFPVersion X.X" format; TCP/IP servers use "AFPX.X" / "AFPX03"
        let clientVersions: [(AFPVersion, [String])] = [
            (.afp22, ["AFP2.2", "AFPVersion 2.2"]),
            (.afp21, ["AFP2.1", "AFPVersion 2.1"]),
            (.afp20, ["AFP2.0", "AFPVersion 2.0"]),
            (.afp34, ["AFP3.4"]),
            (.afp33, ["AFP3.3"]),
            (.afp32, ["AFP3.2"]),
            (.afp31, ["AFP3.1"]),
            (.afp30, ["AFPX03", "AFP3.0"]),
            (.afp11, ["AFPVersion 1.1"]),
        ]

        for (version, possibleStrings) in clientVersions {
            for possibleString in possibleStrings {
                if serverVersions.contains(possibleString) {
                    return version
                }
            }
        }

        return nil
    }

    /// Get the exact version string to use in FPLogin / FPLoginExt
    /// - Parameters:
    ///   - version: The AFP version to use
    ///   - serverVersions: List of version strings advertised by server
    /// - Returns: The exact string from server's list, or default format
    public static func versionString(for version: AFPVersion, from serverVersions: [String]) -> String {
        // Return the exact string from server's list to ensure compatibility
        let possibleStrings: [String]
        switch version {
        case .afp11:
            possibleStrings = ["AFPVersion 1.1"]
        case .afp20:
            possibleStrings = ["AFP2.0", "AFPVersion 2.0"]
        case .afp21:
            possibleStrings = ["AFP2.1", "AFPVersion 2.1"]
        case .afp22:
            possibleStrings = ["AFP2.2", "AFPVersion 2.2"]
        case .afp30:
            possibleStrings = ["AFPX03", "AFP3.0"]
        case .afp31:
            possibleStrings = ["AFP3.1"]
        case .afp32:
            possibleStrings = ["AFP3.2"]
        case .afp33:
            possibleStrings = ["AFP3.3"]
        case .afp34:
            possibleStrings = ["AFP3.4"]
        }

        // Return matching string from server's list
        for possible in possibleStrings {
            if serverVersions.contains(possible) {
                return possible
            }
        }

        // Fallback to default rawValue
        return version.rawValue
    }

    /// Find a matching UAM (User Authentication Method) from server's list
    /// - Parameters:
    ///   - uamName: UAM name to find (case-insensitive)
    ///   - serverUAMs: List of UAMs advertised by server
    /// - Returns: Exact UAM string from server's list, or nil if not found
    public static func findUAM(_ uamName: String, in serverUAMs: [String]) -> String? {
        // Stdlib-only trim: CharacterSet is not in FoundationEssentials (WASI).
        func normalize(_ s: String) -> String {
            let blank: (Character) -> Bool = { $0 == " " || $0 == "\t" }
            return String(s.lowercased().drop(while: blank).reversed().drop(while: blank).reversed())
        }
        let normalizedName = normalize(uamName)
        return serverUAMs.first { normalize($0) == normalizedName }
    }

    /// Check if server supports a specific UAM
    public static func supportsUAM(_ uamName: String, serverUAMs: [String]) -> Bool {
        return findUAM(uamName, in: serverUAMs) != nil
    }

    /// Preferred UAM order for different transport types
    public enum TransportType {
        case appleTalk  // EtherTalk, LocalTalk
        case tcp        // DSI over TCP/IP
    }

    /// Get preferred authentication methods for a transport type.
    /// Always prefers Diffie-Hellman UAMs (DHX2 -> DHCAST128) and challenge-response UAMs
    /// (2-Way Randnum -> Randnum) over cleartext across all transports.
    /// - Parameter transport: The transport being used
    /// - Returns: Ordered list of preferred UAM names
    public static func preferredUAMs(for transport: TransportType) -> [String] {
        switch transport {
        case .appleTalk, .tcp:
            return [
                "DHX2",
                "DHCAST128",
                "2-Way Randnum exchange",
                "Randnum Exchange",
                "Cleartxt Passwrd"
            ]
        }
    }

    /// Select best UAM from server's list based on transport
    /// - Parameters:
    ///   - serverUAMs: UAMs advertised by server
    ///   - transport: Transport type being used
    /// - Returns: Best matching UAM string, or nil if no compatible UAM
    public static func selectUAM(from serverUAMs: [String], for transport: TransportType) -> String? {
        let preferred = preferredUAMs(for: transport)
        for uam in preferred {
            if let match = findUAM(uam, in: serverUAMs) {
                return match
            }
        }
        return nil
    }
}
