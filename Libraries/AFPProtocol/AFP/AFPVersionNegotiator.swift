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

    /// Select the best AFP version supported by both client and server
    /// - Parameter serverVersions: List of version strings advertised by server
    /// - Returns: Best matching version, or nil if no compatible version found
    public static func selectVersion(serverVersions: [String]) -> AFPVersion? {
        // Prefer newer versions, but prioritize what both client and server support
        // Classic Mac servers use "AFPVersion X.X" format
        // Modern servers use "AFPX.X" format

        // Check each version we support, from newest to oldest
        let clientVersions: [(AFPVersion, [String])] = [
            (.afp34, ["AFP3.4"]),
            (.afp33, ["AFP3.3"]),
            (.afp32, ["AFP3.2"]),
            (.afp31, ["AFP3.1"]),
            (.afp30, ["AFP3.0"]),
            (.afp22, ["AFP2.2", "AFPVersion 2.2"]),
            (.afp21, ["AFP2.1", "AFPVersion 2.1"]),
            (.afp20, ["AFP2.0", "AFPVersion 2.0"])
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

    /// Get the exact version string to use in FPLogin
    /// - Parameters:
    ///   - version: The AFP version to use
    ///   - serverVersions: List of version strings advertised by server
    /// - Returns: The exact string from server's list, or default format
    public static func versionString(for version: AFPVersion, from serverVersions: [String]) -> String {
        // Return the exact string from server's list to ensure compatibility
        let possibleStrings: [String]
        switch version {
        case .afp20:
            possibleStrings = ["AFP2.0", "AFPVersion 2.0"]
        case .afp21:
            possibleStrings = ["AFP2.1", "AFPVersion 2.1"]
        case .afp22:
            possibleStrings = ["AFP2.2", "AFPVersion 2.2"]
        case .afp30:
            possibleStrings = ["AFP3.0"]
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

    /// Get preferred authentication methods for a transport type
    /// - Parameter transport: The transport being used
    /// - Returns: Ordered list of preferred UAM names
    public static func preferredUAMs(for transport: TransportType) -> [String] {
        switch transport {
        case .appleTalk:
            // Over AppleTalk, prefer encrypted auth since traffic is visible
            return [
                "2-Way Randnum exchange",
                "Randnum Exchange",
                "Cleartxt Passwrd"
            ]
        case .tcp:
            // Over TCP (typically local or VPN), cleartext is fine and simpler
            return [
                "Cleartxt Passwrd",
                "2-Way Randnum exchange",
                "Randnum Exchange"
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
