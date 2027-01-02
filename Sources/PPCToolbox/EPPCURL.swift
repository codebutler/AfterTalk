// EPPCURL.swift
// PPCToolbox
//
// The address of a program on another Mac (`eppc://`).

import Foundation
import Utilities

// MARK: - EPPC URL Parser (Zero Regex, RFC 3986 Compliant)

/// Parsed representation of a Mac OS 9 / macOS Remote Apple Events URL
/// (`eppc://[user[:password]@]host[:port][/AppName]`).
///
/// Parsed with a deterministic character scanner and percent-decoder (zero regexes).
public struct EPPCURL: Equatable, Sendable {
    public let host: String
    public let port: UInt16
    public let username: String?
    public let password: String?
    public let applicationName: String?

    public init(
        host: String,
        port: UInt16 = PPCConstants.defaultEPPCPort,
        username: String? = nil,
        password: String? = nil,
        applicationName: String? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.applicationName = applicationName
    }

    /// `raw` without the password of an `eppc://` address, for logs and labels. Text that isn't such an
    /// address comes back unchanged. Nothing is rejected, so an address that doesn't parse is safe
    /// to show as well. A password may have been typed with a `/`, `:` or `@` in it, so everything from the first
    /// `:` to the last `@` is left out, also where `parse(_:)` would end the password earlier.
    public static func redactingPassword(in raw: String) -> String {
        let prefix = "eppc://"
        guard let start = raw.firstIndex(where: { !$0.isWhitespace }),
              raw[start...].prefix(prefix.count).lowercased() == prefix else { return raw }
        let authorityStart = raw.index(start, offsetBy: prefix.count)
        guard let at = raw[authorityStart...].lastIndex(of: "@"),
              let colon = raw[authorityStart..<at].firstIndex(of: ":") else { return raw }
        return String(raw[..<colon]) + String(raw[at...])
    }

    /// Parse an `eppc://[user[:pass]@]host[:port][/AppName]` URL string.
    public static func parse(_ raw: String) throws -> EPPCURL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "eppc://"
        guard trimmed.count > prefix.count,
              trimmed.prefix(prefix.count).lowercased() == prefix else {
            throw PPCError.invalidEPPCURL("URL must begin with 'eppc://'")
        }
        let remainder = Substring(trimmed.dropFirst(prefix.count))

        // Split authority from optional /AppName path at the first '/'.
        let authority: Substring
        let appName: String?
        if let slashIdx = remainder.firstIndex(of: "/") {
            authority = remainder[..<slashIdx]
            let rawPath = String(remainder[remainder.index(after: slashIdx)...])
            let decoded = percentDecode(rawPath)
            appName = decoded.isEmpty ? nil : decoded
        } else {
            authority = remainder
            appName = nil
        }

        // Split optional userinfo@hostport at the LAST '@' (passwords may contain '@').
        let hostPort: Substring
        let username: String?
        let password: String?
        if let atIdx = authority.lastIndex(of: "@") {
            let userInfo = authority[..<atIdx]
            hostPort = authority[authority.index(after: atIdx)...]
            if let colonIdx = userInfo.firstIndex(of: ":") {
                username = percentDecode(String(userInfo[..<colonIdx]))
                password = percentDecode(String(userInfo[userInfo.index(after: colonIdx)...]))
            } else {
                username = percentDecode(String(userInfo))
                password = nil
            }
        } else {
            hostPort = authority
            username = nil
            password = nil
        }

        // Parse host and optional :port (supporting bracketed IPv6 literals [::1]:3031).
        let host: String
        let port: UInt16
        if hostPort.hasPrefix("[") {
            guard let closeIdx = hostPort.firstIndex(of: "]") else {
                throw PPCError.invalidEPPCURL("Unclosed IPv6 bracket in host")
            }
            host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<closeIdx])
            let afterBracket = hostPort[hostPort.index(after: closeIdx)...]
            if afterBracket.isEmpty {
                port = PPCConstants.defaultEPPCPort
            } else if afterBracket.hasPrefix(":") {
                let portStr = String(afterBracket.dropFirst())
                guard let parsed = UInt16(portStr), parsed > 0 else {
                    throw PPCError.invalidEPPCURL("Invalid port")
                }
                port = parsed
            } else {
                throw PPCError.invalidEPPCURL("Unexpected characters after IPv6 host")
            }
        } else if let colonIdx = hostPort.lastIndex(of: ":") {
            host = String(hostPort[..<colonIdx])
            let portStr = String(hostPort[hostPort.index(after: colonIdx)...])
            guard let parsed = UInt16(portStr), parsed > 0 else {
                // Without what was read: it is a part of the password if that has a `/` in it.
                throw PPCError.invalidEPPCURL("Invalid port")
            }
            port = parsed
        } else {
            host = String(hostPort)
            port = PPCConstants.defaultEPPCPort
        }

        guard !host.isEmpty else {
            throw PPCError.invalidEPPCURL("Host cannot be empty")
        }

        return EPPCURL(
            host: host,
            port: port,
            username: username,
            password: password,
            applicationName: appName
        )
    }

    /// RFC 3986 percent-decoding without Foundation ICU/NSString regex dependencies.
    private static func percentDecode(_ input: String) -> String {
        let bytes = Array(input.utf8)
        var decoded: [UInt8] = []
        decoded.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25, i + 2 < bytes.count,
               let hi = hexVal(bytes[i + 1]), let lo = hexVal(bytes[i + 2]) {
                decoded.append((hi << 4) | lo)
                i += 3
            } else {
                decoded.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: decoded, as: UTF8.self)
    }

    private static func hexVal(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}
