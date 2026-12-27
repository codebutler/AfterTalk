// ANAQuitApps.swift
// AppleNetworkAssistant
//
// Authentic Apple Network Assistant (ANA 3.6–4.0) & Apple Remote Desktop (ARD 1.0–1.2)
// Quit Applications command (opcode `0x41`).
//
// Authoritative reverse-engineered binary findings (`docs/reverse-engineering/01-ana-ard.md`):
// - Classic ANA 4.0 Admin (`Network_Assistant.pef` `FUN_1003a7d8 @ 0x1003a7d8`, `DLOG 4900`,
//   `STR# 1130 [5]`): sends opcode `0x41` with **0-byte payload** (`FUN_1003254c(0x41, 0, 0, ...)`).
// - Classic ANA 4.0 Client (`Network Assistant Startup`, `PROC_1003.bin @ 0x2800..0x2970`):
//   brings Finder (`'FNDR'`) to front, iterates running processes via `GetNextProcess` /
//   `GetProcessInformation`, and sends `'aevt'/'quit'` to every user application (`'APPL'`,
//   `'mfdr'`, `'cdev'`, `'APPC'`, `'APPD'`, excluding `'aIPG'`), replying on `0x0000` echoing
//   `0x41` with an `Int16` status code (`0x0000` OK, `0x000E` modal dialog open, `0x0013` no
//   privileges, `0x0014` Network Assistant admin open / busy, `0x0018` screen sharing active,
//   `0x001E` screen locked).
// - Mac OS X ARD 1.0–1.2 (`ARD Agent` `Handler_0x41 @ 0x0002c758`, `FUN_0000ebb4 @ 0x0000ebb4`):
//   reuses the exact same opcode `0x41` (`naprivs & 0x80000020`) to send `'aevt'/'rlgo'` to
//   `loginwindow` (Log Out Current User, quitting all user applications).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - Authentic Quit Applications Wire Models & Status Codes

/// Authentic ANA 4.0 Quit Applications scope.
///
/// Binary verification (`Network_Assistant.pef` `FUN_1003a7d8`, `PROC_1003.bin @ 0x2800`,
/// `ARD Agent` `Handler_0x41 @ 0x0002c758`) confirms that ANA 4.0's native `0x41` opcode
/// quits **all running applications** (leaving Finder running on Classic Mac OS, or logging out
/// the console user on Mac OS X ARD 1.x) and carries no per-application name or save-mode byte.
public enum ANAQuitApplicationsTarget: Sendable, Equatable {
    /// Quit all running applications on the workstation via authentic opcode `0x41` (0-byte payload).
    case allApplications
}

/// Authentic `Int16` status codes returned by opcode `0x41` Quit Applications
/// (`Network_Assistant.pef` `FUN_1003a7d8` & `STR# 1030 [117, 119, 149, 226]`;
/// `ARD Agent` `Handler_0x41 @ 0x0002c758`, `FUN_0000ebb4`).
public enum ANAQuitApplicationsStatus: Int16, Sendable, Equatable, CustomStringConvertible {
    /// All running applications were sent `'aevt'/'quit'` cleanly (`0x0000`).
    case ok = 0x0000
    /// General error while quitting applications (`0x0001`).
    case generalError = 0x0001
    /// A modal dialog is open on the workstation screen, blocking quit (`0x000E`; `STR# 1030 [117]`).
    case modalDialogOpen = 0x000E
    /// Authenticated administrator lacks `openQuitLogout` privilege (`0x80000020`) (`0x0013`).
    case noPrivileges = 0x0013
    /// Workstation is busy or has Network Assistant Admin open (`0x0014`; `STR# 1030 [149]`).
    case busyOrAdminOpen = 0x0014
    /// Blocked because screen sharing is currently active (`0x0018`; `FUN_0000ebb4`).
    case screenSharingActive = 0x0018
    /// Blocked because the workstation screen is locked (`0x001E`; `Handler_0x41`).
    case screenLocked = 0x001E

    public var description: String {
        switch self {
        case .ok:
            return "Quit all running applications."
        case .generalError:
            return "Could not quit applications because an error occurred (0x01)."
        case .modalDialogOpen:
            return "Could not quit applications because a modal dialog is on the screen (0x0E)."
        case .noPrivileges:
            return "Not authorized to quit applications (missing open/quit/logout privilege 0x13)."
        case .busyOrAdminOpen:
            return "Could not quit applications because Network Assistant is open or workstation is busy (0x14)."
        case .screenSharingActive:
            return "Could not quit applications while screen sharing is active (0x18)."
        case .screenLocked:
            return "Could not quit applications while the screen is locked (0x1E)."
        }
    }
}

/// Result returned by `ANASession.quitApplications()`.
public struct ANAQuitApplicationsResult: Sendable, Equatable, Codable {
    /// Target computer name from the session endpoint.
    public let computerName: String
    /// Raw big-endian `Int16` status code returned in the `0x0000` reply echoing `0x41`.
    public let statusCode: Int16
    /// Human-readable status summary.
    public let message: String

    public init(computerName: String, statusCode: Int16, message: String) {
        self.computerName = computerName
        self.statusCode = statusCode
        self.message = message
    }
}

/// Wire codec for authentic ANA 4.0 Quit Applications (`0x41`).
public enum ANAQuitApplicationsWireCodec {
    /// Encode opcode `0x41` Quit Applications request payload (`0` bytes, matching
    /// `Network_Assistant.pef` `FUN_1003a7d8 @ 0x1003a7d8`: `FUN_1003254c(0x41, 0, 0, ...)`).
    public static func encodeRequest(_ target: ANAQuitApplicationsTarget = .allApplications) -> Data {
        switch target {
        case .allApplications:
            return Data()
        }
    }

    /// Decode the `Int16` big-endian status code returned in the `0x0000` RPC reply echoing `0x41`.
    public static func decodeReplyStatus(_ body: Data) throws -> ANAStatusCode {
        guard body.count >= 2 else {
            throw ANAWireError.truncatedData(expected: 2, available: body.count)
        }
        return ANAStatusCode(rawValue: Int16(bitPattern: ANAWireCodec.readBE16(body, at: 0)))
    }
}

// MARK: - ANASession Quit Applications Extension

extension ANASession {

    /// Quit all running applications on the remote workstation using authentic ANA 4.0 opcode `0x41`
    /// (`Network_Assistant.pef` `FUN_1003a7d8`, Classic `PROC_1003.bin @ 0x2800`, `ARD Agent`
    /// `Handler_0x41 @ 0x0002c758`).
    ///
    /// - On Classic Mac OS 8/9 (`Network Assistant Startup`), brings Finder to the front and sends
    ///   `'aevt'/'quit'` to every running user application (leaving Finder open).
    /// - On Mac OS X (`ARD Agent`), sends `'aevt'/'rlgo'` to `loginwindow` (logging out the user
    ///   after quitting all user applications).
    /// - Requires `naprivs & 0x80000020` (`ANAPrivileges.openQuitLogout`).
    @discardableResult
    public func quitApplications(
        _ target: ANAQuitApplicationsTarget = .allApplications
    ) async throws -> ANAQuitApplicationsResult {
        let payload = ANAQuitApplicationsWireCodec.encodeRequest(target)
        let body = try await sendRPC(handlerID: ANAOpcodes.logoutUser, payload: payload)
        let status: ANAStatusCode
        do {
            status = try ANAQuitApplicationsWireCodec.decodeReplyStatus(body)
        } catch let wire as ANAWireError {
            throw ANAClientError.wireError(wire)
        }

        let mapped = ANAQuitApplicationsStatus(rawValue: status.rawValue)
        guard status == .ok else {
            let detail = mapped?.description ?? "Opcode 0x41 Quit Applications failed (\(status))"
            throw ANAClientError.remoteError(status, detail)
        }

        return ANAQuitApplicationsResult(
            computerName: endpoint.name,
            statusCode: status.rawValue,
            message: mapped?.description ?? "Quit all running applications."
        )
    }
}
