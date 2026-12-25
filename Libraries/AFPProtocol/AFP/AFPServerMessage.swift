// AFPServerMessage.swift
// AFPProtocol
//
// Wire types and structured events for AFP server messages (FPGetSrvrMsg, 0x26)
// and asynchronous Attention notifications (ASP SPFunction=8 / DSI Command=8).
//
// Spec references:
// - AppleTalk Filing Protocol Version 2.1 (1992), pp. 10–14 ("New AFPUserBytes
//   definitions", "afpGetSrvrMsg")
// - Inside AppleTalk, 2nd Ed., Chapter 11 (ASP SPAttention) & Chapter 13 (AFP)
// - Apple Filing Protocol Reference (AFP 3.0+ UTF-8 server messages, kUTF8SrvrMsg)

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Message type field for `FPGetSrvrMsg` (command `0x26`).
///
/// Per AFP 2.1 spec pp. 13–14:
/// - `0` (`kLoginMessage`): login greeting queried after `FPLogin`.
/// - `1` (`kServerMessage`): live broadcast or shutdown message queried in
///   response to an Attention packet with the Server Message bit (`0x2000`) set.
public enum AFPServerMessageType: UInt16, Sendable, Equatable, Hashable {
    /// Login greeting message (`0`).
    case login = 0
    /// Live server or shutdown message (`1`).
    case server = 1
}

/// Bitmap field for `FPGetSrvrMsg` (command `0x26`).
public struct AFPServerMessageBitmap: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    /// Bit 0 (`0x0001`): Request/return the message string (AFP 2.1+).
    public static let message = AFPServerMessageBitmap(rawValue: 0x0001)
    /// Bit 1 (`0x0002`): Encode message as UTF-8 with a 2-byte big-endian length prefix (AFP 3.0+).
    public static let utf8Message = AFPServerMessageBitmap(rawValue: 0x0002)
}

/// Decoded reply from `FPGetSrvrMsg`.
public struct AFPServerMessageReply: Sendable, Equatable {
    public let type: AFPServerMessageType
    public let bitmap: AFPServerMessageBitmap
    /// Decoded message text with Classic Mac CR line endings normalized to LF.
    public let message: String
    /// Raw encoded message payload bytes (excluding length prefix).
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

/// Decoded 16-bit AFP attention code (`AFPUserBytes`) carried by both
/// ASP Attention (`SPFunction = 8`) and DSI Attention (`DSIAttention`, command `8`).
///
/// Upper 4 bits (`0xF000`) are flags; lower 12 bits (`0x0FFF`) carry the
/// shutdown countdown in minutes (`0...4094`, with `0x0FFF` = cancel).
public struct AFPAttentionCode: Sendable, Equatable, Hashable {
    public let rawValue: UInt16

    /// Bit 15 (`0x8000`): Server shutdown or user disconnect pending.
    public static let shutdownMask: UInt16 = 0x8000
    /// Bit 14 (`0x4000`): Server crash / immediate disconnect with minimal flushing.
    public static let serverCrashMask: UInt16 = 0x4000
    /// Bit 13 (`0x2000`): Server message available — client should call `FPGetSrvrMsg(type: .server)`.
    public static let serverMessageMask: UInt16 = 0x2000
    /// Bit 12 (`0x1000`): User disconnect / do not reconnect (meaningful with `shutdownMask`).
    public static let disconnectMask: UInt16 = 0x1000
    /// Lower 12 bits (`0x0FFF`): Minutes until shutdown (`0...4094`) or `0x0FFF` to cancel.
    public static let minutesMask: UInt16 = 0x0FFF
    /// Sentinel value (`0x0FFF` / 4095) cancelling a previously announced shutdown/disconnect.
    public static let cancelSentinel: UInt16 = 0x0FFF

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    /// Bit 15: Server is shutting down or disconnecting the user.
    public var isShutdown: Bool {
        (rawValue & Self.shutdownMask) != 0
    }

    /// Bit 14: Server crash / unexpected immediate disconnect.
    public var isServerCrash: Bool {
        (rawValue & Self.serverCrashMask) != 0
    }

    /// Bit 13: A server message is available via `FPGetSrvrMsg(type: .server)`.
    public var hasServerMessage: Bool {
        (rawValue & Self.serverMessageMask) != 0
    }

    /// Bit 12: User is being disconnected / do not reconnect.
    public var isDisconnect: Bool {
        (rawValue & Self.disconnectMask) != 0
    }

    /// Raw lower 12-bit value (`0...4095`).
    public var rawMinutes: UInt16 {
        rawValue & Self.minutesMask
    }

    /// Whether this attention cancels a previously announced shutdown/disconnect (`0x8FFF`/`0x9FFF`/`0xAFFF`/`0xBFFF`).
    public var isShutdownCancelled: Bool {
        isShutdown && rawMinutes == Self.cancelSentinel
    }

    /// Minutes remaining until shutdown/disconnect, or `nil` if not a shutdown countdown (or if cancelled).
    public var shutdownMinutes: UInt16? {
        guard isShutdown, !isShutdownCancelled else { return nil }
        return rawMinutes
    }

    /// True if this code indicates a shutdown countdown or server crash.
    public var isShutdownOrCrash: Bool {
        isShutdown || isServerCrash
    }
}

/// Active shutdown or crash state for an AFP server connection.
public struct AFPShutdownState: Sendable, Equatable {
    /// Minutes reported by the server (`0` = shutting down now).
    public let minutesRemaining: UInt16
    /// True when the disconnect bit (`0x1000`) was set (targeted user disconnect / do not reconnect).
    public let isUserDisconnect: Bool
    /// True when the server crash bit (`0x4000`) was set.
    public let isServerCrash: Bool
    /// Optional server message accompanying the shutdown attention.
    public let message: String?
    /// Timestamp when the attention packet was received locally.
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

    /// Estimated wall-clock deadline computed from `receivedAt + minutesRemaining * 60`.
    public var estimatedDeadline: Date? {
        guard !isServerCrash, minutesRemaining > 0 else { return nil }
        return receivedAt.addingTimeInterval(TimeInterval(minutesRemaining) * 60)
    }

    /// Dynamic remaining minutes as of `now` (counts down cleanly between server attention updates).
    public func currentMinutesRemaining(at now: Date = Date()) -> Int {
        guard !isServerCrash else { return 0 }
        guard minutesRemaining > 0, let deadline = estimatedDeadline else { return 0 }
        let remainingSeconds = deadline.timeIntervalSince(now)
        if remainingSeconds <= 0 { return 0 }
        return Int((remainingSeconds + 59.999) / 60.0)
    }

    /// Concise human-readable headline for inline banners and CLI notices.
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

/// Structured server message / attention event emitted by `AFPClient` and `AFPSession`.
public enum AFPServerEventKind: Sendable, Equatable {
    /// Login greeting fetched after authentication (`FPGetSrvrMsg` type 0).
    case loginMessage(String)
    /// Live server broadcast message (`FPGetSrvrMsg` type 1 after `0x2000` attention).
    case serverMessage(String)
    /// Server shutdown or user disconnect warning (`0x8000` / `0x9000` / `0xA000` / `0xB000`).
    case shutdownWarning(minutes: UInt16, isUserDisconnect: Bool, message: String?)
    /// Previously announced shutdown/disconnect was cancelled (`0x8FFF` / `0x9FFF` / `0xAFFF` / `0xBFFF`).
    case shutdownCancelled(isUserDisconnect: Bool, message: String?)
    /// Server crash / immediate disconnect (`0x4000`).
    case serverCrash
    /// Raw attention code that does not match standard shutdown/crash/message semantics.
    case attention(AFPAttentionCode)
}

/// A timestamped, identifiable server message or attention notice.
public struct AFPServerNotice: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let kind: AFPServerEventKind
    public let receivedAt: Date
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

    /// True for shutdown warnings and server crashes (urgent / warning styling).
    public var isWarning: Bool {
        switch kind {
        case .shutdownWarning, .serverCrash:
            return true
        case .loginMessage, .serverMessage, .shutdownCancelled, .attention:
            return false
        }
    }

    /// True if this notice originated from a live server attention (not an initial login greeting).
    public var isLiveAttention: Bool {
        switch kind {
        case .loginMessage:
            return false
        case .serverMessage, .shutdownWarning, .shutdownCancelled, .serverCrash, .attention:
            return true
        }
    }

    /// The accompanying message body text, if present.
    public var messageText: String? {
        switch kind {
        case .loginMessage(let text), .serverMessage(let text):
            return text
        case .shutdownWarning(_, _, let message), .shutdownCancelled(_, let message):
            return message
        case .serverCrash, .attention:
            return nil
        }
    }

    /// Short category label suitable for UI badges, banners, and history lists.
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
        case .attention:
            return "Server Attention"
        }
    }

    /// Human-readable summary line combining headline and message text.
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
        case .attention(let code):
            return "Server attention (0x\(String(code.rawValue, radix: 16, uppercase: true)))."
        }
    }
}
