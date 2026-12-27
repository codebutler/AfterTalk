// AFPServerMessage.swift
// AFPProtocol
//
// Wire types and structured events for AFP server messages (`FPGetSrvrMsg`, command 0x26)
// and asynchronous Attention notifications (ASP `SPAttention` SPFunction=8 / DSI `DSIAttention` Command=8).
//
// Authoritative spec references:
// - AppleShare 3.0 Developer's Kit: AppleTalk Filing Protocol Version 2.1 (1992):
//   * p. 7 (PDF p. 11): `FPGetSrvrInfo` Flags bit 3 (`SupportsServerMessages`, 0x0008)
//   * pp. 10–12 (PDF pp. 14–16): `AFPUserBytes` 16-bit attention bit layout & valid combinations
//   * pp. 13–14 (PDF pp. 17–18): `afpGetSrvrMsg` (command 38 / 0x26) request, reply, & result codes
// - Inside AppleTalk, 2nd Ed. (1990):
//   * Chapter 11, pp. 11-13–14, 11-22, 11-35–36, 11-39, Figs. 11-8 & 11-15: ASP `SPAttention`
//   * Chapter 13, pp. 13-95–97: `FPGetSrvrInfo` reply block & Flags word at offset 8
// - Apple Filing Protocol Reference (AFP 3.0+ & DSI):
//   * `FPGetSrvrMsg` `kUTF8SrvrMsg` (bitmap bit 1 = 0x0002, 2-byte big-endian length prefix)
//   * `DSIAttention` (DSI command 8, one-way server-to-client 2-byte attention quantum)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// `MessageType` field (2-byte big-endian `UInt16` at request/reply offset 2/0) for
/// `FPGetSrvrMsg` (`afpGetSrvrMsg`, command code `38` / `0x26`).
///
/// Spec: *AppleTalk Filing Protocol Version 2.1* (1992), pp. 13–14:
/// - `0` (`kLoginMessage`): login greeting queried after `FPLogin`; returns a zero-length
///   string if no login greeting is configured.
/// - `1` (`kServerMessage`): live broadcast or shutdown message; MUST be queried immediately
///   whenever an ASP/DSI Attention arrives with the Server Message bit (`0x2000`) set.
public enum AFPServerMessageType: UInt16, Sendable, Equatable, Hashable {
    /// Login greeting message (`0`, `kLoginMessage`).
    case login = 0
    /// Live server broadcast or shutdown message (`1`, `kServerMessage`).
    case server = 1
}

/// `MessageBitmap` field (2-byte big-endian `UInt16` at request offset 4 / reply offset 2)
/// for `FPGetSrvrMsg` (command `0x26`).
///
/// Spec: *AFP Version 2.1* pp. 13–14 (bit 0) and *Apple Filing Protocol Reference* (AFP 3.0+, bit 1).
/// Bits 2–15 are reserved and MUST be zero; unrecognized bits cause the server to return
/// `afpBitmapError` (`-5004`). In particular, sending bit 1 (`0x0002`) to an AFP 2.1/2.2 server
/// returns `-5004`.
public struct AFPServerMessageBitmap: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    /// Bit 0 (`0x0001`, `kSrvrMsg`): Request/return the message string (AFP 2.1+).
    public static let message = AFPServerMessageBitmap(rawValue: 0x0001)
    /// Bit 1 (`0x0002`, `kUTF8SrvrMsg`): Encode `ServerMessage` as UTF-8 with a 2-byte big-endian
    /// length prefix instead of a 1-byte MacRoman Pascal string (AFP 3.0+ only).
    public static let utf8Message = AFPServerMessageBitmap(rawValue: 0x0002)
}

/// Decoded reply block from `FPGetSrvrMsg` (command `0x26`).
///
/// Reply wire layout (*AFP Version 2.1* p. 14; *AFP Reference* 3.0+):
/// - Offset 0 (2 bytes, BE): `MessageType` (`0` = login, `1` = server)
/// - Offset 2 (2 bytes, BE): `MessageBitmap` (`0x0001` MacRoman; `0x0003` UTF-8)
/// - Offset 4 (variable): `ServerMessage` string (omitted if bit 0 is clear; 1-byte length +
///   MacRoman `Str199` up to 199 text bytes when bit 1 is clear; 2-byte BE length + UTF-8 bytes
///   when bit 1 is set).
public struct AFPServerMessageReply: Sendable, Equatable {
    /// Echoed message type (`0` = login, `1` = server).
    public let type: AFPServerMessageType
    /// Returned message bitmap indicating presence and encoding of `message`.
    public let bitmap: AFPServerMessageBitmap
    /// Decoded message text with Classic Mac CR (`0x0D`) line endings normalized to LF (`0x0A`).
    public let message: String
    /// Raw encoded message payload bytes excluding the 1-byte or 2-byte length prefix.
    public let rawBytes: Data

    public init(
        type: AFPServerMessageType,
        bitmap: AFPServerMessageBitmap,
        message: String,
        rawBytes: Data
    ) {
        self.type = type
        self.bitmap = bitmap
        self.message = message
        self.rawBytes = rawBytes
    }
}

/// Decoded 16-bit AFP attention code (`AFPUserBytes`, big-endian `UInt16`) carried identically by:
/// - **ASP Attention** (*Inside AppleTalk, 2nd Ed.* Ch. 11, pp. 11-35–36, Fig. 11-15: `SPFunction = 8`,
///   ATP user bytes `[2..3]`, non-zero required on the wire).
/// - **DSI Attention** (*Apple Filing Protocol Reference*, DSI Command `8`: 2-byte payload).
///
/// Bit layout (*AFP Version 2.1*, pp. 10–12, "New AFPUserBytes definitions"):
/// - Bits 15..12 (`0xF000`): 4 attention flag bits (`ShutDown`, `ServerCrash`, `ServerMessage`, `Disconnect`).
/// - Bits 11..0 (`0x0FFF`): Minutes until shutdown/disconnect (`0...4094`), or `0x0FFF` (`4095`) to cancel.
///
/// Valid AFP 2.1 high-nibble combinations (p. 12):
/// - `0x8000 | mins`: Server shutting down in `mins` minutes (`0x8FFF` = cancelled), no message.
/// - `0x9000 | mins`: User disconnect in `mins` minutes (`0x9FFF` = cancelled), no message.
/// - `0xA000 | mins`: Server shutting down in `mins` minutes (`0xAFFF` = cancelled) **with message**.
/// - `0xB000 | mins`: User disconnect in `mins` minutes (`0xBFFF` = cancelled) **with message**.
/// - `0x4000`: Server crash — immediate disconnect with minimal flushing (no message; minutes ignored).
/// - `0x2000`: User/server message available (call `FPGetSrvrMsg(type: .server)` immediately).
public struct AFPAttentionCode: Sendable, Equatable, Hashable {
    /// Raw 16-bit big-endian attention code (`AFPUserBytes`).
    public let rawValue: UInt16

    /// Bit 15 (`0x8000`, `kShutDownNotifyMask`): Server shutdown or user disconnect pending.
    public static let shutdownMask: UInt16 = 0x8000
    /// Bit 14 (`0x4000`, `ServerCrash`): Server crash / immediate disconnect with minimal flushing.
    public static let serverCrashMask: UInt16 = 0x4000
    /// Bit 13 (`0x2000`, `kMsgNotifyMask`): Server message available — issue `FPGetSrvrMsg(type: .server)`.
    public static let serverMessageMask: UInt16 = 0x2000
    /// Bit 12 (`0x1000`, `kDisconnectNotifyMask` / `dontReconnect`): Targeted user disconnect
    /// (per AFP 2.1 p. 12, meaningful only when `shutdownMask` is also set).
    public static let disconnectMask: UInt16 = 0x1000
    /// Lower 12 bits (`0x0FFF`): Shutdown countdown in minutes (`0...4094`) or `0x0FFF` to cancel.
    public static let minutesMask: UInt16 = 0x0FFF
    /// Sentinel value (`0x0FFF` / `4095`) in the low 12 bits cancelling a previously announced shutdown.
    public static let cancelSentinel: UInt16 = 0x0FFF
    /// AFP 2.2+ Server Notification attention code (`0x3001`, `kSupportsSrvrNotify`).
    /// Verified from `AppleShare Client 3.8.8` (`DRVR 41 @ 0x0cde` → `FUN_0000282e`):
    /// upper nibble `0x3` with bit 0 set signals a volume/directory change notification (cache invalidation)
    /// and must NOT be treated as a `0x2000` Server Message (`FPGetSrvrMsg`) or `0x1000` Disconnect!
    public static let serverNotificationRawValue: UInt16 = 0x3001

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    /// True when this attention is an AFP 2.2+ Server Notification (`0x3001`, upper nibble `0x3` + bit 0).
    /// Verified from `AppleShare Client 3.8.8` (`DRVR 41 @ 0x0cde`, `FUN_0000282e`).
    public var isServerNotification: Bool {
        (rawValue & 0xF000) == 0x3000 && (rawValue & 0x0001) != 0
    }

    /// Bit 15 (`0x8000`): Server is shutting down or disconnecting the user.
    public var isShutdown: Bool {
        // Test AFP 2.1 ShutDown flag (bit 15, 0x8000)
        (rawValue & Self.shutdownMask) != 0
    }

    /// Bit 14 (`0x4000`): Server crash / unexpected immediate disconnect.
    public var isServerCrash: Bool {
        // Test AFP 2.1 ServerCrash flag (bit 14, 0x4000)
        (rawValue & Self.serverCrashMask) != 0
    }

    /// Bit 13 (`0x2000`): A server message is available via `FPGetSrvrMsg(type: .server)`.
    /// Note: `0x3001` (AFP 2.2+ Server Notification) also has bit 13 set in its upper nibble `0x3`
    /// and is explicitly excluded here per `DRVR 41 @ 0x0cde`.
    public var hasServerMessage: Bool {
        guard !isServerNotification else { return false }
        // Test AFP 2.1 Server Message flag (bit 13, 0x2000)
        return (rawValue & Self.serverMessageMask) != 0
    }

    /// Bit 12 (`0x1000`): User is being disconnected / do not reconnect.
    /// Excludes `0x3001` (AFP 2.2+ Server Notification) per `DRVR 41 @ 0x0cde`.
    public var isDisconnect: Bool {
        guard !isServerNotification else { return false }
        // Test AFP 2.1 Disconnect / dontReconnect flag (bit 12, 0x1000)
        return (rawValue & Self.disconnectMask) != 0
    }

    /// Raw lower 12-bit value (`0...4095`).
    public var rawMinutes: UInt16 {
        // Mask off the upper 4 flag bits (0xF000) to isolate the 12-bit minute/cancel field
        rawValue & Self.minutesMask
    }

    /// True when this attention cancels a previously announced shutdown/disconnect
    /// (`0x8FFF`, `0x9FFF`, `0xAFFF`, or `0xBFFF` per AFP 2.1 p. 12).
    public var isShutdownCancelled: Bool {
        // Cancel sentinel 0x0FFF (4095) is only defined when ShutDown (0x8000) is set
        isShutdown && rawMinutes == Self.cancelSentinel
    }

    /// Minutes remaining until shutdown/disconnect (`0...4094`), or `nil` if not an active
    /// shutdown countdown (or if `0x0FFF` cancelled it).
    public var shutdownMinutes: UInt16? {
        guard isShutdown, !isShutdownCancelled else { return nil }
        return rawMinutes
    }

    /// True if this attention indicates either a scheduled shutdown (`0x8000`) or crash (`0x4000`).
    public var isShutdownOrCrash: Bool {
        isShutdown || isServerCrash
    }
}

/// Active shutdown or crash state tracked on an AFP client session after receiving a
/// `ShutDown` (`0x8000`) or `ServerCrash` (`0x4000`) attention packet.
public struct AFPShutdownState: Sendable, Equatable {
    /// Whole minutes reported by the server (`0...4094`; `0` = shutting down immediately).
    public let minutesRemaining: UInt16
    /// True when bit 12 (`0x1000`, Disconnect / do not reconnect) was set alongside `0x8000`.
    public let isUserDisconnect: Bool
    /// True when bit 14 (`0x4000`, ServerCrash) was set.
    public let isServerCrash: Bool
    /// Optional shutdown message fetched via `FPGetSrvrMsg(type: .server)` when bit 13 (`0x2000`) was set.
    public let message: String?
    /// Local wall-clock timestamp when the attention packet was received.
    public let receivedAt: Date

    public init(
        minutesRemaining: UInt16,
        isUserDisconnect: Bool,
        isServerCrash: Bool,
        message: String?,
        receivedAt: Date = Date()
    ) {
        self.minutesRemaining = minutesRemaining
        self.isUserDisconnect = isUserDisconnect
        self.isServerCrash = isServerCrash
        self.message = message
        self.receivedAt = receivedAt
    }

    /// Estimated local deadline (`receivedAt + minutesRemaining * 60`) for non-crash countdowns.
    public var estimatedDeadline: Date? {
        guard !isServerCrash, minutesRemaining > 0 else { return nil }
        return receivedAt.addingTimeInterval(TimeInterval(minutesRemaining) * 60)
    }

    /// Dynamic remaining minutes as of `now`, counting down cleanly between server attention updates.
    public func currentMinutesRemaining(at now: Date = Date()) -> Int {
        guard !isServerCrash else { return 0 }
        guard minutesRemaining > 0, let deadline = estimatedDeadline else { return 0 }
        let remainingSeconds = deadline.timeIntervalSince(now)
        if remainingSeconds <= 0 { return 0 }
        // Ceiling to whole minutes so e.g. 4m 01s displays as 5 min until a full minute elapses
        return Int((remainingSeconds + 59.999) / 60.0)
    }

    /// Concise human-readable headline for inline Platinum placards, Connection Info, and CLI `stderr`.
    public func headline(at now: Date = Date()) -> String {
        if isServerCrash {
            return "Server disconnected unexpectedly (crash)."
        }
        let mins = currentMinutesRemaining(at: now)
        if isUserDisconnect {
            if mins == 0 {
                return "You are being disconnected from the server."
            }
            let unit = mins == 1 ? "minute" : "minutes"
            return "You will be disconnected in \(mins) \(unit)."
        } else {
            if mins == 0 {
                return "Server is shutting down immediately."
            }
            let unit = mins == 1 ? "minute" : "minutes"
            return "Server shutting down in \(mins) \(unit)."
        }
    }
}

/// Structured server message or asynchronous attention event emitted by `AFPClient` and `AFPSession`.
public enum AFPServerEventKind: Sendable, Equatable {
    /// Login greeting fetched automatically after authentication (`FPGetSrvrMsg` `MessageType = 0`).
    case loginMessage(String)
    /// Live server broadcast message fetched via `FPGetSrvrMsg` `MessageType = 1` after a `0x2000` attention.
    case serverMessage(String)
    /// Server shutdown or targeted user disconnect warning (`0x8000`/`0x9000`/`0xA000`/`0xB000`).
    case shutdownWarning(minutes: UInt16, isUserDisconnect: Bool, message: String?)
    /// Previously announced shutdown/disconnect cancelled (`0x8FFF`/`0x9FFF`/`0xAFFF`/`0xBFFF`).
    case shutdownCancelled(isUserDisconnect: Bool, message: String?)
    /// Server crash / immediate disconnect (`0x4000`).
    case serverCrash
    /// AFP 2.2+ Server Notification (`0x3001`, `DRVR 41 :: FUN_0000282e`): volume/directory change
    /// signal for client cache invalidation.
    case serverNotification
    /// Unclassified non-zero attention code (e.g. Apple-reserved bit pattern).
    case attention(AFPAttentionCode)
}

/// A timestamped, identifiable server message or attention notice delivered to UI and CLI consumers.
public struct AFPServerNotice: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let kind: AFPServerEventKind
    public let receivedAt: Date
    /// Originating 16-bit attention code, or `nil` for login greetings fetched after `FPLogin`.
    public let attentionCode: AFPAttentionCode?

    public init(
        id: UUID = UUID(),
        kind: AFPServerEventKind,
        receivedAt: Date = Date(),
        attentionCode: AFPAttentionCode? = nil
    ) {
        self.id = id
        self.kind = kind
        self.receivedAt = receivedAt
        self.attentionCode = attentionCode
    }

    /// True for shutdown warnings and server crashes.
    public var isWarning: Bool {
        switch kind {
        case .shutdownWarning, .serverCrash:
            return true
        case .loginMessage, .serverMessage, .shutdownCancelled, .serverNotification, .attention:
            return false
        }
    }

    /// True if this notice arrived asynchronously via ASP/DSI Attention (as opposed to an initial login greeting).
    public var isLiveAttention: Bool {
        switch kind {
        case .loginMessage:
            return false
        case .serverMessage, .shutdownWarning, .shutdownCancelled, .serverCrash, .serverNotification, .attention:
            return true
        }
    }

    /// Accompanying message body text from `FPGetSrvrMsg`, if present.
    public var messageText: String? {
        switch kind {
        case .loginMessage(let text), .serverMessage(let text):
            return text
        case .shutdownWarning(_, _, let message), .shutdownCancelled(_, let message):
            return message
        case .serverCrash, .serverNotification, .attention:
            return nil
        }
    }

    /// Short category label for Connection Info tables, banners, and CLI prefixes.
    public var categoryLabel: String {
        switch kind {
        case .loginMessage:
            return "Login Greeting"
        case .serverMessage:
            return "Server Message"
        case .shutdownWarning(_, let isUserDisconnect, _):
            return isUserDisconnect ? "Disconnect Warning" : "Shutdown Warning"
        case .shutdownCancelled(let isUserDisconnect, _):
            return isUserDisconnect ? "Disconnect Cancelled" : "Shutdown Cancelled"
        case .serverCrash:
            return "Server Disconnected"
        case .serverNotification:
            return "Server Notification"
        case .attention:
            return "Server Attention"
        }
    }

    /// Single-string human-readable summary combining any shutdown headline with message text.
    public var summaryText: String {
        switch kind {
        case .loginMessage(let text), .serverMessage(let text):
            return text
        case .shutdownWarning(let minutes, let isUserDisconnect, let message):
            let base: String
            if isUserDisconnect {
                base = minutes == 0
                    ? "You are being disconnected from the server."
                    : "You will be disconnected in \(minutes) \(minutes == 1 ? "minute" : "minutes")."
            } else {
                base = minutes == 0
                    ? "Server is shutting down immediately."
                    : "Server shutting down in \(minutes) \(minutes == 1 ? "minute" : "minutes")."
            }
            if let message, !message.isEmpty {
                return "\(base) \(message)"
            }
            return base
        case .shutdownCancelled(let isUserDisconnect, let message):
            let base = isUserDisconnect
                ? "Scheduled disconnect was cancelled."
                : "Server shutdown was cancelled."
            if let message, !message.isEmpty {
                return "\(base) \(message)"
            }
            return base
        case .serverCrash:
            return "Server disconnected unexpectedly (crash)."
        case .serverNotification:
            return "Server volume notification received (0x3001)."
        case .attention(let code):
            return "Server attention (0x\(String(code.rawValue, radix: 16, uppercase: true)))."
        }
    }
}
